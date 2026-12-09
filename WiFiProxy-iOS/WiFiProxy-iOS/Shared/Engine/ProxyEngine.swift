import Foundation

/// Trạng thái runtime của một proxy (truyền giữa extension và app qua IPC).
public struct ServerStatus: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case starting, running, waiting, failed, stopped }
    public var phase: Phase
    public var message: String?
    public var traffic: TrafficSnapshot

    public init(phase: Phase, message: String? = nil, traffic: TrafficSnapshot = TrafficSnapshot()) {
        self.phase = phase; self.message = message; self.traffic = traffic
    }
}

/// Bộ điều phối: quyết định proxy nào chạy dựa trên mạng Wi-Fi hiện tại và cấu hình đã lưu.
///
/// Dùng chung cho chế độ Foreground (trong app) và chế độ Nền (trong Packet Tunnel extension).
/// Chỉ gọi từ main thread.
public final class ProxyEngine {
    public let store: ProxyStore
    public private(set) var wifi = WiFiSnapshot()
    private var servers: [Int64: ProxyServer] = [:]
    private var failures: [Int64: String] = [:]
    /// Phần lưu lượng đã ghi vào CSDL cho mỗi server (để chỉ ghi phần chênh lệch).
    private var persisted: [Int64: TrafficSnapshot] = [:]
    private var flushTimer: Timer?

    /// Gọi khi trạng thái server thay đổi (để UI làm mới).
    public var onChange: (() -> Void)?
    /// Có ép listener chỉ nhận kết nối qua interface Wi-Fi hay không.
    /// Mặc định `false`: listener mở trên mọi interface nhưng ACL chỉ chấp nhận client có IP nội bộ
    /// (LAN Wi-Fi, loopback, Personal Hotspot). Nhờ vậy tính năng "Kiểm tra" từ chính máy
    /// (đi qua lo0) vẫn hoạt động. Đặt `true` nếu muốn chặn tuyệt đối mọi interface khác Wi-Fi.
    public var wifiOnly = false

