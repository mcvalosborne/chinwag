import Foundation

struct Snippet: Codable, Identifiable, Hashable {
    var id = UUID()
    var date = Date()
    var text: String
    var raw: String
    var seconds: Double      // length of the recording
    var app: String?         // app it was pasted into
    var words: Int { text.split(whereSeparator: { $0.isWhitespace }).count }
}

final class History: ObservableObject {
    static let shared = History()
    @Published var items: [Snippet] = []
    var readOnly = false
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Chinwag/history.json")

    private init() {
        if let data = try? Data(contentsOf: url) {
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            items = (try? dec.decode([Snippet].self, from: data)) ?? []
        }
    }

    func add(_ s: Snippet) {
        items.insert(s, at: 0)
        if items.count > 5000 { items.removeLast(items.count - 5000) }
        save()
    }

    func delete(_ id: UUID) { items.removeAll { $0.id == id }; save() }
    func clear() { items.removeAll(); save() }

    private func save() {
        guard !readOnly else { return }
        let snapshot = items
        DispatchQueue.global(qos: .utility).async {
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            try? FileManager.default.createDirectory(at: self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? enc.encode(snapshot).write(to: self.url, options: .atomic)
        }
    }

    // MARK: Stats
    var today: [Snippet] { items.filter { Calendar.current.isDateInToday($0.date) } }
    var wordsToday: Int { today.reduce(0) { $0 + $1.words } }
    var totalWords: Int { items.reduce(0) { $0 + $1.words } }
    /// Typing at ~40 wpm vs the time actually spent speaking.
    var minutesSaved: Int {
        let typing = Double(totalWords) / 40.0
        let speaking = items.reduce(0) { $0 + $1.seconds } / 60.0
        return max(0, Int((typing - speaking).rounded()))
    }
}
