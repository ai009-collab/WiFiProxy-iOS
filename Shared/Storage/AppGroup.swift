import Foundation

/// Hằng số dùng chung giữa app chính và Packet Tunnel extension.
/// ĐỔI các giá trị này cho khớp với Bundle ID / App Group của bạn (xem project.yml).
public enum AppGroup {
    public static let identifier = "group.com.example.wifiproxy"
    public static let tunnelBundleID = "com.example.wifiproxy.PacketTunnel"

    /// Thư mục dữ liệu dùng chung. Nếu App Group chưa được cấu hình (tài khoản miễn phí)
    /// thì dùng Application Support của riêng app.
    public static var containerURL: URL {
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) {
            return url
        }
        let fallback = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WiFiProxy", isDirectory: true)
        try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    public static var defaults: UserDefaults {
        UserDefaults(suiteName: identifier) ?? .standard
    }
}

/// Cài đặt người dùng (lưu trong UserDefaults của App Group để extension đọc được).
public enum AppSettings {
    public enum RunMode: String, CaseIterable, Identifiable, Sendable {
        /// Proxy chạy trong app – dừng khi app bị iOS tạm ngưng ở nền.
        case foreground
        /// Proxy chạy trong Network Extension – tiếp tục chạy khi tắt màn hình / app ở nền.
        case background

        public var id: String { rawValue }
        public var title: String { self == .foreground ? "Foreground (trong app)" : "Nền (Network Extension)" }
    }

    private static let modeKey = "runMode"
    private static let bssidKey = "matchBSSID"
    private static let formatKey = "proxyFormat"
    private static let templateKey = "customTemplate"

    /// Kiểu sắp xếp chuỗi proxy dùng để hiển thị / copy / xuất file.
    public static var proxyFormat: ProxyStringStyle {
        get { ProxyStringStyle(rawValue: AppGroup.defaults.string(forKey: formatKey) ?? "") ?? .url }
        set { AppGroup.defaults.set(newValue.rawValue, forKey: formatKey) }
    }

    /// Mẫu tùy chỉnh, vd. "{user}|{pass}|{ip}|{port}".
    public static var customTemplate: String {
        get { AppGroup.defaults.string(forKey: templateKey) ?? "{ip}:{port}:{user}:{pass}" }
        set { AppGroup.defaults.set(newValue, forKey: templateKey) }
    }

    public static var runMode: RunMode {
        get { RunMode(rawValue: AppGroup.defaults.string(forKey: modeKey) ?? "") ?? .foreground }
        set { AppGroup.defaults.set(newValue.rawValue, forKey: modeKey) }
    }

    /// Khớp mạng theo BSSID (router cụ thể) thay vì theo SSID.
    public static var matchBSSID: Bool {
        get { AppGroup.defaults.bool(forKey: bssidKey) }
        set { AppGroup.defaults.set(newValue, forKey: bssidKey) }
    }
}
