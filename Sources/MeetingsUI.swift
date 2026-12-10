import AppKit
import SwiftUI

// MARK: "Would you like to record?" prompt

final class CallPromptModel: ObservableObject {
    @Published var app = ""
    @Published var started = false
    var onRecord: (() -> Void)?
    var onDismiss: (() -> Void)?
}

struct CallPromptView: View {
    @ObservedObject var m: CallPromptModel
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AppIconView(size: 36)
            VStack(alignment: .leading, spacing: 4) {
                if m.started {
                    Text("Recording \(m.app)").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    Text("Stop from the menu bar icon or the Calls tab.")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                } else {
                    Text("\(m.app) call starting").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    Text("Want notes? Let the others know first.")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button(action: { m.onRecord?() }) {
                            Text("Record").font(.system(size: 12, weight: .semibold))
                                .padding(.horizontal, 14).padding(.vertical, 6)
                                .background(Capsule().fill(Brand.cream))
                        }
                        .buttonStyle(.plain).foregroundStyle(Brand.ink)
                        Button(action: { m.onDismiss?() }) {
                            Text("Not now").font(.system(size: 12, weight: .semibold))
                                .padding(.horizontal, 14).padding(.vertical, 6)
                                .background(Capsule().fill(Color.white.opacity(0.14)))
                        }
                        .buttonStyle(.plain).foregroundStyle(.white)
                    }
                    .padding(.top, 4)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(width: 330)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.08).opacity(0.96)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.12)))
        .padding(8)
        .environment(\.colorScheme, .dark)
    }
}

/// Small floating card in the top-right corner. Never takes keyboard focus, so it can't interrupt typing.
final class CallPrompt {
    let model = CallPromptModel()
    private var generation = 0
    lazy var host = NSHostingView(rootView: CallPromptView(m: model))
    lazy var panel: NSPanel = {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 346, height: 110),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.contentView = host
        return p
    }()

    func show(app: String, onRecord: @escaping () -> Void) {
        generation += 1
        let g = generation
        model.app = app
        model.started = false
        model.onRecord = { [weak self] in
            onRecord()
            // The floating call strip is the confirmation; without it, say so here.
            if Settings.shared.showCallPill { self?.hide(after: 0, generation: g); return }
            self?.model.started = true
            self?.place()
            self?.hide(after: 3, generation: g)
        }
        model.onDismiss = { [weak self] in self?.hide(after: 0, generation: g) }
        place()
        panel.orderFrontRegardless()
        hide(after: 25, generation: g)   // no answer: go away quietly
    }

    private func place() {
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        let v = screen?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: v.maxX - size.width - 12, y: v.maxY - size.height - 12, width: size.width, height: size.height), display: true)
    }

    private func hide(after delay: Double, generation g: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            // A "Record" click restarts the timer, so the 25 s timeout must not close the confirmation early.
            guard self.generation == g else { return }
            if delay == 25 && self.model.started { return }
            self.panel.orderOut(nil)
        }
    }
}

// MARK: Live meters

/// Shows, while recording, that each side is being heard: a bar that moves with the sound and a
/// label that says who is talking right now.
struct LevelMeters: View {
    @ObservedObject var lv = MeetingLevels.shared
    @ObservedObject var rec = MeetingRecorder.shared
    var body: some View {
        HStack(spacing: 18) {
            meter("You", "mic.fill", lv.you, lv.youTalking, Brand.you, ok: true)
            meter("Them", "speaker.wave.2.fill", lv.them, lv.themTalking, Brand.them, ok: rec.systemAudioOK)
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .card(10)
    }

    func meter(_ name: String, _ icon: String, _ level: Float, _ talking: Bool, _ color: Color, ok: Bool) -> some View {
        // Speech sits around 0.01–0.2 RMS; a log scale makes quiet voices visible.
        let x = level <= 0.0005 ? 0 : min(1, max(0, (log10(Double(level)) + 3.3) / 2.6))
        return HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 10)).foregroundStyle(color).frame(width: 14)
            Text(name).font(.system(size: 11, weight: .bold)).foregroundStyle(color)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1)).frame(width: 90, height: 5)
                Capsule().fill(color).frame(width: 90 * x, height: 5).animation(.linear(duration: 0.1), value: x)
            }
            Text(!ok ? "not available" : talking ? "hearing speech" : "quiet")
                .font(.system(size: 11)).foregroundStyle(talking && ok ? .primary : .tertiary)
                .frame(width: 92, alignment: .leading)
        }
    }
}

/// "Them · listening…" rows: shown from the moment someone starts talking until their first words
/// are on screen, so it is clear the sound is being picked up.
struct TalkingRows: View {
    let m: Meeting
    let proxy: ScrollViewProxy?
    @ObservedObject var lv = MeetingLevels.shared

    func waiting(_ who: String, _ talking: Bool) -> Bool {
        talking && m.lines.last(where: { $0.who == who })?.draft != true
    }

