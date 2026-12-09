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
        if !bssid.isEmpty, !wifi.bssid.isEmpty {
            return bssid.caseInsensitiveCompare(wifi.bssid) == .orderedSame
        }
        // Không đọc được SSID/BSSID (thiếu quyền Vị trí) -> nhận diện mạng theo dải IP (/24).
        return Self.sameSubnet(lastIP, wifi.ipv4)
    }

    /// Hai IPv4 cùng dải /24 (vd. 192.168.1.10 và 192.168.1.222).
    static func sameSubnet(_ a: String, _ b: String) -> Bool {
        let x = a.split(separator: "."), y = b.split(separator: ".")
        guard x.count == 4, y.count == 4 else { return false }
        return x[0] == y[0] && x[1] == y[1] && x[2] == y[2]
    }
}

// MARK: - Định dạng chuỗi proxy

/// Các kiểu sắp xếp IP / Port / User / Pass.
/// Mỗi kiểu là một mẫu (template) với các token: {protocol} {ip} {port} {user} {pass}.
public enum ProxyStringStyle: String, CaseIterable, Identifiable, Sendable {
    case url                 // http://user:pass@ip:port
    case userPassAtIpPort    // user:pass@ip:port
    case ipPortAtUserPass    // ip:port@user:pass
    case ipPortUserPass      // ip:port:user:pass
    case userPassIpPort      // user:pass:ip:port
    case protoIpPortUserPass // http://ip:port:user:pass
    case ipPort              // ip:port
    case custom              // mẫu do người dùng tự đặt

    public var id: String { rawValue }

    /// Các kiểu có sẵn (không gồm tùy chỉnh).
    public static var presets: [ProxyStringStyle] { allCases.filter { $0 != .custom } }

    public var template: String {
        switch self {
        case .url: return "{protocol}://{user}:{pass}@{ip}:{port}"
        case .userPassAtIpPort: return "{user}:{pass}@{ip}:{port}"
        case .ipPortAtUserPass: return "{ip}:{port}@{user}:{pass}"
        case .ipPortUserPass: return "{ip}:{port}:{user}:{pass}"
        case .userPassIpPort: return "{user}:{pass}:{ip}:{port}"
        case .protoIpPortUserPass: return "{protocol}://{ip}:{port}:{user}:{pass}"
        case .ipPort: return "{ip}:{port}"
        case .custom: return AppSettings.customTemplate
        }
    }

    /// Tên hiển thị dạng mẫu, vd. "ip:port:user:pass".
    public var title: String {
        if self == .custom { return "Tùy chỉnh" }
        return template.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
    }

    /// Có URL-encode user/pass hay không (chỉ dạng URL chuẩn cần).
    var encodesCredentials: Bool { self == .url }
}

public enum ProxyTemplateToken: String, CaseIterable, Identifiable, Sendable {
    case proto = "{protocol}", ip = "{ip}", port = "{port}", user = "{user}", pass = "{pass}"
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .proto: return "protocol"
        case .ip: return "ip"
        case .port: return "port"
        case .user: return "user"
        case .pass: return "pass"
        }
    }
}

public extension ProxyRecord {
    /// Tạo chuỗi proxy theo kiểu sắp xếp đã chọn.
    /// - customTemplate: mẫu cho kiểu `.custom` (mặc định lấy từ Cài đặt).
    /// - maskPassword: thay mật khẩu bằng •••• để hiển thị.
    func proxyString(ip: String, style: ProxyStringStyle = .url,
                     customTemplate: String? = nil, maskPassword: Bool = false) -> String {
        let host = ip.contains(":") ? "[\(ip)]" : ip   // IPv6 cần ngoặc vuông
        var template = style == .custom ? (customTemplate ?? AppSettings.customTemplate) : style.template
        if template.trimmingCharacters(in: .whitespaces).isEmpty { template = ProxyStringStyle.url.template }

        // Proxy không có xác thực: bỏ phần user/pass, giữ lại protocol nếu mẫu có.
        if !hasAuth && (template.contains("{user}") || template.contains("{pass}")) {
            template = template.contains("{protocol}") ? "{protocol}://{ip}:{port}" : "{ip}:{port}"
        }

        let encode = style.encodesCredentials
        let user = encode ? Self.enc(username) : username
        let pass = maskPassword ? "••••" : (encode ? Self.enc(password) : password)
        return template
            .replacingOccurrences(of: "{protocol}", with: proto.urlScheme)
            .replacingOccurrences(of: "{ip}", with: host)
            .replacingOccurrences(of: "{port}", with: String(port))
            .replacingOccurrences(of: "{user}", with: user)
            .replacingOccurrences(of: "{pass}", with: pass)
    }

    private static func enc(_ s: String) -> String {
        var allowed = CharacterSet.urlUserAllowed
        allowed.remove(charactersIn: ":@/?#[]")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}
