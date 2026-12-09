import Foundation
import Network

/// Giao thức proxy được hỗ trợ.
public enum ProxyProtocol: String, Codable, CaseIterable, Identifiable, Sendable {
    case http
    case socks5

    public var id: String { rawValue }
    public var displayName: String { self == .http ? "HTTP" : "SOCKS5" }
    public var urlScheme: String { rawValue }
}

/// Cấu hình cho một instance proxy server đang chạy.
public struct ProxyServerConfig: Sendable, Equatable {
    public var id: Int64
    public var proto: ProxyProtocol
    public var port: UInt16
    public var username: String?
    public var password: String?
    /// Chỉ lắng nghe trên interface Wi-Fi (bật trong app thật; tắt trong unit test).
    public var wifiOnly: Bool = true
    /// Cho phép client có IP công cộng (mặc định chỉ chấp nhận IP nội bộ: LAN/link-local/loopback).
    public var allowPublicClients: Bool = false
    /// Cho phép proxy kết nối tới 127.0.0.1/::1 (mặc định CHẶN để client LAN không truy cập được dịch vụ nội bộ của máy).
    public var allowLoopbackTargets: Bool = false
    public var maxConnections: Int = 256
    public var handshakeTimeout: TimeInterval = 15
    public var connectTimeout: TimeInterval = 10
    public var idleTimeout: TimeInterval = 300

    public init(id: Int64, proto: ProxyProtocol, port: UInt16,
                username: String? = nil, password: String? = nil) {
        self.id = id
        self.proto = proto
        self.port = port
        self.username = username
        self.password = password
    }

    public var requiresAuth: Bool {
        guard let u = username, let p = password else { return false }
        return !u.isEmpty && !p.isEmpty
    }
}

/// Ảnh chụp số liệu lưu lượng của một proxy.
public struct TrafficSnapshot: Codable, Sendable, Equatable {
    public var bytesUp: UInt64 = 0      // client -> Internet
    public var bytesDown: UInt64 = 0    // Internet -> client
    public var activeConnections: Int = 0
    public var totalConnections: Int = 0
    public var lastUsed: Date?

    public init() {}
}

/// Bộ đếm lưu lượng thread-safe.
public final class TrafficStats: @unchecked Sendable {
    private let lock = NSLock()
    private var snap = TrafficSnapshot()

    public init() {}

    public var snapshot: TrafficSnapshot {
        lock.lock(); defer { lock.unlock() }
        return snap
    }

    func addUp(_ n: Int) {
        lock.lock(); snap.bytesUp &+= UInt64(n); lock.unlock()
    }

    func addDown(_ n: Int) {
        lock.lock(); snap.bytesDown &+= UInt64(n); lock.unlock()
    }

    func connectionOpened() {
        lock.lock()
        snap.activeConnections += 1
        snap.totalConnections += 1
        lock.unlock()
    }

    func connectionClosed() {
        lock.lock(); snap.activeConnections = max(0, snap.activeConnections - 1); lock.unlock()
    }

    func markUsed() {
        lock.lock(); snap.lastUsed = Date(); lock.unlock()
    }
}

/// Mã lỗi SOCKS5 (RFC 1928) – cũng được ánh xạ sang mã HTTP cho proxy HTTP.
public enum UpstreamFailure: UInt8, Error, Sendable {
    case general = 0x01
    case notAllowed = 0x02
    case networkUnreachable = 0x03
    case hostUnreachable = 0x04
    case connectionRefused = 0x05
    case ttlExpired = 0x06
    case commandNotSupported = 0x07
    case addressTypeNotSupported = 0x08

    var httpStatus: (Int, String) {
        switch self {
        case .notAllowed: return (403, "Forbidden")
        case .hostUnreachable, .ttlExpired: return (504, "Gateway Timeout")
        default: return (502, "Bad Gateway")
        }
    }

    static func from(_ error: NWError) -> UpstreamFailure {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return .connectionRefused
            case .ENETUNREACH, .ENETDOWN: return .networkUnreachable
            case .EHOSTUNREACH, .EHOSTDOWN: return .hostUnreachable
            case .ETIMEDOUT: return .ttlExpired
            default: return .general
            }
        case .dns: return .hostUnreachable
        default: return .general
        }
    }
}

// MARK: - Tiện ích địa chỉ IP

enum AddressPolicy {
    /// Địa chỉ nội bộ: RFC1918, loopback, link-local, CGNAT, IPv6 ULA/link-local.
    static func isPrivate(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a): return isPrivateV4(a)
        case .ipv6(let a): return isPrivateV6(a)
        case .name(let n, _): return n == "localhost"
        @unknown default: return false
        }
    }

    static func isPrivateV4(_ a: IPv4Address) -> Bool {
        let b = [UInt8](a.rawValue)
        guard b.count == 4 else { return false }
        return b[0] == 10
            || b[0] == 127
            || (b[0] == 172 && (16...31).contains(b[1]))
            || (b[0] == 192 && b[1] == 168)
            || (b[0] == 169 && b[1] == 254)
            || (b[0] == 100 && (64...127).contains(b[1]))
    }

    static func isPrivateV6(_ a: IPv6Address) -> Bool {
        if a.isLoopback || a.isLinkLocal { return true }
        if let v4 = a.asIPv4 { return isPrivateV4(v4) }
        let b = [UInt8](a.rawValue)
        return (b.first ?? 0) & 0xFE == 0xFC   // fc00::/7
    }

    static func isLoopbackOrUnspecified(_ endpoint: NWEndpoint?) -> Bool {
        guard case let .hostPort(host, _)? = endpoint else { return false }
        return isLoopbackOrUnspecified(host)
    }

    static func isLoopbackOrUnspecified(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let a):
            let b = [UInt8](a.rawValue)
            return b.first == 127 || b == [0, 0, 0, 0]
        case .ipv6(let a):
            if a.isLoopback || a.isAny { return true }
            if let v4 = a.asIPv4 { return isLoopbackOrUnspecified(.ipv4(v4)) }
            return false
        case .name(let n, _):
            let l = n.lowercased()
            return l == "localhost" || l.hasSuffix(".localhost")
        @unknown default:
            return false
        }
    }

    /// Tạo NWEndpoint.Host từ chuỗi (IP literal hoặc tên miền).
    static func host(from string: String) -> NWEndpoint.Host {
        if let v4 = IPv4Address(string) { return .ipv4(v4) }
        if let v6 = IPv6Address(string) { return .ipv6(v6) }
        return .name(string, nil)
    }
}

/// So sánh hằng thời gian để chống timing attack khi kiểm tra mật khẩu.
func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    var diff = UInt8(x.count == y.count ? 0 : 1)
    let n = max(x.count, y.count)
    for i in 0..<n {
        let xi = i < x.count ? x[i] : 0
        let yi = i < y.count ? y[i] : 0
        diff |= xi ^ yi
    }
    return diff == 0
}
