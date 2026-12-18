import CommonCrypto
import CryptoKit
import Foundation

/// The wall switch to flash. Lives in lights.json, outside the app, because it holds the
/// switch's own key.
struct LightSettings: Codable, Equatable {
    var address: String
    var key: String
    /// Channel number on the switch to the name of the light.
    var channels: [String: String]
    var port: UInt16? = nil

    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/OnCall Alarm/lights.json")
    }

    static func load(from url: URL = defaultURL) -> LightSettings? {
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder().decode(LightSettings.self, from: data),
              settings.key.utf8.count == 16, !settings.channels.isEmpty else { return nil }
        return settings
    }

    var names: String {
        channels.sorted { $0.key < $1.key }.map(\.value).joined(separator: " and ")
    }
}

enum LightError: Error {
    case unreachable
    case notOurSwitch
    case badReply
    case refused
}

/// Message format of Tuya protocol 3.4, which the wall switch speaks on the local network.
enum TuyaWire {
    static let sessionStart: UInt32 = 3
    static let sessionReply: UInt32 = 4
    static let sessionFinish: UInt32 = 5
    static let control: UInt32 = 13
    static let query: UInt32 = 16

    static let versionHeader = Data("3.4".utf8) + Data(count: 12)
    static let headerSize = 16
    /// HMAC (32 bytes) and the closing marker (4 bytes).
    static let trailerSize = 36