    var body: some View {
        let rows = [("You", waiting("You", lv.youTalking)), ("Them", waiting("Them", lv.themTalking))].filter { $0.1 }.map { $0.0 }
        VStack(alignment: .leading, spacing: 10) {
            ForEach(rows, id: \.self) { who in
                HStack(alignment: .top, spacing: 10) {
                    Text("").frame(width: 42)
                    Text(who).font(.system(size: 12, weight: .bold))
                        .foregroundStyle(who == "You" ? Brand.you : Brand.them).frame(width: 40, alignment: .leading).padding(.top, 1)
                    TimelineView(.periodic(from: .now, by: 0.4)) { c in
                        Text("listening" + String(repeating: ".", count: 1 + Int(c.date.timeIntervalSinceReferenceDate / 0.4) % 3))
                            .font(.system(size: 13)).italic().foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onChange(of: rows) { _ in proxy.map { p in withAnimation { p.scrollTo("tail", anchor: .bottom) } } }
    }
}

// MARK: Floating call strip

struct CallPillView: View {
    @ObservedObject var rec = MeetingRecorder.shared
    @ObservedObject var store = MeetingStore.shared
    @ObservedObject var lv = MeetingLevels.shared

    var meeting: Meeting? { store.meetings.first { $0.id == rec.meetingID } }

    func bar(_ level: Float, _ color: Color, _ name: String) -> some View {
        let x = level <= 0.0005 ? 0 : min(1, max(0, (log10(Double(level)) + 3.3) / 2.6))
        return HStack(spacing: 5) {
            Text(name).font(.system(size: 10, weight: .bold)).foregroundStyle(color).fixedSize()
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.15)).frame(width: 38, height: 4)
                Capsule().fill(color).frame(width: 38 * x, height: 4).animation(.linear(duration: 0.1), value: x)
            }
        }
    }

    @ObservedObject var pill = CallPill.shared

    var body: some View {
        if !rec.isRecording && !rec.finishing, let id = pill.savedID, let m = store.meetings.first(where: { $0.id == id }) {
            CallSavedCard(m: m)
        } else if pill.mini { CallMiniView() } else { strip }
    }

    var strip: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                if rec.isRecording {
                    Circle().fill(Brand.recording).frame(width: 8, height: 8)
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(clock(meeting?.duration ?? 0)).font(.system(size: 12, weight: .medium, design: .monospaced)).foregroundStyle(.white).fixedSize()
                    }
                    bar(lv.you, Brand.youOnDark, "You")
                    bar(rec.systemAudioOK ? lv.them : 0, Brand.themOnDark, "Them")
                } else {
                    ProgressView().controlSize(.small)
                    Text("Finishing transcript…").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                }
                Spacer(minLength: 0)
                Button(action: { CallPill.shared.setMini(true) }) {
                    Image(systemName: "minus").font(.system(size: 10, weight: .bold))
                        .frame(width: 22, height: 22).background(Circle().fill(Color.white.opacity(0.14)))
                }
                .buttonStyle(.plain).foregroundStyle(.white).help("Shrink to a small button")
                Button(action: { CallPill.shared.setTall(!pill.tall) }) {
                    Image(systemName: pill.tall ? "chevron.up" : "text.alignleft").font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22).background(Circle().fill(Color.white.opacity(pill.tall ? 0.28 : 0.14)))
                }
                .buttonStyle(.plain).foregroundStyle(.white).help(pill.tall ? "Hide the live transcript" : "Show the live transcript")
                Button(action: { CallPill.shared.openMeeting() }) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22).background(Circle().fill(Color.white.opacity(0.14)))
                }
                .buttonStyle(.plain).foregroundStyle(.white).help("Open the transcript")
                if rec.isRecording {
                    // Flag this moment; the count shows it worked.
                    Button(action: { rec.flag() }) {
                        HStack(spacing: 3) {
                            Image(systemName: "flag.fill").font(.system(size: 9))
                            if let n = meeting?.marks?.count, n > 0 { Text("\(n)").font(.system(size: 10, weight: .bold)) }
                        }
                        .padding(.horizontal, 6).frame(minWidth: 22, minHeight: 22).background(Capsule().fill(Color.orange.opacity(0.85)))
                    }
                    .buttonStyle(.plain).foregroundStyle(.white).help("Flag this moment, so it stands out in the transcript and to your AI app")
                    Button(action: { rec.stop() }) {
                        Image(systemName: "stop.fill").font(.system(size: 9))
                            .frame(width: 22, height: 22).background(Circle().fill(Brand.recording))
                    }
                    .buttonStyle(.plain).foregroundStyle(.white).help("Stop recording")
                }
            }
            if rec.engineTrouble {
                Label(Settings.shared.callAudioDays == 0 ? "Speech engine isn't responding. Trying to restart it…"
                                                         : "Speech engine isn't responding. The audio is saved, so you can transcribe it again after the call.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if rec.stalled && !rec.engineTrouble {
                Label("No new text for a minute. Restarting the speech engine; the audio is saved and gaps are filled in after the call.", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if rec.themSilent {
                Label("Not hearing the other side. Check the call's sound is playing through this Mac.", systemImage: "speaker.slash.fill")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if pill.tall { CallLiveTranscript(meeting: meeting).frame(height: 300) }
            else { latest.frame(height: 30, alignment: .topLeading) }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(width: pill.tall ? 380 : 340)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.08).opacity(0.96)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.12)))
        .padding(8)
        .environment(\.colorScheme, .dark)
    }

    /// The end of a long line, cut at a word, so the two rows always show the latest words.
    static func tail(_ text: String) -> String {
        guard text.count > 95 else { return text }
        let end = text.suffix(92)
        return "…" + (end.firstIndex(of: " ").map { String(end[end.index(after: $0)...]) } ?? String(end))
    }

    /// The newest line. Long lines keep their end, where the latest words are.
    var latest: some View {
        let line = meeting?.lines.max { $0.last < $1.last }
        let talking = lv.themTalking ? "Them" : lv.youTalking ? "You" : nil
        return Group {
            if let who = talking, rec.isRecording, line == nil || (line!.who != who && line!.draft != true) || (line!.who == who && line!.draft != true) {
                (Text(who + "  ").font(.system(size: 11, weight: .bold)).foregroundColor(who == "You" ? Brand.youOnDark : Brand.themOnDark)
                 + Text("listening…").font(.system(size: 11)).italic().foregroundColor(.white.opacity(0.55)))
            } else if let l = line {
                (Text(l.who + "  ").font(.system(size: 11, weight: .bold)).foregroundColor(l.who == "You" ? Brand.youOnDark : Brand.themOnDark)
                 + Text(CallPillView.tail(l.text)).font(.system(size: 11)).foregroundColor(.white.opacity(l.draft == true ? 0.6 : 0.9)))
                    .lineLimit(2)
            } else {
                Text(rec.systemAudioOK ? "Listening for speech…" : "Only your side is being heard. Allow computer audio in System Settings.")
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.55)).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The running transcript inside the call strip: every line so far, newest at the bottom, grey while
/// still live, with a "listening…" row while someone talks before their words arrive.
struct CallLiveTranscript: View {
    let meeting: Meeting?
    @ObservedObject var lv = MeetingLevels.shared
    @ObservedObject var rec = MeetingRecorder.shared

    func waiting(_ who: String, _ talking: Bool) -> Bool {
        rec.isRecording && talking && meeting?.lines.last(where: { $0.who == who })?.draft != true
    }

    func label(_ who: String) -> some View {
        Text(who).font(.system(size: 11, weight: .bold))
            .foregroundStyle(who == "You" ? Brand.youOnDark : Brand.themOnDark).frame(width: 38, alignment: .leading)
    }

    var body: some View {
        let lines = meeting?.lines ?? []
        let rows = [("You", waiting("You", lv.youTalking)), ("Them", waiting("Them", lv.themTalking))].filter { $0.1 }.map { $0.0 }
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if lines.isEmpty && rows.isEmpty {
                        Text(rec.systemAudioOK ? "Listening for speech…" : "Only your side is being heard. Allow computer audio in System Settings.")
                            .font(.system(size: 12)).foregroundColor(.white.opacity(0.5))
                            .frame(maxWidth: .infinity, minHeight: 260)
                    }
                    ForEach(lines) { l in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            label(l.who)
                            Text(l.text + (l.draft == true ? " …" : ""))
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(l.draft == true ? 0.55 : 0.92))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    ForEach(rows, id: \.self) { who in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            label(who)
                            TimelineView(.periodic(from: .now, by: 0.4)) { c in
                                Text("listening" + String(repeating: ".", count: 1 + Int(c.date.timeIntervalSinceReferenceDate / 0.4) % 3))
                                    .font(.system(size: 12)).italic().foregroundColor(.white.opacity(0.5))
                            }
                        }
                    }
                    Color.clear.frame(height: 1).id("tail")
                }
                .padding(.trailing, 6)
            }
            .onAppear { proxy.scrollTo("tail", anchor: .bottom) }
            .onChange(of: lines.reduce(0) { $0 + $1.text.count } + rows.count * 100_000 + lines.count) { _ in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("tail", anchor: .bottom) }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.06)))
    }
}

