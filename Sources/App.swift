import AppKit
import AVFoundation
import Combine
import ServiceManagement
import SwiftUI

enum MonitorStatus: Equatable {
    case starting
    case watching
    case paused
    case needsAccess
    case problem(String)
}

struct Ringing: Equatable {
    var groupName: String
    var title: String
    var subtitle: String
    var body: String
    var date: Date
    var count: Int
}

final class AppModel: ObservableObject {
    static let shared = AppModel()
    static let whatsAppBundleID = "net.whatsapp.WhatsApp"

    private enum Key {
        static let groups = "groups"
        static let monitoring = "monitoring"
        static let raiseVolume = "raiseVolume"
        static let alarmVolume = "alarmVolume"
        static let pauseMedia = "pauseMedia"
        static let speakGroup = "speakGroup"
        static let reopenWhatsApp = "reopenWhatsApp"
        static let openAtLogin = "openAtLogin"
        static let flashLights = "flashLights"
    }

    private let defaults = UserDefaults.standard

    @Published var groups: [WatchedGroup] { didSet { saveGroups() } }
    @Published var monitoring: Bool { didSet { defaults.set(monitoring, forKey: Key.monitoring); monitoringChanged() } }
    @Published var raiseVolume: Bool { didSet { defaults.set(raiseVolume, forKey: Key.raiseVolume) } }
    @Published var alarmVolume: Double { didSet { defaults.set(alarmVolume, forKey: Key.alarmVolume) } }
    @Published var pauseMedia: Bool { didSet { defaults.set(pauseMedia, forKey: Key.pauseMedia) } }
    @Published var speakGroup: Bool { didSet { defaults.set(speakGroup, forKey: Key.speakGroup) } }
    @Published var reopenWhatsApp: Bool { didSet { defaults.set(reopenWhatsApp, forKey: Key.reopenWhatsApp) } }
    @Published var openAtLogin: Bool { didSet { defaults.set(openAtLogin, forKey: Key.openAtLogin); updateLoginItem() } }
    @Published private(set) var loginItemNeedsApproval = false
    @Published var flashLights: Bool { didSet { defaults.set(flashLights, forKey: Key.flashLights) } }
    @Published private(set) var lightStatus: LightFlasher.Status = .checking

    @Published private(set) var status: MonitorStatus = .starting
    @Published private(set) var whatsAppRunning = false
    @Published private(set) var recent: [SeenNotification] = []
    @Published private(set) var lastChecked: Date?
    @Published private(set) var ringing: Ringing?

    /// Nil when there is no lights.json, and then the app doesn't mention lights at all.
    let lights = LightSettings.load()
    private let flasher = LightFlasher()
    private let alarm = AlarmPlayer()
    private var reader = NotificationReader()
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var whatsAppMissingSince: Date?
    private var lastWhatsAppRelaunch = Date.distantPast
    private var previewPlayer: AVAudioPlayer?

    private init() {
        if let data = defaults.data(forKey: Key.groups),
           let saved = try? JSONDecoder().decode([WatchedGroup].self, from: data) {
            groups = saved
        } else {
            groups = []
        }
        monitoring = defaults.object(forKey: Key.monitoring) as? Bool ?? true
        raiseVolume = defaults.object(forKey: Key.raiseVolume) as? Bool ?? true
        alarmVolume = defaults.object(forKey: Key.alarmVolume) as? Double ?? 80
        pauseMedia = defaults.object(forKey: Key.pauseMedia) as? Bool ?? true
        speakGroup = defaults.object(forKey: Key.speakGroup) as? Bool ?? true
        reopenWhatsApp = defaults.object(forKey: Key.reopenWhatsApp) as? Bool ?? true
        openAtLogin = defaults.object(forKey: Key.openAtLogin) as? Bool ?? true
        flashLights = defaults.object(forKey: Key.flashLights) as? Bool ?? true
        flasher.onStatus = { [weak self] in self?.lightStatus = $0 }
    }

    func start() {
        updateLoginItem()
        // Also makes macOS ask for local network access now instead of during the first alarm.
        checkLights()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        monitoringChanged()
    }

