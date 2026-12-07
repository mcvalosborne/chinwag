import AppKit
import SwiftUI
import Carbon.HIToolbox

struct VocabEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var word = ""
    var soundsLike = ""   // comma-separated things whisper might hear instead
}

// Single modifier keys usable as a hotkey on their own. Mask = device-dependent flag bit for that side.
let modifierKeys: [UInt16: (label: String, mask: UInt)] = [
    61: ("Right ⌥", 0x40), 58: ("Left ⌥", 0x20),
    54: ("Right ⌘", 0x10), 55: ("Left ⌘", 0x08),
    60: ("Right ⇧", 0x04), 56: ("Left ⇧", 0x02),
    62: ("Right ⌃", 0x2000), 59: ("Left ⌃", 0x01),
    63: ("fn", 0x800000),
]

/// One hotkey: either a single modifier key held on its own, or a key combo / F-key.
struct KeyBinding: Equatable {
    var mode = ""            // "" = not set, "modifier", "combo"
    var modKeyCode = 0
    var keyCode: UInt32 = 0
    var modifiers: UInt32 = 0
    var keyLabel = ""
    var isSet: Bool { mode == "modifier" || mode == "combo" }
    var display: String {
        if mode == "modifier" { return modifierKeys[UInt16(modKeyCode)]?.label ?? "?" }
        if mode == "combo" { return Settings.modString(modifiers) + keyLabel }
        return "None"
    }
    func sameKey(as o: KeyBinding) -> Bool {
        guard isSet, mode == o.mode else { return false }
        return mode == "modifier" ? modKeyCode == o.modKeyCode : (keyCode == o.keyCode && modifiers == o.modifiers)
    }
}

