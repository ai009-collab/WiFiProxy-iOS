import Foundation
import SQLite3

/// Lưu trữ cấu hình proxy trong SQLite (thư mục App Group, chia sẻ với extension).
///
/// Thread-safe: mọi truy vấn chạy tuần tự trên một serial queue.
public final class ProxyStore: @unchecked Sendable {
    public enum StoreError: LocalizedError {
        case open(String), sql(String)
        public var errorDescription: String? {
            switch self {
            case .open(let s): return "Không mở được CSDL: \(s)"
            case .sql(let s): return "Lỗi CSDL: \(s)"
            }
        }
    }

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "wifiproxy.store")
    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public static func openDefault() throws -> ProxyStore {
        try ProxyStore(url: AppGroup.containerURL.appendingPathComponent("proxies.sqlite"))
    }

    public init(url: URL) throws {
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(db)
            throw StoreError.open(msg)
        }
        // Extension chạy khi máy khóa -> cần lớp bảo vệ "until first unlock".
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        sqlite3_busy_timeout(db, 3000)
        try exec("PRAGMA journal_mode=WAL;")
        try migrate()
    }

    deinit { sqlite3_close(db) }

    private func migrate() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS proxies(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ssid TEXT NOT NULL DEFAULT '',
            bssid TEXT NOT NULL DEFAULT '',
            protocol TEXT NOT NULL CHECK(protocol IN ('http','socks5')),
            port INTEGER NOT NULL CHECK(port BETWEEN 1 AND 65535),
            auth_enabled INTEGER NOT NULL DEFAULT 0,
            username TEXT NOT NULL DEFAULT '',
            password TEXT NOT NULL DEFAULT '',
            auto_start INTEGER NOT NULL DEFAULT 1,
            desired_running INTEGER NOT NULL DEFAULT 0,
            last_ip TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL,
            last_used_at REAL,
            bytes_up INTEGER NOT NULL DEFAULT 0,
            bytes_down INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_proxies_ssid ON proxies(ssid);
        CREATE INDEX IF NOT EXISTS idx_proxies_bssid ON proxies(bssid);
        PRAGMA user_version = 1;
        """)
    }

    // MARK: - CRUD

    public func all() throws -> [ProxyRecord] {
        try queue.sync {
            try query("SELECT \(Self.columns) FROM proxies ORDER BY created_at DESC", bind: { _ in })
        }
    }

    public func get(_ id: Int64) throws -> ProxyRecord? {
        try queue.sync {
            try query("SELECT \(Self.columns) FROM proxies WHERE id = ?", bind: { sqlite3_bind_int64($0, 1, id) }).first
        }
    }

    @discardableResult
    public func insert(_ r: ProxyRecord) throws -> ProxyRecord {
        try queue.sync {
            let sql = """
            INSERT INTO proxies(ssid,bssid,protocol,port,auth_enabled,username,password,auto_start,
                                desired_running,last_ip,created_at,last_used_at,bytes_up,bytes_down)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """
            try run(sql) { st in self.bindRecord(st, r) }
            var out = r
            out.id = sqlite3_last_insert_rowid(db)
            return out
        }
    }

    public func update(_ r: ProxyRecord) throws {
        try queue.sync {
            let sql = """
            UPDATE proxies SET ssid=?,bssid=?,protocol=?,port=?,auth_enabled=?,username=?,password=?,
                auto_start=?,desired_running=?,last_ip=?,created_at=?,last_used_at=?,bytes_up=?,bytes_down=?
            WHERE id=?
            """
            try run(sql) { st in
                self.bindRecord(st, r)
                sqlite3_bind_int64(st, 15, r.id)
            }
        }
    }

    public func delete(_ id: Int64) throws {
        try queue.sync {
            try run("DELETE FROM proxies WHERE id=?") { sqlite3_bind_int64($0, 1, id) }
        }
    }

    /// Cộng dồn lưu lượng và cập nhật thời điểm sử dụng (gọi định kỳ).
    public func addTraffic(id: Int64, up: UInt64, down: UInt64, lastUsed: Date?) throws {
        guard up > 0 || down > 0 || lastUsed != nil else { return }
        try queue.sync {
            try run("""
            UPDATE proxies SET bytes_up = bytes_up + ?, bytes_down = bytes_down + ?,
                last_used_at = COALESCE(?, last_used_at) WHERE id=?
            """) { st in
                sqlite3_bind_int64(st, 1, Int64(clamping: up))
                sqlite3_bind_int64(st, 2, Int64(clamping: down))
                if let lastUsed { sqlite3_bind_double(st, 3, lastUsed.timeIntervalSince1970) } else { sqlite3_bind_null(st, 3) }
                sqlite3_bind_int64(st, 4, id)
            }
        }
    }

    public func setDesiredRunning(id: Int64, _ running: Bool, ip: String? = nil) throws {
        try queue.sync {
            try run("UPDATE proxies SET desired_running=?, last_ip=COALESCE(?, last_ip) WHERE id=?") { st in
                sqlite3_bind_int(st, 1, running ? 1 : 0)
                if let ip { sqlite3_bind_text(st, 2, ip, -1, Self.SQLITE_TRANSIENT) } else { sqlite3_bind_null(st, 2) }
                sqlite3_bind_int64(st, 3, id)
            }
        }
    }

    // MARK: - Nội bộ

    private static let columns = """
    id,ssid,bssid,protocol,port,auth_enabled,username,password,auto_start,desired_running,
    last_ip,created_at,last_used_at,bytes_up,bytes_down
    """

    private func bindRecord(_ st: OpaquePointer, _ r: ProxyRecord) {
        let T = Self.SQLITE_TRANSIENT
        sqlite3_bind_text(st, 1, r.ssid, -1, T)
        sqlite3_bind_text(st, 2, r.bssid, -1, T)
        sqlite3_bind_text(st, 3, r.proto.rawValue, -1, T)
        sqlite3_bind_int(st, 4, Int32(r.port))
        sqlite3_bind_int(st, 5, r.authEnabled ? 1 : 0)
        sqlite3_bind_text(st, 6, r.username, -1, T)
        sqlite3_bind_text(st, 7, r.password, -1, T)
        sqlite3_bind_int(st, 8, r.autoStart ? 1 : 0)
        sqlite3_bind_int(st, 9, r.desiredRunning ? 1 : 0)
        sqlite3_bind_text(st, 10, r.lastIP, -1, T)
        sqlite3_bind_double(st, 11, r.createdAt.timeIntervalSince1970)
        if let d = r.lastUsedAt { sqlite3_bind_double(st, 12, d.timeIntervalSince1970) } else { sqlite3_bind_null(st, 12) }
        sqlite3_bind_int64(st, 13, Int64(clamping: r.bytesUp))
        sqlite3_bind_int64(st, 14, Int64(clamping: r.bytesDown))
    }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw StoreError.sql(msg)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else {
            throw StoreError.sql(String(cString: sqlite3_errmsg(db)))
        }
        return st
    }

    private func run(_ sql: String, bind: (OpaquePointer) -> Void) throws {
        let st = try prepare(sql)
        defer { sqlite3_finalize(st) }
        bind(st)
        guard sqlite3_step(st) == SQLITE_DONE else {
            throw StoreError.sql(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func query(_ sql: String, bind: (OpaquePointer) -> Void) throws -> [ProxyRecord] {
        let st = try prepare(sql)
        defer { sqlite3_finalize(st) }
        bind(st)
        var rows: [ProxyRecord] = []
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw StoreError.sql(String(cString: sqlite3_errmsg(db))) }
            func text(_ i: Int32) -> String {
                sqlite3_column_text(st, i).map { String(cString: $0) } ?? ""
            }
            let lastUsed: Date? = sqlite3_column_type(st, 12) == SQLITE_NULL
                ? nil : Date(timeIntervalSince1970: sqlite3_column_double(st, 12))
            rows.append(ProxyRecord(
                id: sqlite3_column_int64(st, 0),
                ssid: text(1), bssid: text(2),
                proto: ProxyProtocol(rawValue: text(3)) ?? .http,
                port: UInt16(clamping: sqlite3_column_int(st, 4)),
                authEnabled: sqlite3_column_int(st, 5) != 0,
                username: text(6), password: text(7),
                autoStart: sqlite3_column_int(st, 8) != 0,
                desiredRunning: sqlite3_column_int(st, 9) != 0,
                lastIP: text(10),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 11)),
                lastUsedAt: lastUsed,
                bytesUp: UInt64(clamping: sqlite3_column_int64(st, 13)),
                bytesDown: UInt64(clamping: sqlite3_column_int64(st, 14))))
        }
        return rows
    }
}