    var statusSummary: String {
        if let ringing { return "Alarm: \(ringing.groupName)" }
        switch status {
        case .starting: return "Starting"
        case .paused: return "Paused"
        case .needsAccess: return "Needs Full Disk Access"
        case .problem: return "Can't read notifications"
        case .watching:
            if !whatsAppRunning { return "WhatsApp is not running" }
            return hasGroups ? "Watching " + activeGroupNames.joined(separator: ", ") : "No groups to watch"
        }
    }

    private var activeGroupNames: [String] {
        groups
            .filter { $0.enabled && !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
            .map(\.name)
    }

    /// Without a group nothing can ring, so the app shows a warning instead of the normal bell.
    var hasGroups: Bool { !activeGroupNames.isEmpty }

    // MARK: Watching

    private func monitoringChanged() {
        if monitoring {
            if activity == nil {
                // Keeps the Mac from idling to sleep and stops App Nap from slowing the checks.
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled],
                    reason: "Watching WhatsApp for group messages")
            }
            // Start from the current end so nothing from while it was paused sets off the alarm.
            reader = NotificationReader()
            status = .starting
            tick()
        } else {
            if let activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
            status = .paused
        }
    }

    private func tick() {
        checkWhatsApp()
        guard monitoring else { return }
        do {
            if !reader.isPrimed {
                recent = try reader.prime().map { note in
                    var note = note
                    note.matched = Matcher.group(for: note, in: groups)?.name
                    return note
                }
            } else {
                for var note in try reader.poll() {
                    if let group = Matcher.group(for: note, in: groups) {
                        note.matched = group.name
                        trigger(group: group, note: note)
                    }
                    recent.insert(note, at: 0)
                }
                if recent.count > 40 {
                    recent.removeLast(recent.count - 40)
                }
            }
            if status != .watching { status = .watching }
            lastChecked = Date()
        } catch let error as ReaderError {
            switch error {
            case .needsAccess: if status != .needsAccess { status = .needsAccess }
            case .unexpected(let message): status = .problem(message)
            }
        } catch {
            status = .problem(error.localizedDescription)
        }
    }

    private func checkWhatsApp() {
        let running = NSWorkspace.shared.runningApplications.contains {
            ($0.bundleIdentifier ?? "").lowercased().contains("whatsapp")
        }
        if running != whatsAppRunning { whatsAppRunning = running }

        guard monitoring, reopenWhatsApp, !running else {
            whatsAppMissingSince = nil
            return
        }
        let missingSince = whatsAppMissingSince ?? Date()
        whatsAppMissingSince = missingSince
        // Give a manual restart a moment, then bring WhatsApp back so messages keep coming in.
        if Date().timeIntervalSince(missingSince) > 20, Date().timeIntervalSince(lastWhatsAppRelaunch) > 60 {
            lastWhatsAppRelaunch = Date()
            openWhatsApp(inBackground: true)
        }
    }

    // MARK: Alarm

    private func trigger(group: WatchedGroup, note: SeenNotification) {
        if var current = ringing {
            current.title = note.title
            current.subtitle = note.subtitle
            current.body = note.body
            current.date = note.date
            current.count += 1
            ringing = current
            return
        }
        ringing = Ringing(groupName: group.name, title: note.title, subtitle: note.subtitle, body: note.body, date: note.date, count: 1)
        stopPreview()
        alarm.start(
            tone: group.tone,
            volume: raiseVolume ? Int(alarmVolume) : nil,
            pauseOtherMedia: pauseMedia,
            speech: speakGroup ? "New message in \(group.name)" : nil)
        if flashLights, let lights { flasher.start(lights) }
        AlarmWindow.shared.show()
    }

    func testAlarm() {
        let group = groups.first { $0.enabled && !$0.name.isEmpty } ?? WatchedGroup(name: "Test")
        trigger(group: group, note: SeenNotification(
            recID: -1, id: UUID().uuidString, date: Date(), app: "test",
            title: group.name, subtitle: "Test", body: "This is a test alarm."))
    }

    func stopAlarm(openingWhatsApp: Bool = false) {
        alarm.stop()
        flasher.stop()
        ringing = nil
        AlarmWindow.shared.hide()
        if openingWhatsApp { openWhatsApp() }
    }

    func checkLights() {
        if let lights { flasher.check(lights) }
    }

    func waitForLights() {
        flasher.waitUntilIdle(timeout: 5)
    }

    // MARK: Groups and tones

    func addGroup(named name: String = "") {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, groups.contains(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return
        }
        groups.append(WatchedGroup(name: trimmed))
    }

    func removeGroup(id: UUID) {
        // Deferred so the row's text field binding isn't torn down mid update.
        DispatchQueue.main.async {
            self.groups.removeAll { $0.id == id }
        }
    }

    func preview(tone: String) {
        if previewPlayer?.isPlaying == true {
            stopPreview()
            return
        }
        previewPlayer = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: tone))
        previewPlayer?.play()
    }

    private func stopPreview() {
        previewPlayer?.stop()
        previewPlayer = nil
    }

    private func saveGroups() {
        if let data = try? JSONEncoder().encode(groups) {
            defaults.set(data, forKey: Key.groups)
        }
    }

    // MARK: Login item

    /// Only the copy in /Applications opens at login, so a build run from the project folder
    /// never takes its place.
    var isInstalled: Bool {
        Bundle.main.bundleURL.deletingLastPathComponent().path == "/Applications"
    }

    /// Opening at login means it comes back after a restart, as soon as you log in.
    private func updateLoginItem() {
        guard isInstalled else { return }
        let service = SMAppService.mainApp
        do {
            if openAtLogin, service.status != .enabled {
                try service.register()
            } else if !openAtLogin, service.status != .notRegistered {
                try service.unregister()
            }
        } catch {
            // If macOS wants approval first, the settings window says so below.
        }
        loginItemNeedsApproval = openAtLogin && service.status == .requiresApproval
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    // MARK: System helpers

    func openWhatsApp(inBackground: Bool = false) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.whatsAppBundleID) else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = !inBackground
        NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    func revealApp() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }
}

