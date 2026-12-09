import Foundation

/// Một cấu hình proxy đã lưu, gắn với một mạng Wi-Fi (SSID/BSSID).
public struct ProxyRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: Int64
    public var ssid: String
    public var bssid: String
    public var proto: ProxyProtocol
    public var port: UInt16
    public var authEnabled: Bool
    public var username: String
    public var password: String
    /// Tự bật lại khi thiết bị kết nối lại đúng mạng Wi-Fi này.
    public var autoStart: Bool
    /// Người dùng đã bấm Start (và chưa bấm Stop). Dùng để đồng bộ giữa app và extension.
    public var desiredRunning: Bool
    /// IP gần nhất mà proxy đã chạy (để hiển thị khi đang ở mạng khác).
    public var lastIP: String
    public var createdAt: Date
    public var lastUsedAt: Date?
    public var bytesUp: UInt64
    public var bytesDown: UInt64

    public init(id: Int64 = 0, ssid: String, bssid: String, proto: ProxyProtocol, port: UInt16,
                authEnabled: Bool, username: String, password: String, autoStart: Bool,
                desiredRunning: Bool = true, lastIP: String, createdAt: Date = Date(),
                lastUsedAt: Date? = nil, bytesUp: UInt64 = 0, bytesDown: UInt64 = 0) {
        self.id = id; self.ssid = ssid; self.bssid = bssid; self.proto = proto; self.port = port
        self.authEnabled = authEnabled; self.username = username; self.password = password
        self.autoStart = autoStart; self.desiredRunning = desiredRunning; self.lastIP = lastIP
        self.createdAt = createdAt; self.lastUsedAt = lastUsedAt
        self.bytesUp = bytesUp; self.bytesDown = bytesDown
    }

    public var hasAuth: Bool { authEnabled && !username.isEmpty && !password.isEmpty }

    public func serverConfig() -> ProxyServerConfig {
        ProxyServerConfig(id: id, proto: proto, port: port,
                          username: hasAuth ? username : nil,
                          password: hasAuth ? password : nil)
    }

    /// Kiểm tra bản ghi có thuộc mạng Wi-Fi hiện tại không.
    public func belongs(to wifi: WiFiSnapshot, matchBSSID: Bool) -> Bool {
        guard wifi.isConnected else { return false }
        if matchBSSID, !bssid.isEmpty, !wifi.bssid.isEmpty {
            return bssid.caseInsensitiveCompare(wifi.bssid) == .orderedSame
        }
        if !ssid.isEmpty, !wifi.ssid.isEmpty { return ssid == wifi.ssid }
        // Không đọc được SSID (thiếu quyền) -> thử khớp theo BSSID
        if !bssid.isEmpty, !wifi.bssid.isEmpty {
            return bssid.caseInsensitiveCompare(wifi.bssid) == .orderedSame
        }
        return false
    }
}

// MARK: - Định dạng chuỗi proxy

public enum ProxyStringStyle: String, CaseIterable, Identifiable, Sendable {
    case url            // protocol://user:pass@ip:port
    case ipPort         // ip:port
    case ipPortUserPass // ip:port:user:pass

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .url: return "protocol://user:pass@ip:port"
        case .ipPort: return "ip:port"
        case .ipPortUserPass: return "ip:port:user:pass"
        }
    }
}

public extension ProxyRecord {
    func proxyString(ip: String, style: ProxyStringStyle = .url) -> String {
        let host = ip.contains(":") ? "[\(ip)]" : ip   // IPv6 cần ngoặc vuông
        switch style {
        case .url:
            if hasAuth {
                return "\(proto.urlScheme)://\(Self.enc(username)):\(Self.enc(password))@\(host):\(port)"
            }
            return "\(proto.urlScheme)://\(host):\(port)"
        case .ipPort:
            return "\(host):\(port)"
        case .ipPortUserPass:
            return hasAuth ? "\(host):\(port):\(username):\(password)" : "\(host):\(port)"
        }
    }

    private static func enc(_ s: String) -> String {
        var allowed = CharacterSet.urlUserAllowed
        allowed.remove(charactersIn: ":@/?#[]")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}
