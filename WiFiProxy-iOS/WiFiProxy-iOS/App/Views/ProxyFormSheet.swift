import SwiftUI

/// Biểu mẫu tạo mới / chỉnh sửa proxy.
struct ProxyFormSheet: View {
    enum Mode {
        case create
        case edit(ProxyRecord)
    }

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let mode: Mode
    @State private var draft = ProxyDraft()
    @State private var saving = false
    @State private var showPassword = false

    private var editingRecord: ProxyRecord? {
        if case .edit(let r) = mode { return r }
        return nil
    }

    private var validationError: String? {
        draft.port.isEmpty ? nil : model.validate(draft, editing: editingRecord)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Wi-Fi", value: editingRecord?.ssid ?? model.wifi.displaySSID)
                    LabeledContent("IP", value: model.wifi.ipv4.isEmpty ? "—" : model.wifi.ipv4)
                        .font(.body.monospaced())
                } header: { Text("Mạng") }

                Section {
                    Picker("Giao thức", selection: $draft.proto) {
                        ForEach(ProxyProtocol.allCases) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented)

                    HStack {
                        TextField("Port", text: $draft.port)
                            .keyboardType(.numberPad)
                            .font(.body.monospaced())
                        Button {
                            draft.port = model.randomPort()
                        } label: {
                            Label("Ngẫu nhiên", systemImage: "dice")
                        }
                        .buttonStyle(.bordered)
                    }
                    HStack {
                        ForEach(suggestedPorts, id: \.self) { p in
                            Button(p) { draft.port = p }
                                .buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                } header: { Text("Cấu hình") } footer: {
                    if let err = validationError {
                        Text(err).foregroundStyle(.red)
                    }
                }

                Section {
                    Toggle("Yêu cầu Username / Password", isOn: $draft.authEnabled.animation())
                    if draft.authEnabled {
                        TextField("Username", text: $draft.username)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        HStack {
                            Group {
                                if showPassword {
                                    TextField("Password", text: $draft.password)
                                } else {
                                    SecureField("Password", text: $draft.password)
                                }
                            }
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            Button { showPassword.toggle() } label: {
                                Image(systemName: showPassword ? "eye.slash" : "eye")
                            }.buttonStyle(.borderless)
                        }
                        Button("Tạo ngẫu nhiên") {
                            draft.username = "u" + AppModel.randomCredential(6).lowercased()
                            draft.password = AppModel.randomCredential(14)
                            showPassword = true
                        }
                    }
                } header: { Text("Xác thực") } footer: {
                    if !draft.authEnabled {
                        Text("Không bật xác thực: bất kỳ ai trong cùng mạng Wi-Fi đều dùng được proxy này.")
                    }
                }

                Section {
                    Toggle("Tự động khởi chạy", isOn: $draft.autoStart)
                } footer: {
                    Text("Tự bật lại proxy khi thiết bị kết nối lại mạng Wi-Fi này. Ở chế độ Nền, iOS sẽ tự khởi động proxy kể cả khi app đang đóng.")
                }
            }
            .navigationTitle(editingRecord == nil ? "Tạo Proxy" : "Sửa Proxy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Hủy") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editingRecord == nil ? "Tạo & Chạy" : "Lưu") { save() }
                        .disabled(saving || draft.port.isEmpty || validationError != nil)
                }
            }
            .onAppear(perform: load)
        }
        .presentationDetents([.large])
    }

    private var suggestedPorts: [String] {
        draft.proto == .http ? ["8080", "3128", "8888"] : ["1080", "1081", "9050"]
    }

    private func load() {
        if let r = editingRecord {
            draft = ProxyDraft(proto: r.proto, port: String(r.port), authEnabled: r.authEnabled,
                               username: r.username, password: r.password, autoStart: r.autoStart)
        } else if draft.port.isEmpty {
            draft.port = model.randomPort()
        }
    }

    private func save() {
        saving = true
        Task {
            let ok: Bool
            if let r = editingRecord {
                ok = await model.update(r, with: draft)
            } else {
                ok = await model.create(draft)
            }
            saving = false
            if ok { dismiss() }
        }
    }
}

struct SettingsSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Chế độ chạy", selection: Binding(
                        get: { model.runMode },
                        set: { mode in Task { await model.setRunMode(mode) } })) {
                        ForEach(availableModes) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: { Text("Chế độ chạy") } footer: {
                    Text("""
                    • Foreground: proxy chỉ chạy khi app đang mở trên màn hình (màn hình sẽ không tự khóa). Dùng được với tài khoản Apple miễn phí.
                    • Nền: proxy chạy trong Network Extension, tiếp tục hoạt động khi khóa máy. Cần tài khoản Apple Developer trả phí. iOS hiển thị biểu tượng VPN nhưng KHÔNG có lưu lượng nào bị định tuyến qua VPN.
                    """)
                }

                if model.runMode == .background {
                    Section("Network Extension") {
                        TunnelStatusRow(tunnel: model.tunnel)
                    }
                }

                Section {
                    Toggle("Nhận diện mạng theo BSSID", isOn: Binding(
                        get: { model.matchBSSID },
                        set: { v in Task { await model.setMatchBSSID(v) } }))
                } footer: {
                    Text("Bật nếu bạn có nhiều router cùng tên Wi-Fi và muốn mỗi router có proxy riêng. Mặc định nhận diện theo SSID (hợp với mạng mesh).")
                }

                Section("Quyền") {
                    LocationStatusRow(location: model.location)
                    Button("Mở Cài đặt iOS") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }

                Section("Bảo mật") {
                    Text("• Proxy chỉ nhận client có IP nội bộ (LAN/Hotspot).\n• Chặn truy cập 127.0.0.1 của máy qua proxy.\n• Nên bật Username/Password khi dùng ở Wi-Fi công cộng.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Cài đặt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Xong") { dismiss() } } }
        }
    }
}


private var availableModes: [AppSettings.RunMode] {
    #if LITE
    return [.foreground]
    #else
    return AppSettings.RunMode.allCases
    #endif
}

private struct TunnelStatusRow: View {
    @ObservedObject var tunnel: TunnelController
    var body: some View {
        LabeledContent("Trạng thái", value: text)
    }
    private var text: String {
        switch tunnel.status {
        case .connected: return "Đang chạy"
        case .connecting: return "Đang kết nối"
        case .disconnecting: return "Đang dừng"
        case .disconnected: return "Đã dừng"
        case .reasserting: return "Đang kết nối lại"
        case .invalid: return "Chưa cấu hình"
        @unknown default: return "—"
        }
    }
}

private struct LocationStatusRow: View {
    @ObservedObject var location: LocationPermission
    var body: some View {
        LabeledContent("Vị trí chính xác", value: location.isGranted ? "Đã cấp" : "Chưa cấp")
    }
}
