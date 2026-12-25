import Darwin
import XCTest
@testable import Remora

final class ChatGPTOAuthLoopbackServerTests: XCTestCase {
    private let state = "expected-state"

    func testListensOnBothLoopbackAddressesOnly() async throws {
        let port = try freePort()
        let server = makeServer(port: port)
        _ = try await server.start()
        defer { server.stop() }

        XCTAssertTrue(canConnect(to: "127.0.0.1", port: port))
        XCTAssertTrue(canConnect(to: "::1", port: port))

        let externalAddresses = externalIPv4Addresses()
        try XCTSkipIf(externalAddresses.isEmpty, "No non-loopback interface to test against")
        for address in externalAddresses {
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
        let server = makeServer(port: port, requestTimeout: .milliseconds(200))
        _ = try await server.start()

        XCTAssertEqual(try exchange("GET /auth/callback?code=abc", port: port), "")
        let oversized = "GET /auth/callback?code=abc&state=\(state) HTTP/1.1\r\nX-Padding: "
            + String(repeating: "a", count: ChatGPTOAuthLoopbackServer.maxRequestBytes)
        XCTAssertEqual(try exchange(oversized + "\r\n\r\n", port: port), "")

        _ = try exchange("GET /auth/callback?code=abc&state=\(state) HTTP/1.1\r\n\r\n", port: port)
        let callbackURL = try await server.waitForCallback()
        XCTAssertEqual(callbackURL.query, "code=abc&state=\(state)")
    }

    func testPortCanBeReusedByTheNextAttemptButNotSharedWithIt() async throws {
        let port = try freePort()
        let first = makeServer(port: port)
        _ = try await first.start()

        await assertThrows { _ = try await self.makeServer(port: port).start() }

        _ = try exchange("GET /auth/callback?code=abc&state=\(state) HTTP/1.1\r\n\r\n", port: port)
        _ = try await first.waitForCallback()
        let next = makeServer(port: port)
        _ = try await next.start()
        next.stop()
    }

    func testStopAndTimeoutEndTheWait() async throws {
        let port = try freePort()
        let stopped = makeServer(port: port)
        _ = try await stopped.start()
        stopped.stop()
        await assertThrows(ChatGPTOAuthError.cancelled) { _ = try await stopped.waitForCallback() }

        let timedOut = makeServer(port: port, timeout: .milliseconds(100))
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

    // MARK: - Helpers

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
        guard connect(descriptor, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 else {
            close(descriptor)
            return nil
        }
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

    private func externalIPv4Addresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        return sequence(first: head, next: { $0.pointee.ifa_next }).compactMap { interface in
            guard let address = interface.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  interface.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  interface.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { return nil }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(
                address, socklen_t(address.pointee.sa_len),
                &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
            )
            return String(cString: host)
        }
    }
}
