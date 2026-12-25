import AuthenticationServices
import Darwin
import XCTest
@testable import Remora

final class ChatGPTOAuthLoopbackServerTests: XCTestCase {
    private let state = "expected-state"

    func testListensOnBothLoopbackAddressesOnly() async throws {
        let port = try freePort()
        let server = makeServer(port: port)
        _ = try await server.start()
        defer { server.cancel() }

        XCTAssertTrue(canConnect(to: "127.0.0.1", port: port))
        XCTAssertTrue(canConnect(to: "::1", port: port))

        let addresses = externalAddresses()
        try XCTSkipIf(addresses.isEmpty, "No non-loopback interface to test against")
        for address in addresses {
            XCTAssertFalse(canConnect(to: address, port: port), "Reachable through a network interface")
        }
    }

    func testUnrelatedRequestsDoNotEndTheLogin() async throws {
        let port = try freePort()
        let server = makeServer(port: port)
        let redirectURI = try await server.start()
        XCTAssertEqual(redirectURI, "http://localhost:\(port)/auth/callback")

        for target in [
            "/favicon.ico",
            "/auth/callback",
            "/auth/callback?code=abc",
            "/auth/callback?code=abc&state=another-attempt",
            "/auth/callback?error=access_denied"
        ] {
            let response = try exchange("GET \(target) HTTP/1.1\r\nHost: localhost\r\n\r\n", port: port)
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 404"), "\(target): \(response)")
        }

        let target = "/auth/callback?code=abc&state=\(state)"
        let response = try exchange("GET \(target) HTTP/1.1\r\nHost: localhost\r\n\r\n", port: port)
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK"), response)
        let callbackURL = try await server.waitForCallback()
        XCTAssertEqual(callbackURL.absoluteString, "http://localhost:\(port)\(target)")
    }

    func testIncompleteAndOversizedRequestsAreClosedWithoutEndingTheLogin() async throws {
        let port = try freePort()
        let server = makeServer(port: port, requestTimeout: .seconds(1))
        _ = try await server.start()

        XCTAssertEqual(try exchange("GET /auth/callback?code=abc", port: port), "")
        let oversized = "GET /auth/callback?code=abc&state=\(state) HTTP/1.1\r\nX-Padding: "
            + String(repeating: "a", count: ChatGPTOAuthLoopbackServer.maxRequestBytes)
        XCTAssertEqual(try exchange(oversized + "\r\n\r\n", port: port), "")

        try await assertAcceptsCallback(server, port: port)
    }

    func testIdleConnectionsDoNotKeepTheCallbackOut() async throws {
        let port = try freePort()
        let server = makeServer(port: port)
        _ = try await server.start()

        let idle = (0..<ChatGPTOAuthLoopbackServer.maxConnections + 2).compactMap { _ in
            connectedSocket(to: "127.0.0.1", port: port)
        }
        defer { idle.forEach { close($0) } }

        try await assertAcceptsCallback(server, port: port)
    }

    func testPortCanBeReusedByTheNextAttemptButNotSharedWithIt() async throws {
        let port = try freePort()
        let first = makeServer(port: port)
        _ = try await first.start()

        await assertThrows { _ = try await self.makeServer(port: port).start() }

        try await assertAcceptsCallback(first, port: port)
        for _ in 0..<10 {
            let next = makeServer(port: port)
            _ = try await next.start()
            await next.stop()
        }
    }

    func testStopAndTimeoutEndTheWait() async throws {
        let port = try freePort()
        let stopped = makeServer(port: port)
        _ = try await stopped.start()
        await stopped.stop()
        await assertThrows(ChatGPTOAuthError.cancelled) { _ = try await stopped.waitForCallback() }

        let timedOut = makeServer(port: port, timeout: .seconds(1))
        _ = try await timedOut.start()
        await assertThrows(ChatGPTOAuthError.callbackTimedOut) { _ = try await timedOut.waitForCallback() }
    }

