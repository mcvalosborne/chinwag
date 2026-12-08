import AppKit
import SwiftUI
import Charts

// MARK: Brand
/// Colours from the landing pages: bottle green, cream and ink, with ink-blue for you and
/// terracotta for the other side.
enum Brand {
    private static func hex(_ v: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }
    private static func adaptive(_ light: NSColor, _ dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { a in a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
    }
    /// For fills behind cream text: the same green in light and dark mode.
    static let green = Color(nsColor: hex(0x2E6B5C))
    /// For green text and icons: lighter in dark mode so it can be read.
    static let accent = adaptive(hex(0x2E6B5C), hex(0x6FB09C))
    static let cream = Color(nsColor: hex(0xF4F1EA))
    static let ink = Color(nsColor: hex(0x1E1E1E))
    static let recording = Color(nsColor: hex(0xE5372B))
    static let you = adaptive(hex(0x2F5DA8), hex(0x8FB0F0))
    static let them = adaptive(hex(0xB2401E), hex(0xF0A27A))
    /// The floating panels are always dark, whatever the system setting.
    static let youOnDark = Color(nsColor: hex(0x8FB0F0))
    static let themOnDark = Color(nsColor: hex(0xF0A27A))
    static let sidebar = adaptive(hex(0xEFEBE2), hex(0x1B1A18))
    static let canvas = adaptive(hex(0xFAF8F3), hex(0x232220))
    static let card = adaptive(.white, NSColor(white: 1, alpha: 0.055))
    static let cardEdge = adaptive(hex(0xE8E2D6), NSColor(white: 1, alpha: 0.07))
    static let mono = Font.system(size: 11, design: .monospaced)
    static func serif(_ size: CGFloat) -> Font { .system(size: size, weight: .semibold, design: .serif) }
}

extension View {
    /// A card on the window background: white with a thin warm edge (dark grey in dark mode).
    func card(_ radius: CGFloat) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Brand.card))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Brand.cardEdge))
    }
}

/// The Chinwag mark: a face in profile from the nose down, with sound coming from the mouth.
/// Drawn on a 100×100 grid as centre lines; stroke it to use it.
struct ChinwagMark: Shape {
    func path(in r: CGRect) -> Path {
        let k = min(r.width, r.height) / 100
        let ox = r.midX - 50 * k, oy = r.midY - 50 * k
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * k, y: oy + y * k) }
        var path = Path()
        // Nose, lips and chin, facing right.
        path.move(to: p(30, 6))
        path.addCurve(to: p(48, 33), control1: p(34, 16), control2: p(42, 25))
        path.addCurve(to: p(39, 39), control1: p(49, 36), control2: p(44, 38))
        path.addCurve(to: p(45, 47), control1: p(41, 42), control2: p(45, 44))
        path.addCurve(to: p(39, 52), control1: p(43, 49), control2: p(40, 50))
        path.addCurve(to: p(44, 58), control1: p(41, 54), control2: p(44, 55))
        path.addCurve(to: p(38, 64), control1: p(42, 61), control2: p(38, 62))
        path.addCurve(to: p(45, 75), control1: p(40, 67), control2: p(46, 69))
        path.addCurve(to: p(22, 89), control1: p(44, 83), control2: p(36, 88))
        // Three sound waves from the mouth: (start x, top y, bottom y, radius).
        for (x, top, bottom, radius) in [(56.0, 45.0, 59.0, 9.0), (65, 38, 66, 18), (74, 31, 73, 27)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
            let half = (bottom - top) / 2
            let cx = x - (radius * radius - half * half).squareRoot()
            let a = atan2(half, x - cx)
            path.move(to: p(x, top))
            path.addArc(center: p(cx, top + half), radius: radius * k, startAngle: .radians(-a), endAngle: .radians(a), clockwise: false)
        }
        return path
    }
}

struct AppIconView: View {
    var size: CGFloat
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.225, style: .continuous).fill(Brand.green)
            ChinwagMark()
                .stroke(Brand.cream, style: StrokeStyle(lineWidth: size * 0.78 * 0.065, lineCap: .round, lineJoin: .round))
                .frame(width: size * 0.78, height: size * 0.78)
        }
        .frame(width: size, height: size)
    }
}

/// The mark as a menu bar image: black on clear, so macOS tints it for light and dark menu bars.
func chinwagMenuBarImage() -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { r in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        ctx.addPath(ChinwagMark().path(in: r.insetBy(dx: 0.5, dy: 0.5)).cgPath)
        ctx.setLineWidth(1.6); ctx.setLineCap(.round); ctx.setLineJoin(.round)
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.strokePath()
        return true
    }
    img.isTemplate = true
    img.accessibilityDescription = "Chinwag"
    return img
}

/// Screenshots are drawn in a window that is never active, where macOS paints switches grey as if
/// they were off. For screenshots only, draw them in the app's colour instead.
struct SnapshotSwitch: ToggleStyle {
    func makeBody(configuration c: Configuration) -> some View {
        Capsule().fill(c.isOn ? Brand.green : Color.primary.opacity(0.15))
            .frame(width: 38, height: 22)
            .overlay(Circle().fill(Color.white).shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                .padding(2).offset(x: c.isOn ? 8 : -8))
    }
}

