import Foundation
import Network

/// Client tối giản để đi qua một proxy HTTP/SOCKS5.
/// Dùng cho tính năng "Kiểm tra sống/chết" trong app và cho unit test.
public enum ProxyClient {
    public struct CheckResult: Sendable {
        public var latencyMs: Int
        public var statusCode: Int
        public var body: String
    }

    public enum ClientError: LocalizedError {
        case connectFailed(String)
        case handshakeFailed(String)
        case timeout
        case badResponse

        public var errorDescription: String? {
            switch self {
            case .connectFailed(let s): return "Không kết nối được tới proxy: \(s)"
            case .handshakeFailed(let s): return s
            case .timeout: return "Hết thời gian chờ"
            case .badResponse: return "Phản hồi không hợp lệ"
            }
        }
    }

    /// Gửi `GET http://targetHost:targetPort/path` qua proxy và trả về phản hồi.
    public static func httpGet(viaProxy proxyHost: String, proxyPort: UInt16, proto: ProxyProtocol,
                               username: String?, password: String?,
                               targetHost: String, targetPort: UInt16 = 80, path: String = "/",
                               timeout: TimeInterval = 10) async throws -> CheckResult {
        let start = Date()
        let conn = try await Connection.open(host: proxyHost, port: proxyPort, timeout: timeout)
        defer { conn.cancel() }

        let auth: String? = {
            guard let u = username, let p = password, !u.isEmpty, !p.isEmpty else { return nil }
            return Data("\(u):\(p)".utf8).base64EncodedString()
        }()

        var request: String
        switch proto {
        case .http:
            request = "GET http://\(targetHost):\(targetPort)\(path) HTTP/1.1\r\nHost: \(targetHost)\r\n"
            if let auth { request += "Proxy-Authorization: Basic \(auth)\r\n" }
            request += "User-Agent: WiFiProxy-Check\r\nConnection: close\r\n\r\n"
        case .socks5:
            try await socks5Connect(conn, host: targetHost, port: targetPort,
                                    username: username, password: password, timeout: timeout)
            request = "GET \(path) HTTP/1.1\r\nHost: \(targetHost)\r\nUser-Agent: WiFiProxy-Check\r\nConnection: close\r\n\r\n"
        }
        try await conn.send(Data(request.utf8))
        let raw = try await conn.readToEnd(limit: 256 * 1024, timeout: timeout)
        let text = String(decoding: raw, as: UTF8.self)
        guard let headEnd = text.range(of: "\r\n\r\n") else { throw ClientError.badResponse }
        let statusLine = text[..<headEnd.lowerBound].split(separator: "\r\n").first ?? ""
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let code = Int(parts[1]) else { throw ClientError.badResponse }
        let body = String(text[headEnd.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        return CheckResult(latencyMs: ms, statusCode: code, body: body)
    }

    /// Thực hiện handshake SOCKS5 + lệnh CONNECT trên kết nối đã mở.
    public static func socks5Connect(_ conn: Connection, host: String, port: UInt16,
                                     username: String?, password: String?,
                                     timeout: TimeInterval) async throws {
        let useAuth = !(username ?? "").isEmpty && !(password ?? "").isEmpty
        try await conn.send(Data(useAuth ? [0x05, 0x01, 0x02] : [0x05, 0x01, 0x00]))
        let greet = try await conn.readExactly(2, timeout: timeout)
        guard greet[0] == 0x05 else { throw ClientError.handshakeFailed("Không phải SOCKS5") }
        if greet[1] == 0xFF { throw ClientError.handshakeFailed("Proxy từ chối phương thức xác thực") }
        if greet[1] == 0x02 {
            let u = Array((username ?? "").utf8), p = Array((password ?? "").utf8)
            try await conn.send(Data([0x01, UInt8(u.count)] + u + [UInt8(p.count)] + p))
            let r = try await conn.readExactly(2, timeout: timeout)
            guard r[1] == 0x00 else { throw ClientError.handshakeFailed("Sai username/password") }
        }
        let h = Array(host.utf8)
        var req: [UInt8] = [0x05, 0x01, 0x00]
        if let v4 = IPv4Address(host) {
            req += [0x01] + [UInt8](v4.rawValue)
        } else if let v6 = IPv6Address(host) {
            req += [0x04] + [UInt8](v6.rawValue)
        } else {
            req += [0x03, UInt8(h.count)] + h
        }
        req += [UInt8(port >> 8), UInt8(port & 0xFF)]
        try await conn.send(Data(req))
        let head = try await conn.readExactly(4, timeout: timeout)
        guard head[1] == 0x00 else {
            throw ClientError.handshakeFailed("SOCKS5 CONNECT thất bại (mã \(head[1]))")
        }
        let addrLen: Int
        switch head[3] {
        case 0x01: addrLen = 4
        case 0x04: addrLen = 16
        case 0x03:
            let lenByte = try await conn.readExactly(1, timeout: timeout)
            addrLen = Int(lenByte[0])
        default: throw ClientError.badResponse
        }
        _ = try await conn.readExactly(addrLen + 2, timeout: timeout)
    }

    // MARK: - Wrapper async cho NWConnection

    public final class Connection: @unchecked Sendable {
        let nw: NWConnection
        private let queue = DispatchQueue(label: "wifiproxy.client")
        private var buffer = Data()

        private init(_ nw: NWConnection) { self.nw = nw }

        public static func open(host: String, port: UInt16, timeout: TimeInterval) async throws -> Connection {
            let tcp = NWProtocolTCP.Options()
            tcp.connectionTimeout = Int(timeout)
            let nw = NWConnection(host: AddressPolicy.host(from: host),
                                  port: NWEndpoint.Port(rawValue: port) ?? .any,
                                  using: NWParameters(tls: nil, tcp: tcp))
            let c = Connection(nw)
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                var resumed = false
                let resume: (Result<Void, Error>) -> Void = { r in
                    guard !resumed else { return }
                    resumed = true
                    nw.stateUpdateHandler = nil
                    cont.resume(with: r)
                }
                nw.stateUpdateHandler = { state in
                    switch state {
                    case .ready: resume(.success(()))
                    case .waiting(let e), .failed(let e):
                        nw.cancel()
                        resume(.failure(ClientError.connectFailed(e.localizedDescription)))
                    case .cancelled: resume(.failure(ClientError.connectFailed("cancelled")))
                    default: break
                    }
                }
                nw.start(queue: c.queue)
                c.queue.asyncAfter(deadline: .now() + timeout) {
                    if !resumed { nw.cancel(); resume(.failure(ClientError.timeout)) }
                }
            }
            return c
        }

        public func cancel() { nw.cancel() }

        public func send(_ data: Data) async throws {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                nw.send(content: data, completion: .contentProcessed { err in
                    if let err { cont.resume(throwing: err) } else { cont.resume() }
                })
            }
        }

        /// Đọc một lần (tối đa 64 KB). Trả về nil khi EOF.
        private func receiveOnce(timeout: TimeInterval) async throws -> Data? {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
                var done = false
                let lock = NSLock()
                let finish: (Result<Data?, Error>) -> Void = { r in
                    lock.lock(); defer { lock.unlock() }
                    guard !done else { return }
                    done = true
                    cont.resume(with: r)
                }
                nw.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let data, !data.isEmpty { finish(.success(data)) }
                    else if let error { finish(.failure(error)) }
                    else if isComplete { finish(.success(nil)) }
                    else { finish(.success(Data())) }
                }
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    lock.lock()
                    let alreadyDone = done
                    lock.unlock()
                    guard !alreadyDone else { return }
                    finish(.failure(ClientError.timeout))
                    self?.nw.cancel()
                }
            }
        }

        public func readExactly(_ n: Int, timeout: TimeInterval) async throws -> [UInt8] {
            while buffer.count < n {
                guard let chunk = try await receiveOnce(timeout: timeout) else {
                    throw ClientError.handshakeFailed("Proxy đóng kết nối")
                }
                buffer.append(chunk)
            }
            let out = [UInt8](buffer.prefix(n))
            buffer = Data(buffer.dropFirst(n))
            return out
        }

        public func readToEnd(limit: Int, timeout: TimeInterval) async throws -> Data {
            var out = buffer
            buffer = Data()
            while out.count < limit {
                guard let chunk = try await receiveOnce(timeout: timeout) else { break }
                out.append(chunk)
            }
            return out
        }
    }
}
