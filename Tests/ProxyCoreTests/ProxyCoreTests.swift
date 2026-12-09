import XCTest
import Network
@testable import ProxyCore

/// Test tích hợp: chạy proxy thật + một upstream HTTP thật trên 127.0.0.1.
final class ProxyCoreTests: XCTestCase {
    private var upstream: MiniHTTPServer!

    override func setUp() async throws {
        upstream = try await MiniHTTPServer.start()
    }

    override func tearDown() async throws {
        upstream.stop()
    }

    private func makeProxy(_ proto: ProxyProtocol, user: String? = nil, pass: String? = nil,
                           allowLoopback: Bool = true) async throws -> ProxyServer {
        var cfg = ProxyServerConfig(id: 1, proto: proto, port: UInt16.random(in: 40000...59999),
                                    username: user, password: pass)
        cfg.wifiOnly = false
        cfg.allowLoopbackTargets = allowLoopback
        let server = ProxyServer(config: cfg)
        try server.start()
        for _ in 0..<50 where server.state != .running {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(server.state, .running)
        return server
    }

    func testHTTPPlainGetWithAuth() async throws {
        let proxy = try await makeProxy(.http, user: "alice", pass: "s3cret")
        defer { proxy.stopAndWait() }
        let res = try await ProxyClient.httpGet(viaProxy: "127.0.0.1", proxyPort: proxy.config.port, proto: .http,
                                                username: "alice", password: "s3cret",
                                                targetHost: "127.0.0.1", targetPort: upstream.port, path: "/hello?x=1")
        XCTAssertEqual(res.statusCode, 200)
        XCTAssertEqual(res.body, "hello /hello?x=1")
        XCTAssertGreaterThan(proxy.stats.snapshot.bytesDown, 0)
        XCTAssertGreaterThan(proxy.stats.snapshot.bytesUp, 0)
    }

    func testHTTPRequiresAuth() async throws {
        let proxy = try await makeProxy(.http, user: "alice", pass: "s3cret")
        defer { proxy.stopAndWait() }
        let res = try await ProxyClient.httpGet(viaProxy: "127.0.0.1", proxyPort: proxy.config.port, proto: .http,
                                                username: "alice", password: "wrong",
                                                targetHost: "127.0.0.1", targetPort: upstream.port)
        XCTAssertEqual(res.statusCode, 407)
    }

    func testHTTPConnectTunnel() async throws {
        let proxy = try await makeProxy(.http)
        defer { proxy.stopAndWait() }
        let conn = try await ProxyClient.Connection.open(host: "127.0.0.1", port: proxy.config.port, timeout: 5)
        defer { conn.cancel() }
        try await conn.send(Data("CONNECT 127.0.0.1:\(upstream.port) HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
        let head = try await conn.readExactly(39, timeout: 5)
        XCTAssertTrue(String(decoding: head, as: UTF8.self).hasPrefix("HTTP/1.1 200 Connection Established"))
        // Đọc nốt phần header còn lại của phản hồi CONNECT
        var rest = ""
        while !rest.hasSuffix("\r\n\r\n") {
            rest += String(decoding: try await conn.readExactly(1, timeout: 5), as: UTF8.self)
        }
        try await conn.send(Data("GET /tunnel HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n".utf8))
        let body = String(decoding: try await conn.readToEnd(limit: 4096, timeout: 5), as: UTF8.self)
        XCTAssertTrue(body.hasSuffix("hello /tunnel"), body)
    }

    func testSOCKS5WithAuth() async throws {
        let proxy = try await makeProxy(.socks5, user: "bob", pass: "pw")
        defer { proxy.stopAndWait() }
        let res = try await ProxyClient.httpGet(viaProxy: "127.0.0.1", proxyPort: proxy.config.port, proto: .socks5,
                                                username: "bob", password: "pw",
                                                targetHost: "127.0.0.1", targetPort: upstream.port, path: "/s5")
        XCTAssertEqual(res.statusCode, 200)
        XCTAssertEqual(res.body, "hello /s5")
    }

    func testSOCKS5WithDomainName() async throws {
        let proxy = try await makeProxy(.socks5)
        defer { proxy.stopAndWait() }
        let res = try await ProxyClient.httpGet(viaProxy: "127.0.0.1", proxyPort: proxy.config.port, proto: .socks5,
                                                username: nil, password: nil,
                                                targetHost: "localhost", targetPort: upstream.port, path: "/dn")
        XCTAssertEqual(res.body, "hello /dn")
    }

    func testSOCKS5WrongPassword() async throws {
        let proxy = try await makeProxy(.socks5, user: "bob", pass: "pw")
        defer { proxy.stopAndWait() }
        do {
            _ = try await ProxyClient.httpGet(viaProxy: "127.0.0.1", proxyPort: proxy.config.port, proto: .socks5,
                                              username: "bob", password: "nope",
                                              targetHost: "127.0.0.1", targetPort: upstream.port)
            XCTFail("Phải bị từ chối")
        } catch {}
    }

    func testLoopbackTargetsBlockedByDefault() async throws {
        let proxy = try await makeProxy(.http, allowLoopback: false)
        defer { proxy.stopAndWait() }
        let res = try await ProxyClient.httpGet(viaProxy: "127.0.0.1", proxyPort: proxy.config.port, proto: .http,
                                                username: nil, password: nil,
                                                targetHost: "127.0.0.1", targetPort: upstream.port)
        XCTAssertEqual(res.statusCode, 403)
    }

    func testSessionsReleasedAfterManyConnections() async throws {
        let proxy = try await makeProxy(.socks5)
        for i in 0..<50 {
            let res = try await ProxyClient.httpGet(viaProxy: "127.0.0.1", proxyPort: proxy.config.port, proto: .socks5,
                                                    username: nil, password: nil,
                                                    targetHost: "127.0.0.1", targetPort: upstream.port, path: "/\(i)")
            XCTAssertEqual(res.body, "hello /\(i)")
        }
        // Mọi phiên phải tự đóng sau khi upstream đóng kết nối.
        for _ in 0..<50 where proxy.openSessionCount > 0 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(proxy.openSessionCount, 0)
        XCTAssertEqual(proxy.stats.snapshot.activeConnections, 0)
        XCTAssertEqual(proxy.stats.snapshot.totalConnections, 50)
        proxy.stopAndWait()
        XCTAssertEqual(proxy.state, .stopped)
    }

    func testSplitHostPort() {
        XCTAssertEqual(ProxySession.splitHostPort("example.com:443", defaultPort: 80)?.1, 443)
        XCTAssertEqual(ProxySession.splitHostPort("[::1]:8080", defaultPort: 80)?.0, "::1")
        XCTAssertEqual(ProxySession.splitHostPort("example.com", defaultPort: 443)?.1, 443)
        XCTAssertNil(ProxySession.splitHostPort("a:b:c", defaultPort: 80))
    }
}

/// Upstream HTTP tối giản: trả về "hello <path>" rồi đóng kết nối.
final class MiniHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "mini-http")
    private(set) var port: UInt16 = 0

    private init(_ l: NWListener) { listener = l }

    static func start() async throws -> MiniHTTPServer {
        let l = try NWListener(using: .tcp, on: .any)
        let s = MiniHTTPServer(l)
        l.newConnectionHandler = { [weak s] c in s?.handle(c) }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var done = false
            l.stateUpdateHandler = { st in
                guard !done else { return }
                switch st {
                case .ready: done = true; cont.resume()
                case .failed(let e): done = true; cont.resume(throwing: e)
                default: break
                }
            }
            l.start(queue: s.queue)
        }
        s.port = l.port?.rawValue ?? 0
        return s
    }

    func stop() { listener.cancel() }

    private func handle(_ c: NWConnection) {
        c.start(queue: queue)
        var buf = Data()
        func read() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, err in
                if let data { buf.append(data) }
                if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
                    let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                    let body = "hello \(path)"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    c.send(content: Data(resp.utf8), contentContext: .finalMessage, isComplete: true,
                           completion: .contentProcessed { _ in c.cancel() })
                } else if err != nil || done {
                    c.cancel()
                } else {
                    read()
                }
            }
        }
        read()
    }
}