extension View {
    @ViewBuilder func appSwitch() -> some View {
        if Settings.snapshotMode { toggleStyle(SnapshotSwitch()) } else { toggleStyle(.switch) }
    }
}

struct Keycap: View {
    enum Style { case light, dark }
    var label: String
    var style: Style = .light
    var body: some View {
        Text(label)
            .font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .foregroundStyle(style == .light ? Brand.ink : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(style == .light ? Brand.cream : Color.primary.opacity(0.08))
                    .shadow(color: .black.opacity(0.25), radius: 0, x: 0, y: 2)
            )
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(style == .light ? 0 : 0.12)))
    }
}

// MARK: Window state
enum Tab: String, CaseIterable, Identifiable {
    case home = "Home", history = "History", meetings = "Calls", vocabulary = "Vocabulary", settings = "Settings"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: return "waveform"
        case .history: return "clock.arrow.circlepath"
        case .meetings: return "person.2.wave.2"
        case .vocabulary: return "character.book.closed"
        case .settings: return "gearshape"
        }
    }
}

final class UIState: ObservableObject {
    static let shared = UIState()
    @Published var tab: Tab = .home
    @Published var search = ""
    @Published var notesOpen = true      // the "Notes from this call" section, open or folded
    @Published var engineReady = false
    @Published var modelProgress: Double?   // first-run download of the speech model, 0–1
    @Published var modelFailed = false
    @Published var axTrusted = true
    @Published var copiedID: UUID?
    @Published var meetingID: UUID?     // meeting open in the Calls tab; nil shows the list
}

func copyToClipboard(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

// MARK: Main window
struct MainView: View {
    @ObservedObject var ui = UIState.shared
    var body: some View {
        HStack(spacing: 0) {
            Sidebar()
            Divider().opacity(0.5)
            Group {
                switch ui.tab {
                case .home: HomeView()
                case .history: HistoryView()
                case .meetings: MeetingsView()
                case .vocabulary: VocabularyView()
                case .settings: SettingsPane()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Brand.canvas)
        }
        .frame(minWidth: 780, idealWidth: 880, maxWidth: .infinity, minHeight: 540, idealHeight: 600, maxHeight: .infinity)
        .tint(Brand.accent)
    }
}

struct Sidebar: View {
    @ObservedObject var ui = UIState.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                ChinwagMark()
                    .stroke(Brand.accent, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                    .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Chinwag").font(Brand.serif(19))
                    Text("Dictation and call notes").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 44).padding(.bottom, 22).padding(.horizontal, 6)

            ForEach(Tab.allCases) { t in SidebarRow(tab: t) }
            Spacer()
            UpdateCard().padding(.bottom, 10)
            ChipInCard()
            EngineStatus().padding(.horizontal, 6).padding(.bottom, 16)
        }
        .padding(.horizontal, 12)
        .frame(width: 210)
        .frame(maxHeight: .infinity)
        .background(Brand.sidebar)
    }
}

struct SidebarRow: View {
    @ObservedObject var ui = UIState.shared
    let tab: Tab
    var body: some View {
        let selected = ui.tab == tab
        Button(action: { ui.tab = tab }) {
            HStack(spacing: 10) {
                Image(systemName: tab.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(selected ? AnyShapeStyle(Brand.cream) : AnyShapeStyle(Brand.accent))
                    .frame(width: 18)
                Text(tab.rawValue).font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? AnyShapeStyle(Brand.cream) : AnyShapeStyle(Color.primary))
                Spacer()
                if tab == .history {
                    Text("\(History.shared.items.count)").font(Brand.mono)
                        .foregroundStyle(selected ? AnyShapeStyle(Brand.cream.opacity(0.75)) : AnyShapeStyle(Color.secondary))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? Brand.green : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()   // the green fill already shows the selected tab; no blue focus ring
    }
}

struct EngineStatus: View {
    @ObservedObject var ui = UIState.shared
    var body: some View {
        if let p = ui.modelProgress {
            VStack(alignment: .leading, spacing: 4) {
                Text("Downloading speech model… \(Int(p * 100))%").font(.caption.weight(.medium))
                ProgressView(value: p).frame(width: 150)
                Text("574 MB, once. Then everything runs on this Mac.").font(.caption2).foregroundStyle(.secondary)
            }
        } else if ui.modelFailed {
            VStack(alignment: .leading, spacing: 4) {
                Text("Couldn't download the speech model").font(.caption.weight(.medium)).foregroundStyle(.orange)
                Button("Try again") { delegate.startServer() }.controlSize(.small)
            }
        } else {
            HStack(spacing: 8) {
                Circle().fill(ui.engineReady ? Brand.accent : Color.orange).frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ui.engineReady ? "Whisper turbo · on this Mac" : "Engine starting…").font(.caption.weight(.medium))
                    Text("Uploaded, ever: \(Net.uploadedText)").font(Brand.mono).foregroundStyle(.secondary)
                        .help("Bytes Chinwag has sent to anything outside this Mac. The speech model download and update checks only receive.")
                }
            }
        }
    }
}

// MARK: Home
struct HomeView: View {
    @ObservedObject var s = Settings.shared
    @ObservedObject var st = Stats.shared
    @ObservedObject var h = History.shared
    @ObservedObject var ui = UIState.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "Dictate anywhere", subtitle: "Talk into any text box. It never leaves this Mac.")
                if !ui.axTrusted { PermissionBanner() }
                SetupNudges()
                hero
                HStack(spacing: 12) {
                    StatCard(value: "\(st.today.words)", label: "Words today", icon: "text.word.spacing")
                    StatCard(value: "\(st.today.snippets)", label: "Snippets today", icon: "text.bubble")
                    StatCard(value: Stats.format(st.today.minutesSaved), label: "Time saved today", icon: "bolt")
                }
                TimeSavedChart()
                HStack {
                    Text("Recent").font(.headline)
                    Spacer()
                    if !h.items.isEmpty {
                        Button("View all") { ui.tab = .history }.buttonStyle(.plain).foregroundStyle(Brand.accent)
                    }
                }
                if h.items.isEmpty {
                    EmptyHistory()
                } else {
                    VStack(spacing: 8) {
                        ForEach(h.items.prefix(3)) { SnippetRow(item: $0) }
                    }
                }
            }
            .padding(.horizontal, 32).padding(.top, 40).padding(.bottom, 28)
        }
    }

    var hero: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Brand.green)
            HeroWave().padding(.trailing, 28).frame(maxWidth: .infinity, alignment: .trailing)
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Text(s.recordMode == "toggle" ? "Press" : "Hold").font(Brand.serif(24))
                    Keycap(label: s.hotkeyDisplay)
                    Text("to talk").font(Brand.serif(24))
                }
                Text(s.recordMode == "toggle" ? "Press once to start, press again to stop and paste."
                     : s.recordMode == "hold" ? "Release to paste."
                     : "Release to paste. Tap once to go hands-free, tap again to stop.")
                    .font(.system(size: 13)).opacity(0.9)
                if let hf = s.handsFreeDisplay {
                    Text("Or press \(hf) to start and stop without holding.")
                        .font(.system(size: 13)).opacity(0.9)
                }
            }
            .foregroundStyle(Brand.cream)
            .padding(26)
        }
        .frame(minHeight: 128)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct PermissionBanner: View {
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Chinwag can't paste yet").font(.system(size: 13, weight: .semibold))
                Text("Turn on Chinwag in Privacy & Security → Accessibility, then quit and reopen Chinwag.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
            .controlSize(.small)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.orange.opacity(0.12)))
    }
}

