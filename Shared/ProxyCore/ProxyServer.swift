import Foundation
import Network

/// Một proxy server (HTTP hoặc SOCKS5) lắng nghe trên interface Wi-Fi.
///
/// - Toàn bộ trạng thái nội bộ chạy trên một serial queue riêng.
/// - `stop()` hủy listener và mọi phiên đang mở; không giữ tham chiếu vòng.
public final class ProxyServer: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case starting
        case running
        /// Listener đang chờ (thường là chưa có Wi-Fi).
        case waiting(String)
        case failed(String)
        case stopped

        public var isActive: Bool {
            switch self {
            case .starting, .running, .waiting: return true
            default: return false
            }
        }
    }

    public let config: ProxyServerConfig
    public let stats = TrafficStats()

    private let queue: DispatchQueue
    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: ProxySession] = [:]
    private let stateLock = NSLock()
    private var _state: State = .idle

    /// Gọi trên main queue mỗi khi trạng thái thay đổi.
    public var onStateChange: ((State) -> Void)?

    public init(config: ProxyServerConfig) {
        self.config = config
        self.queue = DispatchQueue(label: "wifiproxy.server.\(config.id).\(config.port)", qos: .userInitiated)
    }

    deinit {
        listener?.cancel()
    }

    public var state: State {
        stateLock.lock(); defer { stateLock.unlock() }
        return _state
    }

    private func setState(_ s: State) {
        stateLock.lock()
        let changed = _state != s
        _state = s
        stateLock.unlock()
        guard changed else { return }
        let cb = onStateChange
        DispatchQueue.main.async { cb?(s) }
    }

    public func start() throws {
        guard let port = NWEndpoint.Port(rawValue: config.port), config.port != 0 else {
            throw ProxyServerError.invalidPort
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.acceptLocalOnly = false
        if config.wifiOnly {
            // Chỉ nhận kết nối đến qua Wi-Fi (không mở trên 4G/5G).
            params.requiredInterfaceType = .wifi
        }

        let l = try NWListener(using: params, on: port)
        l.newConnectionLimit = NWListener.InfiniteConnectionLimit
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .setup: self.setState(.starting)
            case .ready: self.setState(.running)
            case .waiting(let err): self.setState(.waiting(Self.describe(err)))
            case .failed(let err):
                self.setState(.failed(Self.describe(err)))
                self.teardown()
            case .cancelled:
                if case .failed = self.state {} else { self.setState(.stopped) }
            @unknown default: break
            }
        }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        queue.sync { self.listener = l }
        setState(.starting)
        l.start(queue: queue)
    }

    public func stop() {
        queue.async { [weak self] in self?.teardown() }
    }

    /// Dừng và chờ đến khi mọi phiên đã đóng (dùng trong test / khi thoát).
    public func stopAndWait() {
        queue.sync { self.teardown() }
    }

    private func teardown() {
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        let all = Array(sessions.values)
        sessions.removeAll()
        all.forEach { $0.onClose = nil; $0.close() }
        if case .failed = state {} else { setState(.stopped) }
    }

    /// Số phiên đang mở (chỉ dùng để debug/test).
    public var openSessionCount: Int {
        queue.sync { sessions.count }
    }

    private func accept(_ conn: NWConnection) {
        guard listener != nil else { conn.cancel(); return }
        if !config.allowPublicClients && !AddressPolicy.isPrivate(conn.endpoint) {
            conn.cancel(); return
        }
        if sessions.count >= config.maxConnections {
            conn.cancel(); return
        }
        let session = ProxySession(client: conn, config: config, stats: stats, queue: queue)
        let key = ObjectIdentifier(session)
        sessions[key] = session
        session.onClose = { [weak self] in
            self?.sessions.removeValue(forKey: key)
        }
        session.start()
    }

    static func describe(_ error: NWError) -> String {
        if case .posix(let code) = error {
            switch code {
            case .EADDRINUSE: return "Port đang được dùng bởi ứng dụng khác"
            case .EACCES: return "Không có quyền mở port này"
            case .ENETDOWN: return "Chưa kết nối Wi-Fi"
            default: break
            }
        }
        return error.localizedDescription
    }
}

public enum ProxyServerError: LocalizedError {
    case invalidPort

    public var errorDescription: String? {
        switch self {
        case .invalidPort: return "Port không hợp lệ (1–65535)"
        }
    }
}