/// The call strip shrunk to a small button: a red dot and one bar per side. Click it to open the
/// strip again, drag it to move it. Let go near the side of the screen and it tucks against it.
struct CallMiniView: View {
    @ObservedObject var rec = MeetingRecorder.shared
    @ObservedObject var lv = MeetingLevels.shared

    func bar(_ level: Float, _ color: Color) -> some View {
        let x = level <= 0.0005 ? 0 : min(1, max(0, (log10(Double(level)) + 3.3) / 2.6))
        return ZStack(alignment: .bottom) {
            Capsule().fill(Color.white.opacity(0.15)).frame(width: 4, height: 22)
            Capsule().fill(color).frame(width: 4, height: max(4, 22 * x)).animation(.linear(duration: 0.1), value: x)
        }
    }

    var body: some View {
        VStack(spacing: 9) {
            if rec.isRecording {
                TimelineView(.periodic(from: .now, by: 0.8)) { c in
                    Circle().fill(Brand.recording).frame(width: 9, height: 9)
                        .opacity(Int(c.date.timeIntervalSinceReferenceDate / 0.8) % 2 == 0 ? 1 : 0.45)
                        .animation(.easeInOut(duration: 0.6), value: Int(c.date.timeIntervalSinceReferenceDate / 0.8))
                }
                HStack(spacing: 4) {
                    bar(lv.you, Brand.youOnDark)
                    bar(rec.systemAudioOK ? lv.them : 0, Brand.themOnDark)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: 34, height: 66)
        .background(Capsule().fill(Color.black.opacity(0.88)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14)))
        .padding(8)
        .environment(\.colorScheme, .dark)
        .help(rec.isRecording ? "Recording. Click to open, drag to move." : "Finishing transcript…")
    }
}

/// Hosts the strip. While it is the small button, a click opens it and a drag moves it.
final class CallPillHost: NSHostingView<CallPillView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard CallPill.shared.mini, let w = window else { return super.mouseDown(with: event) }
        let start = NSEvent.mouseLocation
        let origin = w.frame.origin
        var dragged = false
        while let e = w.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let p = NSEvent.mouseLocation
            if e.type == .leftMouseUp { break }
            if !dragged && hypot(p.x - start.x, p.y - start.y) < 3 { continue }
            dragged = true
            w.setFrameOrigin(NSPoint(x: origin.x + p.x - start.x, y: origin.y + p.y - start.y))
        }
        if dragged { CallPill.shared.droppedMini() } else { CallPill.shared.setMini(false) }
    }
}

/// Shown while a call is recorded, so the Chinwag window can stay closed. Never takes keyboard focus.
/// The strip and the small button share one spot: the top-right corner, saved between calls.
final class CallPill: NSObject, NSWindowDelegate, ObservableObject {
    static let shared = CallPill()
    @Published private(set) var mini = UserDefaults.standard.bool(forKey: "callPillMini")
    /// Whether the strip shows the whole live transcript or only the latest line.
    @Published private(set) var tall = UserDefaults.standard.bool(forKey: "callPillTall")
    /// The call just written up, shown as a small receipt for a few seconds.
    @Published private(set) var savedID: UUID?
    private var savedGeneration = 0
    private var wasBusy = false
    private var placed = false
    private lazy var host = CallPillHost(rootView: CallPillView())
    lazy var panel: NSPanel = {
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.isMovableByWindowBackground = !mini
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.contentView = host
        p.delegate = self
        return p
    }()

    /// Call whenever recording starts or stops, or the setting changes.
    func update() {
        let rec = MeetingRecorder.shared
        let busy = rec.isRecording || rec.finishing
        if busy { savedID = nil }
        else if wasBusy, let id = rec.meetingID {
            savedID = id
            savedGeneration += 1
            let g = savedGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { if self.savedGeneration == g { self.dismissSaved() } }
            DispatchQueue.main.async { self.place(topRight: NSPoint(x: self.panel.frame.maxX, y: self.panel.frame.maxY)) }
        }
        wasBusy = busy
        guard Settings.shared.showCallPill, busy || savedID != nil, !Settings.snapshotMode else { panel.orderOut(nil); return }
        if !panel.isVisible {
            let d = UserDefaults.standard
            let corner = d.object(forKey: "callPillRight") == nil ? nil
                : NSPoint(x: d.double(forKey: "callPillRight"), y: d.double(forKey: "callPillTop"))
            place(topRight: corner)
            panel.orderFrontRegardless()
        }
    }

    /// Switches between the strip and the small button, keeping the top-right corner where it was.
    func setMini(_ on: Bool) {
        guard on != mini else { return }
        let corner = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
        mini = on
        UserDefaults.standard.set(on, forKey: "callPillMini")
        panel.isMovableByWindowBackground = !on
        DispatchQueue.main.async { self.place(topRight: corner) }   // after SwiftUI swaps the view
    }

    func setTall(_ on: Bool) {
        guard on != tall else { return }
        let corner = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
        tall = on
        UserDefaults.standard.set(on, forKey: "callPillTall")
        DispatchQueue.main.async { self.place(topRight: corner) }
    }

    /// The small button was dragged: tuck it against the side of the screen if it was let go close to it.
    func droppedMini() {
        guard let v = screen(for: panel.frame)?.visibleFrame else { return }
        var f = panel.frame
        if f.minX - v.minX < 40 { f.origin.x = v.minX }
        else if v.maxX - f.maxX < 40 { f.origin.x = v.maxX - f.width }
        place(topRight: NSPoint(x: f.maxX, y: f.maxY))
    }

    private func screen(for r: NSRect) -> NSScreen? {
        NSScreen.screens.max { $0.frame.intersection(r).width * $0.frame.intersection(r).height < $1.frame.intersection(r).width * $1.frame.intersection(r).height }
            .flatMap { $0.frame.intersects(r) ? $0 : nil }
    }

    /// Sizes the panel to its content with its top-right corner at `topRight` (default: top right of
    /// the main screen), kept fully on a connected screen.
    private func place(topRight: NSPoint?) {
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let main = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        var corner = topRight ?? NSPoint(x: main.maxX - 4, y: main.maxY - 4)
        let probe = NSRect(x: corner.x - size.width, y: corner.y - size.height, width: size.width, height: size.height)
        let v = screen(for: probe)?.visibleFrame ?? main
        corner.x = min(max(corner.x, v.minX + size.width), v.maxX)
        corner.y = min(max(corner.y, v.minY + size.height), v.maxY)
        placed = false
        panel.setFrame(NSRect(x: corner.x - size.width, y: corner.y - size.height, width: size.width, height: size.height), display: true)
        placed = true
        save()
    }