struct HeroWave: View {
    var body: some View {
        let heights: [CGFloat] = [14, 26, 40, 22, 52, 34, 62, 30, 46, 20, 36, 16, 28, 12]
        HStack(spacing: 5) {
            ForEach(heights.indices, id: \.self) { i in
                Capsule().fill(Brand.cream.opacity(0.25)).frame(width: 5, height: heights[i])
            }
        }
    }
}

struct PageHeader: View {
    var title: String
    var subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(Brand.serif(28))
            Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
        }
    }
}

/// Bar chart of minutes saved per day, with a range picker. Hover a bar for that day's figure.
final class ChartUI: ObservableObject {
    @Published var range = 30          // days; 0 = everything on record
    @Published var hovered: Date?
}

struct TimeSavedChart: View {
    @ObservedObject var st = Stats.shared
    @StateObject private var c = ChartUI()

    var body: some View {
        let range = c.range, hovered = c.hovered
        let pts = st.series(days: range == 0 ? nil : range)
        let total = pts.reduce(0) { $0 + $1.minutes }
        let picked = hovered.flatMap { h in pts.first { Calendar.current.isDate($0.date, inSameDayAs: h) } }
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Time saved vs typing").font(.headline)
                    Text(picked.map { "\(Stats.format($0.minutes)) on \($0.date.formatted(.dateTime.weekday(.abbreviated).day().month()))" }
                         ?? "\(Stats.format(total)) \(range == 0 ? "in total" : "in the last \(range) days")")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                RangePicker(selection: $c.range)
            }
            Chart(pts, id: \.date) { p in
                BarMark(x: .value("Day", p.date, unit: .day), y: .value("Minutes", p.minutes))
                    .foregroundStyle(picked == nil || Calendar.current.isDate(p.date, inSameDayAs: picked!.date) ? Brand.accent : Brand.accent.opacity(0.35))
                    .cornerRadius(2)
            }
            .chartXSelection(value: $c.hovered)
            .chartYAxis {
                AxisMarks(position: .leading) { v in
                    AxisGridLine()
                    AxisValueLabel { if let m = v.as(Double.self) { Text("\(Int(m))m").font(.caption2) } }
                }
            }
            .frame(height: 150)
            .overlay {
                if total == 0 {
                    Text("Dictate something and your time saved shows up here.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Typing at \(Int(Stats.typingWPM)) words a minute, minus the time spent talking. Dictation only, not calls.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(16)
        .card(14)
    }
}

/// Week / Month / 3 months / All, drawn in the app's own style (the system segmented control
/// picked up the green tint at the wrong size).
struct RangePicker: View {
    @Binding var selection: Int
    let options: [(String, Int)] = [("Week", 7), ("Month", 30), ("3 months", 90), ("All", 0)]
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.1) { o in
                let on = selection == o.1
                Button { selection = o.1 } label: {
                    Text(o.0).font(.caption.weight(on ? .semibold : .regular))
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .foregroundStyle(on ? AnyShapeStyle(Brand.cream) : AnyShapeStyle(Color.secondary))
                        .background(Capsule().fill(on ? Brand.green : Color.clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain).focusEffectDisabled()
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
    }
}

struct StatCard: View {
    var value: String
    var label: String
    var icon: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(Brand.accent)
            Text(value).font(Brand.serif(24).monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(14)
    }
}

struct EmptyHistory: View {
    @ObservedObject var s = Settings.shared
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.badge.mic").font(.system(size: 28)).foregroundStyle(Brand.accent)
            Text("Nothing yet").font(.headline)
            Text("Hold \(s.hotkeyDisplay) in any app and start talking. Your snippets show up here.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 36)
        .card(14)
    }
}

struct SnippetRow: View {
    @ObservedObject var ui = UIState.shared
    let item: Snippet
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.date, format: .dateTime.hour().minute()).font(Brand.mono).foregroundStyle(.secondary)
                if let app = item.app {
                    Text(app).font(.caption2.weight(.medium)).lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
            }
            .frame(width: 84, alignment: .leading)
            Text(item.text).font(.system(size: 13)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 4) {
                IconButton(icon: ui.copiedID == item.id ? "checkmark" : "doc.on.doc", help: "Copy") {
                    copyToClipboard(item.text)
                    ui.copiedID = item.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if ui.copiedID == item.id { ui.copiedID = nil } }
                }
                IconButton(icon: "trash", help: "Delete") { History.shared.delete(item.id) }
            }
        }
        .padding(14)
        .card(12)
    }
}

