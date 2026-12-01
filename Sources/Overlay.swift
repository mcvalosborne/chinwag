import AppKit
import SwiftUI
import ApplicationServices

final class OverlayModel: ObservableObject {
    enum Phase { case recording, transcribing, polishing, message(String), result(String) }
    @Published var phase: Phase = .recording
    @Published var levels: [CGFloat] = Array(repeating: 0.04, count: 32)
    @Published var copied = false
    @Published var needsPermission = false   // result card shown because macOS blocked the paste
    var onClose: (() -> Void)?

    func push(_ level: CGFloat) {
        levels.removeFirst()
        levels.append(level)
    }
}

struct OverlayView: View {
    @ObservedObject var m: OverlayModel

    var body: some View {
        Group {
            if case .result(let text) = m.phase {
                ResultCard(m: m, text: text)
            } else {
                pill
            }
        }
        .padding(8) // room for the shadow
        .environment(\.colorScheme, .dark)
    }

    var pill: some View {
        HStack(spacing: 10) {
            switch m.phase {
            case .recording:
                Circle().fill(Brand.recording).frame(width: 8, height: 8)
                HStack(alignment: .center, spacing: 3) {
                    ForEach(m.levels.indices, id: \.self) { i in
                        Capsule().fill(Brand.cream)
                            .frame(width: 3, height: max(3, m.levels[i] * 26))
                    }
                }
                .frame(height: 26)
                .animation(.linear(duration: 0.06), value: m.levels)
            case .transcribing:
                ProgressView().controlSize(.small).tint(.white)
                Text("Transcribing…")
            case .polishing:
                Image(systemName: "sparkles")
                Text("Polishing…")
            case .message(let t):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                Text(t)
            case .result:
                EmptyView()
            }
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(Capsule().fill(Color.black.opacity(0.85)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12)))
    }
}

/// Shown after a paste attempt when no text field was found, or instead of pasting when macOS blocks it.
struct ResultCard: View {
    @ObservedObject var m: OverlayModel
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "text.bubble.fill").foregroundStyle(Brand.cream)
                Text(m.needsPermission ? "Chinwag isn't allowed to paste yet · copied to clipboard"
                                       : "No text field found · tried to paste · copied to clipboard")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(m.needsPermission ? Color.orange : Color.white.opacity(0.55))
                Spacer()
                Button(action: { m.onClose?() }) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain).foregroundStyle(.white.opacity(0.7))
            }
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(.white)
                .lineLimit(10)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(action: {
                    copyToClipboard(text)
                    m.copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { m.onClose?() }
                }) {
                    Label(m.copied ? "Copied" : "Copy", systemImage: m.copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(Brand.cream))
                }
                .buttonStyle(.plain).foregroundStyle(Brand.ink)
                if m.needsPermission {
                    Button(action: {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }) {
                        Text("Allow in Settings").font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Capsule().fill(Color.white.opacity(0.14)))
                    }
                    .buttonStyle(.plain).foregroundStyle(.white)
                }
                Spacer()
                Text("⌘V to paste anywhere · Esc to close")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
            }
        }
        .padding(16)
        .frame(width: 440)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.black.opacity(0.88)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.12)))
    }
}

/// Borderless panels can't take key status by default; the result card needs it for text selection.
final class OverlayPanel: NSPanel {
    /// Only the result card takes key status (for text selection). The live pill must never steal
    /// keyboard focus, or the paste would land in the panel instead of the user's text field.
    var allowKey = false
    override var canBecomeKey: Bool { allowKey }
}

