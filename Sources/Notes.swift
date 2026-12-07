import Foundation

/// Notes from calls: decisions, commitments, actions, open questions and facts, each tied to the
/// words in the transcript that back it up. An AI app the user connected writes them through the
/// MCP server (save_note) and reads them back across calls (list_notes). Chinwag checks every
/// quote against the transcript and refuses a note it can't find, so a note always points at
/// something that was actually said, and when.
///
/// Stored in ~/Library/Application Support/Chinwag/notes.jsonl, one JSON object per line, only ever
/// appended to: a change is a new record with the same id, a removal is a record with
/// "removed": true. A note that replaces an older one (scope or a date changed) keeps the old one,
/// marked as replaced, so "what did we agree, and did it change?" has an answer.
struct CallNote: Codable, Identifiable, Hashable {
    static let kinds = ["decision", "commitment", "action", "question", "fact"]

    var id: String
    var call: UUID
    var kind: String
    var text: String
    var quote: String             // the transcript's own words, as found
    var t: Double                 // where the quote starts, seconds from the start of the call
    var who: String               // who said it (the speaker's name when saved)
    var owner: String?            // who is on the hook, only if said
    var due: String?              // when, only if said
    var replaces: String?         // the id of an older note this one updates
    var created: Date
    var by: String                // what wrote it ("Claude", "your AI app"…)
    var removed: Bool?
}

enum Notes {
    static var file: URL { MCPServer.dir.appendingPathComponent("notes.jsonl") }

    /// Every current note (the last record for each id, not removed), oldest first.
    static func all() -> [CallNote] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        var byID: [String: CallNote] = [:]
        var order: [String] = []
        for line in text.split(separator: "\n") {
            guard let n = try? dec.decode(CallNote.self, from: Data(line.utf8)) else { continue }
            if byID[n.id] == nil { order.append(n.id) }
            byID[n.id] = n
        }
        return order.compactMap { byID[$0] }.filter { $0.removed != true }
    }

    /// Ids of notes a newer note replaces, with the id of the newer one.
    static func replaced(_ notes: [CallNote]) -> [String: String] {
        var out: [String: String] = [:]
        for n in notes { if let old = n.replaces { out[old] = n.id } }
        return out
    }

    static func append(_ n: CallNote) throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = .sortedKeys
        var data = try enc.encode(n); data.append(0x0A)
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        let h = try FileHandle(forWritingTo: file)
        defer { try? h.close() }
        try h.seekToEnd()
        try h.write(contentsOf: data)
    }

    static func newID() -> String { "n-" + UUID().uuidString.prefix(8).lowercased() }

    /// Where a quote is in a call: the line it starts in, and the words as the transcript has them.
    /// Exact (ignoring case, punctuation and fillers) across up to three neighbouring lines of the
    /// same speaker; or, failing that, at least 85% of the quote's words in order within them.
    static func find(_ quote: String, in m: Meeting) -> (line: MeetingLine, words: String, exact: Bool)? {
        func words(_ s: String) -> [String] { Doubts.norm(s).flatMap(Notes.spellOut).filter { !Doubts.fillers.contains($0) || $0 == "i" || $0 == "a" } }
        let q = words(quote)
        guard q.count >= 2 else { return nil }
        var best: (line: MeetingLine, words: String, score: Double)?
        for (i, l) in m.lines.enumerated() {
            let group = [l] + m.lines[(i + 1)..<min(i + 3, m.lines.count)].filter { $0.key == l.key && $0.t - l.last < 30 }
            let shown = group.flatMap { $0.text.split(separator: " ").map(String.init) }
            var idx: [(n: String, i: Int)] = []
            for (k, w) in shown.enumerated() { for n in words(w) { idx.append((n, k)) } }
            let ws = idx.map(\.n)
            // Exact run.
            if ws.count >= q.count {
                for s in 0...(ws.count - q.count) where Array(ws[s..<(s + q.count)]) == q {
                    let words = shown[idx[s].i...idx[s + q.count - 1].i].joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)
                    // Started in a later line of the group: point at that line.
                    let start = lineIndex(of: idx[s].i, in: group)
                    return (group[start], words, true)
                }
            }
            // Close enough: most of the quote's words in order, in a stretch not much longer than it.
            let ops = Doubts.align(q, ws)
            let same = ops.filter { $0.kind == .equal }
            let score = Double(same.count) / Double(q.count)
            if score >= 0.85, let first = same.first, let last = same.last, last.b.lowerBound - first.b.lowerBound <= Int(Double(q.count) * 1.5),
               score > (best?.score ?? 0) {
                let words = shown[idx[first.b.lowerBound].i...idx[last.b.lowerBound].i].joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)
                best = (group[lineIndex(of: idx[first.b.lowerBound].i, in: group)], words, score)
            }
        }
        return best.map { ($0.line, $0.words, false) }
    }

    /// "it's" → "it is", "don't" → "do not", so a quote matches however it was spelled.
    static func spellOut(_ w: String) -> [String] {
        for (end, full) in [("n't", "not"), ("'re", "are"), ("'m", "am"), ("'ll", "will"), ("'ve", "have"), ("'d", "would"), ("'s", "is")] where w.hasSuffix(end) && w.count > end.count {
            let stem = String(w.dropLast(end.count))
            return [stem == "ca" ? "can" : stem == "wo" ? "will" : stem, full]
        }
        return [w]
    }

    private static func lineIndex(of word: Int, in group: [MeetingLine]) -> Int {
        var n = 0
        for (k, l) in group.enumerated() { n += l.text.split(separator: " ").count; if word < n { return k } }
        return group.count - 1
    }
}

/// The app's view of notes.jsonl. The MCP server writes it from another process, so the app checks
/// the file every few seconds and reloads it when it changed.
final class NotesStore: ObservableObject {
    static let shared = NotesStore()
    /// The latest notes, for writing Markdown copies (read off the main thread).
    static var current: [CallNote] { lock.lock(); defer { lock.unlock() }; return cache }
    private static var cache: [CallNote] = []
    private static let lock = NSLock()
    @Published private(set) var notes: [CallNote] = []
    @Published private(set) var replacedBy: [String: String] = [:]
    private var stamp: Date?
    private var timer: Timer?

    private init() {
        reload(touch: false)
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.reloadIfChanged() }
    }

    func forCall(_ id: UUID) -> [CallNote] { notes.filter { $0.call == id } }

    /// Screenshots: sample notes, no file.
    func setSample(_ n: [CallNote]) { timer?.invalidate(); notes = n; replacedBy = [:] }

    func reloadIfChanged() {
        let m = (try? FileManager.default.attributesOfItem(atPath: Notes.file.path)[.modificationDate]) as? Date
        if m != stamp { reload() }
    }

    func reload(touch: Bool = true) {
        stamp = (try? FileManager.default.attributesOfItem(atPath: Notes.file.path)[.modificationDate]) as? Date
        let old = notes
        notes = Notes.all()
        replacedBy = Notes.replaced(notes)
        NotesStore.lock.lock(); NotesStore.cache = notes; NotesStore.lock.unlock()
        // Keep the Markdown copy of each call whose notes changed in step.
        guard touch else { return }
        let changed = Set(old.map(\.call)).union(notes.map(\.call)).filter { id in old.filter { $0.call == id } != notes.filter { $0.call == id } }
        for id in changed { MeetingStore.shared.touchMarkdown(id) }
    }

    func remove(_ n: CallNote) {
        var gone = n; gone.removed = true; gone.created = Date()
        try? Notes.append(gone)
        reload()
    }
}