struct IconButton: View {
    var icon: String
    var help: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 12, weight: .medium))
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
        }
        .buttonStyle(.plain).foregroundStyle(.secondary).help(help)
    }
}

// MARK: History
struct HistoryView: View {
    @ObservedObject var h = History.shared
    @ObservedObject var ui = UIState.shared

    var filtered: [Snippet] {
        let q = ui.search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? h.items : h.items.filter { $0.text.localizedCaseInsensitiveContains(q) }
    }

    var groups: [(String, [Snippet])] {
        let cal = Calendar.current
        var out: [(String, [Snippet])] = []
        for item in filtered {
            let label: String
            if cal.isDateInToday(item.date) { label = "Today" }
            else if cal.isDateInYesterday(item.date) { label = "Yesterday" }
            else { label = item.date.formatted(.dateTime.weekday(.wide).day().month(.wide)) }
            if out.last?.0 == label { out[out.count - 1].1.append(item) } else { out.append((label, [item])) }
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .bottom) {
                PageHeader(title: "History", subtitle: "\(h.items.count) snippets · \(h.totalWords) words")
                Spacer()
                if !h.items.isEmpty {
                    Button("Clear all") { confirmClear() }.buttonStyle(.bordered).controlSize(.small)
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search snippets", text: $ui.search).textFieldStyle(.plain)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .card(10)

            if h.items.isEmpty {
                EmptyHistory()
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(groups, id: \.0) { g in
                            Text(g.0.uppercased()).font(.caption2.weight(.semibold)).tracking(0.6)
                                .foregroundStyle(.secondary).padding(.top, 10)
                            ForEach(g.1) { SnippetRow(item: $0) }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 32).padding(.top, 40).padding(.bottom, 20)
    }

    func confirmClear() {
        let a = NSAlert()
        a.messageText = "Delete all \(History.shared.items.count) snippets?"
        a.informativeText = "This can't be undone."
        a.addButton(withTitle: "Delete all")
        a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { History.shared.clear() }
    }
}

// MARK: Vocabulary
struct VocabularyView: View {
    @ObservedObject var s = Settings.shared
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PageHeader(title: "Vocabulary",
                           subtitle: "Names and terms you say often. Chinwag primes the speech model with them, then swaps anything that sounds like them for the right spelling.")
                VStack(spacing: 0) {
                    HStack {
                        Text("WORD").frame(width: 160, alignment: .leading)
                        Text("SOUNDS LIKE  ·  comma-separated")
                        Spacer()
                    }
                    .font(.caption2.weight(.semibold)).tracking(0.5).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    Divider().opacity(0.5)
                    ForEach($s.vocab) { $e in
                        HStack(spacing: 12) {
                            TextField("", text: $e.word, prompt: Text("e.g. GitHub"))
                                .textFieldStyle(.plain).font(.system(size: 13, weight: .semibold)).frame(width: 160)
                            TextField("", text: $e.soundsLike, prompt: Text("e.g. neos, nee oh s"))
                                .textFieldStyle(.plain).font(.system(size: 13))
                            IconButton(icon: "minus", help: "Remove") { s.vocab.removeAll { $0.id == e.id } }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        Divider().opacity(0.35)
                    }
                    Button { s.vocab.append(VocabEntry()) } label: {
                        Label("Add word", systemImage: "plus").font(.system(size: 13, weight: .medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain).foregroundStyle(Brand.accent)
                    .padding(.horizontal, 14).padding(.vertical, 11)
                }
                .card(14)
                Text("Tip: say a word a few times and check History to see how Chinwag hears it, then add that here.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 32).padding(.top, 40).padding(.bottom, 28)
        }
    }
}

// MARK: Settings
struct SettingsPane: View {
    @ObservedObject var s = Settings.shared
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "Settings", subtitle: "Shortcut, cleanup and privacy.")
                SettingsGroup(title: "Shortcut") {
                    SettingRow(title: "Dictation key",
                               detail: "Click, then press one key (like Right ⌥ or fn) or a combo.") {
                        HotkeyRecorder()
                    }
                    Divider().opacity(0.35)
                    SettingRow(title: "Hands-free key (optional)",
                               detail: "A second key that never needs holding: press once to start, press again to stop and paste.") {
                        HotkeyRecorder(slot: 1)
                    }
                    Divider().opacity(0.35)
                    SettingRow(title: "How the dictation key works",
                               detail: s.recordMode == "toggle" ? "Press once to start, press again to stop. No holding."
                                     : s.recordMode == "hold" ? "Records only while the key is held down."
                                     : "Hold to talk and release to stop, or tap quickly to go hands-free.") {
                        Picker("", selection: $s.recordMode) {
                            Text("Hold or tap").tag("smart")
                            Text("Press to start / stop").tag("toggle")
                            Text("Hold only").tag("hold")
                        }.frame(width: 170)
                    }
                    if s.hotkeyMode == "modifier" && s.modKeyCode == 63 {
                        Text("Using fn: set System Settings → Keyboard → “Press 🌐 key to” → Do Nothing.")
                            .font(.caption).foregroundStyle(.orange).padding(.horizontal, 14).padding(.bottom, 10)
                    }
                }
                SettingsGroup(title: "Cleanup") {
                    SettingRow(title: "Remove filler words", detail: "um, uh, erm") { Toggle("", isOn: $s.removeFillers).appSwitch() }
                    Divider().opacity(0.35)
                    SettingRow(title: "AI polish",
                               detail: Polish.available ? "Fixes spelling, grammar and false starts with Apple's on-device model. Free, offline." : "Needs macOS 26+ with Apple Intelligence turned on.") {
                        Toggle("", isOn: $s.aiPolish).appSwitch().disabled(!Polish.available)
                    }
                    Divider().opacity(0.35)
                    SettingRow(title: "Language", detail: "Auto-detect is slightly slower") {
                        Picker("", selection: $s.language) {
                            Text("English").tag("en")
                            Text("Auto-detect").tag("auto")
                        }.frame(width: 140)
                    }
                }
                SettingsGroup(title: "General") {
                    SettingRow(title: "Appearance", detail: nil) {
                        Picker("", selection: $s.appearance) {
                            Text("System").tag("system")
                            Text("Light").tag("light")
                            Text("Dark").tag("dark")
                        }.pickerStyle(.segmented).frame(width: 190)
                    }
                    Divider().opacity(0.35)
                    SettingRow(title: "Show in Dock", detail: "Off = menu bar only") { Toggle("", isOn: $s.showInDock).appSwitch() }
                    Divider().opacity(0.35)
                    SettingRow(title: "Launch at login", detail: nil) { Toggle("", isOn: $s.launchAtLogin).appSwitch() }
                    Divider().opacity(0.35)
                    SettingRow(title: "Show waveform while recording", detail: "Drag it anywhere on screen; it remembers the spot") { Toggle("", isOn: $s.showOverlay).appSwitch() }
                    Divider().opacity(0.35)
                    SettingRow(title: "Microphone", detail: "System default follows the input chosen in macOS Sound settings") {
                        let mics = Mic.inputDevices()
                        Picker("", selection: $s.micDevice) {
                            Text("System default").tag("")
                            ForEach(mics, id: \.uid) { m in Text(m.name).tag(m.uid) }
                            if !s.micDevice.isEmpty && !mics.contains(where: { $0.uid == s.micDevice }) {
                                Text("Saved mic (not connected)").tag(s.micDevice)
                            }
                        }.frame(width: 220)
                    }
                    Divider().opacity(0.35)
                    SettingRow(title: "Keep microphone ready",
                               detail: "Some mics (USB webcams, Bluetooth) take about 1s to wake. Keeping it ready makes recording start instantly. Only the last 0.3s is held in memory until you press the key.") {
                        Picker("", selection: $s.micMode) {
                            Text("Always").tag("always")
                            Text("5 min after use").tag("warm")
                            Text("Off").tag("off")
                        }.frame(width: 150)
                    }
                    Divider().opacity(0.35)
                    SettingRow(title: "Sounds", detail: "A soft tick when recording starts") { Toggle("", isOn: $s.playSounds).appSwitch() }
                }
                SettingsGroup(title: "Calls") {
                    SettingRow(title: "Offer to record calls",
                               detail: "Shows a prompt when Zoom, Meet, Teams, WhatsApp, FaceTime, Slack or Discord starts using the microphone. Nothing is recorded until you press Record.") {
                        Toggle("", isOn: $s.offerCallRecording).appSwitch()
                    }
                    SettingRow(title: "Name calls from your calendar",
                               detail: "Calls are named after the calendar event happening at the time, such as \"Weekly sync\" instead of \"Google Meet call\", past calls included. The people invited are offered as names for the speakers, and on a one-to-one call the other person is named for you. Reads your calendars on this Mac; asks for access the first time.") {
                        Toggle("", isOn: Binding(get: { s.nameCallsFromCalendar }, set: { on in
                            if on { CallNaming.enableCalendar() } else { s.nameCallsFromCalendar = false }
                        })).appSwitch()
                    }
                    SettingRow(title: "Floating call strip",
                               detail: "While a call is recorded, a small strip shows the timer, who is being heard and the latest line. Drag it anywhere.") {
                        Toggle("", isOn: $s.showCallPill).appSwitch()
                    }
                    SettingRow(title: "Remove speaker echo",
                               detail: "When you're on speakers, takes the other side's voice out of your microphone, so it doesn't show up again as your words. Uses the call's own sound as the reference, on this Mac.") {
                        Toggle("", isOn: $s.echoCancel).appSwitch()
                    }
                    SettingRow(title: "Keep call audio",
                               detail: "Saved on this Mac, one file for you and one for the other side, about 30 MB per hour of call. Lets you transcribe a call again if something went wrong.") {
                        Picker("", selection: $s.callAudioDays) {
                            Text("Until transcribed").tag(0)
                            Text("30 days").tag(30)
                            Text("Forever").tag(-1)
                        }.frame(width: 150)
                    }
                    SettingRow(title: "Tell speakers apart",
                               detail: Speakers.available ? "After a call, labels the people on the other side Speaker 1, Speaker 2 and so on. Click a name in the transcript to rename them."
                                                          : "Needs the speaker tools. Run install.sh again to download them (about 70 MB).") {
                        Toggle("", isOn: $s.findSpeakers).appSwitch()
                    }
                    SettingRow(title: "Final pass after each call",
                               detail: "When a call ends, Chinwag goes through the saved audio again, one whole turn at a time, for a cleaner copy than the live text. The live version is kept as the previous version.") {
                        Toggle("", isOn: $s.finalPass).appSwitch()
                    }
                    SecondOpinionRow()
                    SettingRow(title: "Recognise voices",
                               detail: "When you name someone, Chinwag learns their voice and suggests their name in later calls (shown with a ?). Voiceprints stay on this Mac. \(People.shared.all.filter { $0.voice != nil }.count) voices learned.") {
                        HStack(spacing: 8) {
                            Button("Forget voices") {
                                let a = NSAlert()
                                a.messageText = "Forget every learned voice?"
                                a.informativeText = "Names stay in the list. Chinwag stops recognising anyone until you name them again."
                                a.addButton(withTitle: "Forget"); a.addButton(withTitle: "Cancel")
                                if a.runModal() == .alertFirstButtonReturn { People.shared.forgetVoices() }
                            }.controlSize(.small)
                            Toggle("", isOn: $s.recogniseVoices).appSwitch()
                        }
                    }
                }
                SettingsGroup(title: "Connect an AI") {
                    SettingRow(title: "Claude Desktop",
                               detail: "Lets Claude read your calls and dictations when you ask, even during a call. Chinwag still uploads nothing, but the AI app sends what it reads to its own servers.") {
                        Button("Install") {
                            if let url = MCPSetup.desktopExtension, !NSWorkspace.shared.open(url) {
                                let a = NSAlert(); a.messageText = "Claude Desktop isn't installed"
                                a.informativeText = "Get it from claude.ai/download, then click Install again."
                                a.runModal()
                            }
                        }.controlSize(.small).disabled(MCPSetup.desktopExtension == nil)
                    }
                    SettingRow(title: "Claude Code", detail: "Paste the command in Terminal.") {
                        Button("Copy command") { copyToClipboard(MCPSetup.claudeCode) }.controlSize(.small)
                    }
                    SettingRow(title: "Codex and the ChatGPT app's Codex",
                               detail: "Paste the command in Terminal, then start a new Codex session.") {
                        Button("Copy command") { copyToClipboard(MCPSetup.codex) }.controlSize(.small)
                    }
                    SettingRow(title: "Grok Bot and other AI apps with access to your Mac",
                               detail: "Their connectors run on their own computers, so give them this prompt instead. It points them at the transcript files on this Mac.") {
                        Button("Copy prompt") { copyToClipboard(MCPSetup.filesPrompt) }.controlSize(.small)
                    }
                    SettingRow(title: "ChatGPT chat",
                               detail: "ChatGPT's chat can't reach apps on your Mac. Open a call and click Copy transcript, then paste it into ChatGPT.") {
                        Button("Show transcripts") { NSWorkspace.shared.open(MCPServer.dir.appendingPathComponent("meetings")) }.controlSize(.small)
                    }
                    SettingRow(title: "Cursor and others",
                               detail: "Any app that runs local MCP servers. Add this to its MCP settings.") {
                        Button("Copy config") { copyToClipboard(MCPSetup.json) }.controlSize(.small)
                    }
                }
                SettingsGroup(title: "Updates and help") {
                    UpdateSettings()
                }
                SettingsGroup(title: "History") {
                    SettingRow(title: "Keep history", detail: "Saved only on this Mac, in ~/Library/Application Support/Chinwag") {
                        Toggle("", isOn: $s.saveHistory).appSwitch()
                    }
                }
            }
            .padding(.horizontal, 32).padding(.top, 40).padding(.bottom, 28)
        }
    }
}

/// Sidebar card shown while an update is on offer, downloading or failed.
/// Whether to ask for a tip. Nothing about tips is uploaded: after paying, the thanks page on
/// chinwag.uk links to chinwag://chipped-in, which marks this Mac as a supporter.
final class ChipIn: ObservableObject {
    static let shared = ChipIn()
    static let url = URL(string: "https://chinwag.uk/tip")!
    /// Closed with × or "Chip in"; comes back the next time the window opens.
    @Published var dismissed = false
    @Published var supporter = UserDefaults.standard.bool(forKey: "chippedIn") {
        didSet { UserDefaults.standard.set(supporter, forKey: "chippedIn") }
    }
    /// For testing: `defaults write com.mcval.chinwag chipInAlwaysShow -bool true` shows the card even to a supporter.
    var alwaysShow: Bool { UserDefaults.standard.bool(forKey: "chipInAlwaysShow") }

