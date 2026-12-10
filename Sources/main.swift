import EventKit
// Chinwag — local push-to-talk dictation for macOS.
// Hold the hotkey to talk (release to paste), or tap it to start and tap again to stop.
// Audio is transcribed by a local whisper.cpp server (model kept warm in memory), cleaned up,
// then pasted into whatever text field has focus.

import AppKit
import SwiftUI
import AVFoundation
import Carbon.HIToolbox
import ApplicationServices

let port = 8178
let modelDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Chinwag/models").path
let modelPath = ProcessInfo.processInfo.environment["CHINWAG_MODEL"]
    ?? "\(modelDir)/ggml-large-v3-turbo-q5_0.bin"
// The disk-image build carries its own engine in Contents/Helpers; a source build uses Homebrew's.
let serverBin = [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/whisper-server").path,
                 "/opt/homebrew/bin/whisper-server", "/usr/local/bin/whisper-server"]
    .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "whisper-server"

// MARK: Global hotkey
// Combo mode: Carbon RegisterEventHotKey (press + release events, no extra permission).
// Modifier mode: a single modifier key (e.g. Right ⌥) watched via NSEvent flagsChanged monitors
// (needs Accessibility, which paste needs anyway). Pressing any other key while it's held cancels,
// so normal shortcuts like Right⌘+C still work.
final class HotKey {
    static let shared = HotKey()
    /// Slot 0 = main dictation key, slot 1 = hands-free key.
    var onDown: ((Int) -> Void)?
    var onUp: ((Int) -> Void)?
    var onCancel: ((Int) -> Void)?
    private var refs: [EventHotKeyRef] = []
    private var monitors: [Any] = []
    private var modDown = [false, false]

    private init() {
        var spec = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                    EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let slot = Int(id.id) - 1
            if GetEventKind(event) == UInt32(kEventHotKeyPressed) { HotKey.shared.onDown?(slot) } else { HotKey.shared.onUp?(slot) }
            return noErr
        }, 2, &spec, nil, nil)
    }

    /// Returns false if the main key couldn't be registered (combo already taken by another app).
    @discardableResult func register() -> Bool {
        unregister()
        var mainOK = true
        var watchKeys = false
        for slot in 0...1 {
            let b = Settings.shared.binding(slot)
            if b.mode == "modifier" {
                let code = UInt16(b.modKeyCode)
                guard let mask = modifierKeys[code]?.mask else { continue }
                let flags: (NSEvent) -> Void = { [weak self] e in
                    guard let self = self, e.keyCode == code else { return }
                    let down = e.modifierFlags.rawValue & mask != 0
                    if down && !self.modDown[slot] { self.modDown[slot] = true; self.onDown?(slot) }
                    else if !down && self.modDown[slot] { self.modDown[slot] = false; self.onUp?(slot) }
                }
                if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(m) }
                if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { flags($0); return $0 }) { monitors.append(m) }
                watchKeys = true
            } else if b.mode == "combo" {
                var ref: EventHotKeyRef?
                let id = EventHotKeyID(signature: OSType(0x4D524D52), id: UInt32(slot + 1)) // 'MRMR'
                let ok = RegisterEventHotKey(b.keyCode, b.modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr
                if let r = ref { refs.append(r) }
                if slot == 0 { mainOK = ok }
            }
        }
        if watchKeys {
            // Another key pressed while a modifier hotkey is held = a normal shortcut, not dictation.
            let other: (NSEvent) -> Void = { [weak self] _ in
                guard let self = self else { return }
                for slot in 0...1 where self.modDown[slot] { self.onCancel?(slot) }
            }
            if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: other) { monitors.append(m) }
            if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { other($0); return $0 }) { monitors.append(m) }
        }
        return mainOK
    }

    func unregister() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        modDown = [false, false]
    }
}

