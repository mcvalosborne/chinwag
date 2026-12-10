import AppKit
import Foundation

/// Gives calls a title that says who they were with. A call starts as "Google Meet call" unless a
/// calendar event matched when it began. After that, in order of trust:
/// - the title the user typed is never changed by Chinwag;
/// - a title an AI app set (rename_call) or a calendar event's title;
/// - "Google Meet call with Sam", once the other side has names the user gave or confirmed;
/// - the app's default ("Google Meet call").
/// The calendar is checked again at the call's start time after the call, so past calls get named
/// once calendar naming is turned on. Names people greet each other with ("Hi Sam") are only
/// offered as suggestions: a misheard name in a title is worse than no name.
enum CallNaming {
    enum Source: String { case app, names, calendar, ai, you }
    static func rank(_ s: Source) -> Int { [.app: 0, .names: 1, .calendar: 2, .ai: 2, .you: 3][s] ?? 0 }

    /// The default title a call gets from its app.
    static func defaultTitle(app: String?) -> String { app.map { "\($0) call" } ?? "Call" }

    /// Where the call's title came from. Calls from before this was kept: their default title is
    /// "app", anything else was typed (or came from the calendar) and is left alone.
    static func source(_ m: Meeting) -> Source {
        if let s = m.titleBy.flatMap(Source.init(rawValue:)) { return s }
        return m.title == defaultTitle(app: m.app) || m.title == "Call" ? .app : .you
    }

    /// The call still has only its app's name, or a title made from speaker names.
    static func needsName(_ m: Meeting) -> Bool { rank(source(m)) < rank(.calendar) }

