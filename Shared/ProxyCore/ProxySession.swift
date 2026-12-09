import Foundation
import Network

/// Một phiên kết nối của client qua proxy.
///
/// Mọi trạng thái của phiên chỉ được truy cập trên `queue` (serial queue của server),
/// vì vậy không cần khóa. Mỗi lần đọc chỉ được thực hiện sau khi lần ghi trước
/// đã hoàn tất (back-pressure) nên bộ nhớ của mỗi phiên bị giới hạn ở ~64 KB mỗi chiều.
final class ProxySession {
    private static let chunk = 64 * 1024
    private static let maxHeaderBytes = 64 * 1024

    let client: NWConnection
    private var upstream: NWConnection?
    private let config: ProxyServerConfig
    private let stats: TrafficStats
    private let queue: DispatchQueue
    /// Endpoint của chính listener, dùng để chặn vòng lặp (proxy tự kết nối vào chính nó).
    private let selfPort: UInt16

    /// Bộ đệm cho giai đoạn handshake (trước khi bắt đầu relay).
    private var buf: [UInt8] = []
    private var closed = false
    private var counted = false
    private var handshakeTimer: DispatchWorkItem?
    private var idleTimer: DispatchSourceTimer?
    private var lastActivity = Date()

    var onClose: (() -> Void)?

    init(client: NWConnection, config: ProxyServerConfig, stats: TrafficStats,
         queue: DispatchQueue) {
        self.client = client
        self.config = config
        self.stats = stats
        self.queue = queue
        self.selfPort = config.port
    }

    // MARK: Vòng đời

    func start() {
        stats.connectionOpened()
        counted = true

        client.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.beginHandshake()
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        client.start(queue: queue)

        let timer = DispatchWorkItem { [weak self] in
            self?.close()   // client không hoàn tất handshake kịp thời
        }
        handshakeTimer = timer
        queue.asyncAfter(deadline: .now() + config.handshakeTimeout, execute: timer)
    }

    func close() {
        guard !closed else { return }
        closed = true
        handshakeTimer?.cancel(); handshakeTimer = nil
        idleTimer?.cancel(); idleTimer = nil
        client.stateUpdateHandler = nil
        client.cancel()
        upstream?.stateUpdateHandler = nil
        upstream?.cancel()
        upstream = nil
        buf.removeAll()
        if counted { stats.connectionClosed(); counted = false }
        let cb = onClose
        onClose = nil
        cb?()
    }

    private func beginHandshake() {
        switch config.proto {
        case .socks5: socksGreeting()
        case .http: httpReadHead()
        }
    }

    // MARK: Đọc / ghi tiện ích (giai đoạn handshake)