    private func save() {
        UserDefaults.standard.set(Double(panel.frame.maxX), forKey: "callPillRight")
        UserDefaults.standard.set(Double(panel.frame.maxY), forKey: "callPillTop")
    }

    func windowDidMove(_ n: Notification) { if placed { save() } }

    func openMeeting() {
        UIState.shared.tab = .meetings
        UIState.shared.meetingID = savedID ?? MeetingRecorder.shared.meetingID
        delegate.openWindow()
        if savedID != nil { dismissSaved() }
    }

    func dismissSaved() {
        savedID = nil
        savedGeneration += 1
        update()
    }
}

// MARK: Meetings tab

struct RecordButton: View {
    @ObservedObject var rec = MeetingRecorder.shared
    @ObservedObject var store = MeetingStore.shared
    var body: some View {
        if rec.isRecording {
            Button(action: { rec.stop() }) {
                HStack(spacing: 7) {
                    Image(systemName: "stop.fill").font(.system(size: 10))
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text("Stop · \(clock(store.meetings.first(where: { $0.id == rec.meetingID })?.duration ?? 0))").monospacedDigit()
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(Capsule().fill(Brand.recording))
            }
            .buttonStyle(.plain).foregroundStyle(.white)
        } else if rec.finishing {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Finishing transcript…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        } else {
            Button(action: {
                rec.start(app: nil)
                UIState.shared.meetingID = rec.meetingID
            }) {
                HStack(spacing: 7) {
                    Image(systemName: "record.circle").font(.system(size: 12))
                    Text("Record a call")
                }
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(Capsule().fill(Brand.green))
            }
            .buttonStyle(.plain).foregroundStyle(Brand.cream)
        }
    }
}

struct MeetingsView: View {
    @ObservedObject var store = MeetingStore.shared
    @ObservedObject var settings = Settings.shared
    @ObservedObject var rec = MeetingRecorder.shared
    @ObservedObject var ui = UIState.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let id = ui.meetingID, let m = store.meetings.first(where: { $0.id == id }) {
                MeetingDetail(m: m)
            } else {
                list
            }
        }
        .padding(.horizontal, 32).padding(.top, 40).padding(.bottom, 20)
    }

    var list: some View {
        Group {
            HStack(alignment: .bottom) {
                PageHeader(title: "Calls", subtitle: "Recorded and written up on this Mac. Nothing is uploaded.")
                Spacer()
                RecordButton()
            }
            if store.meetings.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "person.2.wave.2").font(.system(size: 30)).foregroundStyle(Brand.accent)
                    Text("No calls yet").font(.headline)
                    Text("Press Record a call, or join a Zoom, Meet, Teams or WhatsApp call and Chinwag will offer to listen in.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
                }
                .frame(maxWidth: .infinity).padding(.top, 60)
                Spacer()
            } else {
                let unnamed = store.meetings.filter { $0.end != nil && CallNaming.source($0) == .app }.count
                if unnamed > 0 && settings.nameCallsFromCalendar && CallCalendar.authorized && !CallCalendar.hasOnlineAccount {
                    AddCalendarCard(unnamed: unnamed)
                }
                if unnamed > 0 && !settings.nameCallsFromCalendar {
                    HStack(spacing: 8) {
                        Image(systemName: "calendar").foregroundStyle(Brand.accent)
                        Text("\(unnamed) \(unnamed == 1 ? "call has" : "calls have") only the app's name. Chinwag can name them after the event in your calendar at the time.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("Use my calendar") { CallNaming.enableCalendar() }.controlSize(.small)
                            .buttonStyle(.borderedProminent).tint(Brand.accent)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Brand.accent.opacity(0.10)))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Brand.accent.opacity(0.45), lineWidth: 1))
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(store.meetings) { m in MeetingRow(m: m, live: rec.isRecording && rec.meetingID == m.id) }
                    }
                }
            }
        }
    }
}

