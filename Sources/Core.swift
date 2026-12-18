import Foundation
import SQLite3

struct WatchedGroup: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var tone: String = Tones.defaultTone
    var enabled = true
    var matchMessageText = false
}

struct SeenNotification: Identifiable, Equatable {
    let recID: Int64
    let id: String
    let date: Date
    let app: String
    let title: String
    let subtitle: String
    let body: String
    var matched: String? = nil
}

enum Tones {
    static let systemFolder = "/System/Library/Sounds"
    static let defaultTone = systemFolder + "/Sosumi.aiff"

    static func system() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: systemFolder)) ?? []
        return files.filter { $0.hasSuffix(".aiff") }.sorted().map { systemFolder + "/" + $0 }
    }

    static func displayName(_ path: String) -> String {
        URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }
}

enum Matcher {
    static func group(for note: SeenNotification, in groups: [WatchedGroup]) -> WatchedGroup? {
        groups.first { group in
            let name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard group.enabled, !name.isEmpty else { return false }
            if note.title.localizedCaseInsensitiveContains(name) || note.subtitle.localizedCaseInsensitiveContains(name) {
                return true
            }
            return group.matchMessageText && note.body.localizedCaseInsensitiveContains(name)
        }
    }
}

enum ReaderError: Error, Equatable {
    case needsAccess
    case unexpected(String)
}

/// Reads WhatsApp notifications out of the macOS Notification Center database.
final class NotificationReader {
    static var defaultPath: String {
        if let custom = ProcessInfo.processInfo.environment["ONCALL_ALARM_DB"], !custom.isEmpty {
            return custom
        }
        return NSHomeDirectory() + "/Library/Group Containers/group.com.apple.usernoted/db2/db"
    }

    let path: String
    private(set) var isPrimed = false
    private var lastID: Int64 = 0
    private var lastTime: Double = 0
    private var timeExpr = "0"

    init(path: String = NotificationReader.defaultPath) {
        self.path = path
    }

    /// Remembers where the database ends right now so only notifications that arrive later
    /// can sound the alarm. Returns the latest WhatsApp notifications, newest first.
    func prime(historyLimit: Int = 25) throws -> [SeenNotification] {
        try withDatabase { db in
            let record = try columns(db, table: "record")
            let app = try columns(db, table: "app")
            let required: [(String, Set<String>, [String])] = [
                ("record", record, ["rec_id", "app_id", "data"]),
                ("app", app, ["app_id", "identifier"]),
            ]
            for (table, existing, needed) in required {
                for column in needed where !existing.contains(column) {
                    throw ReaderError.unexpected("The notification database has a different layout than expected (no \(table).\(column)).")
                }
            }
            // delivered_date also moves when a notification is replaced in place, and it still
            // works when macOS reuses row ids after notifications are cleared.
            timeExpr = record.contains("delivered_date") ? "ifnull(r.delivered_date, 0)" : "0"
            (lastID, lastTime) = try endPosition(db)
            isPrimed = true
            return try fetch(db, filter: "1", binds: [], newestFirst: true, limit: historyLimit)
        }
    }

    /// WhatsApp notifications that showed up since the previous call, oldest first.
    func poll() throws -> [SeenNotification] {
        guard isPrimed else {
            _ = try prime()
            return []
        }
        return try withDatabase { db in
            let (endID, endTime) = try endPosition(db)
            let fresh = try fetch(
                db,
                filter: "(r.rec_id > ?1 OR \(timeExpr) > ?2) AND r.rec_id <= ?3 AND \(timeExpr) <= ?4",
                binds: [.int(lastID), .real(lastTime), .int(endID), .real(endTime)],
                newestFirst: false,
                limit: nil)
            lastID = endID
            lastTime = endTime
            return fresh
        }
    }