    static func hmac(_ data: Data, key: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    static func encrypt(_ data: Data, key: Data, padded: Bool = true) -> Data? {
        crypt(CCOperation(kCCEncrypt), data, key: key, padded: padded)
    }

    static func decrypt(_ data: Data, key: Data) -> Data? {
        crypt(CCOperation(kCCDecrypt), data, key: key, padded: true)
    }

    private static func crypt(_ operation: CCOperation, _ data: Data, key: Data, padded: Bool) -> Data? {
        let options = CCOptions(kCCOptionECBMode | (padded ? kCCOptionPKCS7Padding : 0))
        let input = [UInt8](data), keyBytes = [UInt8](key)
        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        var length = 0
        let status = CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), options, keyBytes, keyBytes.count, nil,
                             input, input.count, &output, output.count, &length)
        return status == kCCSuccess ? Data(output.prefix(length)) : nil
    }

    static func number(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    static func number(in data: Data, at offset: Int) -> UInt32 {
        data.dropFirst(offset).prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// `returnCode` is only sent by the switch, never by us.
    static func pack(command: UInt32, sequence: UInt32, payload: Data, key: Data, returnCode: UInt32? = nil) -> Data? {
        guard let encrypted = encrypt(payload, key: key) else { return nil }
        let body = (returnCode.map(number) ?? Data()) + encrypted
        var message = number(0x55AA) + number(sequence) + number(command) + number(UInt32(body.count + trailerSize)) + body
        message += hmac(message, key: key)
        return message + number(0xAA55)
    }

    /// Takes a whole message and checks it was signed with our key.
    static func unpack(_ message: Data, key: Data) -> (command: UInt32, returnCode: UInt32, payload: Data)? {
        guard message.count >= headerSize + trailerSize else { return nil }
        let signed = Data(message.dropLast(trailerSize))
        guard hmac(signed, key: key) == Data(message.suffix(trailerSize).prefix(32)) else { return nil }
        var body = Data(signed.dropFirst(headerSize))
        var returnCode: UInt32 = 0
        // Encrypted data comes in blocks of 16, so 4 bytes extra is a return code.
        if body.count % kCCBlockSizeAES128 == 4 {
            returnCode = number(in: body, at: 0)
            body = Data(body.dropFirst(4))
        }
        var payload = Data()
        if !body.isEmpty {
            guard let plain = decrypt(body, key: key) else { return nil }
            payload = plain
        }
        if payload.starts(with: Data("3.4".utf8)) {
            payload = Data(payload.dropFirst(versionHeader.count))
        }
        return (number(in: message, at: 8), returnCode, payload)
    }
}

/// One connection to the wall switch. Every call blocks, so keep it off the main thread.
final class TuyaSwitch {
    private let settings: LightSettings
    private let timeout: TimeInterval
    private var descriptor: Int32 = -1
    private var sequence: UInt32 = 0
    private var sessionKey = Data()

    var isConnected: Bool { descriptor >= 0 }

    init(_ settings: LightSettings, timeout: TimeInterval = 3) {
        self.settings = settings
        self.timeout = timeout
    }

    deinit { close() }

    func close() {
        if descriptor >= 0 { Darwin.close(descriptor) }
        descriptor = -1
    }

    /// Both sides prove they know the key here, so another device that happens to have the same
    /// address on someone else's network is never mistaken for the switch at home.
    func connect() throws {
        close()
        do {
            try openSocket()
            let key = Data(settings.key.utf8)
            let ours = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
            try send(TuyaWire.sessionStart, ours, key: key)
            let reply = try receive(TuyaWire.sessionReply, key: key).payload
            guard reply.count >= 48, Data(reply.dropFirst(16).prefix(32)) == TuyaWire.hmac(ours, key: key) else {
                throw LightError.notOurSwitch
            }
            let theirs = Data(reply.prefix(16))
            try send(TuyaWire.sessionFinish, TuyaWire.hmac(theirs, key: key), key: key)
            guard let session = TuyaWire.encrypt(Data(zip(ours, theirs).map { $0 ^ $1 }), key: key, padded: false) else {
                throw LightError.badReply
            }
            sessionKey = session
        } catch {
            close()
            throw error
        }
    }

    func read() throws -> [String: Bool] {
        try send(TuyaWire.query, Data("{}".utf8), key: sessionKey)
        let reply = try receive(TuyaWire.query, key: sessionKey)
        guard let json = try? JSONSerialization.jsonObject(with: reply.payload) as? [String: Any],
              let points = (json["dps"] ?? (json["data"] as? [String: Any])?["dps"]) as? [String: Any] else {
            throw LightError.badReply
        }
        var state: [String: Bool] = [:]
        for channel in settings.channels.keys {
            guard let on = points[channel] as? Bool else { throw LightError.badReply }
            state[channel] = on
        }
        return state
    }

    func set(_ state: [String: Bool]) throws {
        let body: [String: Any] = ["protocol": 5, "t": Int(Date().timeIntervalSince1970), "data": ["dps": state]]
        let json = try JSONSerialization.data(withJSONObject: body)
        try send(TuyaWire.control, TuyaWire.versionHeader + json, key: sessionKey)
        guard try receive(TuyaWire.control, key: sessionKey).returnCode == 0 else { throw LightError.refused }
    }

    // MARK: Socket plumbing

    private func openSocket() throws {
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = (settings.port ?? 6668).bigEndian
        guard inet_pton(AF_INET, settings.address, &target.sin_addr) == 1 else { throw LightError.unreachable }

        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw LightError.unreachable }
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)

        let result = withUnsafePointer(to: &target) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            guard errno == EINPROGRESS else { throw LightError.unreachable }
            try wait(for: Int16(POLLOUT), until: Date() + timeout)
            var problem: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &problem, &size)
            guard problem == 0 else { throw LightError.unreachable }
        }
    }

    private func wait(for events: Int16, until deadline: Date) throws {
        var item = pollfd(fd: descriptor, events: events, revents: 0)
        let left = max(0, deadline.timeIntervalSinceNow)
        guard poll(&item, 1, Int32(left * 1000)) > 0 else { throw LightError.unreachable }
    }

    private func send(_ command: UInt32, _ payload: Data, key: Data) throws {
        sequence += 1
        guard let message = TuyaWire.pack(command: command, sequence: sequence, payload: payload, key: key) else {
            throw LightError.badReply
        }
        let deadline = Date() + timeout
        var rest = [UInt8](message)
        while !rest.isEmpty {
            try wait(for: Int16(POLLOUT), until: deadline)
            let sent = Darwin.send(descriptor, rest, rest.count, 0)
            guard sent > 0 else { throw LightError.unreachable }
            rest.removeFirst(sent)
        }
    }

    /// The switch also sends updates nobody asked for, so skip anything but the reply we want.
    private func receive(_ command: UInt32, key: Data) throws -> (returnCode: UInt32, payload: Data) {
        let deadline = Date() + timeout
        while true {
            let header = try receive(bytes: TuyaWire.headerSize, until: deadline)
            let length = Int(TuyaWire.number(in: header, at: 12))
            guard TuyaWire.number(in: header, at: 0) == 0x55AA, (TuyaWire.trailerSize...4096).contains(length) else {
                throw LightError.badReply
            }
            let message = header + (try receive(bytes: length, until: deadline))
            guard TuyaWire.number(in: header, at: 8) == command else { continue }
            guard let reply = TuyaWire.unpack(message, key: key) else { throw LightError.notOurSwitch }
            return (reply.returnCode, reply.payload)
        }
    }

    private func receive(bytes count: Int, until deadline: Date) throws -> Data {
        var data = Data()
        while data.count < count {
            try wait(for: Int16(POLLIN), until: deadline)
            var buffer = [UInt8](repeating: 0, count: count - data.count)
            let got = recv(descriptor, &buffer, buffer.count, 0)
            guard got > 0 else { throw LightError.unreachable }
            data.append(contentsOf: buffer.prefix(got))
        }
        return data
    }
}