final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard
    var onHotkeyChange: (() -> Void)?

    /// "modifier" = a single modifier key held on its own (e.g. Right ⌥). "combo" = key + modifiers, or an F-key.
    @Published var hotkeyMode: String { didSet { d.set(hotkeyMode, forKey: "hotkeyMode"); onHotkeyChange?() } }
    @Published var modKeyCode: Int { didSet { d.set(modKeyCode, forKey: "modKeyCode"); onHotkeyChange?() } }
    @Published var keyCode: UInt32 { didSet { d.set(Int(keyCode), forKey: "keyCode"); onHotkeyChange?() } }
    @Published var modifiers: UInt32 { didSet { d.set(Int(modifiers), forKey: "modifiers"); onHotkeyChange?() } }
    @Published var keyLabel: String { didSet { d.set(keyLabel, forKey: "keyLabel") } }
    // Optional second key: always press-to-start / press-to-stop (hands-free).
    @Published var hk2Mode: String { didSet { d.set(hk2Mode, forKey: "hk2Mode"); onHotkeyChange?() } }
    @Published var hk2ModKeyCode: Int { didSet { d.set(hk2ModKeyCode, forKey: "hk2ModKeyCode"); onHotkeyChange?() } }
    @Published var hk2KeyCode: UInt32 { didSet { d.set(Int(hk2KeyCode), forKey: "hk2KeyCode"); onHotkeyChange?() } }
    @Published var hk2Modifiers: UInt32 { didSet { d.set(Int(hk2Modifiers), forKey: "hk2Modifiers"); onHotkeyChange?() } }
    @Published var hk2KeyLabel: String { didSet { d.set(hk2KeyLabel, forKey: "hk2KeyLabel") } }
    @Published var language: String { didSet { d.set(language, forKey: "language") } }
    @Published var removeFillers: Bool { didSet { d.set(removeFillers, forKey: "removeFillers") } }
    @Published var aiPolish: Bool { didSet { d.set(aiPolish, forKey: "aiPolish") } }
    @Published var showOverlay: Bool { didSet { d.set(showOverlay, forKey: "showOverlay") } }
    /// "always" = mic kept running (instant start), "warm" = 5 min after last use, "off" = start on demand.
    /// Starter list for a new install: common tech words that speech models tend to mishear.
    static let sampleVocab = [VocabEntry(word: "GitHub", soundsLike: "git hub, get hub"),
                              VocabEntry(word: "PostgreSQL", soundsLike: "post gres, postgres q l"),
                              VocabEntry(word: "Kubernetes", soundsLike: "cooper netties, kuber net ease"),
                              VocabEntry(word: "Supabase", soundsLike: "super base"),
                              VocabEntry(word: "Vercel", soundsLike: "versel, versal")]
    /// Set by --snapshot: sample data is shown and nothing is written back to saved settings.
    static var snapshotMode = false
    /// UID of the chosen microphone; "" follows the system default.
    @Published var micDevice: String { didSet { d.set(micDevice, forKey: "micDevice"); Mic.shared.deviceChanged() } }
    @Published var micMode: String { didSet { d.set(micMode, forKey: "micMode"); Mic.shared.applyMode() } }
    /// "smart" = hold to talk or quick-tap for hands-free, "toggle" = press to start / press to stop, "hold" = hold only.
    @Published var recordMode: String { didSet { d.set(recordMode, forKey: "recordMode") } }
    /// "system", "light" or "dark"
    @Published var appearance: String { didSet { if !Settings.snapshotMode { d.set(appearance, forKey: "appearance") }; applyAppearance() } }
    @Published var showInDock: Bool {
        didSet { d.set(showInDock, forKey: "showInDock"); NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
                 if showInDock { NSApp.activate(ignoringOtherApps: true) } }
    }
    /// Show the "start recording?" prompt when a call app starts using the microphone.
    @Published var offerCallRecording: Bool { didSet { d.set(offerCallRecording, forKey: "offerCallRecording") } }
    @Published var nameCallsFromCalendar: Bool { didSet { d.set(nameCallsFromCalendar, forKey: "nameCallsFromCalendar") } }
    /// Remove what the speakers play from the microphone during a call recording.
    @Published var echoCancel: Bool { didSet { d.set(echoCancel, forKey: "echoCancel") } }
    /// Small floating strip with the meters and latest line while a call is recorded.
    @Published var showCallPill: Bool { didSet { d.set(showCallPill, forKey: "showCallPill"); CallPill.shared.update() } }
    /// How long to keep call audio: 0 = only until the transcript is finished, -1 = forever.
    @Published var callAudioDays: Int { didSet { d.set(callAudioDays, forKey: "callAudioDays") } }
    /// After a call, tell the people on the other side apart (Speaker 1, 2…).
    @Published var findSpeakers: Bool { didSet { d.set(findSpeakers, forKey: "findSpeakers") } }
    /// Learn the voice of each person the user names, and suggest their name in later calls.
    @Published var recogniseVoices: Bool { didSet { d.set(recogniseVoices, forKey: "recogniseVoices") } }
    /// After a call, a second speech engine listens again and marks the words it heard differently.
    @Published var secondOpinion: Bool { didSet { d.set(secondOpinion, forKey: "secondOpinion") } }
    /// After a call, transcribe it again from the saved audio for a cleaner final copy.
    @Published var finalPass: Bool { didSet { d.set(finalPass, forKey: "finalPass") } }
    @Published var playSounds: Bool { didSet { d.set(playSounds, forKey: "playSounds") } }
    @Published var checkForUpdates: Bool { didSet { d.set(checkForUpdates, forKey: "checkForUpdates") } }
    @Published var saveHistory: Bool { didSet { d.set(saveHistory, forKey: "saveHistory") } }
    @Published var launchAtLogin: Bool { didSet { d.set(launchAtLogin, forKey: "launchAtLogin"); LoginItem.set(launchAtLogin) } }
    @Published var vocab: [VocabEntry] {
        didSet { if !Settings.snapshotMode { d.set(try? JSONEncoder().encode(vocab), forKey: "vocab") } }
    }

    private init() {
        let firstRun = d.object(forKey: "launchAtLogin") == nil
        d.register(defaults: ["hotkeyMode": "modifier", "modKeyCode": 61,
                              "keyCode": kVK_Space, "modifiers": optionKey, "keyLabel": "Space",
                              "language": "en", "removeFillers": true, "aiPolish": true,
                              "showOverlay": true, "micMode": "always", "showInDock": true, "offerCallRecording": true, "echoCancel": true, "showCallPill": true, "callAudioDays": 30, "findSpeakers": true, "recogniseVoices": true, "secondOpinion": true, "finalPass": true, "playSounds": true, "checkForUpdates": true, "saveHistory": true, "launchAtLogin": true])
        hotkeyMode = d.string(forKey: "hotkeyMode") ?? "modifier"
        modKeyCode = d.integer(forKey: "modKeyCode")
        keyCode = UInt32(d.integer(forKey: "keyCode"))
        modifiers = UInt32(d.integer(forKey: "modifiers"))
        keyLabel = d.string(forKey: "keyLabel") ?? "Space"
        hk2Mode = d.string(forKey: "hk2Mode") ?? ""
        hk2ModKeyCode = d.integer(forKey: "hk2ModKeyCode")
        hk2KeyCode = UInt32(d.integer(forKey: "hk2KeyCode"))
        hk2Modifiers = UInt32(d.integer(forKey: "hk2Modifiers"))
        hk2KeyLabel = d.string(forKey: "hk2KeyLabel") ?? ""
        language = d.string(forKey: "language") ?? "en"
        removeFillers = d.bool(forKey: "removeFillers")
        aiPolish = d.bool(forKey: "aiPolish")
        showOverlay = d.bool(forKey: "showOverlay")
        micDevice = d.string(forKey: "micDevice") ?? ""
        micMode = d.string(forKey: "micMode") ?? "always"
        recordMode = d.string(forKey: "recordMode") ?? "smart"
        appearance = d.string(forKey: "appearance") ?? "system"
        showInDock = d.bool(forKey: "showInDock")
        offerCallRecording = d.bool(forKey: "offerCallRecording")
        nameCallsFromCalendar = d.bool(forKey: "nameCallsFromCalendar")
        echoCancel = d.bool(forKey: "echoCancel")
        showCallPill = d.bool(forKey: "showCallPill")
        callAudioDays = d.integer(forKey: "callAudioDays")
        findSpeakers = d.bool(forKey: "findSpeakers")
        recogniseVoices = d.bool(forKey: "recogniseVoices")
        secondOpinion = d.bool(forKey: "secondOpinion")
        finalPass = d.bool(forKey: "finalPass")
        playSounds = d.bool(forKey: "playSounds")
        checkForUpdates = d.bool(forKey: "checkForUpdates")
        saveHistory = d.bool(forKey: "saveHistory")
        launchAtLogin = d.bool(forKey: "launchAtLogin")
        if let data = d.data(forKey: "vocab"), let v = try? JSONDecoder().decode([VocabEntry].self, from: data) {
            vocab = v
        } else {
            vocab = Settings.sampleVocab
        }
        if firstRun { LoginItem.set(launchAtLogin) }
    }

    func applyAppearance() {
        switch appearance {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }

    /// Slot 0 = main dictation key, slot 1 = optional hands-free key.
    func binding(_ slot: Int) -> KeyBinding {
        slot == 0
            ? KeyBinding(mode: hotkeyMode, modKeyCode: modKeyCode, keyCode: keyCode, modifiers: modifiers, keyLabel: keyLabel)
            : KeyBinding(mode: hk2Mode, modKeyCode: hk2ModKeyCode, keyCode: hk2KeyCode, modifiers: hk2Modifiers, keyLabel: hk2KeyLabel)
    }

    func setBinding(_ slot: Int, _ b: KeyBinding) {
        if slot == 0 {
            keyLabel = b.keyLabel; modifiers = b.modifiers; keyCode = b.keyCode; modKeyCode = b.modKeyCode; hotkeyMode = b.mode
        } else {
            hk2KeyLabel = b.keyLabel; hk2Modifiers = b.modifiers; hk2KeyCode = b.keyCode; hk2ModKeyCode = b.modKeyCode; hk2Mode = b.mode
        }
    }

    var hotkeyDisplay: String { binding(0).display }
    var handsFreeDisplay: String? { binding(1).isSet ? binding(1).display : nil }

    static func modString(_ m: UInt32) -> String {
        var s = ""
        if m & UInt32(controlKey) != 0 { s += "⌃" }
        if m & UInt32(optionKey) != 0 { s += "⌥" }
        if m & UInt32(shiftKey) != 0 { s += "⇧" }
        if m & UInt32(cmdKey) != 0 { s += "⌘" }
        return s
    }
}

