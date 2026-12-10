import EventKit
import Foundation

/// Names a call after the calendar event it belongs to ("Weekly sync with Tom" instead of
/// "Google Meet call"), and remembers who was invited so the other side can be named. Off until the
/// user turns it on in Settings, which asks macOS for calendar access. Read on this Mac; nothing is
/// sent anywhere.
enum CallCalendar {
    static let store = EKEventStore()
    static var authorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    /// The Mac's Calendar has a Google or Outlook/Exchange account, where most work meetings live
    /// (iCloud and "On My Mac" calendars usually don't hold them). They reach Chinwag through
    /// System Settings → Internet Accounts.
    static var hasOnlineAccount: Bool {
        store.calendars(for: .event).contains { c in
            let t = c.source.title.lowercased()
            return c.source.sourceType == .exchange || t.contains("google") || t.contains("gmail") || t.contains("outlook") || t.contains("office")
        }
    }
    static let accountsURL = URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension")!

    static func requestAccess(_ done: @escaping (Bool) -> Void) {
        store.requestFullAccessToEvents { ok, _ in DispatchQueue.main.async { done(ok) } }
    }

    /// The event this call most likely belongs to: happening now or starting within 15 minutes,
    /// not all-day. One whose link matches the call app wins, then the one starting nearest now.
    /// The matched event's title and the other people invited (not you, not rooms).
    struct Match { var title: String; var invited: [String] }

    static func match(at date: Date, app: String?) -> Match? {
        guard let e = event(at: date, app: app), let title = e.title?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        var seen = Set<String>()
        let invited = (e.attendees ?? []).compactMap { p -> String? in
            guard !p.isCurrentUser, p.participantType == .person || p.participantType == .unknown else { return nil }
            return displayName(p)
        }.filter { seen.insert($0.lowercased()).inserted }
        return Match(title: title, invited: invited)
    }

    /// A participant's name, or one made from their email address ("tom.small@…" → "Tom Small").
    private static func displayName(_ p: EKParticipant) -> String? {
        if let n = p.name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty, !n.contains("@") { return n }
        let n = nameFromEmail(p.url.absoluteString.replacingOccurrences(of: "mailto:", with: ""))
        return n.isEmpty ? nil : n
    }

    /// "tom.small@acme.com" → "Tom Small"; anything without an @ is returned as it is.
    static func nameFromEmail(_ s: String) -> String {
        guard s.contains("@"), let local = s.split(separator: "@").first, !local.isEmpty else { return s }
        return local.split(whereSeparator: { ".-_+".contains($0) }).map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    private static func event(at date: Date, app: String?) -> EKEvent? {
        guard Settings.shared.nameCallsFromCalendar, authorized else { return nil }
        let pred = store.predicateForEvents(withStart: date.addingTimeInterval(-4 * 3600), end: date.addingTimeInterval(15 * 60), calendars: nil)
        let events = store.events(matching: pred).filter {
            !$0.isAllDay && $0.endDate > date.addingTimeInterval(-5 * 60) && $0.startDate < date.addingTimeInterval(15 * 60)
                && $0.endDate.timeIntervalSince($0.startDate) <= 6 * 3600 && !($0.title ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        }
        let host: String? = ["Zoom": "zoom.us", "Google Meet": "meet.google.com", "Microsoft Teams": "teams.microsoft", "Teams": "teams.microsoft",
                             "Slack": "slack.com", "Discord": "discord", "WhatsApp": "whatsapp", "FaceTime": "facetime"][app ?? ""]
        func matches(_ e: EKEvent) -> Bool {
            guard let host else { return false }
            return [e.url?.absoluteString, e.location, e.notes].compactMap { $0 }.joined(separator: " ").lowercased().contains(host)
        }
        let best = events.sorted { a, b in
            let ma = matches(a), mb = matches(b)
            if ma != mb { return ma }
            return abs(a.startDate.timeIntervalSince(date)) < abs(b.startDate.timeIntervalSince(date))
        }.first
        return best
    }
}