/// Switches the lights on and off while the alarm rings and puts them back afterwards. It all
/// happens on its own queue, so a switch that doesn't answer can never hold up the alarm.
final class LightFlasher {
    enum Status: Equatable {
        case checking
        case ready
        case unreachable
        case notRestored
    }

    /// Called on the main thread.
    var onStatus: ((Status) -> Void)?

    private let interval: TimeInterval
    private let flashFor: TimeInterval
    private let queue = DispatchQueue(label: "com.drikus.oncallalarm.lights")
    private let condition = NSCondition()
    private var current = 0

    /// After `flashFor` the lights stay on until the alarm stops, to spare the switch.
    init(interval: TimeInterval = 1, flashFor: TimeInterval = 300) {
        self.interval = interval
        self.flashFor = flashFor
    }

    /// Only reads the state. The lights don't change.
    func check(_ settings: LightSettings) {
        report(.checking)
        queue.async {
            let light = TuyaSwitch(settings)
            do {
                try light.connect()
                _ = try light.read()
                self.report(.ready)
            } catch {
                self.report(.unreachable)
            }
        }
    }

    func start(_ settings: LightSettings) {
        condition.lock()
        current += 1
        let run = current
        condition.unlock()
        queue.async { self.flash(settings, run: run) }
    }

    func stop() {
        condition.lock()
        current += 1
        condition.broadcast()
        condition.unlock()
    }

    /// For quitting: gives the lights a moment to go back to how they were.
    func waitUntilIdle(timeout: TimeInterval) {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    private func isActive(_ run: Int) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return current == run
    }

    private func pause(_ seconds: TimeInterval, run: Int) {
        let end = Date() + seconds
        condition.lock()
        while current == run, condition.wait(until: end) {}
        condition.unlock()
    }

    private func report(_ status: Status) {
        DispatchQueue.main.async { self.onStatus?(status) }
    }

    private func flash(_ settings: LightSettings, run: Int) {
        let light = TuyaSwitch(settings)
        let began = Date()
        var original: [String: Bool]?
        var on = true
        var staysOn = false
        var failures = 0

        while isActive(run) {
            do {
                if !light.isConnected { try light.connect() }
                if original == nil {
                    let state = try light.read()
                    original = state
                    on = state.values.contains(false)
                    report(.ready)
                }
                if Date().timeIntervalSince(began) < flashFor {
                    try light.set(settings.channels.mapValues { _ in on })
                    on.toggle()
                } else if !staysOn {
                    try light.set(settings.channels.mapValues { _ in true })
                    staysOn = true
                }
                failures = 0
                pause(interval, run: run)
            } catch {
                light.close()
                failures += 1
                // Never reached the switch: not at home, so leave it at the sound.
                if original == nil, failures == 3 {
                    report(.unreachable)
                    return
                }
                pause(2, run: run)
            }
        }
        if let original { restore(original, light) }
    }

    /// Checks that the lights really went back, because a lost message would leave them wrong.
    private func restore(_ original: [String: Bool], _ light: TuyaSwitch) {
        for _ in 0..<5 {
            do {
                if !light.isConnected { try light.connect() }
                try light.set(original)
                Thread.sleep(forTimeInterval: 0.3)
                if try light.read() == original {
                    report(.ready)
                    return
                }
            } catch {
                light.close()
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        report(.notRestored)
    }
}