    func handle(_ url: URL) {
        guard url.scheme == "chinwag", url.host == "chipped-in" else { return }
        supporter = true
        let a = NSAlert(); a.messageText = "Thanks for chipping in"
        a.informativeText = "Chinwag won't ask again on this Mac."
        NSApp.activate(ignoringOtherApps: true); a.runModal()
    }
}

/// A small "chip in" card at the bottom of the sidebar. It shows each time the window opens once
/// Chinwag has been used, never alongside the update card, and never once this Mac has chipped in.
struct ChipInCard: View {
    @ObservedObject var history = History.shared
    @ObservedObject var calls = MeetingStore.shared
    @ObservedObject var u = Updater.shared
    @ObservedObject var c = ChipIn.shared
    static var forceShow = false   // snapshot mode
    static var url: URL { ChipIn.url }

    var updateShowing: Bool {
        switch u.state { case .available, .downloading, .installing: return true; default: return false }
    }
    var show: Bool {
        if ChipInCard.forceShow { return true }
        guard !updateShowing, !c.dismissed, c.alwaysShow || !c.supporter else { return false }
        return !history.items.isEmpty || !calls.meetings.isEmpty
    }
    func hide() { withAnimation(.easeOut(duration: 0.2)) { c.dismissed = true } }

    var body: some View {
        if show {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    Text("Enjoying Chinwag?").font(.caption.weight(.semibold))
                    Spacer()
                    Button { hide() } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                            .frame(width: 16, height: 16).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Hide for now")
                }
                Text("It's free. If it saves you a subscription, you can chip in what you like.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Chip in") { NSWorkspace.shared.open(ChipInCard.url); hide() }
                    .buttonStyle(.plain).font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(Brand.green)).foregroundStyle(Brand.cream)
                    .padding(.top, 2)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Brand.card))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Brand.cardEdge))
            .padding(.bottom, 10)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

