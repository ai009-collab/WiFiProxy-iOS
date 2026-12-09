import Foundation
import Network
import SwiftUI
import UIKit

/// Trạng thái hiển thị của một proxy trong bảng quản lý.
enum RowStatus: Equatable {
    case running, starting, waiting(String?), stopped, wrongNetwork, error(String)

    var title: String {
        switch self {
        case .running: return "Đang hoạt động"
        case .starting: return "Đang khởi động"
        case .waiting: return "Đang chờ mạng"
        case .stopped: return "Ngoại tuyến"
        case .wrongNetwork: return "Sai dải IP (khác Wi-Fi)"
        case .error: return "Lỗi"
        }
    }

    var color: Color {
        switch self {
        case .running: return .green
        case .starting, .waiting: return .orange
        case .stopped: return .secondary
        case .wrongNetwork: return .purple
        case .error: return .red
        }
    }

    var isOn: Bool {
        switch self {
        case .running, .starting, .waiting: return true
        default: return false
        }
    }
}

enum CheckState: Equatable {
    case checking
    case alive(latencyMs: Int, publicIP: String)
    case dead(String)
}

struct ProxyRow: Identifiable, Equatable {
    var record: ProxyRecord
    var status: RowStatus
    var ip: String
    var totalUp: UInt64
    var totalDown: UInt64
    var speedUp: Double = 0
    var speedDown: Double = 0
    var activeConnections: Int = 0
    var id: Int64 { record.id }

}

/// Dữ liệu biểu mẫu tạo / sửa proxy.
struct ProxyDraft: Equatable {
    var proto: ProxyProtocol = .http
    var port: String = ""
    var authEnabled = false
    var username = ""
    var password = ""
    var autoStart = true
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var wifi = WiFiSnapshot()
    @Published private(set) var rows: [ProxyRow] = []
    @Published var runMode: AppSettings.RunMode = AppSettings.runMode
    @Published var matchBSSID: Bool = AppSettings.matchBSSID
    @Published var checks: [Int64: CheckState] = [:]
    @Published var toast: String?
    @Published var lastNetworkChange: Date?
    /// Kiểu sắp xếp ip/port/user/pass đang chọn (dùng cho hiển thị, copy, xuất file).
    @Published private(set) var proxyFormat: ProxyStringStyle = AppSettings.proxyFormat
    @Published private(set) var customTemplate: String = AppSettings.customTemplate

    let location = LocationPermission()
    let tunnel = TunnelController()

    private let store: ProxyStore
    private let engine: ProxyEngine
    private var records: [ProxyRecord] = []
    private var remoteStatuses: [Int64: ServerStatus] = [:]
    private var remotePending: [Int64: [UInt64]] = [:]
    private var lastTotals: [Int64: (up: UInt64, down: UInt64, at: Date)] = [:]
    private var speeds: [Int64: (up: Double, down: Double)] = [:]
    private var pathMonitor: NWPathMonitor?
    private var refreshWork: DispatchWorkItem?
    private var tick: Timer?
    private var tickCount = 0

    init() {
        do {
            store = try ProxyStore.openDefault()
        } catch {
            // Không mở được App Group DB -> dùng DB tạm để app vẫn chạy được.
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("proxies.sqlite")
            store = try! ProxyStore(url: tmp)
        }
        engine = ProxyEngine(store: store)
        #if LITE
        runMode = .foreground   // bản Lite không có Network Extension
        AppSettings.runMode = .foreground
        #endif
        engine.onChange = { [weak self] in self?.rebuildRows() }
        location.onChange = { [weak self] in Task { await self?.refreshWiFi(force: true) } }
        reloadRecords()
    }

    // MARK: - Vòng đời