    static func makeNotification(recID: Int64, time: Double, app: String, data: Data) -> SeenNotification {
        var title = "", subtitle = "", body = ""
        var when = time
        if let plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
            let req = plist["req"] as? [String: Any] ?? [:]
            title = req["titl"] as? String ?? ""
            subtitle = req["subt"] as? String ?? ""
            body = req["body"] as? String ?? ""
            if when == 0 {
                if let seconds = plist["date"] as? Double {
                    when = seconds
                } else if let date = plist["date"] as? Date {
                    when = date.timeIntervalSinceReferenceDate
                }
            }
        }
        return SeenNotification(
            recID: recID,
            id: "\(recID)-\(time)",
            date: when > 0 ? Date(timeIntervalSinceReferenceDate: when) : Date(),
            app: app,
            title: title,
            subtitle: subtitle,
            body: body)
    }

    // MARK: SQLite plumbing

    private enum Bind {
        case int(Int64)
        case real(Double)
    }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        // Without Full Disk Access macOS refuses to even list this folder.
        let folder = (path as NSString).deletingLastPathComponent
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: folder)
        } catch let error as NSError where error.code == NSFileReadNoSuchFileError {
            throw ReaderError.unexpected("No notification database at \(path).")
        } catch {
            throw ReaderError.needsAccess
        }

        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db = handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error \(rc)"
            sqlite3_close(handle)
            throw classify(message)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        return try body(db)
    }

    private func classify(_ message: String) -> ReaderError {
        let lower = message.lowercased()
        if lower.contains("authorization") || lower.contains("not permitted") || lower.contains("unable to open") {
            return .needsAccess
        }
        return .unexpected("Could not read notifications: \(message)")
    }

    private func query(_ db: OpaquePointer, _ sql: String, _ binds: [Bind] = [], row: (OpaquePointer) throws -> Void) throws {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK, let stmt = prepared else {
            throw classify(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        for (index, bind) in binds.enumerated() {
            switch bind {
            case .int(let value): sqlite3_bind_int64(stmt, Int32(index + 1), value)
            case .real(let value): sqlite3_bind_double(stmt, Int32(index + 1), value)
            }
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                try row(stmt)
            } else if rc == SQLITE_DONE {
                return
            } else {
                throw classify(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private func columns(_ db: OpaquePointer, table: String) throws -> Set<String> {
        var names = Set<String>()
        try query(db, "PRAGMA table_info(\(table))") { stmt in
            if let text = sqlite3_column_text(stmt, 1) {
                names.insert(String(cString: text))
            }
        }
        if names.isEmpty {
            throw ReaderError.unexpected("The notification database has a different layout than expected (no \(table) table).")
        }
        return names
    }

    private func endPosition(_ db: OpaquePointer) throws -> (Int64, Double) {
        var result: (Int64, Double) = (0, 0)
        try query(db, "SELECT ifnull(max(r.rec_id), 0), ifnull(max(\(timeExpr)), 0) FROM record r") { stmt in
            result = (sqlite3_column_int64(stmt, 0), sqlite3_column_double(stmt, 1))
        }
        return result
    }

    private func fetch(_ db: OpaquePointer, filter: String, binds: [Bind], newestFirst: Bool, limit: Int?) throws -> [SeenNotification] {
        var sql = """
            SELECT r.rec_id, \(timeExpr), a.identifier, r.data
            FROM record r JOIN app a ON a.app_id = r.app_id
            WHERE a.identifier LIKE '%whatsapp%' AND \(filter)
            ORDER BY r.rec_id \(newestFirst ? "DESC" : "ASC")
            """
        if let limit {
            sql += " LIMIT \(limit)"
        }
        var notes: [SeenNotification] = []
        try query(db, sql, binds) { stmt in
            let recID = sqlite3_column_int64(stmt, 0)
            let time = sqlite3_column_double(stmt, 1)
            let app = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            var data = Data()
            if let bytes = sqlite3_column_blob(stmt, 3) {
                data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 3)))
            }
            notes.append(NotificationReader.makeNotification(recID: recID, time: time, app: app, data: data))
        }
        return notes
    }
}
