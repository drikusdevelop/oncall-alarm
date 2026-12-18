import Foundation
import SQLite3

// Exercises NotificationReader and Matcher against a fake copy of the
// Notification Center database, written to while the reader polls it,
// and the light flashing against a fake wall switch.

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "ok    \(what)" : "FAIL  \(what)")
    if !ok { failures += 1 }
}

let folder = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSTemporaryDirectory()
try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
let path = folder + "/db"
for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
var db: OpaquePointer?
sqlite3_open(path, &db)

func exec(_ sql: String) {
    var error: UnsafeMutablePointer<CChar>?
    if sqlite3_exec(db, sql, nil, nil, &error) != SQLITE_OK {
        print("SQL error: \(String(cString: error!)) in \(sql)")
        exit(2)
    }
}

exec("PRAGMA journal_mode=WAL")
exec("CREATE TABLE app (app_id INTEGER PRIMARY KEY, identifier VARCHAR, badge INTEGER NULL)")
exec("""
    CREATE TABLE record (rec_id INTEGER PRIMARY KEY, app_id INTEGER, uuid BLOB, data BLOB,
    request_date REAL, request_last_date REAL, delivered_date REAL, presented Bool, style INTEGER,
    snooze_fire_date REAL)
    """)
exec("INSERT INTO app VALUES (1, 'net.whatsapp.WhatsApp', 0), (2, 'com.apple.mail', 0)")

var clock = Date().timeIntervalSinceReferenceDate

func plist(_ title: String, _ subtitle: String, _ body: String) -> Data {
    let dict: [String: Any] = [
        "app": "net.whatsapp.WhatsApp",
        "date": clock,
        "req": ["titl": title, "subt": subtitle, "body": body, "iden": UUID().uuidString],
    ]
    return try! PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
}

@discardableResult
func insert(app: Int32, _ title: String, _ subtitle: String, _ body: String) -> Int64 {
    clock += 1
    var stmt: OpaquePointer?
    sqlite3_prepare_v2(db, "INSERT INTO record (app_id, data, delivered_date) VALUES (?, ?, ?)", -1, &stmt, nil)
    sqlite3_bind_int(stmt, 1, app)
    let data = plist(title, subtitle, body)
    _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32(data.count), SQLITE_TRANSIENT) }
    sqlite3_bind_double(stmt, 3, clock)
    sqlite3_step(stmt)
    sqlite3_finalize(stmt)
    return sqlite3_last_insert_rowid(db)
}

let groups = [WatchedGroup(name: "Dispatch"), WatchedGroup(name: "Night shift", enabled: false)]
func matched(_ notes: [SeenNotification]) -> [String] {
    notes.compactMap { Matcher.group(for: $0, in: groups)?.name }
}

// Notifications that were already there before the app started.
let oldDispatch = insert(app: 1, "Dispatch North", "Alex", "Old message from this morning")
insert(app: 1, "Family", "", "Dinner Sunday?")
insert(app: 2, "Inbox", "", "Mail should be ignored")

let reader = NotificationReader(path: path)
let history = try reader.prime()
check(history.count == 2, "history only has the 2 WhatsApp notifications (got \(history.count))")
check(history.first?.title == "Family", "history is newest first")
check(history.last?.subtitle == "Alex" && history.last?.body == "Old message from this morning", "title, subtitle and body decode from the plist")
check(try reader.poll().isEmpty, "old notifications don't sound the alarm")

// New messages arrive.
insert(app: 1, "Dispatch North", "Sam", "Callout at gate 4")
insert(app: 1, "Family", "", "Also, bring the salad")
insert(app: 2, "Dispatch North", "", "Same title but from Mail")
let fresh = try reader.poll()
check(fresh.count == 2, "picks up 2 new WhatsApp notifications (got \(fresh.count))")
check(matched(fresh) == ["Dispatch"], "only the Dispatch one matches (got \(matched(fresh)))")
check(try reader.poll().isEmpty, "nothing repeats on the next poll")

