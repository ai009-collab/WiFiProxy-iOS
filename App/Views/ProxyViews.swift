import SwiftUI

// MARK: - Thành phần dùng chung

struct StatusBadge: View {
    let status: RowStatus
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(status.color).frame(width: 7, height: 7)
            Text(status.title).font(.caption.weight(.semibold)).lineLimit(1)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(status.color.opacity(0.14), in: Capsule())
        .foregroundStyle(status.color)
    }
}

struct ProtocolBadge: View {
    let proto: ProxyProtocol
    var body: some View {
        Text(proto.displayName)
            .font(.caption2.weight(.bold).monospaced())
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background((proto == .http ? Color.blue : Color.indigo).opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(proto == .http ? .blue : .indigo)
    }
}

/// Chuỗi proxy theo kiểu sắp xếp đang chọn + nút đổi kiểu + nút Copy 1 chạm.
/// Mật khẩu được che, chạm vào con mắt để hiện.
struct ProxyStringView: View {
    @EnvironmentObject private var model: AppModel
    let row: ProxyRow
    @State private var reveal = false
    @State private var copied = false

    var body: some View {
        HStack(spacing: 6) {
            Text(model.string(for: row, mask: row.record.hasAuth && !reveal))
                .font(.footnote.monospaced())
                .lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 4)
            if row.record.hasAuth {
                Button { reveal.toggle() } label: {
                    Image(systemName: reveal ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
            }
            FormatMenu()
            Button {
                UIPasteboard.general.string = model.string(for: row)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                copied = true
                model.show("Đã copy: \(model.proxyFormat.title)")
                Task { try? await Task.sleep(nanoseconds: 1_500_000_000); copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .frame(width: 20)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
        .contextMenu {
            ForEach(ProxyStringStyle.allCases) { style in
                Button {
                    UIPasteboard.general.string = model.string(for: row, style: style)
                    model.show("Đã copy: \(style.title)")
                } label: {
                    Text("Copy \(style.title)")
                    Text(model.string(for: row, style: style, mask: true))
                }
            }
        }
    }
}

/// Menu chọn kiểu sắp xếp ip / port / user / pass (áp dụng cho toàn bộ app).
struct FormatMenu: View {
    @EnvironmentObject private var model: AppModel
    var showsTitle = false

    var body: some View {
        Menu {
            Picker("Kiểu sắp xếp", selection: Binding(
                get: { model.proxyFormat }, set: { model.setProxyFormat($0) })) {
                ForEach(ProxyStringStyle.allCases) { style in
                    VStack(alignment: .leading) {
                        Text(style == .custom ? "Tùy chỉnh: \(model.customTemplate)" : style.title)
                    }
                    .tag(style)
                }
            }
        } label: {
            if showsTitle {
                Label(model.proxyFormat.title, systemImage: "text.alignleft")
            } else {
                Image(systemName: "text.alignleft")
            }
        }
        .buttonStyle(.borderless)
    }
}

struct CheckResultView: View {
    let state: CheckState?
    var body: some View {
        switch state {
        case .checking?:
            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Đang kiểm tra…") }
                .font(.caption).foregroundStyle(.secondary)
        case .alive(let ms, let ip)?:
            Label("Sống · \(ms) ms · IP ra: \(ip)", systemImage: "checkmark.seal.fill")
                .font(.caption).foregroundStyle(.green)
        case .dead(let err)?:
            Label("Chết · \(err)", systemImage: "xmark.octagon.fill")
                .font(.caption).foregroundStyle(.red).lineLimit(2)
        case nil:
            EmptyView()
        }
    }
}

struct RowActions: View {
    @EnvironmentObject private var model: AppModel
    let row: ProxyRow
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button {
                Task { await model.toggle(row) }
            } label: {
                Label(row.status.isOn ? "Dừng" : "Bật", systemImage: row.status.isOn ? "stop.fill" : "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(row.status.isOn ? .red : .green)
            .disabled(row.status == .wrongNetwork)

            Button { Task { await model.check(row) } } label: {
                Label("Kiểm tra", systemImage: "stethoscope")
            }
            .buttonStyle(.bordered)
            .disabled(row.status != .running || model.checks[row.id] == .checking)

            Menu {
                Button(action: onEdit) { Label("Sửa Port / Auth", systemImage: "pencil") }
                Button(role: .destructive, action: onDelete) { Label("Xóa", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3)
            }
        }
        .controlSize(.small)
    }
}

// MARK: - iPhone: dạng thẻ

struct ProxyCardView: View {
    @EnvironmentObject private var model: AppModel
    let row: ProxyRow
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: "wifi").font(.caption).foregroundStyle(.secondary)
                        Text(row.record.ssid.isEmpty ? "Mạng \(row.record.lastIP.split(separator: ".").prefix(3).joined(separator: ".")).x" : row.record.ssid).font(.headline).lineLimit(1)
                    }
                    Text(row.record.bssid.isEmpty ? "BSSID —" : row.record.bssid)
                        .font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                ProtocolBadge(proto: row.record.proto)
                StatusBadge(status: row.status)
            }

            ProxyStringView(row: row)

            if case .error(let msg) = row.status {
                Text(msg).font(.caption).foregroundStyle(.red)
            } else if case .waiting(let msg?) = row.status {
                Text(msg).font(.caption).foregroundStyle(.orange)
            }

            HStack(spacing: 14) {
                Label(Fmt.bytes(row.totalUp), systemImage: "arrow.up")
                Label(Fmt.bytes(row.totalDown), systemImage: "arrow.down")
                if row.status == .running {
                    Text("\(Fmt.speed(row.speedUp + row.speedDown)) · \(row.activeConnections) kết nối")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption.monospacedDigit())

            HStack(spacing: 12) {
                Text("Tạo: \(Fmt.date(row.record.createdAt))")
                Text("Dùng: \(Fmt.relative(row.record.lastUsedAt))")
                if row.record.autoStart {
                    Label("Auto", systemImage: "arrow.clockwise").labelStyle(.titleAndIcon)
                }
            }
            .font(.caption2).foregroundStyle(.secondary)

            CheckResultView(state: model.checks[row.id])
            RowActions(row: row, onEdit: onEdit, onDelete: onDelete)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16)
            .stroke(row.status == .running ? Color.green.opacity(0.5) : .clear, lineWidth: 1.5))
    }
}

// MARK: - iPad / màn hình rộng: dạng bảng

struct ProxyTableView: View {
    @EnvironmentObject private var model: AppModel
    let rows: [ProxyRow]
    let onEdit: (ProxyRecord) -> Void
    let onDelete: (ProxyRecord) -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            ForEach(rows) { row in
                Divider()
                tableRow(row)
            }
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Wi-Fi (SSID / BSSID)").frame(width: 170, alignment: .leading)
            Text("Proxy").frame(maxWidth: .infinity, alignment: .leading)
            Text("Giao thức").frame(width: 76, alignment: .leading)
            Text("Trạng thái").frame(width: 170, alignment: .leading)
            Text("Thời gian").frame(width: 150, alignment: .leading)
            Text("Hành động").frame(width: 230, alignment: .leading)
        }
        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func tableRow(_ row: ProxyRow) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.record.ssid.isEmpty ? "Mạng \(row.record.lastIP.split(separator: ".").prefix(3).joined(separator: ".")).x" : row.record.ssid).font(.subheadline.bold()).lineLimit(1)
                Text(row.record.bssid.isEmpty ? "—" : row.record.bssid).font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
            .frame(width: 170, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                ProxyStringView(row: row)
                CheckResultView(state: model.checks[row.id])
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ProtocolBadge(proto: row.record.proto).frame(width: 76, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                StatusBadge(status: row.status)
                Text("↑ \(Fmt.bytes(row.totalUp))  ↓ \(Fmt.bytes(row.totalDown))")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                if row.status == .running {
                    Text("\(Fmt.speed(row.speedUp + row.speedDown)) · \(row.activeConnections) kết nối")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                if case .error(let msg) = row.status {
                    Text(msg).font(.caption2).foregroundStyle(.red).lineLimit(2)
                }
            }
            .frame(width: 170, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                Text("Tạo: \(Fmt.date(row.record.createdAt))")
                Text("Dùng: \(Fmt.relative(row.record.lastUsedAt))")
            }
            .font(.caption2).foregroundStyle(.secondary)
            .frame(width: 150, alignment: .leading)

            RowActions(row: row, onEdit: { onEdit(row.record) }, onDelete: { onDelete(row.record) })
                .frame(width: 230, alignment: .leading)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}