struct UpdateCard: View {
    @ObservedObject var u = Updater.shared
    var body: some View {
        switch u.state {
        case .available(let r):
            VStack(alignment: .leading, spacing: 6) {
                Text("Chinwag \(r.version) is out").font(.caption.weight(.semibold)).foregroundStyle(Brand.cream)
                Button(u.canInstallInPlace ? "Update and restart" : "Get it") { u.install() }
                    .buttonStyle(.plain).font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(Brand.cream)).foregroundStyle(Brand.ink)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Brand.green))
        case .downloading(let r, let p):
            VStack(alignment: .leading, spacing: 4) {
                Text("Downloading \(r.version)… \(Int(p * 100))%").font(.caption.weight(.medium))
                ProgressView(value: p)
            }.padding(.horizontal, 6)
        case .installing(let r):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking and installing \(r.version)…").font(.caption.weight(.medium))
            }.padding(.horizontal, 6)
        default:
            EmptyView()
        }
    }
}

/// The "Updates and help" rows in Settings.
struct UpdateSettings: View {
    @ObservedObject var u = Updater.shared
    @ObservedObject var s = Settings.shared

    var status: String {
        switch u.state {
        case .checking: return "Checking…"
        case .upToDate: return "You have the latest version."
        case .available(let r): return "Chinwag \(r.version) is available."
        case .downloading(let r, let p): return "Downloading \(r.version)… \(Int(p * 100))%"
        case .installing(let r): return "Checking and installing \(r.version)…"
        case .failed(let why): return why
        case .idle:
            guard let d = u.lastCheck else { return "Not checked yet." }
            return "Last checked \(d.formatted(.relative(presentation: .named)))."
        }
    }