struct MeetingRow: View {
    let m: Meeting
    let live: Bool
    var body: some View {
        Button(action: { UIState.shared.meetingID = m.id }) {
            HStack(spacing: 12) {
                Image(systemName: live ? "record.circle.fill" : "person.2.wave.2")
                    .foregroundStyle(live ? AnyShapeStyle(Brand.recording) : AnyShapeStyle(Brand.accent)).frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(m.title).font(.system(size: 13, weight: .semibold))
                    Text(live ? "Recording now" : "\(m.start.formatted(date: .abbreviated, time: .shortened)) · \(clock(m.duration)) · \(m.words) words")
                        .font(Brand.mono).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            .card(10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct MeetingDetail: View {
    let m: Meeting
    @ObservedObject var rec = MeetingRecorder.shared
    @ObservedObject var ui = UIState.shared
    @ObservedObject var player = LinePlayer.shared
    @StateObject private var spot = CheckSpot()   // where "Next" last jumped to

    /// Flags that fall after the previous line and up to this one.
    func marks(before l: MeetingLine) -> [Meeting.Mark] {
        guard let all = m.marks, !all.isEmpty, let i = m.lines.firstIndex(where: { $0.id == l.id }) else { return [] }
        let from = i == 0 ? -Double.infinity : m.lines[i - 1].t
        return all.filter { $0.t > from && $0.t <= l.t }.sorted { $0.t < $1.t }
    }

    /// Lines with names or numbers worth checking, in order.
    var toCheck: [MeetingLine] { m.lines.filter { $0.doubts?.contains(where: \.important) == true } }

    var live: Bool { rec.meetingID == m.id && (rec.isRecording || rec.finishing) }
    /// Transcribing again or finding speakers: edits would be overwritten when it finishes.
    var busy: Bool { rec.rerunID == m.id || rec.speakersID == m.id }
    /// Fixing a line's words is safe while speakers are being found (that only sets who said each
    /// line); only transcribing again replaces the lines.
    var canEditText: Bool { !live && rec.rerunID != m.id }
    /// The saved audio can be gone through again to tell the people on the other side apart.
    var canFindSpeakers: Bool {
        !live && rec.rerunID == nil && rec.speakersID == nil && rec.splittingID == nil && !rec.isRecording && !rec.finishing && Speakers.available
            && !CallAudio.files(m.id).isEmpty && m.lines.contains(where: { $0.who == "Them" })
    }

    func askFindSpeakers() {
        let a = NSAlert()
        a.messageText = "Find the speakers again?"
        a.informativeText = "If you know how many people were on the other side, pick the number. It's more accurate than letting Chinwag guess. Speakers are numbered again, and people whose voices Chinwag has learned get their names back."
        let pick = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 200, height: 26))
        pick.addItems(withTitles: ["Let Chinwag decide", "2 people", "3 people", "4 people", "5 people", "6 people"])
        a.accessoryView = pick
        a.addButton(withTitle: "Find speakers"); a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn {
            let i = pick.indexOfSelectedItem
            rec.findSpeakers(m.id, count: i == 0 ? nil : i + 1)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            IconButton(icon: "chevron.left", help: "All calls") { ui.meetingID = nil }
            TextField("Title", text: Binding(get: { m.title }, set: { v in guard v != m.title else { return }; MeetingStore.shared.update(m.id) { $0.title = v; $0.titleBy = CallNaming.Source.you.rawValue } }))
                .textFieldStyle(.plain).font(Brand.serif(24))
            Spacer()
            if live { RecordButton() }
            IconButton(icon: ui.copiedID == m.id ? "checkmark" : "doc.on.doc", help: "Copy transcript") {
                copyToClipboard(m.markdown)
                ui.copiedID = m.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if ui.copiedID == m.id { ui.copiedID = nil } }
            }
            IconButton(icon: "folder", help: "Show the files in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([MeetingStore.shared.markdownURL(m)] + CallAudio.files(m.id))
            }
            if !live && rec.rerunID == nil && rec.speakersID == nil && rec.splittingID == nil && !rec.isRecording && !rec.finishing && !CallAudio.files(m.id).isEmpty {
                IconButton(icon: "arrow.clockwise", help: "Transcribe again from the saved audio") {
                    let a = NSAlert()
                    a.messageText = "Transcribe this call again?"
                    a.informativeText = "Chinwag will go through the saved audio and replace the current transcript. A one-hour call takes a few minutes."
                    a.addButton(withTitle: "Transcribe again"); a.addButton(withTitle: "Cancel")
                    if a.runModal() == .alertFirstButtonReturn { rec.retranscribe(m.id) }
                }
            }
            if !live {
                IconButton(icon: "trash", help: "Delete") {
                    let a = NSAlert()
                    a.messageText = "Delete this transcript?"
                    a.informativeText = "This can't be undone."
                    a.addButton(withTitle: "Delete"); a.addButton(withTitle: "Cancel")
                    if a.runModal() == .alertFirstButtonReturn { ui.meetingID = nil; MeetingStore.shared.delete(m.id) }
                }
            }
        }
        Text("\(m.start.formatted(date: .abbreviated, time: .shortened)) · \(clock(m.duration)) · \(m.words) words")
            .font(Brand.mono).foregroundStyle(.secondary)
        if !live { CallReceipt(m: m) }
        if !live, rec.rerunID != m.id, let r = m.rerunSummary {
            HStack(spacing: 8) {
                Image(systemName: "arrow.clockwise").foregroundStyle(.secondary)
                Text(r).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if MeetingStore.shared.hasPrevious(m.id) && rec.speakersID == nil && rec.splittingID == nil {
                    Button("Restore previous version") {
                        let a = NSAlert()
                        a.messageText = "Restore the previous version of this transcript?"
                        a.informativeText = "The current version is kept as the previous one, so you can switch back."
                        a.addButton(withTitle: "Restore"); a.addButton(withTitle: "Cancel")
                        if a.runModal() == .alertFirstButtonReturn { MeetingStore.shared.restorePrevious(m.id) }
                    }.controlSize(.small)
                }
            }
        }
        if !live, rec.rerunID != m.id, let g = m.gapSummary {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("\(g). The speech engine may have stopped.").font(.caption).foregroundStyle(.secondary)
                if !CallAudio.files(m.id).isEmpty && rec.speakersID == nil && rec.splittingID == nil && !rec.isRecording && !rec.finishing {
                    Button("Transcribe again") { rec.retranscribe(m.id) }.controlSize(.small)
                }
            }
        }
        if !live && !busy && CallNaming.source(m) == .app { NameCallBar(m: m) }
        if rec.speakersID == m.id {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                // About 4 minutes for an hour's call, so say so: a bare spinner looked stuck.
                let mins = max(1, Int((m.lines.last?.last ?? 0) / 60 / 15))
                Text("Finding who's speaking on the other side… this takes about \(mins) minute\(mins == 1 ? "" : "s") for this call.").font(.caption).foregroundStyle(.secondary)
            }
        }
        if rec.checkingID == m.id {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("A second speech engine is listening again, to mark words worth checking…").font(.caption).foregroundStyle(.secondary)
            }
        } else if !live, !toCheck.isEmpty {
            let spots = toCheck
            HStack(spacing: 8) {
                Image(systemName: "ear").foregroundStyle(.orange)
                Text("\(spots.count) \(spots.count == 1 ? "line has a name or number" : "lines have names or numbers") worth checking, marked in orange. Hover over one to see why, click its time to listen, and fix it with the pencil at the end of the line.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Next") {
                    let i = spots.firstIndex { $0.id == spot.at }.map { ($0 + 1) % spots.count } ?? 0
                    spot.at = spots[i].id; spot.jump = spots[i].id
                }.controlSize(.small)
                if canEditText, let l = spots.first(where: { $0.id == spot.at }) {
                    Button("Fix this line…") { askEditLine(m, l) }.controlSize(.small).buttonStyle(.borderedProminent).tint(Brand.accent)
                }
            }
        }
        if rec.splittingID == m.id {
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text("Splitting lines where two people talk without a pause…").font(.caption2).foregroundStyle(.secondary)
            }
        }
        if !live && (m.speakerKeys.count > 1 || canFindSpeakers) {
            HStack(spacing: 8) {
                if m.speakerKeys.count > 1 { SpeakerChips(m: m).disabled(busy).opacity(busy ? 0.5 : 1).fixedSize(horizontal: false, vertical: true) }
                if canFindSpeakers {
                    // Named, next to the speakers, so it's found where it's needed: one "Them" for
                    // a group call means the voices haven't been told apart yet.
                    // Highlighted only until a search has run: after one, a single "Them" is
                    // the answer, not a step left to do.
                    Button { askFindSpeakers() } label: { Label(m.voices == nil ? "Find speakers" : "Find speakers again", systemImage: "person.2") }
                        .buttonStyle(.bordered).controlSize(.small)
                        .tint(m.voices == nil && m.speakerKeys.filter { $0 != "You" }.count <= 1 ? Brand.accent : nil)
                        .help("Go through the saved audio again to tell the people on the other side apart")
                }
                Spacer(minLength: 0)
            }
            if let v = m.voices, rec.speakersID != m.id {
                Text(v <= 1
                     ? "Chinwag heard one voice on the other side, so their lines stay together. Click their name above to rename them. If more people spoke, use Find speakers again and pick how many."
                     : "Chinwag heard \(v) voices on the other side. Click a name above to rename it. Give two the same name if they are one person.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        if !live { CallNotesView(m: m) { t in
            if let l = m.lines.min(by: { abs($0.t - t) < abs($1.t - t) }) { spot.at = l.id; spot.jump = l.id }
        } }
        if busy { Text(rec.rerunID == m.id ? "Editing is paused until this finishes." : "You can fix lines now; changing who said them waits until this finishes.").font(.caption2).foregroundStyle(.tertiary) }
        if rec.rerunID == m.id {
            HStack(spacing: 8) {
                ProgressView(value: rec.rerunProgress).frame(width: 160)
                Text("Transcribing again… \(Int(rec.rerunProgress * 100))%").font(.caption).foregroundStyle(.secondary)
            }
        }
        if live && rec.engineTrouble {
            Text("The speech engine isn't responding, so some lines are missing. Chinwag is restarting it. The audio is still being saved.")
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        if live && rec.stalled && !rec.engineTrouble {
            Text("No new text for a minute, so Chinwag is restarting the speech engine. The audio is saved, and any gaps are filled in from it after the call.")
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        if live && rec.themSilent {
            Text("Chinwag isn't hearing the other side. Check the call's sound is playing through this Mac (not a phone or another device), and that it isn't muted.")
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        if live && !rec.systemAudioOK {
            Text("Chinwag can't hear the computer's audio, so only your side is being captured. Allow it in System Settings → Privacy & Security → Screen & System Audio Recording, then record again.")
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        if live && rec.isRecording { LevelMeters() }
        if m.lines.isEmpty {
            Text(live ? "Listening… text appears a few seconds after someone starts talking." : "Nothing was said in this recording.")
                .font(.callout).foregroundStyle(.secondary).padding(.top, 20)
            if live && rec.isRecording { TalkingRows(m: m, proxy: nil).padding(.top, 6) }
            Spacer()
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(m.lines) { l in
                            ForEach(marks(before: l)) { f in FlagRow(m: m, mark: f, editable: !live) }
                            HStack(alignment: .top, spacing: 10) {
                                if !live && player.canPlay(m.id) {
                                    // Click the time to play from this line on, again to stop.
                                    Button(action: { player.toggle(m, l) }) {
                                        HStack(spacing: 2) {
                                            if player.playing == l.id { Image(systemName: "stop.fill").font(.system(size: 8)) }
                                            Text(clock(l.t)).font(.caption.monospacedDigit())
                                        }
                                        .foregroundStyle(player.playing == l.id ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.tertiary))
                                    }
                                    .buttonStyle(.plain).frame(width: 42, alignment: .leading).padding(.top, 2)
                                    .help(player.playing == l.id ? "Stop" : "Play from this line")
                                } else {
                                    Text(clock(l.t)).font(.caption.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 42, alignment: .leading).padding(.top, 2)
                                }
                                if live || busy {
                                    Text(m.name(l.key)).font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(speakerColor(l.key)).frame(width: 40, alignment: .leading).padding(.top, 1)
                                } else {
                                    SpeakerMenu(m: m, line: l).frame(width: 86, alignment: .leading).padding(.top, 1)
                                }
                                // Grey with a trailing "…" while it is the quick live text.
                                Text(l.draft == true && live ? AttributedString(l.text + " …") : Doubts.styled(l.text, l.doubts)).font(.system(size: 13)).textSelection(.enabled)
                                    .foregroundStyle(l.draft == true && live ? .secondary : .primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, spot.at == l.id || player.playing == l.id ? 4 : 0)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(spot.at == l.id ? Color.orange.opacity(0.12)
                                        : player.playing == l.id ? Brand.accent.opacity(0.16) : .clear))
                                    .help(Doubts.help(l.doubts) ?? "")
                                    .contextMenu {
                                        if !live && player.canPlay(m.id) { Button(player.playing == l.id ? "Stop" : "Listen") { player.toggle(m, l) } }
                                        if canEditText {
                                            Button("Edit text…") { askEditLine(m, l) }
                                            Button("Delete line") { MeetingStore.shared.setText(m.id, line: l.id, "") }
                                        }
                                    }
                                // Right-clicking selectable text shows the system's menu, so editing
                                // has a pencil on every line: faint, and clear on the line under the
                                // pointer, the one being checked or the one playing. (Hover alone
                                // isn't enough: selectable text can swallow it.)
                                if canEditText {
                                    let lit = spot.hover == l.id || spot.at == l.id || player.playing == l.id
                                    Button { askEditLine(m, l) } label: { Image(systemName: "pencil").font(.system(size: 12)) }
                                        .buttonStyle(.plain).foregroundStyle(lit ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.tertiary))
                                        .help("Fix this line").padding(.top, 2)
                                        .opacity(lit ? 1 : 0.55)
                                }
                            }
                            .contentShape(Rectangle())
                            .onHover { h in if h { spot.hover = l.id } else if spot.hover == l.id { spot.hover = nil } }
                            .id(l.id)
                        }
                        ForEach((m.marks ?? []).filter { f in f.t > (m.lines.last?.t ?? 0) }) { f in FlagRow(m: m, mark: f, editable: !live) }
                        if live && rec.isRecording { TalkingRows(m: m, proxy: proxy) }
                        Color.clear.frame(height: 1).id("tail")
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: m.lines.map(\.text.count).reduce(0, +)) { _ in
                    if live { withAnimation { proxy.scrollTo("tail", anchor: .bottom) } }
                }
                .onChange(of: player.advanced) { id in
                    // Follow playback as it moves on to the next line.
                    if let id = id { withAnimation { proxy.scrollTo(id, anchor: .center) }; player.advanced = nil }
                }
                .onChange(of: spot.jump) { id in
                    if let id = id { withAnimation { proxy.scrollTo(id, anchor: .center) }; spot.jump = nil }
                }
            }
        }
    }
}