    private func readMore(_ then: @escaping () -> Void) {
        client.receive(minimumIncompleteLength: 1, maximumLength: Self.chunk) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.buf.append(contentsOf: data)
                then()
            } else if error != nil || isComplete {
                self.close()
            } else {
                then()
            }
        }
    }

    /// Đảm bảo bộ đệm có ít nhất `n` byte rồi gọi `then`.
    private func need(_ n: Int, _ then: @escaping () -> Void) {
        if buf.count >= n { then(); return }
        if n > Self.maxHeaderBytes { close(); return }
        readMore { [weak self] in self?.need(n, then) }
    }

    private func consume(_ n: Int) {
        buf.removeFirst(min(n, buf.count))
    }

    private func sendBytes(_ bytes: [UInt8], then: (() -> Void)? = nil) {
        sendToClient(Data(bytes), then: then)
    }

    private func sendToClient(_ data: Data, then: (() -> Void)? = nil) {
        client.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if error != nil { self.close(); return }
            then?()
        })
    }

    private func handshakeFinished() {
        handshakeTimer?.cancel()
        handshakeTimer = nil
        stats.markUsed()
    }

    // MARK: - SOCKS5 (RFC 1928 + RFC 1929)

    private func socksGreeting() {
        need(2) { [weak self] in
            guard let self else { return }
            guard self.buf[0] == 0x05 else { self.close(); return }
            let n = Int(self.buf[1])
            self.need(2 + n) { [weak self] in
                guard let self else { return }
                let methods = Set(self.buf[2..<(2 + n)])
                self.consume(2 + n)
                if self.config.requiresAuth {
                    guard methods.contains(0x02) else {
                        self.sendBytes([0x05, 0xFF]) { [weak self] in self?.close() }
                        return
                    }
                    self.sendBytes([0x05, 0x02]) { [weak self] in self?.socksAuth() }
                } else {
                    guard methods.contains(0x00) else {
                        self.sendBytes([0x05, 0xFF]) { [weak self] in self?.close() }
                        return
                    }
                    self.sendBytes([0x05, 0x00]) { [weak self] in self?.socksRequest() }
                }
            }
        }
    }

    private func socksAuth() {
        need(2) { [weak self] in
            guard let self else { return }
            guard self.buf[0] == 0x01 else { self.close(); return }
            let ulen = Int(self.buf[1])
            self.need(2 + ulen + 1) { [weak self] in
                guard let self else { return }
                let plen = Int(self.buf[2 + ulen])
                self.need(3 + ulen + plen) { [weak self] in
                    guard let self else { return }
                    let user = String(decoding: self.buf[2..<(2 + ulen)], as: UTF8.self)
                    let pass = String(decoding: self.buf[(3 + ulen)..<(3 + ulen + plen)], as: UTF8.self)
                    self.consume(3 + ulen + plen)
                    let okUser = constantTimeEquals(user, self.config.username ?? "")
                    let okPass = constantTimeEquals(pass, self.config.password ?? "")
                    if okUser && okPass {
                        self.sendBytes([0x01, 0x00]) { [weak self] in self?.socksRequest() }
                    } else {
                        self.sendBytes([0x01, 0x01]) { [weak self] in self?.close() }
                    }
                }
            }
        }
    }

    private func socksRequest() {
        need(4) { [weak self] in
            guard let self else { return }
            guard self.buf[0] == 0x05 else { self.close(); return }
            let cmd = self.buf[1]
            let atyp = self.buf[3]
            switch atyp {
            case 0x01:
                self.need(4 + 4 + 2) { [weak self] in
                    guard let self else { return }
                    let raw = Data(self.buf[4..<8])
                    let host = IPv4Address(raw).map { NWEndpoint.Host.ipv4($0) }
                    let port = UInt16(self.buf[8]) << 8 | UInt16(self.buf[9])
                    self.consume(10)
                    self.socksExecute(cmd: cmd, host: host, port: port)
                }
            case 0x03:
                self.need(5) { [weak self] in
                    guard let self else { return }
                    let len = Int(self.buf[4])
                    self.need(5 + len + 2) { [weak self] in
                        guard let self else { return }
                        let name = String(decoding: self.buf[5..<(5 + len)], as: UTF8.self)
                        let port = UInt16(self.buf[5 + len]) << 8 | UInt16(self.buf[6 + len])
                        self.consume(7 + len)
                        let host: NWEndpoint.Host? = name.isEmpty ? nil : AddressPolicy.host(from: name)
                        self.socksExecute(cmd: cmd, host: host, port: port)
                    }
                }
            case 0x04:
                self.need(4 + 16 + 2) { [weak self] in
                    guard let self else { return }
                    let raw = Data(self.buf[4..<20])
                    let host = IPv6Address(raw).map { NWEndpoint.Host.ipv6($0) }
                    let port = UInt16(self.buf[20]) << 8 | UInt16(self.buf[21])
                    self.consume(22)
                    self.socksExecute(cmd: cmd, host: host, port: port)
                }
            default:
                self.socksReply(.addressTypeNotSupported)
            }
        }
    }

    private func socksExecute(cmd: UInt8, host: NWEndpoint.Host?, port: UInt16) {
        guard cmd == 0x01 else { socksReply(.commandNotSupported); return }   // chỉ hỗ trợ CONNECT
        guard let host, port != 0 else { socksReply(.addressTypeNotSupported); return }
        connectUpstream(host: host, port: port) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let f):
                self.socksReply(f)
            case .success(let up):
                self.handshakeFinished()
                let reply = Self.socksSuccessReply(bound: up.currentPath?.localEndpoint)
                self.sendBytes(reply) { [weak self] in
                    guard let self else { return }
                    let leftover = self.buf.isEmpty ? nil : Data(self.buf)
                    self.buf.removeAll()
                    self.startRelay(initialToUpstream: leftover, closeOnUpstreamEOF: false)
                }
            }
        }
    }

    private func socksReply(_ failure: UpstreamFailure) {
        // VER REP RSV ATYP(IPv4) 0.0.0.0:0
        sendBytes([0x05, failure.rawValue, 0x00, 0x01, 0, 0, 0, 0, 0, 0]) { [weak self] in
            self?.close()
        }
    }

    private static func socksSuccessReply(bound: NWEndpoint?) -> [UInt8] {
        var out: [UInt8] = [0x05, 0x00, 0x00]
        if case let .hostPort(host, port)? = bound {
            let p = port.rawValue
            switch host {
            case .ipv4(let a):
                out.append(0x01); out += [UInt8](a.rawValue)
                out += [UInt8(p >> 8), UInt8(p & 0xFF)]
                return out
            case .ipv6(let a):
                out.append(0x04); out += [UInt8](a.rawValue)
                out += [UInt8(p >> 8), UInt8(p & 0xFF)]
                return out
            default: break
            }
        }
        out += [0x01, 0, 0, 0, 0, 0, 0]
        return out
    }

    // MARK: - HTTP proxy (CONNECT + absolute-URI)

    private static let crlfcrlf: [UInt8] = [13, 10, 13, 10]

    private func httpReadHead() {
        if let end = Self.find(Self.crlfcrlf, in: buf) {
            let headLen = end + 4
            let head = String(decoding: buf[0..<end], as: UTF8.self)
            consume(headLen)
            handleHTTP(head: head)
            return
        }
        if buf.count > Self.maxHeaderBytes {
            httpError(431, "Request Header Fields Too Large")
            return
        }
        readMore { [weak self] in self?.httpReadHead() }
    }

    private func handleHTTP(head: String) {
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { close(); return }
        let requestLine = lines.removeFirst()
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3 else { httpError(400, "Bad Request"); return }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        let version = String(parts[2])

        var headers: [(String, String)] = []
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers.append((name, value))
        }

        // Xác thực Basic
        if config.requiresAuth {
            let auth = headers.first { $0.0.caseInsensitiveCompare("Proxy-Authorization") == .orderedSame }?.1
            guard let auth, checkBasic(auth) else {
                let body = "Proxy authentication required\n"
                let resp = "HTTP/1.1 407 Proxy Authentication Required\r\n" +
                    "Proxy-Authenticate: Basic realm=\"WiFiProxy\"\r\n" +
                    "Content-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\n" +
                    "Connection: close\r\n\r\n" + body
                sendToClient(Data(resp.utf8)) { [weak self] in self?.close() }
                return
            }
        }

        if method == "CONNECT" {
            guard let hostPort = Self.splitHostPort(target, defaultPort: 443) else {
                httpError(400, "Bad Request"); return
            }
            let (host, port) = hostPort
            connectUpstream(host: AddressPolicy.host(from: host), port: port) { [weak self] result in
                guard let self else { return }
                switch result {
                case .failure(let f):
                    let (code, text) = f.httpStatus
                    self.httpError(code, text)
                case .success:
                    self.handshakeFinished()
                    let ok = "HTTP/1.1 200 Connection Established\r\nProxy-Agent: WiFiProxy-iOS\r\n\r\n"
                    self.sendToClient(Data(ok.utf8)) { [weak self] in
                        guard let self else { return }
                        let leftover = self.buf.isEmpty ? nil : Data(self.buf)
                        self.buf.removeAll()
                        self.startRelay(initialToUpstream: leftover, closeOnUpstreamEOF: false)
                    }
                }
            }
            return
        }

        // Yêu cầu HTTP thường: target phải là absolute-URI http://host[:port]/path
        guard let comps = URLComponents(string: target),
              comps.scheme?.lowercased() == "http",
              let host = comps.host, !host.isEmpty else {
            httpError(400, "Bad Request (proxy expects absolute http:// URI)")
            return
        }
        let port = UInt16(clamping: comps.port ?? 80)
        var path = comps.percentEncodedPath.isEmpty ? "/" : comps.percentEncodedPath
        if let q = comps.percentEncodedQuery { path += "?" + q }

        let hop: Set<String> = ["proxy-authorization", "proxy-connection", "connection", "keep-alive"]
        var out = "\(method) \(path) \(version)\r\n"
        var hasHost = false
        for (name, value) in headers where !hop.contains(name.lowercased()) {
            if name.lowercased() == "host" { hasHost = true }
            out += "\(name): \(value)\r\n"
        }
        if !hasHost {
            let hostHeader = comps.port != nil ? "\(host):\(port)" : host
            out += "Host: \(hostHeader)\r\n"
        }
        // Mỗi request dùng một kết nối upstream riêng -> đơn giản, không rò rỉ trạng thái giữa các request.
        out += "Connection: close\r\n\r\n"

        var initial = Data(out.utf8)
        if !buf.isEmpty { initial.append(contentsOf: buf); buf.removeAll() }

        let cleanHost = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
        connectUpstream(host: AddressPolicy.host(from: cleanHost), port: port) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let f):
                let (code, text) = f.httpStatus
                self.httpError(code, text)
            case .success:
                self.handshakeFinished()
                self.startRelay(initialToUpstream: initial, closeOnUpstreamEOF: true)
            }
        }
    }

    private func checkBasic(_ header: String) -> Bool {
        let parts = header.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "basic",
              let decoded = Data(base64Encoded: String(parts[1]).trimmingCharacters(in: .whitespaces)),
              let text = String(data: decoded, encoding: .utf8),
              let colon = text.firstIndex(of: ":") else { return false }
        let user = String(text[..<colon])
        let pass = String(text[text.index(after: colon)...])
        let a = constantTimeEquals(user, config.username ?? "")
        let b = constantTimeEquals(pass, config.password ?? "")
        return a && b
    }

    private func httpError(_ code: Int, _ text: String) {
        let body = "\(code) \(text)\n"
        let resp = "HTTP/1.1 \(code) \(text)\r\nContent-Type: text/plain\r\n" +
            "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        sendToClient(Data(resp.utf8)) { [weak self] in self?.close() }
    }

    static func splitHostPort(_ s: String, defaultPort: UInt16) -> (String, UInt16)? {
        if s.hasPrefix("[") {   // [IPv6]:port
            guard let end = s.firstIndex(of: "]") else { return nil }
            let host = String(s[s.index(after: s.startIndex)..<end])
            let rest = s[s.index(after: end)...]
            if rest.isEmpty { return (host, defaultPort) }
            guard rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()), p != 0 else { return nil }
            return (host, p)
        }
        let pieces = s.split(separator: ":", omittingEmptySubsequences: false)
        if pieces.count == 1 { return s.isEmpty ? nil : (s, defaultPort) }
        if pieces.count == 2, let p = UInt16(pieces[1]), p != 0, !pieces[0].isEmpty {
            return (String(pieces[0]), p)
        }
        return nil
    }

    static func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        var i = 0
        let last = hay.count - needle.count
        while i <= last {
            if hay[i] == needle[0] {
                var match = true
                for j in 1..<needle.count where hay[i + j] != needle[j] { match = false; break }
                if match { return i }
            }
            i += 1
        }
        return nil
    }

    // MARK: - Kết nối upstream

    private func connectUpstream(host: NWEndpoint.Host, port: UInt16,
                                 completion: @escaping (Result<NWConnection, UpstreamFailure>) -> Void) {
        if !config.allowLoopbackTargets && AddressPolicy.isLoopbackOrUnspecified(host) {
            completion(.failure(.notAllowed)); return
        }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            completion(.failure(.general)); return
        }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = Int(config.connectTimeout)
        let params = NWParameters(tls: nil, tcp: tcp)
        let conn = NWConnection(host: host, port: nwPort, using: params)
        upstream = conn

        var finished = false
        let finish: (Result<NWConnection, UpstreamFailure>) -> Void = { [weak self] r in
            guard !finished else { return }
            finished = true
            if case .failure = r {
                conn.stateUpdateHandler = nil
                conn.cancel()
                if self?.upstream === conn { self?.upstream = nil }
            }
            completion(r)
        }

        let timeout = DispatchWorkItem { finish(.failure(.ttlExpired)) }
        queue.asyncAfter(deadline: .now() + config.connectTimeout + 1, execute: timeout)

        conn.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { timeout.cancel(); finish(.failure(.general)); return }
            switch state {
            case .ready:
                timeout.cancel()
                // Chặn tên miền phân giải ra loopback (vd. "localtest.me") và chặn tự kết nối vào chính mình.
                let remote = conn.currentPath?.remoteEndpoint
                if !self.config.allowLoopbackTargets && AddressPolicy.isLoopbackOrUnspecified(remote) {
                    finish(.failure(.notAllowed)); return
                }
                if self.isSelf(remote: remote, local: conn.currentPath?.localEndpoint) {
                    finish(.failure(.notAllowed)); return
                }
                finish(.success(conn))
            case .waiting(let err), .failed(let err):
                // .waiting = không có đường đi / bị từ chối; không chờ mạng thay đổi.
                timeout.cancel()
                finish(.failure(UpstreamFailure.from(err)))
            case .cancelled:
                timeout.cancel()
                finish(.failure(.general))
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    /// Đích trùng IP:port của chính listener này -> vòng lặp vô hạn.
    private func isSelf(remote: NWEndpoint?, local: NWEndpoint?) -> Bool {
        guard case let .hostPort(rHost, rPort)? = remote, rPort.rawValue == selfPort else { return false }
        if case let .hostPort(lHost, _)? = local, lHost == rHost { return true }
        if case let .hostPort(cHost, _)? = client.currentPath?.localEndpoint, cHost == rHost { return true }
        return false
    }

    // MARK: - Relay 2 chiều

    private func startRelay(initialToUpstream: Data?, closeOnUpstreamEOF: Bool) {
        guard let up = upstream, !closed else { close(); return }
        up.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        startIdleTimer()

        let begin = { [weak self] in
            guard let self else { return }
            self.pumpClientToUpstream()
            self.pumpUpstreamToClient(closeOnEOF: closeOnUpstreamEOF)
        }

        if let initial = initialToUpstream, !initial.isEmpty {
            stats.addUp(initial.count)
            up.send(content: initial, completion: .contentProcessed { [weak self] err in
                guard let self, !self.closed else { return }
                if err != nil { self.close(); return }
                begin()
            })
        } else {
            begin()
        }
    }

    private func pumpClientToUpstream() {
        client.receive(minimumIncompleteLength: 1, maximumLength: Self.chunk) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed, let up = self.upstream else { return }
            if let data, !data.isEmpty {
                self.lastActivity = Date()
                self.stats.addUp(data.count)
                up.send(content: data, completion: .contentProcessed { [weak self] err in
                    guard let self, !self.closed else { return }
                    if err != nil { self.close(); return }
                    if isComplete { self.halfCloseUpstream() } else { self.pumpClientToUpstream() }
                })
                return
            }
            if error != nil { self.close(); return }
            if isComplete { self.halfCloseUpstream(); return }
            self.pumpClientToUpstream()
        }
    }

    /// Client đã gửi xong (FIN) -> chuyển FIN sang upstream, tiếp tục nhận dữ liệu trả về.
    private func halfCloseUpstream() {
        upstream?.send(content: nil, contentContext: .finalMessage, isComplete: true,
                       completion: .contentProcessed { _ in })
    }

    private func pumpUpstreamToClient(closeOnEOF: Bool) {
        guard let up = upstream else { close(); return }
        up.receive(minimumIncompleteLength: 1, maximumLength: Self.chunk) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.lastActivity = Date()
                self.stats.addDown(data.count)
                self.client.send(content: data, completion: .contentProcessed { [weak self] err in
                    guard let self, !self.closed else { return }
                    if err != nil { self.close(); return }
                    if isComplete { self.finishAfterUpstreamEOF() } else { self.pumpUpstreamToClient(closeOnEOF: closeOnEOF) }
                })
                return
            }
            if error != nil || isComplete { self.finishAfterUpstreamEOF(); return }
            self.pumpUpstreamToClient(closeOnEOF: closeOnEOF)
        }
    }

    /// Upstream đóng -> gửi FIN cho client rồi đóng phiên.
    private func finishAfterUpstreamEOF() {
        client.send(content: nil, contentContext: .finalMessage, isComplete: true,
                    completion: .contentProcessed { [weak self] _ in self?.close() })
    }

    private func startIdleTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        let interval = min(15.0, config.idleTimeout)
        t.schedule(deadline: .now() + interval, repeating: interval)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastActivity) >= self.config.idleTimeout {
                self.close()
            }
        }
        idleTimer = t
        t.resume()
    }
}
