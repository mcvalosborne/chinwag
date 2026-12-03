import EventKit
import Foundation

/// Names a call after the calendar event it belongs to ("Weekly sync with Tom" instead of
/// "Google Meet call"). Off until the user turns it on in Settings, which asks macOS for calendar
/// access. Only the event's title is used, read on this Mac; nothing is sent anywhere.
enum CallCalendar {
    static let store = EKEventStore()
    static var authorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    static func requestAccess(_ done: @escaping (Bool) -> Void) {
        store.requestFullAccessToEvents { ok, _ in DispatchQueue.main.async { done(ok) } }
    }

    /// The event this call most likely belongs to: happening now or starting within 15 minutes,
    /// not all-day. One whose link matches the call app wins, then the one starting nearest now.
    static func eventTitle(at date: Date, app: String?) -> String? {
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
        return best?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