/// Colour for a speaker: ink-blue for you, terracotta for "Them", and a set of others for Speaker 1, 2…
func speakerColor(_ key: String) -> Color {
    if key == "You" { return Brand.you }
    guard key.hasPrefix("S"), let n = Int(key.dropFirst()) else { return Brand.them }
    let others: [Color] = [Brand.them, Brand.accent, .orange, .purple, .teal, .brown, .indigo, .pink]
    return others[(n - 1) % others.count]
}

/// Lets the user correct what was said on one line. Saving empty text deletes the line.
func askEditLine(_ m: Meeting, _ l: MeetingLine) {
    let a = NSAlert()
    a.messageText = "Edit what \(m.name(l.key)) said"
    let field = NSTextField(wrappingLabelWithString: l.text)
    field.isEditable = true; field.isSelectable = true; field.isBezeled = true; field.drawsBackground = true
    field.frame = NSRect(x: 0, y: 0, width: 380, height: 110)
    a.accessoryView = field
    a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
    a.window.initialFirstResponder = field
    if a.runModal() == .alertFirstButtonReturn { MeetingStore.shared.setText(m.id, line: l.id, field.stringValue) }
}

/// Asks for a new name for a speaker in this call and applies it to all their lines.
func askRename(_ m: Meeting, _ key: String) {
    let a = NSAlert()
    a.messageText = "Rename \(m.name(key))"
    a.informativeText = "Changes every line by \(m.name(key)) in this call. Use a name another speaker already has to merge the two."
    // Type a name, or pick someone named in an earlier call.
    let field = NSComboBox(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
    // People on this call's invite come first.
    let invited = m.unusedInvitees
    field.addItems(withObjectValues: invited + People.shared.names.filter { n in !invited.contains { $0.caseInsensitiveCompare(n) == .orderedSame } })
    field.completes = true
    field.numberOfVisibleItems = 10
    field.stringValue = m.names?[key] ?? m.guesses?[key] ?? ""
    field.placeholderString = m.name(key)
    a.accessoryView = field
    a.addButton(withTitle: "Rename"); a.addButton(withTitle: "Cancel")
    a.window.initialFirstResponder = field
    if a.runModal() == .alertFirstButtonReturn { MeetingStore.shared.rename(m.id, key, to: field.stringValue) }
}

/// Everyone in the call, with how many lines each said. Click a name to rename that speaker.
struct SpeakerChips: View {
    let m: Meeting
    var body: some View {
        // Scrolls sideways when there are more speakers than fit, instead of squashing each one.
        ScrollView(.horizontal, showsIndicators: false) { chips }
    }
    private var chips: some View {
        HStack(spacing: 6) {
            ForEach(m.speakerKeys, id: \.self) { key in
                Button(action: { askRename(m, key) }) {
                    HStack(spacing: 5) {
                        Circle().fill(speakerColor(key)).frame(width: 7, height: 7)
                        Text(m.name(key) + (m.guessed(key) ? "?" : "")).font(.system(size: 11, weight: .semibold)).italic(m.guessed(key))
                        Text("\(m.lines.filter { $0.key == key }.count)").font(.system(size: 10)).foregroundStyle(.tertiary)
                        Image(systemName: "pencil").font(.system(size: 9)).foregroundStyle(.tertiary)
                    }
                    .lineLimit(1).fixedSize()
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain).help(m.guessed(key) ? "Guessed from their voice. Click to confirm or change it." : "Rename \(m.name(key)) everywhere in this call")
            }
        }
    }
}

/// The speaker name on a line. Its menu moves the line to someone else or renames the speaker.
struct SpeakerMenu: View {
    let m: Meeting
    let line: MeetingLine
    var body: some View {
        Menu {
            Section("Who said this line?") {
                ForEach(m.speakerKeys.filter { $0 != line.key }, id: \.self) { key in
                    Button(m.name(key)) { MeetingStore.shared.move(m.id, line: line.id, to: key) }
                }
                if !m.speakerKeys.contains("You") && line.key != "You" {
                    Button(m.name("You")) { MeetingStore.shared.move(m.id, line: line.id, to: "You") }
                }
                Button("New speaker") { MeetingStore.shared.move(m.id, line: line.id, to: MeetingStore.shared.newSpeakerKey(m.id)) }
            }
            Divider()
            if m.guessed(line.key), let g = m.guesses?[line.key] {
                Button("Yes, this is \(g)") { MeetingStore.shared.rename(m.id, line.key, to: g) }
            }
            if line.key != "You" && !m.unusedInvitees.isEmpty {
                Section("Invited to this call") {
                    ForEach(m.unusedInvitees, id: \.self) { n in
                        Button("\(m.name(line.key)) is \(n)") { MeetingStore.shared.rename(m.id, line.key, to: n) }
                    }
                }
            }
            Button("Rename \(m.name(line.key)) everywhere…") { askRename(m, line.key) }
            Divider()
            Button("Edit text…") { askEditLine(m, line) }
            Button("Delete line") { MeetingStore.shared.setText(m.id, line: line.id, "") }
        } label: {
            Text(m.name(line.key) + (m.guessed(line.key) ? "?" : "")).font(.system(size: 12, weight: .bold)).italic(m.guessed(line.key)).foregroundStyle(speakerColor(line.key))
                .lineLimit(1).truncationMode(.tail)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true)
        .help("Change who said this, or rename \(m.name(line.key))")
    }
}

// MARK: Receipts

/// What audio Chinwag still has for a call, in a few words.
func audioKeptText(_ m: Meeting) -> String {
    if CallAudio.files(m.id).isEmpty { return "Audio deleted" }
    switch Settings.shared.callAudioDays {
    case 0: return "Audio kept until written up"
    case -1: return "Audio kept forever"
    default: return "Audio kept \(Settings.shared.callAudioDays) days"
    }
}

/// The dashed line under a call's title: who was on it, how much was said, and that none of it left the Mac.
struct CallReceipt: View {
    let m: Meeting
    var body: some View {
        let n = m.speakerKeys.count
        HStack(spacing: 18) {
            Text(n == 1 ? "1 speaker" : "\(n) speakers")
            Text("\(m.lines.count) lines")
            Text(audioKeptText(m))
            Text("Uploaded: nothing").foregroundStyle(Brand.accent)
        }
        .font(Brand.mono)
        .lineLimit(1)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(Color.secondary.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
    }
}

/// Shown in the call panel's place for a few seconds after a call is written up.
struct CallSavedCard: View {
    let m: Meeting
    func row(_ a: String, _ b: String) -> some View {
        HStack { Text(a); Spacer(); Text(b) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("CALL SAVED").fontWeight(.semibold)
            Rectangle().fill(Color.clear).frame(height: 1)
                .overlay(Rectangle().stroke(Color.gray, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
            row("Length", clock(m.duration))
            row("Speakers", "\(m.speakerKeys.count)")
            row("Words", "\(m.words)")
            row("Uploaded", "0 bytes")
            Rectangle().fill(Brand.ink).frame(height: 1).padding(.top, 2)
            HStack {
                Button("Open notes →") { CallPill.shared.openMeeting() }
                    .buttonStyle(.plain).foregroundStyle(Brand.green).fontWeight(.semibold)
                Spacer()
                Button(action: { CallPill.shared.dismissSaved() }) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                }
                .buttonStyle(.plain).foregroundStyle(Color.gray).help("Close")
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .foregroundStyle(Brand.ink)
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(width: 240)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(red: 0.984, green: 0.98, blue: 0.965)))
        .rotationEffect(.degrees(-1))
        .padding(12)
        .environment(\.colorScheme, .light)
    }
}

/// The line "Next" jumped to in a transcript, and a scroll request.
final class CheckSpot: ObservableObject {
    @Published var at: UUID?
    @Published var jump: UUID?
    @Published var hover: UUID?    // the line under the pointer, which shows its pencil
}

/// A flagged moment in a transcript, with its note. Right-click to add a note or remove it.
struct FlagRow: View {
    let m: Meeting
    let mark: Meeting.Mark
    let editable: Bool
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "flag.fill").font(.system(size: 10)).foregroundStyle(.orange)
            Text("Flagged \(clock(mark.t))").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            if let n = mark.note { Text(n).font(.caption).foregroundStyle(.primary) }
            else if editable { Text("right-click to add a note").font(.caption).foregroundStyle(.tertiary) }
            Spacer()
        }
        .padding(.vertical, 3).padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.08)))
        .contextMenu {
            if editable {
                Button(mark.note == nil ? "Add a note…" : "Edit note…") {
                    let a = NSAlert()
                    a.messageText = "Note for the flag at \(clock(mark.t))"
                    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
                    field.stringValue = mark.note ?? ""
                    field.placeholderString = "What mattered here"
                    a.accessoryView = field
                    a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
                    a.window.initialFirstResponder = field
                    if a.runModal() == .alertFirstButtonReturn { MeetingStore.shared.setMarkNote(m.id, mark.id, field.stringValue) }
                }
                Button("Remove flag") { MeetingStore.shared.removeMark(m.id, mark.id) }
            }
        }
    }
}

