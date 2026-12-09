import Foundation

/// Lưu Wi-Fi gần nhất mà app đọc được, để extension dùng khi không tự đọc được SSID.
public enum WiFiCache {
    private static let key = "lastWiFiSnapshot"

    public static func save(_ snap: WiFiSnapshot) {
        guard snap.isConnected, !snap.ssid.isEmpty,
              let data = try? JSONEncoder().encode(snap) else { return }
        AppGroup.defaults.set(data, forKey: key)
    }

    public static func load() -> WiFiSnapshot? {
        guard let data = AppGroup.defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(WiFiSnapshot.self, from: data)
    }
}