// MARK: - Sound

final class AlarmPlayer {
    private var player: AVAudioPlayer?
    private var beepTimer: Timer?
    private var speechTimer: Timer?
    private let synthesizer = AVSpeechSynthesizer()
    private var savedVolume: SystemVolume.State?

    func start(tone: String, volume: Int?, pauseOtherMedia: Bool, speech: String?) {
        stop()
        if pauseOtherMedia {
            OtherMedia.pause()
        }
        if let volume {
            let current = SystemVolume.current()
            savedVolume = current
            SystemVolume.raise(to: max(volume, current.volume ?? 0))
        }

        let path = FileManager.default.fileExists(atPath: tone) ? tone : Tones.defaultTone
        player = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
        player?.numberOfLoops = -1
        player?.volume = 1
        if player?.play() != true {
            player = nil
            beepTimer = repeating(every: 0.6) { NSSound.beep() }
        }

        if let speech {
            say(speech)
            speechTimer = repeating(every: 12) { [weak self] in self?.say(speech) }
        }
    }

    func stop() {
        beepTimer?.invalidate()
        beepTimer = nil
        speechTimer?.invalidate()
        speechTimer = nil
        synthesizer.stopSpeaking(at: .immediate)
        player?.stop()
        player = nil
        if let savedVolume {
            SystemVolume.restore(savedVolume)
            self.savedVolume = nil
        }
    }

    private func say(_ text: String) {
        guard !synthesizer.isSpeaking else { return }
        synthesizer.speak(AVSpeechUtterance(string: text))
    }

    private func repeating(every seconds: TimeInterval, _ action: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: seconds, repeats: true) { _ in action() }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }
}

enum SystemVolume {
    struct State {
        let volume: Int?
        let muted: Bool?
    }

    static func current() -> State {
        let volume = run("(output volume of (get volume settings)) as text").flatMap { Int($0) }
        let muted = run("(output muted of (get volume settings)) as text").flatMap { text -> Bool? in
            text == "true" ? true : (text == "false" ? false : nil)
        }
        return State(volume: volume, muted: muted)
    }

    static func raise(to volume: Int) {
        run("set volume output volume \(min(100, max(0, volume)))")
        run("set volume without output muted")
    }

    static func restore(_ state: State) {
        if let volume = state.volume {
            run("set volume output volume \(volume)")
        }
        if let muted = state.muted {
            run(muted ? "set volume with output muted" : "set volume without output muted")
        }
    }