    var body: some View {
        SettingRow(title: "Check for updates automatically",
                   detail: "Once a day Chinwag asks GitHub for the latest version number. Nothing about you or your recordings is sent.") {
            Toggle("", isOn: $s.checkForUpdates).appSwitch()
        }
        Divider().opacity(0.35)
        SettingRow(title: "Chinwag \(Updater.currentVersion)", detail: status) {
            if case .available = u.state {
                Button(u.canInstallInPlace ? "Update and restart" : "Get it") { u.install() }
            } else {
                Button("Check now") { u.check(userInitiated: true) }
                    .disabled(u.state == .checking || u.release != nil)
            }
        }
        if case .available(let r) = u.state, !r.notes.isEmpty {
            Text(r.notes.replacingOccurrences(of: "**", with: ""))
                .font(.caption).foregroundStyle(.secondary).lineLimit(6)
                .padding(.horizontal, 14).padding(.bottom, 10)
        }
        Divider().opacity(0.35)
        SettingRow(title: "Report a problem", detail: "On GitHub (public) or by email to hello@chinwag.uk (private), with your versions filled in.") {
            Button("Report…") { ProblemReport.open() }
        }
        Divider().opacity(0.35)
        SettingRow(title: "Chip in", detail: ChipIn.shared.supporter ? "Thanks for chipping in." : "Chinwag is free. If it saves you a subscription, you can pay what you like.") {
            Button("Chip in…") { NSWorkspace.shared.open(ChipInCard.url) }
        }
    }
}

