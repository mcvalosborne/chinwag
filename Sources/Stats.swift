import Foundation

/// Daily dictation totals for the time-saved chart: words, seconds spoken and snippet count per day.
/// Kept in stats.json, separate from history, so deleting snippets or turning history off doesn't
/// erase the record. Holds numbers only, never text. Calls aren't counted.
struct DayStats: Codable {
    var words = 0
    var seconds = 0.0
    var snippets = 0
    /// Typing the same words at `Stats.typingWPM`, minus the time spent talking.
    var minutesSaved: Double { max(0, Double(words) / Stats.typingWPM - seconds / 60) }
}

final class Stats: ObservableObject {
    static let shared = Stats()
    static let typingWPM = 40.0   // a typical typing speed
    @Published private(set) var days: [String: DayStats] = [:]
    var readOnly = false
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Chinwag/stats.json")

    private static let keyFormat: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f
    }()
    static func key(_ d: Date) -> String { keyFormat.string(from: d) }

    private init() {
        if Settings.snapshotMode { readOnly = true; return }   // sample screens must never touch the real file
        if let data = try? Data(contentsOf: url), let d = try? JSONDecoder().decode([String: DayStats].self, from: data) {
            days = d
        } else {
            // First run with stats: rebuild the past from whatever history is kept.
            for s in History.shared.items { add(s, to: &days) }
            save()
        }
    }

    private func add(_ s: Snippet, to d: inout [String: DayStats]) {
        let k = Stats.key(s.date)
        d[k, default: DayStats()].words += s.words
        d[k, default: DayStats()].seconds += s.seconds
        d[k, default: DayStats()].snippets += 1
    }

    func record(_ s: Snippet) { add(s, to: &days); save() }

    /// For snapshots: replace the record without saving.
    func setSample(_ d: [String: DayStats]) { readOnly = true; days = d }

    var today: DayStats { days[Stats.key(Date())] ?? DayStats() }
    var totalMinutes: Double { days.values.reduce(0) { $0 + $1.minutesSaved } }

    /// Minutes saved per day for the last `n` days (nil = since the first day on record), oldest first,
    /// with zero for days without dictation.
    func series(days n: Int?) -> [(date: Date, minutes: Double)] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let first = days.keys.compactMap { Stats.keyFormat.date(from: $0) }.min().map { cal.startOfDay(for: $0) } ?? today
        let start = n.map { cal.date(byAdding: .day, value: -($0 - 1), to: today)! } ?? min(first, cal.date(byAdding: .day, value: -6, to: today)!)
        var out: [(Date, Double)] = []
        var d = start
        while d <= today {
            out.append((d, days[Stats.key(d)]?.minutesSaved ?? 0))
            d = cal.date(byAdding: .day, value: 1, to: d)!
        }
        return out
    }

    private func save() {
        guard !readOnly else { return }
        let snapshot = days
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.createDirectory(at: self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(snapshot).write(to: self.url, options: .atomic)
        }
    }

    static func format(_ minutes: Double) -> String {
        let m = Int(minutes.rounded())
        return m < 60 ? "\(m) min" : "\(m / 60) h \(m % 60) min"
    }
}