    func testCallbackURLRejectsAnythingButTheExactRequest() {
        let target = "/auth/callback?code=abc&state=\(state)"
        XCTAssertNotNil(callbackURL("GET \(target) HTTP/1.1\r\nHost: localhost"))

        for head in [
            "",
            "GET",
            "POST \(target) HTTP/1.1",
            "GET \(target) HTTP/1.0",
            "GET \(target)",
            "GET  \(target) HTTP/1.1",
            "GET /auth/callback/extra?code=abc&state=\(state) HTTP/1.1",
            "GET //evil.example/auth/callback?code=abc&state=\(state) HTTP/1.1",
            "GET http://evil.example\(target) HTTP/1.1",
            "GET \(target)#fragment HTTP/1.1",
            "GET \(target)&x=\u{0} HTTP/1.1",
            "GET \(target)&x=\n HTTP/1.1",
            "GET \(target)&state=other HTTP/1.1",
            "GET /auth/callback?code=abc&state= HTTP/1.1"
        ] {
            XCTAssertNil(callbackURL(head), head)
        }
        XCTAssertNil(ChatGPTOAuthLoopbackServer.callbackURL(
            requestHead: Data("GET \(target)&x=".utf8) + Data([0xFF]) + Data(" HTTP/1.1".utf8),
            publicHost: "localhost",
            port: 1455,
            path: "/auth/callback",
            expectedState: state
        ))
    }

    // MARK: - Session runner

    @MainActor
    func testNewAttemptReplacesTheActiveOneAndIgnoresItsLateCompletion() async throws {
        let port = try freePort()
        let browser = FakeBrowser()
        let runner = ChatGPTOAuthSessionRunner(port: port, makeWebSession: browser.makeWebSession)

        let first = Task { try await runner.authenticate(state: "first") }
        try await browser.waitForSessions(1)
        let second = Task { try await runner.authenticate(state: state) }
        await assertThrows(ChatGPTOAuthError.cancelled) { _ = try await first.value }
        XCTAssertTrue(browser.sessions[0].isCancelled)

        try await browser.waitForSessions(2)
        browser.sessions[0].complete(with: ASWebAuthenticationSessionError(.canceledLogin))
        let response = try exchange("GET /auth/callback?code=abc&state=\(state) HTTP/1.1\r\n\r\n", port: port)
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK"), response)
        let result = try await second.value
        XCTAssertEqual(result.redirectURI, "http://localhost:\(port)/auth/callback")
        XCTAssertEqual(result.callbackURL.query, "code=abc&state=\(state)")
    }

    @MainActor
    func testLatestOfSeveralSimultaneousAttemptsWins() async throws {
        let port = try freePort()
        let browser = FakeBrowser()
        let runner = ChatGPTOAuthSessionRunner(port: port, makeWebSession: browser.makeWebSession)

        for round in 1...10 {
            let active = Task { try await runner.authenticate(state: "active") }
            try await browser.waitForSessions(round * 2 - 1)
            let replaced = Task { try await runner.authenticate(state: "replaced") }
            let latest = Task { try await runner.authenticate(state: state) }
            await assertThrows(ChatGPTOAuthError.cancelled) { _ = try await active.value }
            await assertThrows(ChatGPTOAuthError.cancelled) { _ = try await replaced.value }

            try await browser.waitForSessions(round * 2)
            _ = try exchange("GET /auth/callback?code=abc&state=\(state) HTTP/1.1\r\n\r\n", port: port)
            let result = try await latest.value
            XCTAssertEqual(result.callbackURL.query, "code=abc&state=\(state)")
        }
    }

    @MainActor
    func testClosingTheBrowserCancelsAndTheNextAttemptStartsRightAway() async throws {
        let browser = FakeBrowser()
        let runner = ChatGPTOAuthSessionRunner(port: try freePort(), makeWebSession: browser.makeWebSession)

        for attempt in 1...5 {
            let login = Task { try await runner.authenticate(state: state) }
            try await browser.waitForSessions(attempt)
            browser.sessions[attempt - 1].complete(with: ASWebAuthenticationSessionError(.canceledLogin))
            await assertThrows(ChatGPTOAuthError.cancelled) { _ = try await login.value }
        }
    }

    // MARK: - Helpers

    private func assertAcceptsCallback(
        _ server: ChatGPTOAuthLoopbackServer,
        port: UInt16,
        line: UInt = #line
    ) async throws {
        let query = "code=abc&state=\(state)"
        let response = try exchange("GET /auth/callback?\(query) HTTP/1.1\r\n\r\n", port: port)
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK"), response, line: line)
        let callbackURL = try await server.waitForCallback()
        XCTAssertEqual(callbackURL.query, query, line: line)
    }