struct SettingsGroup<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.caption2.weight(.semibold)).tracking(0.6).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) { content }
                .card(14)
        }
    }
}

struct SettingRow<Control: View>: View {
    var title: String
    var detail: String?
    @ViewBuilder var control: Control
    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                if let d = detail { Text(d).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer()
            control.labelsHidden()
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }
}

/// Settings row: a second speech engine double-checks each call and marks words it heard differently.
struct SecondOpinionRow: View {
    @ObservedObject var s = Settings.shared
    @ObservedObject var dl = SecondModelDownload.shared
    var detail: String {
        if !SecondOpinion.hasTool { return "Needs whisper.cpp's parakeet-cli, which comes with Chinwag's installer (or brew install whisper-cpp)." }
        if let p = dl.progress { return "Downloading the second engine… \(Int(p * 100))%" }
        if dl.failed { return "The download didn't finish. Check your connection and try again." }
        let base = "After a call, a second speech engine (NVIDIA Parakeet) listens again, on this Mac. Where it hears a name or number differently, the word is marked so you know where to listen. Run-on lines get its punctuation. No words are changed."
        return SecondOpinion.hasModel ? base : base + " Downloads the engine once (670 MB)."
    }
    var body: some View {
        SettingRow(title: "Double-check names and numbers", detail: detail) {
            if SecondOpinion.hasTool && !SecondOpinion.hasModel && dl.progress == nil {
                Button("Download") { dl.start() }.controlSize(.small).buttonStyle(.borderedProminent).tint(Brand.accent)
            } else {
                Toggle("", isOn: $s.secondOpinion).appSwitch().disabled(!SecondOpinion.available)
            }
        }
    }
}

/// Home card: features worth one click to set up, until each is done or dismissed.
struct SetupNudges: View {
    @ObservedObject var s = Settings.shared
    @ObservedObject var store = MeetingStore.shared
    @ObservedObject var dl = SecondModelDownload.shared
    @ObservedObject var seen = Dismissed.shared

    struct Nudge: Identifiable { let id: String, icon: String, title: String, detail: String, button: String, act: () -> Void }

    var nudges: [Nudge] {
        var out: [Nudge] = []
        let unnamed = store.meetings.filter { $0.end != nil && CallNaming.source($0) == .app }.count
        if !s.nameCallsFromCalendar && !store.meetings.isEmpty {
            out.append(Nudge(id: "calendar", icon: "calendar", title: "Name calls from your calendar",
                             detail: (unnamed > 0 ? "\(unnamed) \(unnamed == 1 ? "call is" : "calls are") called after the app. " : "") + "Chinwag can use the event on your calendar at the time, past calls included.",
                             button: "Use my calendar") { CallNaming.enableCalendar() })
        } else if s.nameCallsFromCalendar && CallCalendar.authorized && !CallCalendar.hasOnlineAccount {
            out.append(Nudge(id: "account", icon: "person.crop.circle.badge.plus", title: "Add your Google or Outlook calendar",
                             detail: "The Mac's Calendar app has none yet, so Chinwag can't see your meetings. Add your account in Internet Accounts and turn on Calendars.",
                             button: "Open Internet Accounts") { NSWorkspace.shared.open(CallCalendar.accountsURL) })
        }
        if SecondOpinion.hasTool && !SecondOpinion.hasModel {
            out.append(Nudge(id: "second", icon: "ear", title: "Double-check names and numbers",
                             detail: dl.progress.map { "Downloading… \(Int($0 * 100))%" } ?? "A second speech engine listens to each call again and marks the names and numbers worth checking. One download, 670 MB.",
                             button: "Download") { dl.start() })
        }
        return out.filter { !seen.ids.contains($0.id) }
    }

    var body: some View {
        if !nudges.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Worth setting up").font(.headline)
                ForEach(nudges) { n in
                    HStack(spacing: 12) {
                        Image(systemName: n.icon).font(.title3).foregroundStyle(Brand.accent).frame(width: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(n.title).font(.callout.weight(.semibold))
                            Text(n.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button(n.button, action: n.act).buttonStyle(.borderedProminent).tint(Brand.accent).disabled(n.id == "second" && dl.progress != nil)
                        IconButton(icon: "xmark", help: "Not now") { seen.add(n.id) }
                    }
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Brand.accent.opacity(0.10)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Brand.accent.opacity(0.45), lineWidth: 1))
        }
    }
}

/// Setup cards the user closed.
final class Dismissed: ObservableObject {
    static let shared = Dismissed()
    @Published private(set) var ids = Set(UserDefaults.standard.stringArray(forKey: "dismissedNudges") ?? [])
    func add(_ id: String) { ids.insert(id); UserDefaults.standard.set(Array(ids), forKey: "dismissedNudges") }
}