final class App: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var server: Process?
    var lastRestart = Date.distantPast   // main thread
    // Long dictation goes to the engine in pieces of about 20 s, cut at a pause, while the user is
    // still talking: Whisper loses its place on long clips, and only the last piece is left at the end.
    var pieces: [String?] = []          // main thread; one slot per piece sent, filled when it's done
    var piecesSent = 0                   // samples already sent
    var pieceTimer: Timer?
    var pieceSession = 0
    var pieceWaiters: [() -> Void] = []
    /// Dictation requests in flight. Background work (a call, transcribing again) waits for them.
    static let dictationLock = NSLock()
    static var dictationInFlight = 0
    var pingTimer: Timer?
    var recording = false
    var pressedAt = Date()
    var toggleMode = false
    var targetApp: String?
    var session = 0
    var releaseToken = 0
    var handsFreePressed = false
    let overlay = Overlay()
    var mainWindow: NSWindow?
    let wavURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("chinwag.wav")
    let s = Settings.shared

    func applicationDidFinishLaunching(_ n: Notification) {
        let args = CommandLine.arguments
        // Dry run: what call naming would do for every call, without changing anything.
        if args.contains("--naming") {
            MeetingStore.shared.readOnly = true
            for m in MeetingStore.shared.meetings {
                let cal = CallCalendar.match(at: m.start, app: m.app)?.title ?? "-"
                print("\(m.start.formatted(date: .abbreviated, time: .shortened))\t\(CallNaming.source(m).rawValue)\t\(m.title)\tcalendar: \(cal)\tpicks: \(CallNaming.suggestions(m).joined(separator: ", "))")
            }
            exit(0)
        }
        // Diagnostic: `--calendars` prints calendar access and the calendars Chinwag can read.
        if args.contains("--calendars") {
            let st = EKEventStore.authorizationStatus(for: .event)
            print("access: \(st.rawValue) (3 = full)  naming on: \(Settings.shared.nameCallsFromCalendar)  online account: \(CallCalendar.hasOnlineAccount)")
            for c in CallCalendar.store.calendars(for: .event) { print("\(c.source.title) [\(c.source.sourceType.rawValue)]\t\(c.title)") }
            // With a date after it (YYYY-MM-DD), also that day's events.
            if let i = args.firstIndex(of: "--calendars"), i + 1 < args.count, let day = ISO8601DateFormatter().date(from: args[i + 1] + "T00:00:00Z") {
                let pred = CallCalendar.store.predicateForEvents(withStart: day, end: day.addingTimeInterval(86400), calendars: nil)
                for e in CallCalendar.store.events(matching: pred) { print("\(e.startDate!) \(e.calendar.title): \(e.title ?? "")") }
            }
            exit(0)
        }
        // Test hook: `--echo-delays` prints the echo delay of every call with saved audio.
        if args.contains("--echo-delays") {
            for m in MeetingStore.shared.meetings where !CallAudio.files(m.id).isEmpty && m.end != nil {
                let f = EchoDelays.stretches(m.id, duration: m.duration)
                print("\(m.id.uuidString.prefix(8))  \(m.start.formatted(date: .numeric, time: .shortened))  \(Int(m.duration / 60)) min  \(m.app ?? "-")  \(f.isEmpty ? "no echo found" : f.map { "\($0 / 16)" }.joined(separator: " ") + " ms")")
            }
            exit(0)
        }
        // Test hook: `--line-mix <meeting id> <from s> <to s> <You|Them|mic> <out.wav>` writes what
        // clicking a line's time plays ("mic": the cleaned microphone alone).
        if let i = args.firstIndex(of: "--line-mix"), i + 5 < args.count, let id = UUID(uuidString: args[i + 1]),
           let a = Double(args[i + 2]), let b = Double(args[i + 3]) {
            try? Mic.wav(LinePlayer.mix(id, from: a, to: b, talking: args[i + 4])).write(to: URL(fileURLWithPath: args[i + 5])); exit(0)
        }
        if args.contains("--list-mics") { for m in Mic.inputDevices() { print("\(m.name)\t\(m.uid)") }; exit(0) }
        if args.contains("--list-audio") { print(CallDetector.appsUsingMic().joined(separator: "\n")); exit(0) }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count { snapshot(to: args[i + 1]); return }
        if let i = args.firstIndex(of: "--make-icon"), i + 1 < args.count { makeIcon(to: args[i + 1]); return }

        if Installer.moveIfOnDiskImage() { return }
        _ = NotesStore.shared   // before any call is saved: Markdown copies include notes
        Installer.ejectInstallerDisk()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setIcon(.idle)
        buildMenu()
        startServer()
        CallAudio.tidy(days: s.callAudioDays, except: nil)
        // A call cut off by a crash or force-quit lost the end of its transcript: rebuild it from the
        // saved audio (the most recent one; others can be redone from their transcript's ↻ button).
        if let id = MeetingStore.shared.cutOff.max(by: { a, b in
            (MeetingStore.shared.meetings.first { $0.id == a }?.start ?? .distantPast) < (MeetingStore.shared.meetings.first { $0.id == b }?.start ?? .distantPast) }),
           !CallAudio.files(id).isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { debugLog("cut-off call, transcribing again"); MeetingRecorder.shared.retranscribe(id, quiet: true, by: "Chinwag, after it quit mid-call") }
        }
        // Calls finished before calendar naming was on, or before their speakers had names.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { CallNaming.applyAll() }
        // A calendar account added later (Google through Internet Accounts) names past calls then.
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: CallCalendar.store, queue: .main) { _ in CallNaming.applyAll() }
        pingTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.pingServer() }
        HotKey.shared.onDown = { [weak self] slot in slot == 0 ? self?.keyDown() : self?.handsFreeDown() }
        HotKey.shared.onUp = { [weak self] slot in if slot == 0 { self?.keyUp() } else { self?.handsFreePressed = false } }
        HotKey.shared.onCancel = { [weak self] slot in self?.cancelIfHolding(slot) }
        if !HotKey.shared.register() { overlay.show(.message("Shortcut \(s.hotkeyDisplay) is taken — pick another")); overlay.hide(after: 4) }
        s.onHotkeyChange = { [weak self] in HotKey.shared.register(); self?.buildMenu() }
        Polish.prewarm()
        Mic.shared.onLevel = { [weak self] level in self?.overlay.model.push(max(0.04, level * level * 1.4)) }
        Mic.shared.applyMode()
        s.applyAppearance()
        buildMainMenu()
        NSApp.setActivationPolicy(s.showInDock ? .regular : .accessory)
        if s.launchAtLogin { LoginItem.set(true) }   // refresh the launch agent (adds --background)
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        // Opened by the user → show the window. Started at login (--background) → stay quiet.
        if !CommandLine.arguments.contains("--background") { openWindow() }
        MeetingRecorder.shared.onStateChange = { [weak self] in self?.buildMenu(); self?.setIcon(.idle); CallPill.shared.update() }
        CallDetector.shared.start()
        Updater.shared.startAutomaticChecks()
        // Test hook: `--voice-test a.wav b.wav …` prints how alike each pair of voices is, then quits.
        // Test hook: `--speakers-test a.wav` prints who spoke when, before and after merging.
        if let i = args.firstIndex(of: "--speakers-test"), i + 1 < args.count {
            guard let a = try? AVAudioFile(forReading: URL(fileURLWithPath: args[i + 1]), commonFormat: .pcmFormatInt16, interleaved: true),
                  let b = AVAudioPCMBuffer(pcmFormat: a.processingFormat, frameCapacity: AVAudioFrameCount(a.length)),
                  (try? a.read(into: b)) != nil, let p = b.int16ChannelData?[0] else { exit(1) }
            let s = Array(UnsafeBufferPointer(start: p, count: Int(b.frameLength)))
            let raw = Speakers.find(s, count: nil) ?? []
            print("raw groups:", Set(raw.map(\.speaker)).count)
            for t in Speakers.merge(raw, s) { print(String(format: "%7.1f %7.1f S%d", t.start, t.end, t.speaker)) }
            exit(0)
        }
        if let i = args.firstIndex(of: "--voice-test") {
            let files = Array(args[(i + 1)...])
            let prints = files.map { f -> [Float]? in
                guard let a = try? AVAudioFile(forReading: URL(fileURLWithPath: f), commonFormat: .pcmFormatInt16, interleaved: true),
                      let b = AVAudioPCMBuffer(pcmFormat: a.processingFormat, frameCapacity: AVAudioFrameCount(a.length)),
                      (try? a.read(into: b)) != nil, let p = b.int16ChannelData?[0] else { return nil }
                return VoicePrint.shared.of(Array(UnsafeBufferPointer(start: p, count: Int(b.frameLength))))
            }
            for x in 0..<files.count { for y in (x + 1)..<files.count {
                if let a = prints[x], let b = prints[y] { print(String(format: "%.2f  %@  %@", VoicePrint.similarity(a, b), (files[x] as NSString).lastPathComponent, (files[y] as NSString).lastPathComponent)) }
            } }
            exit(0)
        }
        // Test hook: `--dictate-test in.wav out.txt` dictates a recording (fed in at 4x speed) and
        // writes what would have been pasted to out.txt.
        if let i = args.firstIndex(of: "--dictate-test"), i + 2 < args.count,
           let f = try? AVAudioFile(forReading: URL(fileURLWithPath: args[i + 1]), commonFormat: .pcmFormatInt16, interleaved: true),
           let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)), (try? f.read(into: b)) != nil,
           let p = b.int16ChannelData?[0] {
            let all = Array(UnsafeBufferPointer(start: p, count: Int(b.frameLength)))
            dictationTestOut = args[i + 2]
            Mic.shared.testFeed = true
            let wait = Double(ProcessInfo.processInfo.environment["CHINWAG_DICTATE_AFTER"] ?? "") ?? 3
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                debugLog("dictation test start")
                self.recording = true
                self.startRecording()
                var pos = 0
                // CHINWAG_DICTATE_RATE=1 feeds the clip in real time (for screen recordings).
                let rate = Double(ProcessInfo.processInfo.environment["CHINWAG_DICTATE_RATE"] ?? "") ?? 4
                let chunk = Int(800 * rate)
                Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { t in
                    let n = min(chunk, all.count - pos)
                    if n > 0 { Mic.shared.injectForTest(Array(all[pos..<pos + n])); pos += n }
                    else { t.invalidate(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.stopAndTranscribe() } }
                }
            }
        }
        // Test hook: `--rename <meeting id> <speaker key> <name>` renames (or merges) a speaker, then quits.
        if let i = args.firstIndex(of: "--rename"), i + 3 < args.count, let id = UUID(uuidString: args[i + 1]) {
            MeetingStore.shared.rename(id, args[i + 2], to: args[i + 3])
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { NSApp.terminate(nil) }
            return
        }
        // Test hook: `--find-speakers <meeting id>` finds the speakers in a saved call again.
        if let i = args.firstIndex(of: "--find-speakers"), i + 1 < args.count, let id = UUID(uuidString: args[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MeetingRecorder.shared.findSpeakers(id) }
        }
        // Test hook: `--retranscribe <meeting id>` transcribes a saved call again from its audio.
        if let i = args.firstIndex(of: "--retranscribe"), i + 1 < args.count, let id = UUID(uuidString: args[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MeetingRecorder.shared.retranscribe(id, quiet: true, by: "a test run") }
        }
        // Test hook: `--meeting-test 20` records a call for 20 s, then stops.
        if let i = args.firstIndex(of: "--meeting-test"), i + 1 < args.count, let secs = Double(args[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { MeetingRecorder.shared.start(app: "Test") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4 + secs) {
                MeetingRecorder.shared.stop()
                // `--again`: a second call as soon as the first is finished, to check nothing carries over.
                guard args.contains("--again") else { return }
                func later() {
                    if MeetingRecorder.shared.finishing { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: later); return }
                    MeetingRecorder.shared.start(app: "Test")
                    DispatchQueue.main.asyncAfter(deadline: .now() + secs) { MeetingRecorder.shared.stop() }
                }
                later()
            }
        }
    }

    func applicationWillTerminate(_ n: Notification) { server?.terminate(); MeetingStore.shared.flush() }

    // Re-open the window when the app is launched again (e.g. from Finder/Spotlight).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openWindow(); return true
    }

    // MARK: Menu bar
    enum IconState { case idle, recording, busy }
    func setIcon(_ st: IconState) {
        DispatchQueue.main.async {
            let name: String
            let call = MeetingRecorder.shared.isRecording
            switch st { case .idle: name = call ? "record.circle" : "waveform"; case .recording: name = "record.circle.fill"; case .busy: name = "ellipsis.circle" }
            let img = st == .idle && !call ? chinwagMenuBarImage() : NSImage(systemSymbolName: name, accessibilityDescription: "Chinwag")
            img?.isTemplate = st != .recording && !(call && st == .idle)
            self.statusItem.button?.image = img
            self.statusItem.button?.contentTintColor = (st == .recording || (call && st == .idle)) ? .systemRed : nil
        }
    }

    @objc func flagMoment() { MeetingRecorder.shared.flag() }

    func buildMenu() {
        guard statusItem != nil else { return }   // screenshot mode has no menu bar icon
        let m = NSMenu()
        m.addItem(withTitle: "Hold or tap \(s.hotkeyDisplay) to dictate", action: nil, keyEquivalent: "")
        if let hf = s.handsFreeDisplay { m.addItem(withTitle: "Press \(hf) to start / stop hands-free", action: nil, keyEquivalent: "") }
        m.addItem(.separator())
        m.addItem(withTitle: "Open Chinwag", action: #selector(openWindow), keyEquivalent: "o")
        m.addItem(withTitle: MeetingRecorder.shared.isRecording ? "Stop recording call" : "Record a call", action: #selector(toggleMeeting), keyEquivalent: "")
        if MeetingRecorder.shared.isRecording { m.addItem(withTitle: "Flag this moment", action: #selector(flagMoment), keyEquivalent: "") }
        let recent = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let items = History.shared.items.prefix(8)
        if items.isEmpty { sub.addItem(withTitle: "Nothing yet", action: nil, keyEquivalent: "") }
        for it in items {
            let title = it.text.count > 60 ? String(it.text.prefix(60)) + "…" : it.text
            let mi = NSMenuItem(title: title, action: #selector(copyRecent(_:)), keyEquivalent: "")
            mi.representedObject = it.text
            mi.toolTip = "Click to copy"
            sub.addItem(mi)
        }
        recent.submenu = sub
        m.addItem(recent)
        m.addItem(withTitle: "Reset overlay position", action: #selector(resetOverlay), keyEquivalent: "")
        m.addItem(withTitle: "Restart engine", action: #selector(restartServer), keyEquivalent: "")
        m.addItem(.separator())
        if let r = Updater.shared.release { m.addItem(withTitle: "Update to Chinwag \(r.version)…", action: #selector(installUpdate), keyEquivalent: "") }
        else { m.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "") }
        m.addItem(withTitle: "Report a Problem…", action: #selector(reportProblem), keyEquivalent: "")
        m.addItem(withTitle: "Chip In…", action: #selector(chipIn), keyEquivalent: "")
        m.addItem(.separator())
        m.addItem(withTitle: "Quit Chinwag", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = m
    }

    /// Standard menu bar shown when Chinwag is the active app (also makes ⌘C/⌘V/⌘W work in its window).
    func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Chinwag", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettingsTab), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Chinwag", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Chinwag", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        let winItem = NSMenuItem(); main.addItem(winItem)
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winItem.submenu = win

        let helpItem = NSMenuItem(); main.addItem(helpItem)
        let help = NSMenu(title: "Help")
        help.addItem(withTitle: "Report a Problem…", action: #selector(reportProblem), keyEquivalent: "")
        help.addItem(.separator())
        help.addItem(withTitle: "Chinwag Website", action: #selector(openWebsite), keyEquivalent: "")
        help.addItem(withTitle: "Source Code on GitHub", action: #selector(openSource), keyEquivalent: "")
        help.addItem(.separator())
        help.addItem(withTitle: "Chip In…", action: #selector(chipIn), keyEquivalent: "")
        helpItem.submenu = help
        NSApp.helpMenu = help
        NSApp.mainMenu = main
        NSApp.windowsMenu = win
    }

    @objc func checkForUpdates() { Updater.shared.check(userInitiated: true) }
    @objc func installUpdate() { UIState.shared.tab = .settings; openWindow(); Updater.shared.install() }
    @objc func reportProblem() { ProblemReport.open() }
    @objc func openWebsite() { NSWorkspace.shared.open(URL(string: "https://chinwag.uk")!) }
    /// chinwag.uk/tip redirects to the Stripe payment link, so the link can change without a release.
    @objc func chipIn() { NSWorkspace.shared.open(URL(string: "https://chinwag.uk/tip")!) }
    @objc func openSource() { NSWorkspace.shared.open(URL(string: "https://github.com/\(Updater.repo)")!) }

    @objc func openSettingsTab() {
        UIState.shared.tab = .settings
        openWindow()
    }

    @objc func resetOverlay() {
        Overlay.resetPosition()
        overlay.show(.message("Drag me anywhere"))
        overlay.hide(after: 2)
    }

    @objc func copyRecent(_ sender: NSMenuItem) {
        if let t = sender.representedObject as? String { copyToClipboard(t) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            // chinwag://retranscribe?id=<call id>, sent by Chinwag's own connector when an AI app asks.
            if url.scheme == "chinwag", url.host == "retranscribe",
               let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value.flatMap(UUID.init) {
                debugLog("retranscribe asked by AI app \(id.uuidString.prefix(8))")
                MeetingRecorder.shared.retranscribe(id, quiet: true, by: "your AI app")
            } else if url.scheme == "chinwag", url.host == "rename",
                      let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                      let id = q.first(where: { $0.name == "id" })?.value.flatMap(UUID.init),
                      let title = q.first(where: { $0.name == "title" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                // chinwag://rename?id=<call id>&title=<title>, from the connector's rename_call.
                debugLog("call \(id.uuidString.prefix(8)) named by AI app")
                MeetingStore.shared.update(id) { $0.title = String(title.prefix(120)); $0.titleBy = CallNaming.Source.ai.rawValue }
            } else if url.scheme == "chinwag", url.host == "invited",
                      let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                      let id = q.first(where: { $0.name == "id" })?.value.flatMap(UUID.init) {
                // chinwag://invited?id=<call id>&p=<person>&p=…, from the connector's set_invited:
                // the invite list read from the user's calendar by their AI app.
                var seen = Set<String>()
                let people = q.filter { $0.name == "p" }.compactMap { $0.value?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.map { CallCalendar.nameFromEmail($0) }
                debugLog("call \(id.uuidString.prefix(8)) invite list from AI app (\(people.count))")
                MeetingStore.shared.update(id) { m in m.invited = people.isEmpty ? nil : people; m.guessFromInvite() }
            } else if url.scheme == "chinwag", url.host == "name-speaker",
                      let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                      let id = q.first(where: { $0.name == "id" })?.value.flatMap(UUID.init),
                      let key = q.first(where: { $0.name == "key" })?.value,
                      let name = q.first(where: { $0.name == "name" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                // chinwag://name-speaker?id=&key=&name=, from the connector's name_speaker.
                debugLog("call \(id.uuidString.prefix(8)) speaker named by AI app")
                MeetingStore.shared.rename(id, key, to: String(name.prefix(80)))
            } else {
                ChipIn.shared.handle(url)
            }
        }
    }

    @objc func openWindow() {
        if mainWindow?.isVisible != true { ChipIn.shared.dismissed = false }
        if mainWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.contentMinSize = NSSize(width: 780, height: 540)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = true
            w.contentView = NSHostingView(rootView: MainView())
            w.isReleasedWhenClosed = false
            w.center()
            w.setFrameAutosaveName("ChinwagMain")   // remembers the size and place you leave it at
            mainWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: whisper.cpp server
    func startServer() {
        guard FileManager.default.fileExists(atPath: modelPath) else {
            ModelDownload.shared.start { [weak self] in self?.startServer() }
            openWindow()
            return
        }
        // A crash or force-quit skips applicationWillTerminate and leaves the old server holding the
        // port and the model in memory. Clear any leftover before starting ours.
        let stale = Process()
        stale.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        stale.arguments = ["-f", "whisper-server.*--port \(port)"]
        if (try? stale.run()) != nil { stale.waitUntilExit() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: serverBin)
        p.arguments = ["-m", modelPath, "--host", "127.0.0.1", "--port", "\(port)",
                       "-t", "\(max(4, ProcessInfo.processInfo.activeProcessorCount - 2))", "-nt"]
        // Keep the server's own output so a failure can be traced. Started fresh each launch.
        let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Chinwag/server.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = (try? FileHandle(forWritingTo: logURL)) ?? FileHandle.nullDevice
        p.standardOutput = log
        p.standardError = log
        lastRestart = Date()
        do { try p.run(); server = p } catch { NSLog("Chinwag: failed to start server: \(error)") }
    }

    func pingServer() {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!)
        req.timeoutInterval = 1
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            let ok = (resp as? HTTPURLResponse) != nil
            DispatchQueue.main.async {
                if UIState.shared.engineReady != ok { UIState.shared.engineReady = ok }
                let ax = AXIsProcessTrusted()
                if UIState.shared.axTrusted != ax { UIState.shared.axTrusted = ax }
            }
        }.resume()
    }

    @objc func toggleMeeting() {
        let rec = MeetingRecorder.shared
        if rec.isRecording { rec.stop() } else {
            rec.start(app: nil)
            UIState.shared.meetingID = rec.meetingID
            UIState.shared.tab = .meetings
            openWindow()
        }
    }

    /// The server can get stuck and answer every request with an error until it is restarted.
    /// Restart it, at most once every 10 seconds.
    func restartStuckServer() {
        DispatchQueue.main.async {
            guard Date().timeIntervalSince(self.lastRestart) > 10 else { return }
            self.lastRestart = Date()
            debugLog("server error, restarting")
            self.restartServer()
        }
    }

    /// Stops the engine off the main thread (forcing it after 3 s), then starts a new one.
    @objc func restartServer() {
        UIState.shared.engineReady = false
        let old = server
        server = nil
        DispatchQueue.global(qos: .userInitiated).async {
            if let p = old, p.isRunning {
                p.terminate()
                let deadline = Date().addingTimeInterval(3)
                while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
            DispatchQueue.main.async { self.startServer() }
        }
    }

    // MARK: Hotkey behaviour
    func keyDown() {
        if dictationTestOut != nil { return }   // a dictation test is running: leave it alone
        if recording {
            if toggleMode { stopAndTranscribe() }
            else { releaseToken += 1 }   // key came back down within the grace period: keep recording
            return
        }
        pressedAt = Date()
        toggleMode = false
        targetApp = NSWorkspace.shared.frontmostApplication?.localizedName
        startRecording()
    }

    /// Second hotkey: press once to start, press again to stop. Never needs holding.
    func handsFreeDown() {
        if dictationTestOut != nil { return }   // a dictation test is running: leave it alone
        if recording { stopAndTranscribe(); return }
        pressedAt = Date()
        toggleMode = true
        handsFreePressed = true
        targetApp = NSWorkspace.shared.frontmostApplication?.localizedName
        startRecording()
    }

    func keyUp() {
        guard recording, !toggleMode else { return }
        switch s.recordMode {
        case "toggle": toggleMode = true                 // press once to start, press again to stop
        case "hold": stopAfterGrace()
        default:                                         // "smart": quick tap → hands-free, hold → push-to-talk
            if Date().timeIntervalSince(pressedAt) < 0.4 { toggleMode = true } else { stopAfterGrace() }
        }
    }

    /// Don't stop the instant the key lifts: a finger easing off for a moment shouldn't end the recording,
    /// and the extra 0.25s also keeps the tail of the last word.
    func stopAfterGrace() {
        releaseToken += 1
        let token = releaseToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard self.recording, !self.toggleMode, self.releaseToken == token else { return }
            self.stopAndTranscribe()
        }
    }

    /// Another key was pressed while a single-modifier hotkey was held: it's a normal shortcut, not dictation.
    func cancelIfHolding(_ slot: Int) {
        // Main key: only while it's being held. Hands-free key: only if this very press started the recording.
        guard recording, slot == 0 ? !toggleMode : handsFreePressed else { return }
        handsFreePressed = false
        _ = Mic.shared.stop()
        pieceTimer?.invalidate(); pieceSession += 1
        recording = false
        setIcon(.idle)
        overlay.hide()
    }

    // MARK: Recording + waveform
    func startRecording() {
        Mic.shared.start()
        pieceSession += 1; pieces = []; piecesSent = 0; pieceWaiters = []
        pieceTimer?.invalidate()
        pieceTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.sendPieceIfLong() }
        recording = true
        prewarmAccessibility()
        session += 1
        let mySession = session
        let showUI = {
            guard self.recording, self.session == mySession else { return }
            self.setIcon(.recording)
            if self.s.playSounds { NSSound(named: "Tink")?.play() }
            self.overlay.show(.recording)
        }
        // With a single modifier key, wait a beat so using it for a normal shortcut doesn't flash the UI.
        if s.binding(toggleMode && handsFreePressed ? 1 : 0).mode == "modifier" { DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: showUI) }
        else { showUI() }
    }

    /// While recording: once 24 s or more is waiting, send the first 16–24 s of it, cut at the
    /// quietest moment so no word is split.
    func sendPieceIfLong() {
        let s = Mic.shared.recorded(from: piecesSent)
        guard s.count >= 24 * 16000 else { return }
        var cut = 240, low = Float.greatestFiniteMagnitude
        for f in 160..<240 {
            var sum: Float = 0
            for v in s[(f * 1600)..<((f + 1) * 1600)] { let x = Float(v) / 32768; sum += x * x }
            if sum < low { low = sum; cut = f }
        }
        let n = cut * 1600 + 800
        sendPiece(Array(s[0..<n]))
        piecesSent += n
    }

    func sendPiece(_ samples: [Int16]) {
        let slot = pieces.count, session = pieceSession
        pieces.append(nil)
        // The vocabulary list nudges the engine towards those words. On a short clip that nudge can
        // win over what was said ("Cool" written as a name on the list), so only longer clips get it.
        let vocab = samples.count >= 3 * 16000 ? s.vocab.map(\.word).filter { !$0.isEmpty }.joined(separator: ", ") : ""
        // The previous piece's last words help the engine carry the sentence on.
        let before = slot > 0 ? (pieces[slot - 1] ?? "").split(separator: " ").suffix(20).joined(separator: " ") : ""
        let prompt = [vocab, before].filter { !$0.isEmpty }.joined(separator: ". ")
        App.dictationLock.lock(); App.dictationInFlight += 1; App.dictationLock.unlock()
        transcribe(Mic.wav(samples), prompt: prompt, attempt: 0) { raw in
            App.dictationLock.lock(); App.dictationInFlight -= 1; App.dictationLock.unlock()
            DispatchQueue.main.async {
                guard session == self.pieceSession, slot < self.pieces.count else { return }
                self.pieces[slot] = Cleanup.dropRepeats((raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
                if raw == nil { self.pieceFailed = true }
                if !self.pieces.contains(where: { $0 == nil }) { let w = self.pieceWaiters; self.pieceWaiters = []; w.forEach { $0() } }
            }
        }
    }
    var pieceFailed = false
    var dictationTestOut: String?   // test hook: write the result here instead of pasting

    func stopAndTranscribe() {
        pieceTimer?.invalidate()
        let rest = Mic.shared.stopSamples()
        let dur = Double(rest.count) / 16000
        recording = false
        guard dur > 0.4 else { pieceSession += 1; setIcon(.idle); overlay.hide(); return }
        setIcon(.busy)
        overlay.show(.transcribing)
        let vocabWords = s.vocab.map(\.word).filter { !$0.isEmpty }
        let app = targetApp
        // Send what's left after the pieces already sent, then wait for all of them.
        pieceFailed = false
        let tail = piecesSent < rest.count ? Array(rest[piecesSent...]) : []
        if tail.count > 16000 / 2 || pieces.isEmpty { sendPiece(tail) }
        let session = pieceSession
        let sent = pieces.count
        pieceWaiters.append { [weak self] in
            guard let self = self, session == self.pieceSession else { return }
            let joined = self.pieces.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            if sent > 1 { debugLog("dictation \(Int(dur)) s in \(sent) pieces") }
            self.finishDictation(self.pieceFailed && joined.isEmpty ? nil : joined, dur: dur, vocabWords: vocabWords, app: app)
        }
        if !pieces.contains(where: { $0 == nil }) { let w = pieceWaiters; pieceWaiters = []; w.forEach { $0() } }
    }

    func finishDictation(_ raw: String?, dur: Double, vocabWords: [String], app: String?) {
        do {
            Task { @MainActor in
                let rawText = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                var text = Cleanup.basic(rawText, vocab: self.s.vocab, removeFillers: self.s.removeFillers)
                if text.isEmpty || text.hasPrefix("[") || text.hasPrefix("(") {
                    self.setIcon(.idle)
                    if raw == nil { self.overlay.show(.message("Engine not ready — try again")); self.overlay.hide(after: 2.5) }
                    else { self.overlay.hide() }
                    return
                }
                if self.s.aiPolish && Polish.available && text.split(separator: " ").count > 2 {
                    self.overlay.show(.polishing)
                    text = await Polish.run(text)
                }
                if let out = self.dictationTestOut {
                    try? (rawText + "\n---\n" + text).write(toFile: out, atomically: true, encoding: .utf8)
                    debugLog("dictation test done words=\(text.split(separator: " ").count)")
                    self.setIcon(.idle); self.overlay.hide()
                    return
                }
                let snippet = Snippet(text: text, raw: rawText, seconds: dur, app: app)
                Stats.shared.record(snippet)   // numbers only; kept even with history off
                if self.s.saveHistory {
                    History.shared.add(snippet)
                    self.buildMenu()
                }
                self.setIcon(.idle)
                debugLog("dictation app=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?") trusted=\(AXIsProcessTrusted()) field=\(focusedFieldState())")
                if !AXIsProcessTrusted() {
                    // macOS would silently drop the paste. Show the text and say why.
                    copyToClipboard(text)
                    self.overlay.model.needsPermission = true
                    self.overlay.show(.result(text))
                } else if await self.nothingToPasteInto() {
                    self.overlay.model.needsPermission = false
                    // No text field found, but that check can be wrong for apps that describe
                    // themselves badly. Paste anyway, then show the transcript in case it missed.
                    self.paste(text)
                    try? await Task.sleep(nanoseconds: 200_000_000)   // let the paste land first
                    self.overlay.show(.result(text))
                } else {
                    self.overlay.hide()
                    self.paste(text)
                }
            }
        }
    }

    func transcribe(_ audio: Data, prompt: String, attempt: Int, background: Bool = false, done: @escaping (String?) -> Void) {
        transcribeReply(audio, prompt: prompt, attempt: attempt, background: background) { done($0?.text) }
    }

    /// Like transcribe, with the confidence of each word as well.
    func transcribeReply(_ audio: Data, prompt: String, attempt: Int, background: Bool = false, done: @escaping (Engine.Reply?) -> Void) {
        // Dictation goes first: the engine does one request at a time, so call work and
        // "transcribe again" wait while a dictation is in flight.
        if background {
            App.dictationLock.lock(); let busy = App.dictationInFlight > 0; App.dictationLock.unlock()
            if busy {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { self.transcribeReply(audio, prompt: prompt, attempt: attempt, background: true, done: done) }
                return
            }
        }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/inference")!)
        req.httpMethod = "POST"
        // Long enough for the clip (the engine runs ~10x faster than real time), short enough that a
        // frozen engine is noticed in seconds, not minutes.
        req.timeoutInterval = 20 + Double(audio.count) / 32000 * 0.5
        let (body, type) = Engine.form(audio, prompt: prompt, language: s.language)
        req.setValue(type, forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        URLSession.shared.dataTask(with: req) { data, _, err in
            if let e = err as? URLError, e.code == .timedOut {
                // Connected but no answer: the engine is frozen. Restart it and try once more.
                self.restartStuckServer()
                if attempt < 15 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) { self.transcribeReply(audio, prompt: prompt, attempt: max(attempt, 10) + 5, background: background, done: done) }
                } else { done(nil) }
                return
            }
            if err != nil {
                // Server may still be loading the model right after launch — retry for ~10s. If it
                // still can't be reached after ~6 s, it has probably quit: start it again.
                if attempt == 12 { self.restartStuckServer() }
                if attempt < 20 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                        self.transcribeReply(audio, prompt: prompt, attempt: attempt + 1, background: background, done: done)
                    }
                } else { done(nil) }
                return
            }
            let text = data.flatMap { App.speech(from: $0) }
            // An error reply is never speech. Restart the server and try again; the retries above
            // cover the seconds it takes to load the model. Give up after about 3 tries.
            if let t = text, t.hasPrefix("{\"error\"") {
                if attempt < 15 {
                    self.restartStuckServer()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                        self.transcribeReply(audio, prompt: prompt, attempt: attempt + 5, background: background, done: done)
                    }
                } else { done(nil) }
                return
            }
            done(text.map { Engine.Reply(text: $0, minConf: nil, words: []).withWords(from: data ?? Data()) })
        }.resume()
    }

    /// The text of a verbose_json reply, or "" when it's most likely not speech. On noise Whisper
    /// still writes something short ("The", "And I'm"), but it's unsure what language it heard:
    /// measured 0.22–0.40 on noise and hum against 0.67+ on short real replies ("Cool", "Mm-hmm").
    /// An error reply is passed through unchanged so the caller can restart the engine.
    static func speech(from data: Data) -> String? {
        guard let raw = String(data: data, encoding: .utf8) else { return nil }
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], j["error"] == nil else { return raw }
        let text = (j["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sure = (j["detected_language_probability"] as? Double) ?? 1
        let words = text.split(whereSeparator: { $0.isWhitespace }).count
        // Short real replies come out a little unsure too (0.45–0.5 on call audio), and they matter.
        let replies: Set<String> = ["yeah", "yes", "yep", "yup", "no", "nope", "okay", "ok", "right", "sure", "cool", "great", "thanks",
                                    "perfect", "exactly", "nice", "bye", "hi", "hello", "true", "totally", "absolutely", "alright", "mm-hmm", "uh-huh", "lovely", "brilliant", "cheers"]
        let said = text.lowercased().split { !$0.isLetter && $0 != "-" && $0 != "'" }.map(String.init)
        let isReply = !said.isEmpty && said.allSatisfy { replies.contains($0) }
        if sure < 0.5 && words <= 3 && !isReply {
            debugLog(String(format: "dropped unsure piece words=%d lang=%.2f", words, sure))
            return ""
        }
        return text
    }

    // MARK: Paste into focused field. The transcript stays on the clipboard afterwards,
    // so it can be pasted again somewhere else.
    /// True only if the app still reports no text field after a second look. The first answer from
    /// an Electron app can be wrong while its accessibility tree is still being built.
    func nothingToPasteInto() async -> Bool {
        if focusedFieldState() != .notEditable { return false }
        try? await Task.sleep(nanoseconds: 300_000_000)
        return focusedFieldState() == .notEditable
    }

    func paste(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        let src = CGEventSource(stateID: .combinedSessionState)
        let v = CGKeyCode(kVK_ANSI_V)
        let down = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: false)
        down?.flags = .maskCommand; up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap); up?.post(tap: .cghidEventTap)
    }

    // MARK: Snapshot + icon modes (render UI to PNGs without needing screen-recording permission)
    func renderPNG(_ view: NSView, _ path: String) {
        let w = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.contentView = view
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    func makeIcon(to path: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            let v = NSHostingView(rootView: AppIconView(size: 824).compositingGroup().shadow(color: .black.opacity(0.3), radius: 18, y: 10).padding(100))
            v.frame = NSRect(x: 0, y: 0, width: 1024, height: 1024)
            self.renderPNG(v, path)
            NSApp.terminate(nil)
        }
    }

    func snapshot(to dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        Settings.snapshotMode = true
        s.vocab = Settings.sampleVocab
        s.appearance = CommandLine.arguments.contains("--light") ? "light" : "dark"
        let h = History.shared
        h.readOnly = true
        let now = Date()
        h.items = [
            Snippet(date: now.addingTimeInterval(-240), text: "Hey Sam, can we move the demo to Thursday at 3? I'll send the deck tonight.", raw: "", seconds: 6, app: "Slack"),
            Snippet(date: now.addingTimeInterval(-1900), text: "Add a retry around the Supabase insert so a dropped connection doesn't lose the batch.", raw: "", seconds: 5, app: "Cursor"),
            Snippet(date: now.addingTimeInterval(-5200), text: "Thanks for the call today. Quick recap: the pilot starts Monday, two seats, review in four weeks.", raw: "", seconds: 8, app: "Gmail"),
            Snippet(date: now.addingTimeInterval(-90000), text: "Remind me to renew the Vercel domain before the end of the month.", raw: "", seconds: 4, app: "Notes"),
            Snippet(date: now.addingTimeInterval(-96000), text: "Onboarding should start with one person, not the company form.", raw: "", seconds: 5, app: "Linear"),
        ]
        var sample: [String: DayStats] = [:]
        for i in 0..<30 {
            let words = [0, 220, 410, 180, 650, 90, 0, 0, 380, 520, 300, 710, 240, 0, 0, 460, 330, 590, 270, 810, 120, 0, 0, 400, 560, 350, 690, 280, 140, 300][i]
            if words > 0 { sample[Stats.key(now.addingTimeInterval(Double(i - 29) * 86400))] = DayStats(words: words, seconds: Double(words) / 2.2, snippets: words / 30) }
        }
        Stats.shared.setSample(sample)
        UIState.shared.engineReady = true
        MeetingStore.shared.readOnly = true
        MeetingStore.shared.meetings = [
            Meeting(start: now.addingTimeInterval(-3000), end: now.addingTimeInterval(-1260), title: "Zoom call", app: "Zoom", lines: [
                MeetingLine(t: 4, who: "Them", text: "Thanks for making time. Shall we start with the launch date?", speaker: "S1"),
                MeetingLine(t: 11, who: "You", text: "Yes. We're on track for the 14th, as long as the review comes back by Friday.",
                            doubts: [Doubt(said: "14th", alt: "40th", p: nil, key: true)]),
                MeetingLine(t: 21, who: "Them", text: "Legal has it now. I asked them to prioritise it this week.", speaker: "S2"),
                MeetingLine(t: 29, who: "Them", text: "Good. I'll chase the review today and confirm by email.", speaker: "S1"),
                MeetingLine(t: 38, who: "You", text: "Perfect. I'll send the launch checklist after this."),
            ], file: "sample.md", names: ["S1": "Tom Small"], guesses: ["S2": "Priya Shah"], checked: now,
               marks: [Meeting.Mark(t: 26, note: "Legal review is the blocker")]),
            Meeting(start: now.addingTimeInterval(-90000), end: now.addingTimeInterval(-88500), title: "Google Meet call", app: "Google Meet", lines: [
                MeetingLine(t: 3, who: "You", text: "Can everyone see the dashboard?"),
            ], file: "sample2.md"),
        ]
        if let first = MeetingStore.shared.meetings.first {
            func note(_ kind: String, _ text: String, _ quote: String, _ who: String, _ t: Double, owner: String? = nil) -> CallNote {
                CallNote(id: Notes.newID(), call: first.id, kind: kind, text: text, quote: quote, t: t, who: who, owner: owner, due: nil, replaces: nil, created: now, by: "Claude")
            }
            NotesStore.shared.setSample([
                note("decision", "Launch on the 14th if legal's review is back by Friday.", "We're on track for the 14th, as long as the review comes back by Friday", "You", 11),
                note("action", "Chase the legal review and confirm by email.", "I'll chase the review today and confirm by email", "Tom Small", 29, owner: "Tom Small"),
                note("commitment", "Send the launch checklist after the call.", "I'll send the launch checklist after this", "You", 38, owner: "You"),
            ])
        }
        let tabs: [(Tab, String)] = [(.home, "home"), (.history, "history"), (.meetings, "meetings"), (.vocabulary, "vocabulary"), (.settings, "settings")]
        let m = OverlayModel()
        m.levels = (0..<32).map { (i: Int) -> CGFloat in
            let x = Double(i)
            let wave: Double = abs(sin(x * 0.55)) * (0.5 + 0.5 * cos(x * 0.21))
            return CGFloat(0.15 + 0.75 * wave)
        }
        let overlays: [(String, OverlayModel.Phase)] = [("overlay-recording", .recording),
                                                        ("overlay-transcribing", .transcribing),
                                                        ("overlay-polishing", .polishing),
                                                        ("overlay-result", .result("Hey Sam, can we move the demo to Thursday at 3? I'll send the deck tonight, and we can go through the numbers before the call."))]
        var i = 0
        func next() {
            if i < tabs.count {
                UIState.shared.tab = tabs[i].0
                let v = NSHostingView(rootView: MainView())
                v.frame = NSRect(x: 0, y: 0, width: 880, height: 600)
                v.appearance = NSAppearance(named: CommandLine.arguments.contains("--light") ? .aqua : .darkAqua)
                let name = tabs[i].1
                i += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.renderPNG(v, "\(dir)/\(name).png"); next() }
                return
            }
            if UIState.shared.meetingID == nil, let first = MeetingStore.shared.meetings.first {
                UIState.shared.tab = .meetings
                UIState.shared.meetingID = first.id
                let v = NSHostingView(rootView: MainView())
                v.frame = NSRect(x: 0, y: 0, width: 880, height: 600)
                v.appearance = NSAppearance(named: CommandLine.arguments.contains("--light") ? .aqua : .darkAqua)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.renderPNG(v, "\(dir)/meeting-detail.png"); next() }
                return
            }
            for (name, phase) in overlays {
                m.phase = phase
                let v = NSHostingView(rootView: OverlayView(m: m).background(Color(white: 0.3)))
                v.frame = NSRect(origin: .zero, size: v.fittingSize)
                renderPNG(v, "\(dir)/\(name).png")
            }
            if let first = MeetingStore.shared.meetings.first {
                let v = NSHostingView(rootView: CallSavedCard(m: first))
                v.frame = NSRect(origin: .zero, size: v.fittingSize)
                renderPNG(v, "\(dir)/call-saved.png")
            }
            let prompt = CallPromptModel()
            prompt.app = "Google Meet"
            let pv = NSHostingView(rootView: CallPromptView(m: prompt))
            pv.frame = NSRect(origin: .zero, size: pv.fittingSize)
            renderPNG(pv, "\(dir)/call-prompt.png")
            ChipInCard.forceShow = true
            let cs = NSHostingView(rootView: Sidebar().frame(height: 600))
            cs.frame = NSRect(x: 0, y: 0, width: 210, height: 600)
            cs.appearance = NSAppearance(named: CommandLine.arguments.contains("--light") ? .aqua : .darkAqua)
            cs.layoutSubtreeIfNeeded()
            renderPNG(cs, "\(dir)/chipin-sidebar.png")
            ChipInCard.forceShow = false
            Updater.shared.showForSnapshot(.available(.init(version: "0.8", notes: "New in 0.8: a sample of what the release notes look like.",
                page: Updater.releasesPage, dmg: Updater.releasesPage, sha256: nil, size: 0)))
            let look = NSAppearance(named: CommandLine.arguments.contains("--light") ? .aqua : .darkAqua)
            let us = NSHostingView(rootView: SettingsGroup(title: "Updates and help") { UpdateSettings() }.padding(24).frame(width: 640).background(Brand.canvas))
            us.frame = NSRect(origin: .zero, size: us.fittingSize); us.appearance = look
            let sb = NSHostingView(rootView: Sidebar().frame(height: 600))
            sb.frame = NSRect(x: 0, y: 0, width: 210, height: 600); sb.appearance = look
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                self.renderPNG(us, "\(dir)/update-settings.png")
                self.renderPNG(sb, "\(dir)/update-sidebar.png")
                NSApp.terminate(nil)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { next() }
    }
}

// `Chinwag --mcp`: answer an AI app over stdin/stdout instead of starting the app. See MCP.swift.
if CommandLine.arguments.contains("--mcp") { MCPServer.run() }
if CommandLine.arguments.contains("--eval") { Eval.run(CommandLine.arguments) }
if let i = CommandLine.arguments.firstIndex(of: "--live-echo-test") { LiveEchoTest.run(Array(CommandLine.arguments.dropFirst(i + 1))) }
if let i = CommandLine.arguments.firstIndex(of: "--echo-test") { EchoTest.run(Array(CommandLine.arguments.dropFirst(i + 1))) }

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // switched to .regular (Dock icon) in applicationDidFinishLaunching if enabled
app.run()

/// Appends one line per dictation to ~/Library/Application Support/Chinwag/debug.log: which app was
/// in front and what it reported. Never the spoken text. Used to diagnose "it didn't paste" reports.
func debugLog(_ line: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Chinwag/debug.log")
    let stamp = ISO8601DateFormatter().string(from: Date())
    guard let data = "\(stamp) \(line)\n".data(using: .utf8) else { return }
    if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 200_000 { try? FileManager.default.removeItem(at: url) }
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() }
    else { try? data.write(to: url) }
}
