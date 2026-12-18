import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            StatusSection()
            GroupsSection()
            AlarmSection()
            RecentSection()
        }
        .formStyle(.grouped)
        .frame(minWidth: 600, idealWidth: 640, minHeight: 560, idealHeight: 760)
    }
}

// MARK: Status

struct StatusSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Section("Status") {
            HStack {
                Circle().fill(dotColor).frame(width: 10, height: 10)
                Text(model.statusSummary)
                Spacer()
                Toggle("Monitoring", isOn: $model.monitoring)
                    .toggleStyle(.switch)
                    .labelsHidden()
            }

            if model.status == .needsAccess {
                VStack(alignment: .leading, spacing: 8) {
                    Text("macOS keeps notifications in a protected database, so this app needs Full Disk Access. Open the settings, click +, choose OnCall Alarm in Applications (or drag it in from Finder) and switch it on. Then reopen the app.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Open Full Disk Access") { model.openFullDiskAccessSettings() }
                        Button("Show app in Finder") { model.revealApp() }
                        Button("Reopen app") { model.relaunch() }
                    }
                }
            }

            if case .problem(let message) = model.status {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                Text("WhatsApp")
                Spacer()
                Text(model.whatsAppRunning ? "Running" : "Not running")
                    .foregroundStyle(model.whatsAppRunning ? Color.secondary : Color.red)
                if !model.whatsAppRunning {
                    Button("Open") { model.openWhatsApp() }
                }
            }
            Toggle("Reopen WhatsApp if it quits", isOn: $model.reopenWhatsApp)
            Toggle("Open at login", isOn: $model.openAtLogin)
                .disabled(!model.isInstalled)
            if !model.isInstalled {
                Text("This copy is running from \(Bundle.main.bundleURL.deletingLastPathComponent().path). Only the copy in Applications opens at login, so use that one.")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.loginItemNeedsApproval {
                HStack {
                    Text("macOS is holding it back. Allow OnCall Alarm in Login Items.")
                        .font(.callout)
                        .foregroundStyle(.red)
                    Spacer()
                    Button("Open Login Items") { model.openLoginItemsSettings() }
                }
            }

            if let checked = model.lastChecked {
                LabeledContent("Last checked", value: checked.formatted(date: .omitted, time: .standard))
            }
        }
    }

    private var dotColor: Color {
        if model.ringing != nil { return .red }
        switch model.status {
        case .watching: return model.whatsAppRunning && model.hasGroups ? .green : .orange
        case .starting, .paused: return .gray
        case .needsAccess, .problem: return .red
        }
    }
}

// MARK: Groups

struct GroupsSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Section {
            ForEach($model.groups) { $group in
                GroupRow(group: $group)
            }
            Button {
                model.addGroup()
            } label: {
                Label("Add group", systemImage: "plus")
            }
        } header: {
            Text("Groups to watch")
        } footer: {
            Text("The alarm goes off when a WhatsApp notification's title or subtitle contains one of these names. Capitals don't matter and part of the name is enough, so \"Dispatch\" also catches \"Dispatch North\".")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct GroupRow: View {
    @EnvironmentObject var model: AppModel
    @Binding var group: WatchedGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Enabled", isOn: $group.enabled).labelsHidden()
                TextField("Group name", text: $group.name)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                TonePicker(tone: $group.tone)
                Button {
                    model.preview(tone: group.tone)
                } label: {
                    Image(systemName: "play.circle")
                }
                .buttonStyle(.borderless)
                .help("Play this tone")
                Button {
                    model.removeGroup(id: group.id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Remove this group")
            }
            Toggle("Also match the message text", isOn: $group.matchMessageText)
                .font(.caption)
                .padding(.leading, 28)
        }
    }
}

struct TonePicker: View {
    @Binding var tone: String
    private static let chooseTag = "__choose_file__"

    var body: some View {
        let system = Tones.system()
        Picker("Tone", selection: selection) {
            ForEach(system, id: \.self) { path in
                Text(Tones.displayName(path)).tag(path)
            }
            if !system.contains(tone) {
                Text(Tones.displayName(tone)).tag(tone)
            }
            Divider()
            Text("Choose file…").tag(Self.chooseTag)
        }
        .labelsHidden()
        .frame(width: 140)
    }

    private var selection: Binding<String> {
        Binding(
            get: { tone },
            set: { picked in
                if picked == Self.chooseTag {
                    DispatchQueue.main.async { chooseFile() }
                } else {
                    tone = picked
                }
            })
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.message = "Pick a sound file for this group's alarm"
        if panel.runModal() == .OK, let url = panel.url {
            tone = url.path
        }
    }
}

