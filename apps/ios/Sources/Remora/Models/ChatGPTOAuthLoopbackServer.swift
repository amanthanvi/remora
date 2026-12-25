import Foundation
import Network

/// One-shot HTTP listener that receives the ChatGPT login redirect.
///
/// It listens on the loopback addresses only, so nothing outside this device can
/// connect, and it keeps waiting until a request carries this attempt's `state`.
/// All mutable state is confined to `queue`.
final class ChatGPTOAuthLoopbackServer: @unchecked Sendable {
    /// The redirect uses `localhost`, which can resolve to either address. Both are
    /// required: leaving one free would let another process receive the redirect.
    static let bindAddresses: [NWEndpoint.Host] = [.ipv4(.loopback), .ipv6(.loopback)]
    static let maxRequestBytes = 16 * 1024
    static let maxConnections = 8

    private static let headTerminator = Data("\r\n\r\n".utf8)

    private let publicHost: String
    private let port: UInt16
    private let path: String
    private let expectedState: String
    private let timeout: DispatchTimeInterval
    private let requestTimeout: DispatchTimeInterval
    private let queue = DispatchQueue(label: "com.remora.app.chatgpt-oauth")

    private var listeners: [NWListener] = []
    private var readyListeners = 0
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var startContinuation: CheckedContinuation<String, Error>?
    private var callbackContinuation: CheckedContinuation<URL, Error>?
    private var result: Result<URL, Error>?

    init(
        publicHost: String,
        port: UInt16,
        path: String,
        expectedState: String,
        timeout: DispatchTimeInterval,
        requestTimeout: DispatchTimeInterval = .seconds(5)
    ) {
        self.publicHost = publicHost
        self.port = port
        self.path = path
        self.expectedState = expectedState
        self.timeout = timeout
        self.requestTimeout = requestTimeout
    }

    /// Starts listening and returns the redirect URI to send to the login page.
    func start() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if case .failure(let error) = self.result {
                    continuation.resume(throwing: error)
                    return
                }
                self.startContinuation = continuation
                do {
                    self.listeners = try Self.bindAddresses.map(self.makeListener)
                } catch {
                    self.finish(with: .failure(error))
                    return
                }
                self.listeners.forEach { $0.start(queue: self.queue) }
                self.queue.asyncAfter(deadline: .now() + self.timeout) { [weak self] in
                    self?.finish(with: .failure(ChatGPTOAuthError.callbackTimedOut))
                }
            }
        }
    }

    func waitForCallback() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let result = self.result {
                    continuation.resume(with: result)
                } else {
                    self.callbackContinuation = continuation
                }
            }
        }
    }

    func stop() {
        queue.async {
            self.finish(with: .failure(ChatGPTOAuthError.cancelled))
        }
    }

    /// Returns the callback URL when `head` is a `GET` for exactly `path` that carries
    /// `expectedState`. A callback without it belongs to some other login attempt.
    static func callbackURL(
        requestHead head: Data,
        publicHost: String,
        port: UInt16,
        path: String,
        expectedState: String
    ) -> URL? {
        guard let requestLine = String(data: head, encoding: .utf8)?
            .components(separatedBy: "\r\n").first else {
            return nil
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "GET", parts[2] == "HTTP/1.1",
              parts[1].hasPrefix("\(path)?"),
              let url = URL(string: "http://\(publicHost):\(port)\(parts[1])"),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.path == path,
              components.fragment == nil,
              components.queryItems?.filter({ $0.name == "state" }).map(\.value) == [expectedState] else {
            return nil
        }
        return url
    }

    private func makeListener(on host: NWEndpoint.Host) throws -> NWListener {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw ChatGPTOAuthError.invalidCallbackURL
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: nwPort)
        // Lets the two addresses share the port. An address that is already taken still fails.
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            self.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            self?.listenerStateChanged(state)
        }
        return listener
    }

    private func listenerStateChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            readyListeners += 1
            guard readyListeners == listeners.count else { return }
            LLog.info("auth", "ChatGPT auth callback listener ready", fields: ["port": port])
            resumeStart(with: .success("http://\(publicHost):\(port)\(path)"))
        case .waiting(let error), .failed(let error):
            // Loopback is always available, so waiting means the port is taken.
            guard result == nil else { return }
            LLog.warn(
                "auth",
                "ChatGPT auth callback listener failed",
                fields: LLog.operationalFailureFields(operation: "callback_listener", error: error)
            )
            finish(with: .failure(error))
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard result == nil, connections.count < Self.maxConnections else {
            connection.cancel()
            return
        }
        connections[ObjectIdentifier(connection)] = connection
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + requestTimeout) { [weak self] in
            self?.connections[ObjectIdentifier(connection)] = nil
            connection.cancel()
        }
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: Self.maxRequestBytes - buffer.count
        ) { [weak self] data, _, isComplete, error in
            guard let self, self.connections[ObjectIdentifier(connection)] != nil else {
                connection.cancel()
                return
            }
            let request = buffer + (data ?? Data())
            if let end = request.range(of: Self.headTerminator) {
                self.handleRequest(head: request[..<end.lowerBound], on: connection)
            } else if isComplete || error != nil || request.count >= Self.maxRequestBytes {
                self.connections[ObjectIdentifier(connection)] = nil
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: request)
            }
        }
    }

    private func handleRequest(head: Data, on connection: NWConnection) {
        guard let callbackURL = Self.callbackURL(
            requestHead: head,
            publicHost: publicHost,
            port: port,
            path: path,
            expectedState: expectedState
        ) else {
            LLog.warn("auth", "ChatGPT auth callback request rejected")
            respond(
                status: "404 Not Found",
                body: "<h3>Not found</h3><p>Return to Remora and try signing in again.</p>",
                on: connection
            )
            return
        }
        LLog.info("auth", "ChatGPT auth callback accepted")
        respond(
            status: "200 OK",
            body: "<h3>Login complete</h3><p>You can return to Remora.</p>",
            on: connection
        )
        finish(with: .success(callbackURL))
    }

    private func respond(status: String, body: String, on connection: NWConnection) {
        // No longer tracked, so finishing the attempt does not cut the response off.
        connections[ObjectIdentifier(connection)] = nil
        let html = "<html><body>\(body)</body></html>"
        let response = [
            "HTTP/1.1 \(status)",
            "Content-Type: text/html; charset=UTF-8",
            "Connection: close",
            "Content-Length: \(html.utf8.count)",
            "",
            html
        ].joined(separator: "\r\n")
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// Settles the attempt once and closes everything it opened.
    private func finish(with result: Result<URL, Error>) {
        guard self.result == nil else { return }
        self.result = result
        listeners.forEach { $0.cancel() }
        listeners = []
        connections.values.forEach { $0.cancel() }
        connections = [:]
        if case .failure(let error) = result {
            resumeStart(with: .failure(error))
        }
        callbackContinuation?.resume(with: result)
        callbackContinuation = nil
    }

    private func resumeStart(with result: Result<String, Error>) {
        startContinuation?.resume(with: result)
        startContinuation = nil
    }
}
