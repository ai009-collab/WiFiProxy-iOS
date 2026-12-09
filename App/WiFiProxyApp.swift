import SwiftUI

@main
struct WiFiProxyApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .task { await model.onLaunch() }
                .onChange(of: scenePhase) { model.scenePhaseChanged($0) }
        }
    }
}

// MARK: - Định dạng

enum Fmt {
    static func bytes(_ n: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .binary)
    }

    static func speed(_ bps: Double) -> String {
        bps < 1 ? "0 B/s" : ByteCountFormatter.string(fromByteCount: Int64(bps), countStyle: .binary) + "/s"
    }

    static func date(_ d: Date?) -> String {
        guard let d else { return "—" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "vi_VN")
        f.dateFormat = "dd/MM/yyyy HH:mm"
        return f.string(from: d)
    }

    static func relative(_ d: Date?) -> String {
        guard let d else { return "Chưa dùng" }
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "vi_VN")
        f.unitsStyle = .short
        return f.localizedString(for: d, relativeTo: Date())
    }
}
