import Foundation
import NetworkExtension

/// Quản lý cấu hình Packet Tunnel (chế độ chạy nền) và giao tiếp với extension.
@MainActor
final class TunnelController: ObservableObject {
    @Published private(set) var status: NEVPNStatus = .invalid
    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?

    var isRunning: Bool { status == .connected }

    func load() async {
        let managers = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        manager = managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?
            .providerBundleIdentifier == AppGroup.tunnelBundleID }
        observeStatus()
    }

    /// Tạo (nếu chưa có) cấu hình VPN cục bộ. Lần đầu iOS sẽ hỏi "Cho phép thêm cấu hình VPN".
    private func ensureManager() async throws -> NETunnelProviderManager {
        if let m = manager { return m }
        let m = NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = AppGroup.tunnelBundleID
        proto.serverAddress = "WiFi Proxy (cục bộ)"
        proto.disconnectOnSleep = false
        m.protocolConfiguration = proto
        m.localizedDescription = "WiFi Proxy"
        m.isEnabled = true
        try await m.saveToPreferences()
        try await m.loadFromPreferences()
        manager = m
        observeStatus()
        return m
    }

    /// On-Demand: iOS tự khởi động extension khi kết nối vào các SSID có Auto-start,
    /// kể cả khi app không mở. Các mạng khác: "Ignore" (không tự bật, không tự tắt).
    func configureOnDemand(ssids: [String]) async throws {
        let m = try await ensureManager()
        let unique = Array(Set(ssids.filter { !$0.isEmpty })).sorted()
        if unique.isEmpty {
            m.onDemandRules = []
            m.isOnDemandEnabled = false
        } else {
            let connect = NEOnDemandRuleConnect()
            connect.interfaceTypeMatch = .wiFi
            connect.ssidMatch = unique
            let ignore = NEOnDemandRuleIgnore()
            ignore.interfaceTypeMatch = .any
            m.onDemandRules = [connect, ignore]
            m.isOnDemandEnabled = true
        }
        m.isEnabled = true
        try await m.saveToPreferences()
        try await m.loadFromPreferences()
    }

    func start() async throws {
        let m = try await ensureManager()
        if !m.isEnabled {
            m.isEnabled = true
            try await m.saveToPreferences()
            try await m.loadFromPreferences()
        }
        switch m.connection.status {
        case .connected, .connecting, .reasserting: return
        default: try m.connection.startVPNTunnel()
        }
    }

    func stop() async {
        guard let m = manager else { return }
        if m.isOnDemandEnabled {
            // Tắt On-Demand, nếu không iOS sẽ bật lại tunnel ngay.
            m.isOnDemandEnabled = false
            try? await m.saveToPreferences()
        }
        m.connection.stopVPNTunnel()
    }

    /// Gửi lệnh cho extension; trả về nil nếu extension chưa chạy.
    func send(_ request: TunnelRequest) async -> TunnelResponse? {
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected,
              let data = try? JSONEncoder().encode(request) else { return nil }
        return await withCheckedContinuation { cont in
            do {
                try session.sendProviderMessage(data) { reply in
                    let resp = reply.flatMap { try? JSONDecoder().decode(TunnelResponse.self, from: $0) }
                    cont.resume(returning: resp)
                }
            } catch {
                cont.resume(returning: nil)
            }
        }
    }

    private func observeStatus() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        status = manager?.connection.status ?? .invalid
        guard let conn = manager?.connection else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: conn, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.status = conn.status }
        }
    }
}