// MARK: Launch at login (LaunchAgent — works with ad-hoc signed apps)
enum LoginItem {
    static let plist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/com.mcval.chinwag.plist")
    static func set(_ on: Bool) {
        if on {
            let dict: [String: Any] = ["Label": "com.mcval.chinwag",
                                       "ProgramArguments": ["/usr/bin/open", "-a", Bundle.main.bundlePath, "--args", "--background"],
                                       "RunAtLoad": true]
            try? FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            (dict as NSDictionary).write(to: plist, atomically: true)
        } else {
            try? FileManager.default.removeItem(at: plist)
        }
    }
}

// MARK: Key helpers
let fKeys: [UInt16: String] = [122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7",
                               100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
                               105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19"]
let namedKeys: [UInt16: String] = [49: "Space", 36: "Return", 48: "Tab", 51: "Delete", 123: "←", 124: "→",
                                   125: "↓", 126: "↑", 50: "`"]

func keyName(_ e: NSEvent) -> String {
    if let f = fKeys[e.keyCode] { return f }
    if let n = namedKeys[e.keyCode] { return n }
    return (e.charactersIgnoringModifiers ?? "?").uppercased()
}

func carbonMods(_ f: NSEvent.ModifierFlags) -> UInt32 {
    var m: UInt32 = 0
    if f.contains(.command) { m |= UInt32(cmdKey) }
    if f.contains(.option) { m |= UInt32(optionKey) }
    if f.contains(.control) { m |= UInt32(controlKey) }
    if f.contains(.shift) { m |= UInt32(shiftKey) }
    return m
}

// MARK: Shortcut recorder
final class HotkeyListenState: ObservableObject {
    @Published var listening = false
    var keyMonitor: Any?
    var flagMonitor: Any?
    var candidate: UInt16?
}

struct HotkeyRecorder: View {
    var slot = 0
    @ObservedObject var s = Settings.shared
    @StateObject private var st = HotkeyListenState()

    var body: some View {
        let b = s.binding(slot)
        HStack(spacing: 6) {
            Button(action: { st.listening ? stop() : start() }) {
                HStack(spacing: 8) {
                    if st.listening {
                        Circle().fill(Color.red).frame(width: 7, height: 7)
                        Text("Press a key…").foregroundStyle(.secondary)
                    } else if b.isSet {
                        Keycap(label: b.display, style: .dark)
                        Text("Change").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Label("Set a key", systemImage: "plus").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Brand.accent)
                    }
                }
                .frame(minWidth: 130, minHeight: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if slot == 1 && b.isSet && !st.listening {
                IconButton(icon: "xmark", help: "Remove this key") { s.setBinding(1, KeyBinding()) }
            }
        }
    }

    func commit(_ b: KeyBinding) {
        if b.sameKey(as: s.binding(1 - slot)) { NSSound.beep() }   // already used by the other key
        else { s.setBinding(slot, b) }
        stop()
    }

    func start() {
        st.listening = true
        st.candidate = nil
        HotKey.shared.unregister()
        st.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            st.candidate = nil
            let mods = carbonMods(e.modifierFlags)
            if e.keyCode == 53 && mods == 0 { stop(); return nil }               // Esc cancels
            if mods == 0 && fKeys[e.keyCode] == nil { NSSound.beep(); return nil } // plain letters would block typing
            commit(KeyBinding(mode: "combo", keyCode: UInt32(e.keyCode), modifiers: mods, keyLabel: keyName(e)))
            return nil
        }
        st.flagMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { e in
            guard let info = modifierKeys[e.keyCode] else { return e }
            let down = e.modifierFlags.rawValue & info.mask != 0
            if down { st.candidate = e.keyCode }
            else if st.candidate == e.keyCode {   // pressed and released on its own → single-key hotkey
                commit(KeyBinding(mode: "modifier", modKeyCode: Int(e.keyCode)))
            }
            return e
        }
    }

    func stop() {
        st.listening = false
        if let m = st.keyMonitor { NSEvent.removeMonitor(m) }
        if let m = st.flagMonitor { NSEvent.removeMonitor(m) }
        st.keyMonitor = nil; st.flagMonitor = nil
        HotKey.shared.register()
    }
}