    private func makeServer(
        port: UInt16,
        timeout: DispatchTimeInterval = .seconds(30),
        requestTimeout: DispatchTimeInterval = .seconds(5)
    ) -> ChatGPTOAuthLoopbackServer {
        ChatGPTOAuthLoopbackServer(
            publicHost: "localhost",
            port: port,
            path: "/auth/callback",
            expectedState: state,
            timeout: timeout,
            requestTimeout: requestTimeout
        )
    }

    private func callbackURL(_ head: String) -> URL? {
        ChatGPTOAuthLoopbackServer.callbackURL(
            requestHead: Data(head.utf8),
            publicHost: "localhost",
            port: 1455,
            path: "/auth/callback",
            expectedState: state
        )
    }

    private func assertThrows(
        _ expected: ChatGPTOAuthError? = nil,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("Expected an error", line: line)
        } catch {
            guard let expected else { return }
            XCTAssertEqual("\(error)", "\(expected)", line: line)
        }
    }

    /// Sends raw bytes over IPv4 loopback and returns everything read until the server closes.
    private func exchange(_ request: String, port: UInt16) throws -> String {
        let socket = try XCTUnwrap(connectedSocket(to: "127.0.0.1", port: port))
        defer { close(socket) }
        let bytes = Array(request.utf8)
        var sent = 0
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { send(socket, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { break }
            sent += count
        }
        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(socket, &chunk, chunk.count, 0)
            guard count > 0 else { break }
            response.append(contentsOf: chunk[..<count])
        }
        return String(decoding: response, as: UTF8.self)
    }

    private func canConnect(to host: String, port: UInt16) -> Bool {
        guard let socket = connectedSocket(to: host, port: port) else { return false }
        close(socket)
        return true
    }

    private func connectedSocket(to host: String, port: UInt16) -> Int32? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_NUMERICHOST
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let info else { return nil }
        defer { freeaddrinfo(info) }

        let descriptor = socket(info.pointee.ai_family, SOCK_STREAM, 0)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        var noSignal: Int32 = 1
        let length = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, length)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, length)
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))

        // Socket timeouts don't apply to `connect`, so wait for it with `poll`.
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
        if connect(descriptor, info.pointee.ai_addr, info.pointee.ai_addrlen) != 0 {
            var pending = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            var status = errno
            var statusLength = socklen_t(MemoryLayout<Int32>.size)
            if status == EINPROGRESS, poll(&pending, 1, 5_000) == 1 {
                getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &status, &statusLength)
            }
            guard status == 0 else {
                close(descriptor)
                return nil
            }
        }
        _ = fcntl(descriptor, F_SETFL, flags)
        return descriptor
    }

    private func freePort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 ? getsockname(descriptor, $0, &length) : -1
            }
        }
        XCTAssertEqual(status, 0)
        return UInt16(bigEndian: address.sin_port)
    }

    private func externalAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        return sequence(first: head, next: { $0.pointee.ifa_next }).compactMap { interface in
            guard let address = interface.pointee.ifa_addr,
                  [UInt8(AF_INET), UInt8(AF_INET6)].contains(address.pointee.sa_family),
                  interface.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  interface.pointee.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { return nil }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(
                address, socklen_t(address.pointee.sa_len),
                &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
            )
            let name = String(cString: host)
            return name.hasPrefix("fe80:") ? nil : name
        }
    }
}

@MainActor
private final class FakeBrowser {
    @MainActor
    final class Session: ChatGPTOAuthWebSession {
        private let completion: @Sendable (URL?, Error?) -> Void
        private(set) var isCancelled = false

        init(completion: @escaping @Sendable (URL?, Error?) -> Void) {
            self.completion = completion
        }

        func start() -> Bool { true }
        func cancel() { isCancelled = true }
        func complete(with error: Error) { completion(nil, error) }
    }

    private(set) var sessions: [Session] = []

    func makeWebSession(
        authorizeURL: URL,
        isEphemeral: Bool,
        completion: @escaping @Sendable (URL?, Error?) -> Void
    ) -> ChatGPTOAuthWebSession {
        let session = Session(completion: completion)
        sessions.append(session)
        return session
    }

    func waitForSessions(_ count: Int) async throws {
        for _ in 0..<500 where sessions.count < count {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(sessions.count, count)
    }
}

private extension ChatGPTOAuthSessionRunner {
    func authenticate(state: String) async throws -> ChatGPTOAuthSessionResult {
        try await authenticate(state: state, timeout: .seconds(30)) { redirectURI in
            try XCTUnwrap(URL(string: "https://login.example/?redirect_uri=\(redirectURI)"))
        }
    }
}