/// Notes your AI app saved from this call (decisions, commitments…), each with the words behind it.
struct CallNotesView: View {
    let m: Meeting
    let show: (Double) -> Void
    @ObservedObject var store = NotesStore.shared
    @ObservedObject var ui = UIState.shared
    var body: some View {
        let notes = store.forCall(m.id)
        if !notes.isEmpty {
            DisclosureGroup(isExpanded: Binding(get: { ui.notesOpen }, set: { ui.notesOpen = $0 })) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(notes) { n in row(n, replaced: store.replacedBy[n.id] != nil) }
                }
                .padding(.top, 6)
            } label: {
                Text("Notes from this call · \(notes.count)").font(.system(size: 12, weight: .semibold))
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
        }
    }

    func row(_ n: CallNote, replaced: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(n.kind.uppercased()).font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(Capsule().fill(color(n.kind))).frame(width: 84, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(n.text + (n.owner.map { " · \($0)" } ?? "") + (n.due.map { " · due \($0)" } ?? ""))
                    .font(.system(size: 12)).strikethrough(replaced).foregroundStyle(replaced ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Text("“\(n.quote)”").font(.system(size: 11)).italic().foregroundStyle(.secondary).lineLimit(2)
                    Button(action: { show(n.t) }) { Text("\(n.who), \(clock(n.t))").font(.system(size: 11, weight: .medium)).foregroundStyle(Brand.accent) }
                        .buttonStyle(.plain).help("Show this in the transcript")
                }
                if replaced { Text("Replaced by a later note").font(.system(size: 10)).foregroundStyle(.tertiary) }
            }
            Spacer(minLength: 0)
        }
        .contextMenu {
            Button("Copy") { copyToClipboard("\(n.kind.capitalized): \(n.text)\n“\(n.quote)” (\(n.who), \(clock(n.t)))") }
            Button("Remove note") { store.remove(n) }
        }
        .help("Saved by \(n.by), \(n.created.formatted(date: .abbreviated, time: .shortened)). Right-click to copy or remove.")
    }

    func color(_ kind: String) -> Color {
        switch kind {
        case "decision": return Brand.accent
        case "commitment": return Brand.you
        case "action": return .orange
        case "question": return .purple
        default: return .gray
        }
    }
}