    func onLaunch() async {
        location.requestIfNeeded()
        await tunnel.load()
        startMonitoring()
        await refreshWiFi(force: true)
        if runMode == .background { try? await syncOnDemand() }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            if runMode == .foreground { engine.recoverAfterResume() }
            Task { await refreshWiFi(force: true) }
        case .background:
            engine.flushTraffic()
        default: break
        }
    }

    private func startMonitoring() {
        let m = NWPathMonitor(requiredInterfaceType: .wifi)
        m.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.scheduleRefresh() }
        }
        m.start(queue: .main)
        pathMonitor = m

        tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.onTick() }
        }
    }

    private func scheduleRefresh() {
        refreshWork?.cancel()
        let w = DispatchWorkItem { [weak self] in Task { await self?.refreshWiFi(force: false) } }
        refreshWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
    }

    private func onTick() async {
        tickCount += 1
        if runMode == .background {
            if let resp = await tunnel.send(TunnelRequest(command: .status)) {
                remoteStatuses = resp.statuses
                remotePending = resp.pending
            } else {
                remoteStatuses = [:]; remotePending = [:]
            }
        }
        // BSSID có thể đổi (roaming) mà không có sự kiện path -> kiểm tra mỗi 5 giây.
        if tickCount % 5 == 0 {
            reloadRecords()
            await refreshWiFi(force: false)
        }
        updateSpeeds()
        rebuildRows()
    }

    // MARK: - Wi-Fi

    func refreshWiFi(force: Bool) async {
        let snap = await WiFiInfoProvider.current()
        WiFiCache.save(snap)
        guard force || snap.fingerprint != wifi.fingerprint else { return }
        if snap.fingerprint != wifi.fingerprint { lastNetworkChange = Date() }
        wifi = snap
        switch runMode {
        case .foreground:
            engine.handleNetworkChange(snap, matchBSSID: matchBSSID)
        case .background:
            _ = await tunnel.send(TunnelRequest(command: .reload, wifi: snap))
        }
        reloadRecords()
    }

    // MARK: - CRUD

    func randomPort() -> String {
        let used = Set(records.filter { $0.belongs(to: wifi, matchBSSID: matchBSSID) }.map(\.port))
        for _ in 0..<100 {
            let p = UInt16.random(in: 20000...60999)
            if !used.contains(p) { return String(p) }
        }
        return "8080"
    }

    static func randomCredential(_ length: Int) -> String {
        let chars = Array("abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String((0..<length).map { _ in chars.randomElement()! })
    }

    /// Kiểm tra dữ liệu nhập. Trả về thông báo lỗi hoặc nil nếu hợp lệ.
    func validate(_ d: ProxyDraft, editing: ProxyRecord? = nil) -> String? {
        guard let port = UInt16(d.port.trimmingCharacters(in: .whitespaces)), port > 0 else {
            return "Port phải là số từ 1 đến 65535"
        }
        if port < 1024 { return "iOS không cho phép mở port < 1024. Hãy dùng port ≥ 1024 (vd. 8080, 1080, 3128)" }
        if d.authEnabled {
            if d.username.isEmpty || d.password.isEmpty { return "Nhập đầy đủ Username và Password" }
            if d.username.contains(":") { return "Username không được chứa dấu ':'" }
            if d.username.utf8.count > 255 || d.password.utf8.count > 255 { return "Username/Password tối đa 255 byte" }
        }
        let ssid = editing?.ssid ?? wifi.ssid
        let bssid = editing?.bssid ?? wifi.bssid
        let clash = records.contains { r in
            r.id != editing?.id && r.port == port &&
            ((!ssid.isEmpty && r.ssid == ssid) || (ssid.isEmpty && !bssid.isEmpty && r.bssid == bssid))
        }
        if clash { return "Port \(port) đã được dùng cho một proxy khác trên cùng mạng Wi-Fi" }
        return nil
    }

    func create(_ d: ProxyDraft) async -> Bool {
        guard wifi.isConnected else { show("Chưa kết nối Wi-Fi"); return false }
        if let err = validate(d) { show(err); return false }
        let rec = ProxyRecord(ssid: wifi.ssid, bssid: wifi.bssid, proto: d.proto, port: UInt16(d.port)!,
                              authEnabled: d.authEnabled, username: d.authEnabled ? d.username : "",
                              password: d.authEnabled ? d.password : "", autoStart: d.autoStart,
                              desiredRunning: true, lastIP: wifi.ipv4)
        do {
            let saved = try store.insert(rec)
            reloadRecords()
            await applyStart(id: saved.id)
            show("Đã tạo proxy \(saved.proto.displayName) trên port \(saved.port)")
            return true
        } catch {
            show(error.localizedDescription); return false
        }
    }

    func update(_ rec: ProxyRecord, with d: ProxyDraft) async -> Bool {
        if let err = validate(d, editing: rec) { show(err); return false }
        var r = rec
        r.proto = d.proto
        r.port = UInt16(d.port)!
        r.authEnabled = d.authEnabled
        r.username = d.authEnabled ? d.username : ""
        r.password = d.authEnabled ? d.password : ""
        r.autoStart = d.autoStart
        do {
            // Giữ nguyên lưu lượng/thời gian mà extension có thể vừa cập nhật.
            if let fresh = try store.get(rec.id) {
                r.bytesUp = fresh.bytesUp; r.bytesDown = fresh.bytesDown
                r.lastUsedAt = fresh.lastUsedAt; r.desiredRunning = fresh.desiredRunning
            }
            try store.update(r)
            reloadRecords()
            switch runMode {
            case .foreground: engine.restart(id: r.id)
            case .background:
                _ = await tunnel.send(TunnelRequest(command: .reload, wifi: wifi, restartIDs: [r.id]))
                try? await syncOnDemand()
            }
            show("Đã lưu thay đổi")
            return true
        } catch {
            show(error.localizedDescription); return false
        }
    }

    func delete(_ rec: ProxyRecord) async {
        do {
            try store.setDesiredRunning(id: rec.id, false)
            switch runMode {
            case .foreground: engine.remove(id: rec.id)
            case .background: _ = await tunnel.send(TunnelRequest(command: .reload, wifi: wifi))
            }
            try store.delete(rec.id)
            checks[rec.id] = nil
            reloadRecords()
            if runMode == .background { try? await syncOnDemand() }
        } catch {
            show(error.localizedDescription)
        }
    }

    func toggle(_ row: ProxyRow) async {
        switch row.status {
        case .running, .starting, .waiting:
            await applyStop(id: row.id)
        case .wrongNetwork:
            show("Proxy này thuộc mạng “\(row.record.ssid)”. Hãy kết nối đúng Wi-Fi để bật.")
        case .stopped, .error:
            await applyStart(id: row.id)   // với trạng thái lỗi: thử lại
        }
    }

    private func applyStart(id: Int64) async {
        switch runMode {
        case .foreground:
            engine.start(id: id)
            UIApplication.shared.isIdleTimerDisabled = true   // tránh khóa màn hình làm app bị tạm ngưng
        case .background:
            try? store.setDesiredRunning(id: id, true, ip: wifi.ipv4.isEmpty ? nil : wifi.ipv4)
            do {
                try await syncOnDemand()
                try await tunnel.start()
                // Extension có thể cần ~1 giây để khởi động.
                for _ in 0..<10 {
                    if await tunnel.send(TunnelRequest(command: .reload, wifi: wifi, restartIDs: [id])) != nil { break }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            } catch {
                show("Không bật được chế độ nền: \(error.localizedDescription)")
            }
        }
        reloadRecords()
    }

    private func applyStop(id: Int64) async {
        switch runMode {
        case .foreground:
            engine.stop(id: id)
            if engine.statuses().isEmpty { UIApplication.shared.isIdleTimerDisabled = false }
        case .background:
            try? store.setDesiredRunning(id: id, false)
            _ = await tunnel.send(TunnelRequest(command: .reload, wifi: wifi))
        }
        reloadRecords()
    }

    // MARK: - Kiểm tra sống/chết

    func check(_ row: ProxyRow) async {
        guard row.status == .running else {
            checks[row.id] = .dead("Proxy chưa chạy"); return
        }
        checks[row.id] = .checking
        let r = row.record
        let user = r.hasAuth ? r.username : nil
        let pass = r.hasAuth ? r.password : nil
        var lastError = "Không xác định"
        // Thử qua IP Wi-Fi trước (giống client LAN), sau đó qua loopback.
        for host in [row.ip, "127.0.0.1"] where !host.isEmpty {
            do {
                let res = try await ProxyClient.httpGet(viaProxy: host, proxyPort: r.port, proto: r.proto,
                                                        username: user, password: pass,
                                                        targetHost: "api.ipify.org", timeout: 8)
                if res.statusCode == 200 {
                    checks[row.id] = .alive(latencyMs: res.latencyMs, publicIP: res.body)
                } else {
                    checks[row.id] = .dead("Proxy hoạt động nhưng nhận HTTP \(res.statusCode) (không ra được Internet?)")
                }
                return
            } catch {
                lastError = error.localizedDescription
            }
        }
        checks[row.id] = .dead(lastError)
    }

    // MARK: - Chế độ chạy

    func setRunMode(_ mode: AppSettings.RunMode) async {
        guard mode != runMode else { return }
        AppSettings.runMode = mode
        runMode = mode
        switch mode {
        case .background:
            engine.stopAll()
            UIApplication.shared.isIdleTimerDisabled = false
            do {
                try await syncOnDemand()
                if records.contains(where: { $0.desiredRunning }) { try await tunnel.start() }
            } catch {
                show("Không bật được chế độ nền: \(error.localizedDescription)")
            }
        case .foreground:
            await tunnel.stop()
            try? await Task.sleep(nanoseconds: 500_000_000)   // chờ extension giải phóng port
            engine.handleNetworkChange(wifi, matchBSSID: matchBSSID)
        }
        reloadRecords()
    }

    func setMatchBSSID(_ v: Bool) async {
        AppSettings.matchBSSID = v
        matchBSSID = v
        await refreshWiFi(force: true)
    }

    private func syncOnDemand() async throws {
        let ssids = records.filter { $0.autoStart }.map(\.ssid)
        try await tunnel.configureOnDemand(ssids: ssids)
    }

    // MARK: - Định dạng chuỗi proxy

    func setProxyFormat(_ f: ProxyStringStyle) {
        AppSettings.proxyFormat = f
        proxyFormat = f
    }

    func setCustomTemplate(_ t: String) {
        AppSettings.customTemplate = t
        customTemplate = t
    }

    /// Chuỗi proxy của một dòng theo kiểu đang chọn (hoặc kiểu chỉ định).
    func string(for row: ProxyRow, style: ProxyStringStyle? = nil, mask: Bool = false) -> String {
        row.record.proxyString(ip: row.ip, style: style ?? proxyFormat,
                               customTemplate: customTemplate, maskPassword: mask)
    }

    /// Xem trước một kiểu định dạng với dữ liệu mẫu.
    func sample(_ style: ProxyStringStyle, template: String? = nil) -> String {
        let rec = ProxyRecord(ssid: "", bssid: "", proto: .http, port: 8080, authEnabled: true,
                              username: "user", password: "pass", autoStart: false, lastIP: "")
        return rec.proxyString(ip: wifi.ipv4.isEmpty ? "192.168.1.23" : wifi.ipv4, style: style,
                               customTemplate: template ?? customTemplate)
    }

    // MARK: - Export

    func exportText(style: ProxyStringStyle) -> String {
        rows.map { string(for: $0, style: style) }.joined(separator: "\n") + "\n"
    }

    func exportCSV() -> String {
        let iso = ISO8601DateFormatter()
        func esc(_ s: String) -> String {
            let needs = s.contains(",") || s.contains("\"") || s.contains("\n")
            let v = s.replacingOccurrences(of: "\"", with: "\"\"")
            return needs ? "\"\(v)\"" : v
        }
        var out = "ssid,bssid,protocol,ip,port,username,password,proxy_url,proxy,status,auto_start,created_at,last_used_at,bytes_up,bytes_down\n"
        for r in rows {
            let rec = r.record
            let cols = [rec.ssid, rec.bssid, rec.proto.rawValue, r.ip, String(rec.port),
                        rec.hasAuth ? rec.username : "", rec.hasAuth ? rec.password : "",
                        string(for: r, style: .url), string(for: r), r.status.title, rec.autoStart ? "1" : "0",
                        iso.string(from: rec.createdAt), rec.lastUsedAt.map { iso.string(from: $0) } ?? "",
                        String(r.totalUp), String(r.totalDown)]
            out += cols.map(esc).joined(separator: ",") + "\n"
        }
        return out
    }

    /// Ghi nội dung export ra file tạm để chia sẻ (AirDrop, Files, ...).
    func exportFile(csv: Bool, style: ProxyStringStyle? = nil) -> URL? {
        let style = style ?? proxyFormat
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxies-\(stamp).\(csv ? "csv" : "txt")")
        let text = csv ? "\u{FEFF}" + exportCSV() : exportText(style: style)   // BOM để Excel đọc đúng UTF-8
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            show(error.localizedDescription); return nil
        }
    }

    // MARK: - Dựng dữ liệu hiển thị

    func show(_ message: String) {
        toast = message
        let current = message
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if self.toast == current { self.toast = nil }
        }
    }

    private func reloadRecords() {
        records = (try? store.all()) ?? []
        rebuildRows()
    }

    private func currentStatuses() -> [Int64: ServerStatus] {
        runMode == .foreground ? engine.statuses() : remoteStatuses
    }

    private func pending(_ id: Int64) -> (UInt64, UInt64) {
        if runMode == .foreground { return engine.unpersistedTraffic(id: id) }
        let p = remotePending[id] ?? [0, 0]
        return (p.first ?? 0, p.count > 1 ? p[1] : 0)
    }

    private func updateSpeeds() {
        let now = Date()
        for r in records {
            let p = pending(r.id)
            let up = r.bytesUp &+ p.0, down = r.bytesDown &+ p.1
            if let last = lastTotals[r.id] {
                let dt = max(now.timeIntervalSince(last.at), 0.001)
                let su = up >= last.up ? Double(up - last.up) / dt : 0
                let sd = down >= last.down ? Double(down - last.down) / dt : 0
                speeds[r.id] = (su, sd)
            }
            lastTotals[r.id] = (up, down, now)
        }
    }

    private func rebuildRows() {
        let statuses = currentStatuses()
        let newRows: [ProxyRow] = records.map { r in
            let belongs = r.belongs(to: wifi, matchBSSID: matchBSSID)
            let s = statuses[r.id]
            let status: RowStatus
            switch s?.phase {
            case .running?: status = .running
            case .starting?: status = .starting
            case .waiting?: status = .waiting(s?.message)
            case .failed?: status = .error(s?.message ?? "Lỗi")
            case .stopped?, nil: status = belongs ? .stopped : .wrongNetwork
            }
            let p = pending(r.id)
            let ip = belongs && !wifi.ipv4.isEmpty ? wifi.ipv4 : r.lastIP
            let sp = speeds[r.id] ?? (0, 0)
            return ProxyRow(record: r, status: status, ip: ip,
                            totalUp: r.bytesUp &+ p.0, totalDown: r.bytesDown &+ p.1,
                            speedUp: sp.up, speedDown: sp.down,
                            activeConnections: s?.traffic.activeConnections ?? 0)
        }
        if newRows != rows { rows = newRows }
    }
}
