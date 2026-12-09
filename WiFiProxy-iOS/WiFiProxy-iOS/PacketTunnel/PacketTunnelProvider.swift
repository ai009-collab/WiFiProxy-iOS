import NetworkExtension
import Network
import os

/// Packet Tunnel "rỗng": KHÔNG định tuyến lưu lượng của thiết bị.
/// Mục đích duy nhất là giữ một tiến trình chạy nền hợp lệ trên iOS để
/// các proxy server (ProxyCore) tiếp tục lắng nghe khi app bị tạm ngưng / tắt màn hình.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let log = Logger(subsystem: "com.example.wifiproxy", category: "tunnel")
    private var engine: ProxyEngine?
    private var pathMonitor: NWPathMonitor?
    private var refreshWork: DispatchWorkItem?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        // Một địa chỉ ảo và KHÔNG có route nào -> mọi lưu lượng vẫn đi trực tiếp như bình thường.
        let ipv4 = NEIPv4Settings(addresses: ["198.18.255.1"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = []
        settings.ipv4Settings = ipv4
        settings.mtu = 1500

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            if let error {
                self.log.error("setTunnelNetworkSettings: \(error.localizedDescription, privacy: .public)")
                completionHandler(error)
                return
            }
            DispatchQueue.main.async {
                do {
                    let store = try ProxyStore.openDefault()
                    self.engine = ProxyEngine(store: store)
                    self.startMonitoring()
                    completionHandler(nil)
                } catch {
                    completionHandler(error)
                }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            self.pathMonitor?.cancel()
            self.pathMonitor = nil
            self.engine?.stopAll()
            self.engine = nil
            completionHandler()
        }
    }

    /// App gửi lệnh qua NETunnelProviderSession.sendProviderMessage.
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        DispatchQueue.main.async {
            guard let engine = self.engine,
                  let req = try? JSONDecoder().decode(TunnelRequest.self, from: messageData) else {
                completionHandler?(nil); return
            }
            switch req.command {
            case .reload:
                if let wifi = req.wifi { WiFiCache.save(wifi) }
                req.restartIDs?.forEach { engine.restart(id: $0) }
                self.refreshWiFi(reload: true)
                completionHandler?(self.makeResponse())
            case .status:
                completionHandler?(self.makeResponse())
            }
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        engine?.flushTraffic()
        completionHandler()
    }

    override func wake() {
        DispatchQueue.main.async { self.refreshWiFi(reload: false) }
    }

    // MARK: - Theo dõi Wi-Fi

    private func startMonitoring() {
        let m = NWPathMonitor(requiredInterfaceType: .wifi)
        m.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.scheduleRefresh() }
        }
        m.start(queue: .main)
        pathMonitor = m
        refreshWiFi(reload: true)
    }

    /// Gộp các sự kiện mạng liên tiếp (roaming, DHCP) thành một lần cập nhật.
    private func scheduleRefresh() {
        refreshWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.refreshWiFi(reload: false) }
        refreshWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: w)
    }

    private func refreshWiFi(reload: Bool) {
        Task { @MainActor in
            var snap = await WiFiInfoProvider.current()
            // Nếu extension không tự đọc được SSID, dùng SSID app đã thấy cho cùng IP.
            if snap.isConnected, snap.ssid.isEmpty, let cached = WiFiCache.load(), cached.ipv4 == snap.ipv4 {
                snap.ssid = cached.ssid
                snap.bssid = cached.bssid
            }
            guard let engine = self.engine else { return }
            if reload || snap.fingerprint != engine.wifi.fingerprint {
                self.log.info("Wi-Fi: \(snap.ssid, privacy: .private) \(snap.ipv4, privacy: .private)")
                engine.handleNetworkChange(snap, matchBSSID: AppSettings.matchBSSID)
            }
        }
    }

    private func makeResponse() -> Data? {
        guard let engine else { return nil }
        let statuses = engine.statuses()
        var pending: [Int64: [UInt64]] = [:]
        for id in statuses.keys {
            let p = engine.unpersistedTraffic(id: id)
            pending[id] = [p.up, p.down]
        }
        return try? JSONEncoder().encode(TunnelResponse(statuses: statuses, pending: pending, wifi: engine.wifi))
    }
}