// WhatsApp replaces an existing notification in place.
clock += 5
var stmt: OpaquePointer?
sqlite3_prepare_v2(db, "UPDATE record SET delivered_date = ?, data = ? WHERE rec_id = ?", -1, &stmt, nil)
sqlite3_bind_double(stmt, 1, clock)
let replaced = plist("Dispatch North", "Alex", "Edited: callout at gate 7")
_ = replaced.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32(replaced.count), SQLITE_TRANSIENT) }
sqlite3_bind_int64(stmt, 3, oldDispatch)
sqlite3_step(stmt)
sqlite3_finalize(stmt)
let updated = try reader.poll()
check(updated.count == 1 && updated.first?.body == "Edited: callout at gate 7", "a notification replaced in place is picked up")

// User clears notifications, so macOS can hand out the same row ids again.
exec("DELETE FROM record WHERE rec_id > 2")
insert(app: 1, "Dispatch North", "Robin", "After clearing")
let afterClear = try reader.poll()
check(afterClear.count == 1 && matched(afterClear) == ["Dispatch"], "still works after notifications are cleared and row ids are reused")

// Matching rules.
func note(_ title: String, _ subtitle: String = "", _ body: String = "") -> SeenNotification {
    SeenNotification(recID: 0, id: "x", date: Date(), app: "", title: title, subtitle: subtitle, body: body)
}
check(Matcher.group(for: note("dispatch north"), in: groups) != nil, "matching ignores capitals")
check(Matcher.group(for: note("Alex", "Dispatch North"), in: groups) != nil, "group name in the subtitle matches")
check(Matcher.group(for: note("Family", "", "are you at Dispatch today?"), in: groups) == nil, "message text is ignored by default")
check(Matcher.group(for: note("Family", "", "are you at Dispatch today?"), in: [WatchedGroup(name: "Dispatch", matchMessageText: true)]) != nil, "message text matches when switched on")
check(Matcher.group(for: note("Night shift"), in: groups) == nil, "disabled groups don't match")
check(Matcher.group(for: note("Anything"), in: [WatchedGroup(name: "  ")]) == nil, "blank group names never match")

// Layout changes and missing permissions give clear errors.
let broken = folder + "/broken.db"
try? FileManager.default.removeItem(atPath: broken)
var other: OpaquePointer?
sqlite3_open(broken, &other)
sqlite3_exec(other, "CREATE TABLE something_else (x)", nil, nil, nil)
sqlite3_close(other)
do {
    _ = try NotificationReader(path: broken).prime()
    check(false, "an unexpected layout is reported")
} catch ReaderError.unexpected(let message) {
    check(true, "an unexpected layout is reported: \(message)")
}

let realPath = NSHomeDirectory() + "/Library/Group Containers/group.com.apple.usernoted/db2/db"
do {
    _ = try NotificationReader(path: realPath).prime()
    print("info  this process can read the real notification database")
} catch ReaderError.needsAccess {
    print("info  real database needs Full Disk Access for this process (expected without it)")
} catch {
    print("info  real database: \(error)")
}

// Lights, against a fake wall switch on this Mac.
final class FakeSwitch {
    let key: Data
    private(set) var port: UInt16 = 0
    private let listener: Int32
    private let lock = NSLock()
    private var lights: [String: Bool]
    private var changes: [[String: Bool]] = []
    private var dropNext = false

    var state: [String: Bool] { lock.withLock { lights } }
    var history: [[String: Bool]] { lock.withLock { changes } }
    func dropNextChange() { lock.withLock { dropNext = true } }

