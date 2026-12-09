import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showCreate = false
    @State private var showSettings = false
    @State private var editing: ProxyRecord?
    @State private var deleting: ProxyRecord?
    @State private var onlyCurrent = false
    @State private var shareURL: ShareItem?

    private var visibleRows: [ProxyRow] {
        guard onlyCurrent else { return model.rows }
        return model.rows.filter { $0.record.belongs(to: model.wifi, matchBSSID: model.matchBSSID) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    WiFiCard(onCreate: { showCreate = true })
                    StatsStrip(rows: model.rows)
                    listHeader
                    if visibleRows.isEmpty {
                        EmptyState(connected: model.wifi.isConnected) { showCreate = true }
                    } else if sizeClass == .regular {
                        ProxyTableView(rows: visibleRows, onEdit: { editing = $0 }, onDelete: { deleting = $0 })
                    } else {
                        LazyVStack(spacing: 12) {
                            ForEach(visibleRows) { row in
                                ProxyCardView(row: row, onEdit: { editing = row.record },
                                              onDelete: { deleting = row.record })
                            }
                        }
                    }
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("WiFi Proxy")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    exportMenu
                    Button { showCreate = true } label: { Image(systemName: "plus.circle.fill") }
                        .disabled(!model.wifi.isConnected)
                }
            }
            .refreshable { await model.refreshWiFi(force: true) }
            .sheet(isPresented: $showCreate) { ProxyFormSheet(mode: .create) }
            .sheet(item: $editing) { rec in ProxyFormSheet(mode: .edit(rec)) }
            .sheet(isPresented: $showSettings) { SettingsSheet() }
            .sheet(item: $shareURL) { item in ShareSheet(items: [item.url]) }
            .confirmationDialog("Xóa proxy này?", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Xóa", role: .destructive) {
                    if let rec = deleting { Task { await model.delete(rec) } }
                    deleting = nil
                }
            } message: {
                if let rec = deleting { Text("\(rec.proto.displayName) port \(rec.port) – \(rec.ssid)") }
            }
            .overlay(alignment: .bottom) { ToastView(text: model.toast) }
        }
    }

    private var listHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Danh sách Proxy").font(.title3.bold())
                Spacer()
                FormatMenu(showsTitle: true)
                    .font(.caption.monospaced())
                    .lineLimit(1)
            }
            Picker("Lọc", selection: $onlyCurrent) {
                Text("Tất cả").tag(false)
                Text("Mạng này").tag(true)
            }
            .pickerStyle(.segmented)
        }
    }

    private var exportMenu: some View {
        Menu {
            Section("Xuất .txt theo kiểu sắp xếp") {
                ForEach(ProxyStringStyle.allCases) { style in
                    Button {
                        if let url = model.exportFile(csv: false, style: style) { shareURL = ShareItem(url: url) }
                    } label: {
                        if style == model.proxyFormat {
                            Label(style == .custom ? "Tùy chỉnh: \(model.customTemplate)" : style.title, systemImage: "checkmark")
                        } else {
                            Text(style == .custom ? "Tùy chỉnh: \(model.customTemplate)" : style.title)
                        }
                    }
                }
            }
            Button {
                if let url = model.exportFile(csv: true) { shareURL = ShareItem(url: url) }
            } label: { Label("Xuất .csv", systemImage: "tablecells") }
            Button {
                UIPasteboard.general.string = model.exportText(style: model.proxyFormat)
                model.show("Đã copy \(model.rows.count) proxy")
            } label: { Label("Copy tất cả", systemImage: "doc.on.doc") }
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .disabled(model.rows.isEmpty)
    }
}

struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct ToastView: View {
    let text: String?
    var body: some View {
        Group {
            if let text {
                Text(text)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .shadow(radius: 6)
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: text)
    }
}

struct EmptyState: View {
    let connected: Bool
    let onCreate: () -> Void
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "network.badge.shield.half.filled")
                .font(.system(size: 44)).foregroundStyle(.secondary)
            Text("Chưa có proxy nào").font(.headline)
            Text(connected ? "Tạo proxy đầu tiên cho mạng Wi-Fi hiện tại."
                           : "Hãy kết nối Wi-Fi để tạo proxy.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if connected {
                Button("Tạo Proxy", action: onCreate).buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(32)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

struct StatsStrip: View {
    let rows: [ProxyRow]
    var body: some View {
        let running = rows.filter { $0.status == .running }
        HStack(spacing: 10) {
            StatTile(title: "Đang chạy", value: "\(running.count)/\(rows.count)", icon: "bolt.fill", tint: .green)
            StatTile(title: "Upload", value: Fmt.bytes(rows.reduce(0) { $0 &+ $1.totalUp }),
                     sub: Fmt.speed(running.reduce(0) { $0 + $1.speedUp }), icon: "arrow.up", tint: .blue)
            StatTile(title: "Download", value: Fmt.bytes(rows.reduce(0) { $0 &+ $1.totalDown }),
                     sub: Fmt.speed(running.reduce(0) { $0 + $1.speedDown }), icon: "arrow.down", tint: .teal)
        }
    }
}

struct StatTile: View {
    let title: String
    let value: String
    var sub: String? = nil
    let icon: String
    let tint: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon).font(.caption).foregroundStyle(tint)
            Text(value).font(.headline.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
            if let sub { Text(sub).font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}