    @discardableResult
    private static func run(_ source: String) -> String? {
        var error: NSDictionary?
        return NSAppleScript(source: source)?.executeAndReturnError(&error).stringValue
    }
}

/// Pauses music or video playing in another app (Music, Spotify, a browser tab) by sending the
/// Now Playing app a pause, like the media keys do. A pause never starts anything when nothing is
/// playing, which the play/pause key would. MediaRemote is private, so if it goes away this does
/// nothing and the alarm still rings. macOS no longer lets other apps see what was playing, so
/// there is no way to know what to resume afterwards.
enum OtherMedia {
    private typealias SendCommand = @convention(c) (UInt32, CFDictionary?) -> Bool
    private static let pauseCommand: UInt32 = 1

    private static let send: SendCommand? = {
        guard let framework = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY),
              let symbol = dlsym(framework, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(symbol, to: SendCommand.self)
    }()

    static func pause() {
        _ = send?(pauseCommand, nil)
    }
}

// MARK: - Windows

final class SettingsWindow {
    static let shared = SettingsWindow()
    private var window: NSWindow?

    func show() {
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 760),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false)
            window.title = "OnCall Alarm"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView().environmentObject(AppModel.shared))
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

final class AlarmWindow {
    static let shared = AlarmWindow()
    private var window: NSWindow?

    func show() {
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 500, height: 340),
                styleMask: [.titled, .fullSizeContentView],
                backing: .buffered,
                defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.level = .statusBar
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.contentView = NSHostingView(rootView: AlarmView().environmentObject(AppModel.shared))
            self.window = window
        }
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    func hide() {
        window?.orderOut(nil)
    }
}

// MARK: - App delegate and menu bar

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let model = AppModel.shared
    private var statusItem: NSStatusItem!
    private var iconName = ""
    private var observer: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        observer = model.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }

        model.start()
        updateIcon()

        let firstLaunch = !UserDefaults.standard.bool(forKey: "launchedBefore")
        UserDefaults.standard.set(true, forKey: "launchedBefore")
        if firstLaunch || model.status == .needsAccess {
            SettingsWindow.shared.show()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindow.shared.show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.stopAlarm()
        model.waitForLights()
    }

    private func updateIcon() {
        let name: String
        if model.ringing != nil {
            name = "bell.and.waves.left.and.right.fill"
        } else {
            switch model.status {
            case .watching: name = model.whatsAppRunning && model.hasGroups ? "bell.fill" : "exclamationmark.triangle.fill"
            case .starting: name = "bell"
            case .paused: name = "bell.slash"
            case .needsAccess, .problem: name = "exclamationmark.triangle.fill"
            }
        }
        guard name != iconName else { return }
        iconName = name
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "OnCall Alarm")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(NSMenuItem(title: model.statusSummary, action: nil, keyEquivalent: ""))
        if model.ringing != nil {
            menu.addItem(item("Stop alarm", #selector(stopAlarm)))
        }
        menu.addItem(.separator())
        let monitoring = item("Monitoring", #selector(toggleMonitoring))
        monitoring.state = model.monitoring ? .on : .off
        menu.addItem(monitoring)
        menu.addItem(item("Test alarm", #selector(testAlarm)))
        menu.addItem(item("Settings…", #selector(openSettings), key: ","))
        menu.addItem(.separator())
        menu.addItem(item("Quit OnCall Alarm", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func stopAlarm() { model.stopAlarm() }
    @objc private func toggleMonitoring() { model.monitoring.toggle() }
    @objc private func testAlarm() { model.testAlarm() }
    @objc private func openSettings() { SettingsWindow.shared.show() }

    @objc private func quit() {
        if model.monitoring {
            let alert = NSAlert()
            alert.messageText = "Quit OnCall Alarm?"
            alert.informativeText = "You won't get alarms for WhatsApp group messages until you open it again."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        NSApp.terminate(nil)
    }

    /// Menu bar apps have no visible menu, but text fields still need the Edit shortcuts.
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(item("Quit OnCall Alarm", #selector(quit), key: "q"))
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        editItem.submenu = edit
        main.addItem(editItem)

        return main
    }
}