    init(key: String, lights: [String: Bool]) {
        self.key = Data(key.utf8)
        self.lights = lights
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(listener, $0, size)
                _ = getsockname(listener, $0, &size)
            }
        }
        port = UInt16(bigEndian: address.sin_port)
        listen(listener, 5)
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                var yes: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { [self] in serve(client) }
            }
        }
    }

    private func take(_ client: Int32, _ count: Int) -> Data? {
        var buffer = [UInt8](repeating: 0, count: count)
        return recv(client, &buffer, count, MSG_WAITALL) == count ? Data(buffer) : nil
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var session = key
        let nonce = Data((0..<16).map { UInt8($0 + 40) })
        var theirs = Data()
        func reply(_ command: UInt32, _ payload: Data) {
            let bytes = [UInt8](TuyaWire.pack(command: command, sequence: 1, payload: payload, key: session, returnCode: 0)!)
            _ = send(client, bytes, bytes.count, 0)
        }
        while let header = take(client, 16), let rest = take(client, Int(TuyaWire.number(in: header, at: 12))) {
            guard let message = TuyaWire.unpack(header + rest, key: session) else { return }
            switch message.command {
            case TuyaWire.sessionStart:
                theirs = message.payload
                reply(TuyaWire.sessionReply, nonce + TuyaWire.hmac(theirs, key: key))
            case TuyaWire.sessionFinish:
                guard message.payload == TuyaWire.hmac(nonce, key: key) else { return }
                session = TuyaWire.encrypt(Data(zip(theirs, nonce).map { $0 ^ $1 }), key: key, padded: false)!
            case TuyaWire.query:
                reply(TuyaWire.query, try! JSONSerialization.data(withJSONObject: ["dps": state]))
            case TuyaWire.control:
                let json = try! JSONSerialization.jsonObject(with: message.payload) as! [String: Any]
                let wanted = (json["data"] as! [String: Any])["dps"] as! [String: Bool]
                let drop = lock.withLock { () -> Bool in
                    if dropNext { dropNext = false; return true }
                    lights.merge(wanted) { $1 }
                    changes.append(wanted)
                    return false
                }
                if drop { return }
                // The real switch announces the change before it answers.
                reply(8, Data("{}".utf8))
                reply(TuyaWire.control, Data())
            default:
                return
            }
        }
    }
}

let before = ["1": true, "2": false]
let fake = FakeSwitch(key: "0123456789abcdef", lights: before)
func lightSettings(key: String = "0123456789abcdef", port: UInt16? = nil) -> LightSettings {
    LightSettings(address: "127.0.0.1", key: key, channels: ["1": "hall", "2": "porch"], port: port ?? fake.port)
}
check(lightSettings().names == "hall and porch", "the lights are named in order")

let flasher = LightFlasher(interval: 0.1, flashFor: 60)
flasher.start(lightSettings())
Thread.sleep(forTimeInterval: 0.75)
fake.dropNextChange()
Thread.sleep(forTimeInterval: 2.6)
flasher.stop()
flasher.waitUntilIdle(timeout: 5)
let flashes = fake.history.dropLast()
check(flashes.count > 5 && flashes.allSatisfy { $0["1"] == $0["2"] }, "both lights flash together (got \(flashes.count) changes)")
check(zip(flashes, flashes.dropFirst()).filter { $0 != $1 }.count >= flashes.count - 2, "they go on and off in turn, also after a dropped connection")
check(fake.state == before, "the lights go back to how they were")
let settled = fake.history.count
Thread.sleep(forTimeInterval: 0.4)
check(fake.history.count == settled, "nothing changes after the alarm stops")

let short = LightFlasher(interval: 0.05, flashFor: 0.3)
short.start(lightSettings())
Thread.sleep(forTimeInterval: 1)
check(fake.state == ["1": true, "2": true], "the lights stay on when the flashing time is over")
short.stop()
short.waitUntilIdle(timeout: 5)
check(fake.state == before, "and still go back afterwards")

let untouched = fake.history.count
do {
    try TuyaSwitch(lightSettings(key: "fedcba9876543210"), timeout: 1).connect()
    check(false, "a switch with another key is refused")
} catch {
    check(fake.history.count == untouched, "a switch with another key is refused and left alone")
}
let asked = Date()
flasher.start(lightSettings(port: 1))
check(Date().timeIntervalSince(asked) < 0.1, "a switch that isn't there doesn't hold up the alarm")
flasher.stop()
flasher.waitUntilIdle(timeout: 5)

sqlite3_close(db)
print(failures == 0 ? "\nAll checks passed" : "\n\(failures) check(s) failed")
exit(failures == 0 ? 0 : 1)