    public init(store: ProxyStore) {
        self.store = store
        flushTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.flushTraffic()
        }
    }

    deinit { flushTimer?.invalidate() }

    // MARK: - Xử lý thay đổi mạng

    /// Gọi mỗi khi phát hiện thông tin Wi-Fi mới.
    public func handleNetworkChange(_ new: WiFiSnapshot, matchBSSID: Bool) {
        let old = wifi
        wifi = new
        let records = (try? store.all()) ?? []
        let arrived = new.isConnected && (!old.isConnected || Self.networkKey(old, matchBSSID) != Self.networkKey(new, matchBSSID))
        // Mạng mới -> cho phép thử lại các proxy từng lỗi (vd. port bận ở mạng trước).
        if arrived { failures.removeAll() }

        for var r in records {
            let belongs = r.belongs(to: new, matchBSSID: matchBSSID)
            if belongs {
                // Vừa kết nối (lại) vào mạng đã lưu -> bật lại các proxy có Auto-start.
                if arrived && r.autoStart && !r.desiredRunning {
                    r.desiredRunning = true
                    try? store.setDesiredRunning(id: r.id, true)
                }
                if r.desiredRunning && !new.ipv4.isEmpty && r.lastIP != new.ipv4 {
                    try? store.setDesiredRunning(id: r.id, true, ip: new.ipv4)
                }
            } else if r.desiredRunning && !r.autoStart {
                // Rời mạng: proxy không bật Auto-start sẽ không tự chạy lại.
                try? store.setDesiredRunning(id: r.id, false)
            }
        }
        reconcile(matchBSSID: matchBSSID)
    }

    /// Đồng bộ danh sách server đang chạy với CSDL + mạng hiện tại.
    public func reconcile(matchBSSID: Bool = AppSettings.matchBSSID) {
        let records = (try? store.all()) ?? []
        let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })

        for (id, server) in servers {
            guard let r = byID[id], r.desiredRunning, r.belongs(to: wifi, matchBSSID: matchBSSID),
                  r.serverConfig().port == server.config.port,
                  r.serverConfig().proto == server.config.proto,
                  r.serverConfig().username == server.config.username,
                  r.serverConfig().password == server.config.password else {
                stopServer(id)
                continue
            }
        }

        for r in records where r.desiredRunning && r.belongs(to: wifi, matchBSSID: matchBSSID) && servers[r.id] == nil {
            startServer(r)
        }
        onChange?()
    }

    // MARK: - Điều khiển từng proxy

    public func start(id: Int64) {
        failures[id] = nil
        try? store.setDesiredRunning(id: id, true, ip: wifi.ipv4.isEmpty ? nil : wifi.ipv4)
        reconcile()
    }

    public func stop(id: Int64) {
        try? store.setDesiredRunning(id: id, false)
        reconcile()
    }

    /// Khởi động lại sau khi sửa port/auth.
    public func restart(id: Int64) {
        stopServer(id)
        failures[id] = nil
        reconcile()
    }

    public func remove(id: Int64) {
        stopServer(id)
        failures[id] = nil
        persisted[id] = nil
    }

    /// Gọi khi app quay lại foreground: listener có thể đã bị hệ thống hủy khi app bị tạm ngưng.
    public func recoverAfterResume() {
        failures.removeAll()
        for (id, s) in servers where s.state != .running { stopServer(id) }
        reconcile()
    }

    public func stopAll() {
        flushTraffic()
        for id in Array(servers.keys) { stopServer(id) }
        onChange?()
    }

    /// Trạng thái runtime của mọi proxy đang được quản lý.
    public func statuses() -> [Int64: ServerStatus] {
        var out: [Int64: ServerStatus] = [:]
        for (id, s) in servers {
            let phase: ServerStatus.Phase
            var msg: String?
            switch s.state {
            case .idle, .starting: phase = .starting
            case .running: phase = .running
            case .waiting(let m): phase = .waiting; msg = m
            case .failed(let m): phase = .failed; msg = m
            case .stopped: phase = .stopped
            }
            out[id] = ServerStatus(phase: phase, message: msg, traffic: s.stats.snapshot)
        }
        for (id, m) in failures where out[id] == nil {
            out[id] = ServerStatus(phase: .failed, message: m)
        }
        return out
    }

    /// Ghi phần lưu lượng mới vào CSDL.
    public func flushTraffic() {
        for (id, s) in servers { persist(id: id, snapshot: s.stats.snapshot) }
    }

    // MARK: - Nội bộ

    private func startServer(_ r: ProxyRecord) {
        if failures[r.id] != nil { return }   // đã lỗi (vd. port bận) – chờ người dùng bấm Start lại
        var cfg = r.serverConfig()
        cfg.wifiOnly = wifiOnly
        let server = ProxyServer(config: cfg)
        server.onStateChange = { [weak self, weak server] state in
            guard let self, let server else { return }
            if case .failed(let msg) = state {
                self.failures[r.id] = msg
                if self.servers[r.id] === server {
                    self.persist(id: r.id, snapshot: server.stats.snapshot)
                    self.servers[r.id] = nil
                    self.persisted[r.id] = nil
                }
            }
            self.onChange?()
        }
        do {
            try server.start()
            servers[r.id] = server
            persisted[r.id] = TrafficSnapshot()
        } catch {
            failures[r.id] = error.localizedDescription
        }
    }

    private func stopServer(_ id: Int64) {
        guard let s = servers.removeValue(forKey: id) else { return }
        persist(id: id, snapshot: s.stats.snapshot)
        persisted[id] = nil
        s.onStateChange = nil
        s.stop()
    }

    private func persist(id: Int64, snapshot: TrafficSnapshot) {
        let prev = persisted[id] ?? TrafficSnapshot()
        let up = snapshot.bytesUp &- prev.bytesUp
        let down = snapshot.bytesDown &- prev.bytesDown
        let used = snapshot.lastUsed != prev.lastUsed ? snapshot.lastUsed : nil
        guard up > 0 || down > 0 || used != nil else { return }
        do {
            try store.addTraffic(id: id, up: up, down: down, lastUsed: used)
            persisted[id] = snapshot
        } catch {
            // giữ nguyên `persisted` để lần sau ghi lại
        }
    }

    /// Lưu lượng của phiên hiện tại chưa được ghi vào CSDL (để UI cộng thêm).
    public func unpersistedTraffic(id: Int64) -> (up: UInt64, down: UInt64) {
        guard let s = servers[id] else { return (0, 0) }
        let cur = s.stats.snapshot, prev = persisted[id] ?? TrafficSnapshot()
        return (cur.bytesUp &- prev.bytesUp, cur.bytesDown &- prev.bytesDown)
    }

    static func networkKey(_ w: WiFiSnapshot, _ matchBSSID: Bool) -> String {
        if matchBSSID && !w.bssid.isEmpty { return w.bssid.lowercased() }
        return w.ssid.isEmpty ? w.bssid.lowercased() : w.ssid
    }
}

// MARK: - Giao tiếp app <-> extension

public enum TunnelCommand: String, Codable, Sendable {
    /// Đọc lại CSDL + Wi-Fi và đồng bộ server.
    case reload
    /// Trả về trạng thái và lưu lượng.
    case status
}

public struct TunnelRequest: Codable, Sendable {
    public var command: TunnelCommand
    /// Wi-Fi mà app đang thấy (extension dùng khi không tự đọc được SSID).
    public var wifi: WiFiSnapshot?
    public var restartIDs: [Int64]?

    public init(command: TunnelCommand, wifi: WiFiSnapshot? = nil, restartIDs: [Int64]? = nil) {
        self.command = command; self.wifi = wifi; self.restartIDs = restartIDs
    }
}

public struct TunnelResponse: Codable, Sendable {
    public var statuses: [Int64: ServerStatus]
    /// Lưu lượng chưa ghi vào CSDL, theo id.
    public var pending: [Int64: [UInt64]]
    public var wifi: WiFiSnapshot

    public init(statuses: [Int64: ServerStatus], pending: [Int64: [UInt64]], wifi: WiFiSnapshot) {
        self.statuses = statuses; self.pending = pending; self.wifi = wifi
    }
}