/// Asks who an unnamed call was with: one click on a likely name, a typed title, or the calendar.
struct NameCallBar: View {
    let m: Meeting
    @ObservedObject var settings = Settings.shared
    @StateObject private var box = TypedText()

    /// Names the call after this person, and the one voice on the other side too when it has no name yet.
    func pick(_ name: String) {
        let others = m.speakerKeys.filter { $0 != "You" }
        if others.count == 1, m.names?[others[0]] == nil { MeetingStore.shared.rename(m.id, others[0], to: name) }
        MeetingStore.shared.update(m.id) { $0.title = CallNaming.titleWith([name], app: m.app); $0.titleBy = CallNaming.Source.you.rawValue }
    }

    var body: some View {
        let picks = CallNaming.suggestions(m)
        HStack(spacing: 8) {
            Image(systemName: "person.crop.circle.badge.questionmark").foregroundStyle(Brand.accent)
            Text(picks.isEmpty ? "Who was this call with?" : "Was this call with").font(.caption).foregroundStyle(.secondary)
            ForEach(picks, id: \.self) { n in Button(n) { pick(n) }.controlSize(.small) }
            TextField(picks.isEmpty ? "Name or title" : "someone else?", text: $box.text)
                .textFieldStyle(.roundedBorder).controlSize(.small).frame(maxWidth: 160)
                .onSubmit {
                    let t = box.text.trimmingCharacters(in: .whitespaces)
                    guard !t.isEmpty else { return }
                    // One or two words reads as a person; longer is a title.
                    if t.split(separator: " ").count <= 2 { pick(t) } else { MeetingStore.shared.update(m.id) { $0.title = t; $0.titleBy = CallNaming.Source.you.rawValue } }
                    box.text = ""
                }
            if !settings.nameCallsFromCalendar {
                Button("Use my calendar") { CallNaming.enableCalendar() }.controlSize(.small)
                    .buttonStyle(.borderedProminent).tint(Brand.accent)
                    .help("Name calls after the calendar event at the time, including past calls. Reads your calendars on this Mac.")
            } else if CallCalendar.authorized && !CallCalendar.hasOnlineAccount {
                Button("Add Google calendar…") { NSWorkspace.shared.open(CallCalendar.accountsURL) }.controlSize(.small)
                    .buttonStyle(.borderedProminent).tint(Brand.accent)
                    .help("Your Mac's Calendar has no Google or Outlook calendar, so there's no event to name this call after. Add your account in Internet Accounts with Calendars switched on.")
            }
            Spacer()
            IconButton(icon: "xmark", help: "Keep this title") { MeetingStore.shared.update(m.id) { $0.titleBy = CallNaming.Source.you.rawValue } }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Brand.accent.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Brand.accent.opacity(0.45), lineWidth: 1))
    }
}

/// Text being typed in a view (no @State: this builds without Swift macros).
final class TypedText: ObservableObject { @Published var text = "" }

/// Shown when calendar naming is on but the Mac's Calendar has only local calendars: work
/// meetings live in Google or Outlook, which reach Chinwag once added in Internet Accounts.
/// Chinwag names past calls by itself when the calendars change.
struct AddCalendarCard: View {
    let unnamed: Int
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "calendar.badge.plus").foregroundStyle(Brand.accent)
            Text("\(unnamed) \(unnamed == 1 ? "call has" : "calls have") only the app's name: your Mac's Calendar has no Google or Outlook calendar to match them with. Add your account in Internet Accounts with Calendars on, and Chinwag names them, past calls included.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Add Google calendar…") { NSWorkspace.shared.open(CallCalendar.accountsURL) }.controlSize(.small)
                .buttonStyle(.borderedProminent).tint(Brand.accent)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Brand.accent.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Brand.accent.opacity(0.45), lineWidth: 1))
    }
}