final class Overlay {
    let model = OverlayModel()
    private var generation = 0
    private var escMonitors: [Any] = []
    lazy var host = NSHostingView(rootView: OverlayView(m: model))
    lazy var panel: NSPanel = {
        let p = OverlayPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 60),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.ignoresMouseEvents = false
        p.isMovableByWindowBackground = true   // drag the pill/card anywhere; position is remembered
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.contentView = host
        return p
    }()

    private var positioning = false

    init() {
        model.onClose = { [weak self] in self?.hide() }
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            guard let self = self, !self.positioning else { return }
            // Save the bottom-centre so the pill and the taller card both grow from the same spot.
            let f = self.panel.frame
            UserDefaults.standard.set(f.midX, forKey: "overlayX")
            UserDefaults.standard.set(f.minY, forKey: "overlayY")
        }
    }

    static func resetPosition() {
        UserDefaults.standard.removeObject(forKey: "overlayX")
        UserDefaults.standard.removeObject(forKey: "overlayY")
    }

    private func frame(for size: NSSize) -> NSRect {
        let d = UserDefaults.standard
        if d.object(forKey: "overlayX") != nil {
            let p = NSPoint(x: d.double(forKey: "overlayX"), y: d.double(forKey: "overlayY"))
            let screen = NSScreen.screens.first { NSPointInRect(p, $0.frame) } ?? NSScreen.main
            if let v = screen?.visibleFrame {
                let x = min(max(p.x - size.width / 2, v.minX), v.maxX - size.width)
                let y = min(max(p.y, v.minY), v.maxY - size.height)
                return NSRect(x: x, y: y, width: size.width, height: size.height)
            }
        }
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        let v = screen?.visibleFrame ?? .zero
        return NSRect(x: v.midX - size.width / 2, y: v.minY + 32, width: size.width, height: size.height)
    }

    func show(_ phase: OverlayModel.Phase) {
        DispatchQueue.main.async {
            self.generation += 1
            self.removeEsc()
            if case .recording = phase { self.model.levels = Array(repeating: 0.04, count: 32) }
            self.model.copied = false
            self.model.phase = phase
            let isResult: Bool = { if case .result = phase { return true }; return false }()
            let isMessage: Bool = { if case .message = phase { return true }; return false }()
            guard Settings.shared.showOverlay || isResult || isMessage else { return }
            (self.panel as? OverlayPanel)?.allowKey = isResult
            self.host.layoutSubtreeIfNeeded()
            self.positioning = true
            self.panel.setFrame(self.frame(for: self.host.fittingSize), display: true)
            self.positioning = false
            self.panel.orderFrontRegardless()
            if isResult {
                self.addEsc()
                let g = self.generation
                DispatchQueue.main.asyncAfter(deadline: .now() + 45) { if self.generation == g { self.hide() } }
            }
        }
    }

    func hide(after delay: Double = 0) {
        let g = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard self.generation == g else { return } // a newer state is showing; leave it
            self.removeEsc()
            self.panel.orderOut(nil)
        }
    }

    private func addEsc() {
        let handler: (NSEvent) -> Void = { [weak self] e in if e.keyCode == 53 { self?.hide() } }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handler) { escMonitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { handler($0); return $0 }) { escMonitors.append(m) }
    }

    private func removeEsc() {
        escMonitors.forEach { NSEvent.removeMonitor($0) }
        escMonitors.removeAll()
    }
}

// MARK: Is the cursor in a text field?
enum FocusState { case editable, notEditable, unknown }

/// Electron and Chromium apps build their accessibility tree only when asked, and it takes a moment.
/// Ask when recording starts so the tree is ready by the time we need to know where the cursor is.
func prewarmAccessibility() {
    guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else { return }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
}

func focusedFieldState() -> FocusState {
    guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else { return .unknown }
    // Terminals draw their own text views and don't report them as text fields, but always accept paste.
    let alwaysPaste: Set<String> = ["com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2",
                                    "dev.warp.Warp-Stable", "net.kovidgoyal.kitty", "org.alacritty",
                                    "com.github.wez.wezterm", "co.zeit.hyper"]
    if let id = app.bundleIdentifier, alwaysPaste.contains(id) { return .editable }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    // Electron apps (Slack, Cursor, VS Code…) only build their accessibility tree when asked.
    AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    var focused: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focused)
    if err == .noValue { return .notEditable }        // app has nothing focused (e.g. Finder desktop)
    guard err == .success, let f = focused, CFGetTypeID(f) == AXUIElementGetTypeID() else { return .unknown }
    let el = f as! AXUIElement

    var roleRef: CFTypeRef?
    AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
    let role = roleRef as? String ?? ""
    if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) { return .editable }

    var settable: DarwinBoolean = false
    if AXUIElementIsAttributeSettable(el, kAXSelectedTextRangeAttribute as CFString, &settable) == .success, settable.boolValue {
        return .editable
    }
    var ancestor: CFTypeRef?   // contenteditable areas in browsers
    if AXUIElementCopyAttributeValue(el, "AXEditableAncestor" as CFString, &ancestor) == .success, ancestor != nil {
        return .editable
    }
    return .notEditable
}