    /// Confirmed names of the people on the other side, in the order they first talk.
    static func otherNames(_ m: Meeting) -> [String] {
        var seen = Set<String>()
        return m.speakerKeys.filter { $0 != "You" }.compactMap { m.names?[$0] }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    static func list(_ names: [String]) -> String {
        names.count <= 1 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    static func titleWith(_ names: [String], app: String?) -> String {
        "\(defaultTitle(app: app)) with \(list(Array(names.prefix(3))))\(names.count > 3 ? " and others" : "")"
    }

    /// Sets a better title when one is known and it outranks the current one. Main thread.
    static func apply(_ id: UUID) {
        guard let m = MeetingStore.shared.meetings.first(where: { $0.id == id }), m.end != nil else { return }
        let have = rank(source(m))
        // A title from the calendar follows the calendar: a better event that synced later (or a
        // stricter match) replaces it, and with no event left the call gets its app's name back.
        if source(m) == .calendar && CallCalendar.authorized && Settings.shared.nameCallsFromCalendar {
            let cal = CallCalendar.match(at: m.start, app: m.app)
            guard cal?.title != m.title else { return }
            MeetingStore.shared.update(id) { x in
                x.title = cal?.title ?? defaultTitle(app: x.app)
                x.titleBy = (cal == nil ? Source.app : Source.calendar).rawValue
                if let cal, !cal.invited.isEmpty { x.invited = cal.invited; x.guessFromInvite() }
            }
            debugLog("call \(id.uuidString.prefix(8)) calendar name \(cal == nil ? "cleared" : "updated")")
            if cal == nil { apply(id) }
            return
        }
        if have < rank(.calendar), let cal = CallCalendar.match(at: m.start, app: m.app) {
            MeetingStore.shared.update(id) { x in
                x.title = cal.title; x.titleBy = Source.calendar.rawValue
                if x.invited == nil, !cal.invited.isEmpty { x.invited = cal.invited; x.guessFromInvite() }
            }
            debugLog("call \(id.uuidString.prefix(8)) named from calendar")
            return
        }
        if have <= rank(.names) {
            let names = otherNames(m)
            guard !names.isEmpty else { return }
            let t = titleWith(names, app: m.app)
            if t != m.title { MeetingStore.shared.update(id) { $0.title = t; $0.titleBy = Source.names.rawValue } }
        }
    }

    /// Names every finished call that still needs one (after calendar naming is turned on, and at launch).
    static func applyAll() {
        for m in MeetingStore.shared.meetings where m.end != nil && (needsName(m) || source(m) == .calendar) { apply(m.id) }
    }

    /// Names that might be the other side, for one-click picks: confirmed and guessed speaker
    /// names, the calendar invite, and names said in greetings near the start of the call.
    static func suggestions(_ m: Meeting) -> [String] {
        var out = otherNames(m)
        out += m.speakerKeys.filter { $0 != "You" && m.guessed($0) }.compactMap { m.guesses?[$0] }
        out += m.invited ?? []
        out += greeted(m)
        var seen = Set<String>()
        return out.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.prefix(5).map { $0 }
    }

    /// Names from the first five minutes: someone you greet or thank ("Hi Sam", "thanks, Sarah"),
    /// or someone on the other side introducing themselves ("I'm Sarah", "this is Sarah").
    /// A capitalised word that isn't an everyday word, or a name Chinwag already knows.
    static func greeted(_ m: Meeting) -> [String] {
        let known = Set((People.shared.names + (m.invited ?? [])).flatMap { $0.split(separator: " ").map { $0.lowercased() } })
        let greet = try! NSRegularExpression(pattern: #"\b(?:hi|hey|hello|hiya|morning|afternoon|thanks|thank you|cheers|nice to meet you|good to see you)([,!.]?)\s+([A-Z][a-z]{2,})\b"#, options: [.caseInsensitive])
        let intro = try! NSRegularExpression(pattern: #"\b(?:I'm|I am|this is|my name is|it's)()\s+([A-Z][a-z]{2,})\b"#, options: [])
        let notNames: Set<String> = ["you", "everyone", "everybody", "all", "guys", "team", "folks", "mate", "man", "buddy", "both", "again", "there",
                                     "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december",
                                     "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
        var out: [String] = []
        for l in m.lines where l.t < 300 {
            let rx = l.who == "You" ? greet : intro
            let s = l.text as NSString
            for r in rx.matches(in: l.text, range: NSRange(location: 0, length: s.length)) {
                let w = s.substring(with: r.range(at: 2)), lower = w.lowercased()
                guard w.first?.isUppercase == true, !notNames.contains(lower) else { continue }
                // "Hi Sam" or "Thanks, Sam": a capital there marks a name. After a full stop the
                // word starts a sentence, so it must also not be an everyday word ("Thanks. Great").
                // Checked in lower case: the spell checker accepts names from Contacts when capitalised.
                let sentenceStart = [".", "!"].contains(s.substring(with: r.range(at: 1)))
                if known.contains(lower) || (l.who == "You" && !sentenceStart) || !NameHints.isWord(lower) { out.append(w) }
            }
        }
        return out
    }

    /// Turns on calendar naming (asking macOS for access the first time) and names past calls.
    static func enableCalendar() {
        let on = {
            Settings.shared.nameCallsFromCalendar = true
            applyAll()
            if !CallCalendar.hasOnlineAccount { askForAccount() }
        }
        if CallCalendar.authorized { on(); return }
        CallCalendar.requestAccess { ok in
            if ok { on(); return }
            Settings.shared.nameCallsFromCalendar = false
            let a = NSAlert(); a.messageText = "Chinwag can't see your calendars"
            a.informativeText = "Allow it in System Settings → Privacy & Security → Calendars, then turn this on again."
            a.addButton(withTitle: "Open Settings"); a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn, let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") { NSWorkspace.shared.open(u) }
        }
    }

    /// Calendar access works but the Mac's Calendar has no Google or Outlook account to read.
    static func askForAccount() {
        let a = NSAlert()
        a.messageText = "Add your Google or Outlook calendar to this Mac"
        a.informativeText = "Chinwag reads the calendars in the Mac's Calendar app, which has none from Google or Outlook yet. In System Settings → Internet Accounts, add your Google account and turn on Calendars. Chinwag picks them up straight away, and nothing goes through Chinwag's servers (it has none)."
        a.addButton(withTitle: "Open Internet Accounts"); a.addButton(withTitle: "Later")
        if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(CallCalendar.accountsURL) }
    }
}
