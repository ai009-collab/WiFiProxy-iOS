import Foundation
#if canImport(NetworkExtension)
import NetworkExtension
#endif

/// Thông tin mạng Wi-Fi hiện tại của thiết bị.
public struct WiFiSnapshot: Equatable, Codable, Sendable {
    public var isConnected: Bool = false
    public var ssid: String = ""
    public var bssid: String = ""
    public var interfaceName: String = "en0"
    public var ipv4: String = ""
    public var ipv6: [String] = []
    /// Lý do không đọc được SSID (thường là thiếu quyền Vị trí / entitlement).
    public var ssidUnavailableReason: String?
    public var updatedAt: Date = Date()

    public init() {}

    public var displaySSID: String {
        if !ssid.isEmpty { return ssid }
        return isConnected ? "(Không đọc được SSID)" : "Chưa kết nối Wi-Fi"
    }

    /// Dấu vân tay dùng để phát hiện thay đổi mạng (bỏ qua thời gian cập nhật).
    public var fingerprint: String {
        "\(isConnected)|\(ssid)|\(bssid.lowercased())|\(ipv4)"
    }
}

/// Đọc SSID/BSSID và địa chỉ IP của interface Wi-Fi.
public enum WiFiInfoProvider {
    /// Interface Wi-Fi trên iPhone/iPad luôn là en0.
    public static let wifiInterface = "en0"

    public static func current() async -> WiFiSnapshot {
        var snap = WiFiSnapshot()
        let addrs = InterfaceAddresses.addresses(of: wifiInterface)
        snap.ipv4 = addrs.ipv4.first ?? ""
        snap.ipv6 = addrs.ipv6
        snap.isConnected = !snap.ipv4.isEmpty

        #if canImport(NetworkExtension) && os(iOS)
        if snap.isConnected {
            // Yêu cầu: entitlement "Access Wi-Fi Information" + quyền Vị trí chính xác
            // (hoặc app có cấu hình VPN/NEHotspot đang hoạt động).
            if let net = await NEHotspotNetwork.fetchCurrent() {
                snap.ssid = net.ssid
                snap.bssid = net.bssid.uppercased()
            } else {
                snap.ssidUnavailableReason = "Cần cấp quyền Vị trí chính xác và entitlement Access Wi-Fi Information"
            }
        }
        #endif
        snap.updatedAt = Date()
        return snap
    }
}

/// Đọc địa chỉ IP của một interface bằng getifaddrs().
public enum InterfaceAddresses {
    public static func addresses(of name: String) -> (ipv4: [String], ipv6: [String]) {
        var v4: [String] = [], v6: [String] = [], v6LinkLocal: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return ([], []) }
        defer { freeifaddrs(head) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            defer { ptr = p.pointee.ifa_next }
            let ifa = p.pointee
            guard String(cString: ifa.ifa_name) == name,
                  let sa = ifa.ifa_addr,
                  (ifa.ifa_flags & UInt32(IFF_UP)) != 0,
                  (ifa.ifa_flags & UInt32(IFF_RUNNING)) != 0 else { continue }

            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let len = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(sa, len, &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            var addr = String(cString: hostBuf)
            if family == AF_INET {
                if !addr.hasPrefix("169.254.") { v4.append(addr) }
            } else {
                if let pct = addr.firstIndex(of: "%") { addr = String(addr[..<pct]) }
                if addr.lowercased().hasPrefix("fe80") { v6LinkLocal.append(addr) } else { v6.append(addr) }
            }
        }
        return (v4, v6 + v6LinkLocal)
    }
}
