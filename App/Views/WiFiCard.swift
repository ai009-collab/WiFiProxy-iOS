import SwiftUI

struct WiFiCard: View {
    @EnvironmentObject private var model: AppModel
    let onCreate: () -> Void

    var body: some View {
        let w = model.wifi
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                Image(systemName: w.isConnected ? "wifi" : "wifi.slash")
                    .font(.title2)
                    .foregroundStyle(w.isConnected ? Color.accentColor : .secondary)
                    .frame(width: 44, height: 44)
                    .background((w.isConnected ? Color.accentColor : Color.gray).opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mạng Wi-Fi hiện tại").font(.caption).foregroundStyle(.secondary)
                    Text(w.displaySSID).font(.title3.bold()).lineLimit(1)
                }
                Spacer()
                Text(w.isConnected ? "Đã kết nối" : "Mất kết nối")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background((w.isConnected ? Color.green : Color.red).opacity(0.15), in: Capsule())
                    .foregroundStyle(w.isConnected ? .green : .red)
            }

            if w.isConnected {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    InfoRow(label: "BSSID", value: w.bssid.isEmpty ? "—" : w.bssid)
                    InfoRow(label: "IPv4", value: w.ipv4.isEmpty ? "—" : w.ipv4)
                    InfoRow(label: "IPv6", value: w.ipv6.first ?? "—")
                    InfoRow(label: "Interface", value: w.interfaceName)
                    if let changed = model.lastNetworkChange {
                        InfoRow(label: "Đổi mạng", value: Fmt.relative(changed))
                    }
                }
            }

            if w.isConnected && w.ssid.isEmpty {
                PermissionHint()
            }

            Button(action: onCreate) {
                Label("Tạo Proxy trên mạng này", systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!w.isConnected)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct InfoRow: View {
    let label: String
    let value: String
    var body: some View {
        GridRow {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Text(value).font(.subheadline.monospaced()).textSelection(.enabled).lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }
}

private struct PermissionHint: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "location.slash").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text("Không đọc được tên Wi-Fi").font(.subheadline.bold())
                Text("iOS chỉ cho xem SSID/BSSID khi app có quyền Vị trí (Vị trí chính xác) và entitlement Access Wi-Fi Information.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Cấp quyền") { model.location.requestIfNeeded() }
                    Button("Mở Cài đặt") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
                .font(.caption.bold())
                .buttonStyle(.bordered)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }
}