// MARK: Alarm settings

struct AlarmSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Section("Alarm") {
            Toggle("Turn up the Mac's volume while it rings", isOn: $model.raiseVolume)
            if model.raiseVolume {
                Slider(value: $model.alarmVolume, in: 20...100, step: 5) {
                    Text("Volume \(Int(model.alarmVolume))%")
                }
            }
            Toggle("Pause music and videos playing in other apps", isOn: $model.pauseMedia)
            Toggle("Say the group name out loud", isOn: $model.speakGroup)
            if let lights = model.lights {
                Toggle("Flash the \(lights.names) lights", isOn: $model.flashLights)
                if model.flashLights {
                    HStack {
                        Text(lightLabel)
                            .font(.callout)
                            .foregroundStyle(model.lightStatus == .notRestored ? Color.red : Color.secondary)
                        Spacer()
                        Button("Check again") { model.checkLights() }
                            .disabled(model.ringing != nil)
                    }
                }
            }
            HStack {
                Button("Test alarm") { model.testAlarm() }
                if model.ringing != nil {
                    Button("Stop alarm") { model.stopAlarm() }
                }
            }
        }
    }

    private var lightLabel: String {
        switch model.lightStatus {
        case .checking: return "Looking for the light switch"
        case .ready: return "Light switch found"
        case .unreachable: return "Light switch not found. That's normal away from home, and the alarm still rings."
        case .notRestored: return "Couldn't put the lights back. Check them at the wall."
        }
    }
}

// MARK: Recent notifications

struct RecentSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Section {
            if model.recent.isEmpty {
                Text("Nothing yet. WhatsApp notifications show up here as they arrive.")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.recent) { note in
                RecentRow(note: note)
            }
        } header: {
            Text("Recent WhatsApp notifications")
        } footer: {
            Text("Use this to check the exact group name WhatsApp shows. Keep message previews switched on in WhatsApp's notification settings, otherwise the group name isn't included.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct RecentRow: View {
    @EnvironmentObject var model: AppModel
    let note: SeenNotification

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(note.title.isEmpty ? "(no title)" : note.title).bold()
                    if !note.subtitle.isEmpty {
                        Text(note.subtitle).foregroundStyle(.secondary)
                    }
                }
                if !note.body.isEmpty {
                    Text(note.body)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if let matched = note.matched {
                Text("Alarm: \(matched)")
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.red.opacity(0.15)))
            }
            Text(timeLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
            Menu {
                if !note.title.isEmpty {
                    Button("Watch \"\(note.title)\"") { model.addGroup(named: note.title) }
                }
                if !note.subtitle.isEmpty {
                    Button("Watch \"\(note.subtitle)\"") { model.addGroup(named: note.subtitle) }
                }
            } label: {
                Image(systemName: "plus.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Add this group to the watch list")
        }
    }

    private var timeLabel: String {
        if Calendar.current.isDateInToday(note.date) {
            return note.date.formatted(date: .omitted, time: .shortened)
        }
        return note.date.formatted(date: .abbreviated, time: .shortened)
    }
}

// MARK: Alarm window

struct AlarmView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "bell.and.waves.left.and.right.fill")
                .font(.system(size: 52))
            Text(model.ringing?.groupName ?? "Alarm")
                .font(.system(size: 30, weight: .bold))
            if let ringing = model.ringing {
                let heading = [ringing.title, ringing.subtitle].filter { !$0.isEmpty }.joined(separator: " · ")
                if !heading.isEmpty {
                    Text(heading).font(.headline)
                }
                if !ringing.body.isEmpty {
                    Text(ringing.body)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                }
                Text(ringing.count > 1
                     ? "\(ringing.count) messages, latest at \(ringing.date.formatted(date: .omitted, time: .shortened))"
                     : "Received at \(ringing.date.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .opacity(0.85)
            }
            Spacer(minLength: 4)
            HStack(spacing: 12) {
                Button("Stop and open WhatsApp") { model.stopAlarm(openingWhatsApp: true) }
                Button("Stop alarm") { model.stopAlarm() }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .foregroundStyle(.white)
        .padding(28)
        .frame(width: 500, height: 340)
        .background {
            // phaseAnimator instead of @State: the Command Line Tools have no plugin for the
            // SwiftUI macros, so @State doesn't compile with plain swiftc.
            Color.red.phaseAnimator([false, true]) { red, bright in
                red.opacity(bright ? 1 : 0.7)
            } animation: { _ in
                .easeInOut(duration: 0.7)
            }
        }
    }
}
