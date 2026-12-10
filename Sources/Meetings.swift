import AVFoundation
import AppKit
import CoreAudio
import ApplicationServices

// MARK: Model + storage

struct MeetingLine: Codable, Identifiable, Hashable {
    var id = UUID()
    var t: Double        // seconds from the start of the call
    var who: String      // "You" (microphone) or "Them" (computer audio)
    var text: String
    var e: Double?       // when the line's last piece ended; set while a long turn grows live
    var draft: Bool?     // true while this is the quick live text, before the cleaner second pass
    var speaker: String? // "S1", "S2"… once the people on the other side are told apart
    var doubts: [Doubt]? // words worth checking: the engine was unsure, or a second engine heard otherwise
    var last: Double { e ?? t }
    /// Who said it: a found speaker, or else "You" / "Them".
    var key: String { speaker ?? who }
}

struct Meeting: Codable, Identifiable, Hashable {
    var id = UUID()
    var start = Date()
    var end: Date?
    var title: String
    var app: String?
    var lines: [MeetingLine] = []
    var file: String     // name of the Markdown copy
    var names: [String: String]?   // speaker key ("S1", "You", "Them") → the name the user gave it
    var guesses: [String: String]? // speaker key → a name Chinwag guessed from the voice, not yet confirmed
    var voices: Int?     // how many voices the last speaker search found on the other side
    var rerun: Rerun?               // the latest "transcribe again", and what came of it
    var invited: [String]?          // other people on the calendar invite (not you), when known
    var checked: Date?              // when a second speech engine went over the call (see SecondOpinion)
    var marks: [Mark]?              // moments the user flagged during the call
    var titleBy: String?            // where the title came from: app, names, calendar, ai, you (see CallNaming)

    /// A moment flagged during the call ("that's important"), with an optional note.
    struct Mark: Codable, Hashable, Identifiable {
        var id = UUID()
        var t: Double          // seconds from the start of the call
        var note: String?
    }

    /// Invited people not already used as a name in this call, for quick picks when renaming.
    var unusedInvitees: [String] {
        let used = Set(speakerKeys.map { name($0).lowercased() })
        return (invited ?? []).filter { !used.contains($0.lowercased()) }
    }
    /// With exactly one other person invited and one voice on the other side, that's who it is.
    /// Kept as a guess (shown with "?") until the user confirms it.
    mutating func guessFromInvite() {
        guard let only = invited, only.count == 1, names?["Them"] == nil, guesses?["Them"] == nil,
              !lines.contains(where: { $0.speaker != nil }) else { return }
        guesses = (guesses ?? [:]).merging(["Them": only[0]]) { a, _ in a }
    }

    /// A "transcribe again" request and its outcome. The new transcript only replaces the old one
    /// when it's about as good or better; the old one is kept as the previous version either way.
    struct Rerun: Codable, Hashable {
        var date: Date
        var by: String                 // "you", "after the call", "your AI app"
        var state: String              // "running", "new", "old", "failed", "busy"
        var before: Score?
        var after: Score?
        var note: String?
    }
    struct Score: Codable, Hashable { var words: Int; var coverage: Double }
    var score: Score { Score(words: words, coverage: coverage) }
    /// Share of the call that has text: the union of every line's span over the call's length.
    var coverage: Double {
        guard duration > 1 else { return lines.isEmpty ? 0 : 1 }
        var covered = 0.0, cursor = 0.0
        for l in lines.sorted(by: { $0.t < $1.t }) {
            let a = max(l.t, cursor), b = max(l.last, l.t + 0.5)
            if b > a { covered += b - a }
            cursor = max(cursor, b)
        }
        return min(1, covered / duration)
    }
    var rerunSummary: String? {
        guard let r = rerun else { return nil }
        let when = r.date.formatted(date: .abbreviated, time: .shortened)
        let nums: String = {
            guard let b = r.before, let a = r.after else { return "" }
            return " (words \(b.words) → \(a.words), text covers \(Int(b.coverage * 100))% → \(Int(a.coverage * 100))% of the call)"
        }()
        switch r.state {
        case "running": return "Being transcribed again (asked by \(r.by), \(when))."
        case "new": return "Transcribed again \(when), asked by \(r.by): the new transcript was kept\(nums). The previous version is saved."
        case "old": return "Transcribed again \(when), asked by \(r.by): the old transcript was kept, because \(r.note ?? "the new one wasn't as good")\(nums)."
        case "busy": return "Couldn't transcribe again \(when): \(r.note ?? "Chinwag was busy")."
        default: return "Transcribing again failed \(when): \(r.note ?? "the speech engine didn't respond"). The transcript was left as it was."
        }
    }

    /// A name guessed from the voice that the user hasn't confirmed.
    func guessed(_ key: String) -> Bool { names?[key] == nil && guesses?[key] != nil }

    /// The name shown for a speaker key: what the user typed, a guess from the voice, or
    /// "Speaker 1", "You", "Them".
    func name(_ key: String) -> String {
        if let n = names?[key], !n.isEmpty { return n }
        if let g = guesses?[key], !g.isEmpty { return g }
        if key.hasPrefix("S"), let n = Int(key.dropFirst()) { return "Speaker \(n)" }
        return key
    }

    /// Every speaker in the call, in the order they first talk.
    var speakerKeys: [String] {
        var seen: [String] = []
        for l in lines where !seen.contains(l.key) { seen.append(l.key) }
        return seen
    }

    var duration: Double { (end ?? Date()).timeIntervalSince(start) }
    /// Stretches of five minutes or more with no text at all, in a finished call: usually the
    /// speech engine stopped, not silence. Long quiet spells do happen, so this is a hint to check.
    var gaps: [(from: Double, to: Double)] {
        guard end != nil, duration > 300 else { return [] }
        var out: [(Double, Double)] = []
        var cursor = 0.0
        for l in lines.sorted(by: { $0.t < $1.t }) {
            if l.t - cursor >= 300 { out.append((cursor, l.t)) }
            cursor = max(cursor, l.last)
        }
        if duration - cursor >= 300 { out.append((cursor, duration)) }
        return out
    }
    var gapSummary: String? {
        let g = gaps
        guard !g.isEmpty else { return nil }
        return "No text for " + g.map { "\(clock($0.from))–\(clock($0.to))" }.joined(separator: ", ") + " of \(clock(duration))"
    }
    var words: Int { lines.reduce(0) { $0 + $1.text.split(whereSeparator: { $0.isWhitespace }).count } }

    var markdown: String {
        var out = "# \(title)\n\n\(start.formatted(date: .abbreviated, time: .shortened)) · \(clock(duration))"
        if let app = app { out += " · \(app)" }
        if let who = invited, !who.isEmpty { out += "\nInvited: " + who.joined(separator: ", ") }
        out += "\n\n"
        var flags = (marks ?? []).sorted { $0.t < $1.t }
        for l in lines {
            while let f = flags.first, f.t <= l.t { out += "> Flagged (\(clock(f.t)))\(f.note.map { ": " + $0 } ?? "")\n\n"; flags.removeFirst() }
            out += "**\(name(l.key))** (\(clock(l.t))): \(l.text)\n\n"
        }
        for f in flags { out += "> Flagged (\(clock(f.t)))\(f.note.map { ": " + $0 } ?? "")\n\n" }
        let notes = NotesStore.current.filter { $0.call == id }
        if !notes.isEmpty {
            let replaced = Notes.replaced(NotesStore.current)
            out += "## Notes\n\n"
            for n in notes {
                out += "- **\(n.kind.capitalized)**: \(n.text)" + (n.owner.map { " (owner: \($0))" } ?? "") + (n.due.map { " (due: \($0))" } ?? "")
                out += (replaced[n.id] != nil ? " *(replaced by a later note)*" : "") + "\n  > \"\(n.quote)\" (\(n.who), \(clock(n.t)))\n"
            }
            out += "\n"
        }
        return out
    }
}

func clock(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
}

/// Calls are stored one per file in ~/Library/Application Support/Chinwag/meetings: a .json the app
/// reads back, and a .md copy any other tool can read. Call audio is kept apart, see CallAudio.
final class MeetingStore: ObservableObject {
    static let shared = MeetingStore()
    @Published var meetings: [Meeting] = []
    var readOnly = false
    /// Calls that were still recording when Chinwag last quit unexpectedly.
    private(set) var cutOff: [UUID] = []
    let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Chinwag/meetings")

    private init() {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var all: [Meeting] = []
        for f in files where f.pathExtension == "json" {
            guard let data = try? Data(contentsOf: f), var m = try? dec.decode(Meeting.self, from: data) else { continue }
            // The app quit mid-call: close the meeting at its last line.
            if m.end == nil { m.end = m.start.addingTimeInterval((m.lines.map(\.last).max() ?? 0) + 5); cutOff.append(m.id) }
            for i in m.lines.indices { m.lines[i].draft = nil }
            if m.rerun?.state == "running" { m.rerun?.state = "failed"; m.rerun?.note = "Chinwag quit before it finished" }
            all.append(m)
        }
        meetings = all.sorted { $0.start > $1.start }
    }

    func add(_ m: Meeting) { meetings.insert(m, at: 0); save(m) }

    /// One earlier version of each call, kept when a "transcribe again" replaces its transcript.
    /// In a subfolder so it's never read as a call of its own.
    func previousURL(_ id: UUID) -> URL { dir.appendingPathComponent("previous/\(id.uuidString).json") }
    func hasPrevious(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: previousURL(id).path) }
    func savePrevious(_ m: Meeting) {
        guard !readOnly else { return }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: previousURL(m.id).deletingLastPathComponent(), withIntermediateDirectories: true)
        try? enc.encode(m).write(to: previousURL(m.id), options: .atomic)
    }
    /// Swaps the call with its previous version, so restoring can itself be undone.
    func restorePrevious(_ id: UUID) {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let cur = meetings.first(where: { $0.id == id }), let data = try? Data(contentsOf: previousURL(id)),
              var old = try? dec.decode(Meeting.self, from: data) else { return }
        savePrevious(cur)
        old.file = cur.file
        old.rerun = cur.rerun.map { var r = $0; r.state = "old"; r.note = "you restored the previous version"; return r }
        update(id) { $0 = old }
    }

    func update(_ id: UUID, _ change: (inout Meeting) -> Void) {
        guard let i = meetings.firstIndex(where: { $0.id == id }) else { return }
        change(&meetings[i])
        save(meetings[i])
    }

    /// Adds a line in time order. If the microphone picked up the other side through the speakers,
    /// the same words arrive as both "You" and "Them"; the "You" copy is dropped.
    func addLine(_ id: UUID, _ line: MeetingLine) {
        update(id) { MeetingStore.insert(line, into: &$0) }
    }

    static func insert(_ line: MeetingLine, into m: inout Meeting) {
        if line.who == "You" {
            if m.lines.contains(where: { $0.who == "Them" && line.t > $0.t - 6 && line.t < $0.last + 6 && isEcho(line.text, of: $0.text) }) { return }
        } else {
            m.lines.removeAll { $0.who == "You" && line.t > $0.t - 6 && line.t < $0.last + 6 && isEcho($0.text, of: line.text) }
        }
        let at = m.lines.firstIndex { $0.t > line.t } ?? m.lines.count
        m.lines.insert(line, at: at)
    }

    /// A long turn arrives in pieces. Each later piece is added to the end of the line it continues.
    /// Returns false if that line is gone, so the caller can start a new one.
    func appendToLine(_ id: UUID, _ lineID: UUID, _ text: String, at t: Double, who: String) -> Bool {
        guard let m = meetings.first(where: { $0.id == id }), let i = m.lines.firstIndex(where: { $0.id == lineID }) else { return false }
        if who == "You", m.lines.contains(where: { $0.who == "Them" && t > $0.t - 6 && t < $0.last + 6 && isEcho(text, of: $0.text) }) { return true }
        update(id) { m in
            if who == "Them" { m.lines.removeAll { $0.who == "You" && t > $0.t - 6 && t < $0.last + 6 && isEcho($0.text, of: text) } }
            guard let i = m.lines.firstIndex(where: { $0.id == lineID }) else { return }
            m.lines[i].text += " " + text
            m.lines[i].e = t
        }
        _ = i
        return true
    }

    /// The second pass over a whole turn is done: swap in its text (if it produced any) and mark the
    /// line as final.
    func finalizeLine(_ id: UUID, _ lineID: UUID, text: String?, doubts: [Doubt]? = nil) {
        update(id) { m in
            guard let i = m.lines.firstIndex(where: { $0.id == lineID }) else { return }
            if let text = text { m.lines[i].text = text; m.lines[i].doubts = (doubts?.isEmpty ?? true) ? nil : doubts }
            m.lines[i].draft = nil
            let l = m.lines[i]
            if l.who == "You" {
                if m.lines.contains(where: { $0.who == "Them" && l.t > $0.t - 6 && l.t < $0.last + 6 && isEcho(l.text, of: $0.text) }) { m.lines.remove(at: i) }
            } else {
                m.lines.removeAll { $0.who == "You" && $0.t > l.t - 6 && $0.t < l.last + 6 && isEcho($0.text, of: l.text) }
            }
        }
    }

    // MARK: Editing a finished transcript

    /// Gives a speaker a name in this call. If another speaker already has that name, the two are
    /// the same person: their lines are merged under the other speaker. An empty name resets it.
    func rename(_ id: UUID, _ key: String, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let before = meetings.first(where: { $0.id == id }) else { return }
        // Where this speaker talks on the other side, to learn their voice from.
        let ranges = before.lines.filter { $0.key == key && $0.who == "Them" }.map { ($0.t, $0.last) }
        if !name.isEmpty {
            People.shared.remember(name)
            if !ranges.isEmpty && Speakers.available && Settings.shared.recogniseVoices {
                MeetingStore.voiceQ.async {
                    guard let clip = CallAudio.load(id, "Them", ranges: ranges), let v = VoicePrint.shared.of(clip) else { return }
                    DispatchQueue.main.async { People.shared.remember(name, voice: v) }
                }
            }
        }
        update(id) { m in
            m.guesses?[key] = nil
            if !name.isEmpty, let other = m.speakerKeys.first(where: { $0 != key && m.name($0).caseInsensitiveCompare(name) == .orderedSame }) {
                for i in m.lines.indices where m.lines[i].key == key { m.lines[i].speaker = other == m.lines[i].who ? nil : other }
                m.names?[key] = nil
                if m.names?[other] == nil { m.names = (m.names ?? [:]).merging([other: name]) { $1 } }
            } else {
                var n = m.names ?? [:]
                n[key] = name.isEmpty ? nil : name
                m.names = n.isEmpty ? nil : n
            }
        }
        CallNaming.apply(id)
    }

    /// Says a single line was said by someone else.
    func move(_ id: UUID, line lineID: UUID, to key: String) {
        update(id) { m in
            guard let i = m.lines.firstIndex(where: { $0.id == lineID }) else { return }
            m.lines[i].speaker = key == m.lines[i].who ? nil : key
        }
    }

    /// A speaker key not used yet in this call ("S4" if there are three).
    func newSpeakerKey(_ id: UUID) -> String {
        let used = meetings.first { $0.id == id }?.lines.compactMap { $0.speaker?.dropFirst() }.compactMap { Int($0) } ?? []
        return "S\((used.max() ?? 0) + 1)"
    }

    /// Replaces a line's text. Empty text deletes the line.
    func setText(_ id: UUID, line lineID: UUID, _ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        update(id) { m in
            guard let i = m.lines.firstIndex(where: { $0.id == lineID }) else { return }
            if text.isEmpty { m.lines.remove(at: i) } else { m.lines[i].text = text; m.lines[i].doubts = nil }   // the user has checked it
        }
    }

    func addMark(_ id: UUID, at t: Double, note: String? = nil) {
        update(id) { m in m.marks = (m.marks ?? []) + [Meeting.Mark(t: max(0, t), note: note)] }
    }

    func setMarkNote(_ id: UUID, _ mark: UUID, _ note: String?) {
        let n = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        update(id) { m in if let i = m.marks?.firstIndex(where: { $0.id == mark }) { m.marks?[i].note = (n?.isEmpty ?? true) ? nil : n } }
    }

    func removeMark(_ id: UUID, _ mark: UUID) {
        update(id) { m in m.marks?.removeAll { $0.id == mark }; if m.marks?.isEmpty == true { m.marks = nil } }
    }

    func clearDrafts(_ id: UUID) {
        guard let m = meetings.first(where: { $0.id == id }), m.lines.contains(where: { $0.draft == true }) else { return }
        update(id) { m in for i in m.lines.indices { m.lines[i].draft = nil } }
    }

    func delete(_ id: UUID) {
        guard let m = meetings.first(where: { $0.id == id }) else { return }
        meetings.removeAll { $0.id == id }
        guard !readOnly else { return }
        // On the save queue, after any save still waiting, so a late save can't bring the call back.
        let dir = self.dir
        saveQ.async {
            self.unsaved[m.id] = nil
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(m.id.uuidString).json"))
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(m.file))
            CallAudio.delete(m.id)
        }
    }

    func markdownURL(_ m: Meeting) -> URL { dir.appendingPathComponent(m.file) }

    /// Writes a call's files again (its notes changed, so its Markdown copy did too).
    func touchMarkdown(_ id: UUID) {
        if let m = meetings.first(where: { $0.id == id }) { save(m) }
    }

    /// Saves run one at a time, in order, on their own queue. A meeting changed several times
    /// before its save runs is written once, at its latest state.
    private let saveQ = DispatchQueue(label: "chinwag.save", qos: .utility)
    /// Learning voices after renames, one at a time.
    static let voiceQ = DispatchQueue(label: "chinwag.voices", qos: .utility)
    private var unsaved: [UUID: Meeting] = [:]   // on saveQ

    private func save(_ m: Meeting) {
        guard !readOnly else { return }
        let dir = self.dir
        saveQ.async { self.unsaved[m.id] = m }
        saveQ.async {
            guard let m = self.unsaved.removeValue(forKey: m.id) else { return }
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? enc.encode(m).write(to: dir.appendingPathComponent("\(m.id.uuidString).json"), options: .atomic)
            try? m.markdown.data(using: .utf8)?.write(to: dir.appendingPathComponent(m.file), options: .atomic)
        }
    }

    /// Waits for every pending save. Called when the app quits.
    func flush() { saveQ.sync {} }
}

private func tokens(_ s: String) -> [String] {
    s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
}

/// True when most of `text`'s words also appear in `other` (same speech heard on both channels).
private func isEcho(_ text: String, of other: String) -> Bool {
    let a = tokens(text)
    guard a.count >= 3 else { return false }
    let b = Set(tokens(other))
    return Double(a.filter { b.contains($0) }.count) / Double(a.count) >= 0.7
}

// MARK: Splitting a channel into spoken turns

/// Watches one audio channel (16 kHz mono) and cuts it into turns and pieces.
/// A *turn* is one stretch of talking, ended by 0.8 s of quiet (or cut at about 20 s). While a turn
/// is still going it is handed out in *pieces* of 4–8 s so text can appear live. When the turn ends
/// its whole audio is handed out once more, for a cleaner second pass.
final class Segmenter {
    private let frame = 1600                 // 100 ms
    private var pending: [Int16] = []
    private var preroll: [[Int16]] = []      // last 300 ms before speech starts
    private var segment: [Int16] = []        // the piece being collected
    private var energy: [Float] = []         // loudness of each 100 ms frame in `segment`
    private var segmentStart = Date()
    private var inSpeech = false
    private var speechFrames = 0
    private var silenceFrames = 0
    private var sinceEmit = 1000             // frames since the last piece was cut
    private var turn: [Int16] = []           // everything in the current turn, gaps included
    private var turnStart = Date()
    private var turnID = UUID()
    private var turnPieces = 0
    private var turnOpen = false
    private var noise: Float = 0.002
    private let floor: Float
    /// Set when replaying saved audio: times are then counted from this date by samples fed,
    /// instead of read from the clock.
    var base: Date?
    private var fed = 0
    private func now() -> Date { base.map { $0.addingTimeInterval(Double(fed) / 16000) } ?? Date() }
    /// A piece of speech: audio, when it started, and the turn it belongs to.
    var onPiece: (([Int16], Date, UUID) -> Void)?
    /// A turn ended: its id, when it started, how many pieces it had, and its whole audio
    /// (empty when the turn was a single piece, which needs no second pass).
    var onTurnEnd: ((UUID, Date, Int, [Int16]) -> Void)?
    /// Called every 100 ms with the loudness and whether someone is speaking.
    var onLevel: ((Float, Bool) -> Void)?

    init(floor: Float) { self.floor = floor }

    func feed(_ samples: [Int16]) {
        pending.append(contentsOf: samples)
        while pending.count >= frame {
            let f = Array(pending[0..<frame])
            pending.removeFirst(frame)
            step(f)
        }
    }

    private func step(_ f: [Int16]) {
        var sum: Float = 0
        for s in f { let v = Float(s) / 32768; sum += v * v }
        let rms = sqrt(sum / Float(f.count))
        fed += f.count
        let loud = rms > max(floor, noise * 3)
        if !loud { noise = 0.95 * noise + 0.05 * rms }
        defer { onLevel?(rms, inSpeech) }

        if !inSpeech {
            sinceEmit += 1
            if loud {
                inSpeech = true
                segment = preroll.flatMap { $0 } + f
                energy = Array(repeating: rms, count: preroll.count + 1)
                segmentStart = now().addingTimeInterval(-Double(segment.count) / 16000)
                speechFrames = 1; silenceFrames = 0
                if turnOpen { turn.append(contentsOf: f) }
                else { turnOpen = true; turnID = UUID(); turnPieces = 0; turn = segment; turnStart = segmentStart }
            } else {
                if turnOpen {
                    turn.append(contentsOf: f)
                    if sinceEmit > 12 { closeTurn(turn) }      // the short pause became a real one
                }
                preroll.append(f)
                if preroll.count > 3 { preroll.removeFirst() }
            }
            return
        }
        segment.append(contentsOf: f)
        turn.append(contentsOf: f)
        energy.append(rms)
        if loud { speechFrames += 1; silenceFrames = 0 } else { silenceFrames += 1 }
        // After 4 s, cut a piece at the next short pause; at 8 s, cut anyway.
        let seconds = segment.count / 16000
        if silenceFrames >= 8 { emitPiece(); closeTurn(turn) }
        else if seconds >= 4 && silenceFrames >= 2 {
            emitPiece()
            if turn.count >= 20 * 16000 { closeTurn(turn) }
        }
        else if seconds >= 8 { split() }
    }

    func flush() {
        if inSpeech { emitPiece() }
        if turnOpen { closeTurn(turn) }
    }

    private func emitPiece() {
        if speechFrames >= 3 { turnPieces += 1; onPiece?(segment, segmentStart, turnID) }
        segment = []; energy = []; preroll = []; inSpeech = false; speechFrames = 0; silenceFrames = 0; sinceEmit = 0
    }

    private func closeTurn(_ audio: [Int16]) {
        if turnPieces > 0 { onTurnEnd?(turnID, turnStart, turnPieces, turnPieces > 1 ? audio : []) }
        turnOpen = false; turn = []; turnPieces = 0
    }

    /// No pause for 8 s (fast talker, or music under the voice): cut at the quietest moment of the
    /// last 2 s, which is most likely between words, and keep the rest for the next piece.
    private func split() {
        let n = energy.count
        var cut = n - 1
        for i in max(1, n - 20)..<n where energy[i] < energy[cut] { cut = i }
        let samples = (cut + 1) * frame
        turnPieces += 1
        onPiece?(Array(segment[0..<samples]), segmentStart, turnID)
        segmentStart = segmentStart.addingTimeInterval(Double(samples) / 16000)
        segment.removeFirst(samples)
        energy.removeFirst(cut + 1)
        speechFrames = max(3, energy.count); silenceFrames = 0
        if turn.count >= 20 * 16000 {
            // Long monologue: finish this turn at the cut and carry the rest into a new one.
            closeTurn(Array(turn.dropLast(segment.count)))
            turnOpen = true; turnID = UUID(); turn = segment; turnStart = segmentStart
        }
    }
}

/// Live loudness of each side, for the meters. Kept apart from MeetingRecorder so ten updates a
/// second redraw only the meters.
final class MeetingLevels: ObservableObject {
    static let shared = MeetingLevels()
    @Published var you: Float = 0
    @Published var them: Float = 0
    @Published var youTalking = false
    @Published var themTalking = false
    func reset() { you = 0; them = 0; youTalking = false; themTalking = false }
}

/// Learns how loud your own voice is at the mic and turns away speech that is much quieter: a
/// radio downstairs or a voice in the next room reaches the mic far weaker than you do.
struct VoiceLevel {
    private var levels: [Float] = []   // loudness of recent pieces that were kept
    private(set) var dropped = 0
    private(set) var kept = 0

    /// Loudness of a piece: the 90th percentile of its 100 ms frames, so pauses don't drag it down.
    static func level(_ s: [Int16]) -> Float {
        var frames: [Float] = []
        var i = 0
        while i + 1600 <= s.count {
            var sum: Float = 0
            for j in i..<(i + 1600) { let v = Float(s[j]) / 32768; sum += v * v }
            frames.append(sqrt(sum / 1600))
            i += 1600
        }
        guard !frames.isEmpty else { return 0 }
        frames.sort()
        return frames[min(frames.count - 1, Int(Double(frames.count) * 0.9))]
    }

    /// Your usual level: a high-ish middle of recent kept pieces, so a quiet first piece can't set it.
    var typical: Float? {
        guard levels.count >= 3 else { return nil }
        let s = levels.sorted()
        return s[Int(Double(s.count - 1) * 0.7)]
    }

    mutating func accept(_ s: [Int16]) -> Bool {
        let l = VoiceLevel.level(s)
        let ok = l >= 0.008 && l >= 0.3 * (typical ?? 0)
        if ok {
            kept += 1
            if s.count >= 16000 { levels.append(l); if levels.count > 30 { levels.removeFirst() } }
        } else { dropped += 1 }
        return ok
    }

    var summary: String {
        String(format: "voice typical=%.4f kept=%d dropped=%d", typical ?? -1, kept, dropped)
    }
}

// MARK: Computer audio (the other side of the call)

/// Captures everything the Mac is playing, using a Core Audio process tap. macOS asks once for the
/// "System Audio Recording" permission.
@available(macOS 14.4, *)
final class SystemAudioTap {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private let ioQueue = DispatchQueue(label: "chinwag.tap", qos: .userInitiated)
    private let onSamples: ([Int16]) -> Void
    private(set) var outputUID = ""

    init(onSamples: @escaping ([Int16]) -> Void) { self.onSamples = onSamples }

    static func defaultOutputUID() -> String? {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id: AudioDeviceID = 0
        var s = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s, &id) == noErr, id != 0 else { return nil }
        return Mic.cfString(id, kAudioDevicePropertyDeviceUID)
    }

    func start() -> Bool {
        guard let uid = SystemAudioTap.defaultOutputUID() else { return false }
        outputUID = uid
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        var err = AudioHardwareCreateProcessTap(desc, &tapID)
        guard err == noErr else { NSLog("Chinwag: tap create failed \(err)"); return false }

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Chinwag call capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        err = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard err == noErr else { NSLog("Chinwag: aggregate create failed \(err)"); stop(); return false }

        var a = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        err = AudioObjectGetPropertyData(tapID, &a, 0, nil, &size, &asbd)
        guard err == noErr, let fmt = AVAudioFormat(streamDescription: &asbd) else { NSLog("Chinwag: tap format failed \(err)"); stop(); return false }
        inFormat = fmt
        converter = AVAudioConverter(from: fmt, to: outFormat)

        err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) { [weak self] _, inInputData, _, _, _ in
            self?.process(inInputData)
        }
        guard err == noErr else { NSLog("Chinwag: io proc failed \(err)"); stop(); return false }
        err = AudioDeviceStart(aggregateID, procID)
        guard err == noErr else { NSLog("Chinwag: tap start failed \(err)"); stop(); return false }
        return true
    }

    private func process(_ list: UnsafePointer<AudioBufferList>) {
        guard let fmt = inFormat, let conv = converter,
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, bufferListNoCopy: list, deallocator: nil), buf.frameLength > 0 else { return }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * 16000 / fmt.sampleRate + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        let n = Int(out.frameLength)
        guard n > 0, let p = out.int16ChannelData?[0] else { return }
        onSamples(Array(UnsafeBufferPointer(start: p, count: n)))
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            if let p = procID { AudioDeviceDestroyIOProcID(aggregateID, p) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown); tapID = AudioObjectID(kAudioObjectUnknown); procID = nil
    }
}

// MARK: Keeping the other side out of the microphone

// MARK: Recording a call

final class MeetingRecorder: ObservableObject {
    static let shared = MeetingRecorder()
    @Published var isRecording = false
    @Published var finishing = false          // call ended; last pieces still being transcribed
    @Published var checkingID: UUID?          // the call a second engine is going over
    @Published var systemAudioOK = true
    @Published private(set) var meetingID: UUID?
    /// The speech engine failed twice in a row during this call.
    @Published var engineTrouble = false
    /// Speech is coming in but no text has come back for a minute (the engine has stalled).
    @Published var stalled = false
    /// The computer's audio is being captured but has been silent since the call started.
    @Published var themSilent = false
    /// The meeting being transcribed again from its saved audio, and how far along (0–1).
    @Published var rerunID: UUID?
    @Published var rerunProgress = 0.0
    /// The meeting whose speakers are being found.
    @Published var speakersID: UUID?
    /// The meeting whose mixed lines are being split after its speakers were found (editing allowed).
    @Published var splittingID: UUID?
    private var failStreak = 0                // main thread
    // Watchdog (main thread): pieces answered since the last text, when text last arrived, and
    // whether anything went wrong, so a call with gaps is transcribed again from its audio.
    private var piecesSinceText = 0
    private var lastTextAt = Date()
    private var failedPieces = 0
    private var stalls = 0
    private var themHeard = false             // on q
    private var watchdog: Timer?
    private(set) var sourceKey: String?       // the call app that triggered the recording, for auto-stop
    var onStateChange: (() -> Void)?

    private struct Job { var samples: [Int16]; var t: Double; var who: String; var turn: UUID; var final: Bool }

    private let q = DispatchQueue(label: "chinwag.meeting")
    private var you = Segmenter(floor: 0.006)   // on q; new for every call
    private var them = Segmenter(floor: 0.002)
    private var accepting = false               // on q: audio is wanted (between start and stop)
    private var drafts: [Job] = []            // live pieces: always done first
    private var finals: [Job] = []            // whole turns, for the second pass
    private var busy = false
    private var draining = false
    private var queueMeetingID: UUID?         // copy of meetingID owned by q
    private var echo: LiveEcho?               // on q: takes the speakers' sound out of the mic
    private var peak: [String: Float] = [:]   // loudest moment per side, for the debug log (on q)
    private var lineFor: [UUID: UUID] = [:]   // turn → its line in the transcript (main thread)
    private var voice = VoiceLevel()          // on q
    private var keptTurns: Set<UUID> = []     // "You" turns with at least one piece loud enough (on q)
    private var audio: [String: CallAudioWriter] = [:]   // each side's audio file (on q)
    private var startDate = Date()
    private var tap: AnyObject?               // only touched on tapQueue
    private var lastOutput: String?           // the output device the call last played on
    private var currentApp: String?           // the call's app, for its remembered echo delay
    /// Starting the tap can wait on the macOS permission prompt, so it never runs on the main thread.
    private let tapQueue = DispatchQueue(label: "chinwag.tap.control")
    private var outputWatch: Timer?

    private init() { wire() }

    /// Hooks the two Segmenters up to the transcription queue.
    private func wire() {
        for (seg, who) in [(you, "You"), (them, "Them")] {
            seg.onPiece = { [weak self] s, d, turn in
                guard let self = self else { return }
                // Quiet, distant speech on the mic (a radio, someone in the next room) is not you.
                if who == "You" { guard self.voice.accept(s) else { return }; self.keptTurns.insert(turn) }
                self.enqueue(Job(samples: s, t: 0, who: who, turn: turn, final: false), d)
            }
            seg.onTurnEnd = { [weak self] turn, d, _, s in
                guard let self = self else { return }
                if who == "You" { guard self.keptTurns.remove(turn) != nil else { return } }
                self.enqueue(Job(samples: s, t: 0, who: who, turn: turn, final: true), d)
            }
            seg.onLevel = { [weak self] rms, talking in
                if let self = self {
                    if rms > (self.peak[who] ?? 0) { self.peak[who] = rms }
                    if who == "Them", rms > 0.0005 { self.themHeard = true }
                }
                DispatchQueue.main.async {
                    let lv = MeetingLevels.shared
                    if who == "You" { lv.you = rms; if lv.youTalking != talking { lv.youTalking = talking } }
                    else { lv.them = rms; if lv.themTalking != talking { lv.themTalking = talking } }
                }
            }
        }
    }

    func start(app: String?, sourceKey: String? = nil) {
        guard !isRecording, !finishing else { return }
        let now = Date()
        let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let cal = CallCalendar.match(at: now, app: app)
        let title = cal?.title ?? CallNaming.defaultTitle(app: app)
        let safe = String(title.map { "/:\\".contains($0) ? "-" : $0 }.prefix(80))
        var m = Meeting(start: now, title: title, app: app, file: "\(stamp.string(from: now)) \(safe).md")
        m.titleBy = (cal == nil ? CallNaming.Source.app : .calendar).rawValue
        if let who = cal?.invited, !who.isEmpty { m.invited = who; m.guessFromInvite() }
        MeetingStore.shared.add(m)
        meetingID = m.id
        self.sourceKey = sourceKey
        startDate = now
        lineFor = [:]
        failStreak = 0; engineTrouble = false
        stalled = false; themSilent = false; piecesSinceText = 0; lastTextAt = now; failedPieces = 0; stalls = 0
        q.sync { themHeard = false }
        let writers = Dictionary(uniqueKeysWithValues: CallAudio.sides.compactMap { w in
            CallAudioWriter(CallAudio.url(m.id, w, "wav"), start: now).map { (w, $0) } })
        q.sync { audio = writers }
        q.sync {
            drafts = []; finals = []; busy = false; draining = false; queueMeetingID = m.id; peak = [:]; voice = VoiceLevel(); keptTurns = []
            // Nothing left over from the last call (a half-open turn, its audio, its clock).
            you = Segmenter(floor: 0.006); them = Segmenter(floor: 0.002); wire()
            accepting = true
        }
        let echoOn = Settings.shared.echoCancel
        currentApp = app
        var output: String?
        if #available(macOS 14.4, *) { output = SystemAudioTap.defaultOutputUID() }
        let track = EchoDelays.track, known = EchoDelays.remembered(output, app: app)
        q.sync { echo = echoOn ? LiveEcho(start: now, delay: known, track: track, queue: q) : nil }
        if echoOn && track { debugLog("live echo tracking, starting delay \(known.map { "\($0 / 16) ms" } ?? "unknown")") }
        Mic.shared.meetingSink = { [weak self] chunk in
            self?.q.async {
                guard let self = self, self.accepting else { return }
                // The file keeps the mic as captured, so a re-transcription can redo the echo removal.
                self.audio["You"]?.write(chunk)
                if let e = self.echo { let c = e.feedMic(chunk); if !c.isEmpty { self.you.feed(c) } } else { self.you.feed(chunk) }
            }
        }
        Mic.shared.setMeeting(true)
        systemAudioOK = true
        tapQueue.async {
            let ok = self.startTap()
            DispatchQueue.main.async { self.systemAudioOK = ok; debugLog("meeting systemAudio=\(ok)") }
        }
        outputWatch = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.followOutputDevice() }
        watchdog = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.checkHealth() }
        isRecording = true
        debugLog("meeting start app=\(app ?? "manual") echoCancel=\(echoOn)")
        onStateChange?()
    }

    private func startTap() -> Bool {
        guard #available(macOS 14.4, *) else { return false }
        let t = SystemAudioTap { [weak self] chunk in
            self?.q.async { guard let self = self, self.accepting else { return }; self.audio["Them"]?.write(chunk); self.echo?.feedFar(chunk); self.them.feed(chunk) }
        }
        guard t.start() else { return false }
        debugLog("meeting tap on output \(t.outputUID)")
        tap = t
        lastOutput = t.outputUID
        return true
    }

    private func stopTap() {
        if #available(macOS 14.4, *) { (tap as? SystemAudioTap)?.stop() }
        tap = nil
    }

    /// Headphones plugged in or AirPods connected mid-call: move the capture to the new output.
    private func followOutputDevice() {
        guard isRecording, #available(macOS 14.4, *) else { return }
        tapQueue.async {
            guard let t = self.tap as? SystemAudioTap, let uid = SystemAudioTap.defaultOutputUID(), uid != t.outputUID else { return }
            self.stopTap()
            let ok = self.startTap()
            let known = EchoDelays.remembered(uid, app: self.currentApp)
            self.q.async { self.echo?.outputChanged(delay: known) }
            DispatchQueue.main.async { self.systemAudioOK = ok }
        }
    }

    /// Flags this moment of the call. The flag goes a few seconds back: people press it just
    /// after hearing the thing that matters.
    func flag(note: String? = nil) {
        guard isRecording, let id = meetingID else { return }
        MeetingStore.shared.addMark(id, at: Date().timeIntervalSince(startDate) - 5, note: note)
        debugLog("call flagged")
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        finishing = true
        outputWatch?.invalidate(); outputWatch = nil
        watchdog?.invalidate(); watchdog = nil
        stalled = false; themSilent = false
        Mic.shared.meetingSink = nil
        Mic.shared.setMeeting(false)
        tapQueue.async { self.stopTap() }
        if let id = meetingID { MeetingStore.shared.update(id) { $0.end = Date() } }
        q.async {
            self.accepting = false
            if let e = self.echo { let rest = e.flush(); if !rest.isEmpty { self.you.feed(rest) } }
            self.you.flush(); self.them.flush()
            self.audio.values.forEach { $0.close() }
            self.audio = [:]
            debugLog(String(format: "meeting peaks you=%.4f them=%.4f ", self.peak["You"] ?? 0, self.peak["Them"] ?? 0) + (self.echo.map { "echo frames=\($0.frames)" } ?? "echo=off") + " " + self.voice.summary)
            self.draining = true
            self.pump()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MeetingLevels.shared.reset() }
        debugLog("meeting stop")
        onStateChange?()
    }

    private func enqueue(_ job: Job, _ started: Date) {   // on q
        var j = job
        j.t = started.timeIntervalSince(startDate)
        if j.final { finals.append(j) } else { drafts.append(j) }
        pump()
    }

    /// Transcribes one piece at a time so the speech engine is never flooded and dictation stays
    /// quick. Live pieces go first; second passes fill the gaps.
    private func pump() {   // on q
        guard !busy else { return }
        guard let job = drafts.isEmpty ? finals.first : drafts.first else {
            if draining {
                draining = false
                let id = queueMeetingID
                DispatchQueue.main.async {
                    self.finishing = false
                    if let id = id {
                        MeetingStore.shared.clearDrafts(id)
                        let output = self.lastOutput
                        let pack = {
                            if Settings.shared.callAudioDays == 0 { CallAudio.delete(id) } else {
                                // Then, from the packed files, how late the speakers reached the mic.
                                let m = MeetingStore.shared.meetings.first { $0.id == id }
                                CallAudio.pack(id) { EchoDelays.measure(id, output: output, app: m?.app, duration: m?.duration ?? 0) }
                            }
                            CallNaming.apply(id)
                        }
                        let wrapUp = { self.secondOpinion(id, then: pack) }
                        // Pieces were lost (engine failures or a stall): go through the saved audio
                        // again now, rather than leave a transcript with holes nobody notices.
                        // A final pass from the saved audio, one whole turn at a time, is more accurate than
                        // the live text (measured on a real call: see tools/eval). Always when pieces were
                        // lost; otherwise when the setting is on.
                        let gaps = self.failedPieces > 0 || self.stalls > 0
                        if (gaps || Settings.shared.finalPass) && !CallAudio.files(id).isEmpty {
                            debugLog("call had gaps (failed=\(self.failedPieces) stalls=\(self.stalls)) or final pass on, transcribing again")
                            self.retranscribe(id, quiet: true, by: gaps ? "Chinwag, after gaps in the call" : "Chinwag, for a cleaner final copy", then: pack)   // runs the second opinion itself
                        } else if Settings.shared.findSpeakers { self.findSpeakers(id, then: wrapUp) } else { wrapUp() }
                    }
                    self.onStateChange?()
                }
            }
            return
        }
        if drafts.isEmpty { finals.removeFirst() } else { drafts.removeFirst() }
        busy = true
        let id = queueMeetingID
        let seconds = Double(job.samples.count) / 16000
        DispatchQueue.main.async {
            let next = { self.q.async { self.busy = false; self.pump() } }
            guard let id = id else { next(); return }
            let store = MeetingStore.shared
            // A turn that was a single piece is already as good as it gets.
            if job.final && job.samples.isEmpty {
                if let line = self.lineFor[job.turn] { store.finalizeLine(id, line, text: nil) }
                self.lineFor[job.turn] = nil
                next(); return
            }
            let s = Settings.shared
            let context = self.context(for: job, in: id)
            // No vocabulary list here: on short call clips it pulls the engine towards those words
            // ("Cool" became a name on the list). The sounds-like corrections still apply below.
            let prompt = context
            delegate.transcribeReply(Mic.wav(job.samples), prompt: prompt, attempt: 0, background: true) { reply in
                let raw = reply?.text
                let unsure = Doubts.lowConfidence(reply?.words ?? [])
                let rawText = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    self.failStreak = raw == nil ? self.failStreak + 1 : 0
                    let trouble = self.failStreak >= 2
                    if self.engineTrouble != trouble { self.engineTrouble = trouble }
                    let text = Cleanup.basic(rawText, vocab: s.vocab, removeFillers: false)
                    // On near-silence the speech model sometimes just repeats the context it was given.
                    let ok = MeetingRecorder.keep(text, seconds: seconds) && !(context.count > 0 && tokens(text).count >= 3 && context.lowercased().contains(text.lowercased().trimmingCharacters(in: .punctuationCharacters)))
                    if raw == nil { self.failedPieces += 1; debugLog(String(format: "call piece failed who=%@ t=%.0f secs=%.1f", job.who, job.t, seconds)) }
                    else if !ok && !text.isEmpty { debugLog(String(format: "call piece filtered who=%@ t=%.0f secs=%.1f words=%d", job.who, job.t, seconds, tokens(text).count)) }
                    if ok { self.piecesSinceText = 0; self.lastTextAt = Date(); if self.stalled { self.stalled = false } }
                    else if !job.final { self.piecesSinceText += 1 }
                    if job.final { self.finish(job, ok ? text : nil, doubts: unsure, in: id) }
                    else if ok { self.addDraft(job, text, seconds, in: id) }
                    next()
                }
            }
        }
    }

    /// Every 5 s during a call. Speech has been sent but nothing has come back for a minute: the
    /// engine has stalled, so say so and restart it. And if the computer's audio has been silent
    /// since the start, the other side isn't being heard at all.
    private func checkHealth() {   // main thread
        guard isRecording else { return }
        let quietFor = Date().timeIntervalSince(lastTextAt)
        if piecesSinceText >= 6 && quietFor > 60 {
            if !stalled {
                stalled = true; stalls += 1
                debugLog(String(format: "call stalled: %d pieces, no text for %.0f s, restarting engine", piecesSinceText, quietFor))
                delegate.restartStuckServer()
            } else if Int(quietFor) % 60 < 5 { delegate.restartStuckServer() }
        }
        let heard = q.sync { themHeard }
        let silent = systemAudioOK && !heard && Date().timeIntervalSince(startDate) > 45
        if themSilent != silent { themSilent = silent; if silent { debugLog("call: computer audio silent since start") } }
    }

    /// The last few words said before this audio, so the speech model knows what came before.
    private func context(for job: Job, in id: UUID) -> String {   // main thread
        guard let m = MeetingStore.shared.meetings.first(where: { $0.id == id }) else { return "" }
        let own = lineFor[job.turn]
        let line: MeetingLine?
        if !job.final, let own = own { line = m.lines.first { $0.id == own } }
        else { line = m.lines.last { $0.who == job.who && $0.id != own && $0.last > job.t - 20 && $0.t < job.t } }
        return (line?.text.split(separator: " ").suffix(25).joined(separator: " ")) ?? ""
    }

    /// A live piece: starts the turn's line, or is added to the end of it.
    private func addDraft(_ job: Job, _ text: String, _ seconds: Double, in id: UUID) {   // main thread
        let store = MeetingStore.shared
        if let open = lineFor[job.turn], let line = store.meetings.first(where: { $0.id == id })?.lines.first(where: { $0.id == open }) {
            // A cut in the middle of a sentence: the next piece shouldn't start with a capital.
            var piece = text
            if !".?!".contains(line.text.last ?? " "), let w = piece.split(separator: " ").first, w != "I", !w.hasPrefix("I'"), w.dropFirst().allSatisfy({ !$0.isUppercase }) {
                piece = piece.prefix(1).lowercased() + piece.dropFirst()
            }
            _ = store.appendToLine(id, open, piece, at: job.t + seconds, who: job.who)
            return
        }
        guard lineFor[job.turn] == nil else { return }   // its line was dropped as an echo
        let line = MeetingLine(t: max(0, job.t), who: job.who, text: text, e: job.t + seconds, draft: true)
        store.addLine(id, line)
        lineFor[job.turn] = line.id
    }

    /// The second pass over the whole turn replaces the live text.
    private func finish(_ job: Job, _ text: String?, doubts: [Doubt] = [], in id: UUID) {   // main thread
        let store = MeetingStore.shared
        if let line = lineFor[job.turn] { store.finalizeLine(id, line, text: text, doubts: text == nil ? nil : doubts) }
        else if let text = text {
            store.addLine(id, MeetingLine(t: max(0, job.t), who: job.who, text: text, e: job.t + Double(job.samples.count) / 16000, doubts: doubts.isEmpty ? nil : doubts))
        }
        lineFor[job.turn] = nil
    }

    /// One turn of a saved call: a range into its side's audio.
    struct Turn { var who: String; var t: Double; var lo: Int; var n: Int }

    /// Cuts a saved call's audio into turns the same way as during the call (and for "transcribe
    /// again"), with the speakers' sound taken out of the mic. Also returns each side's samples.
    static func cutTurns(_ id: UUID, echo echoOn: Bool) -> ([Turn], [String: [Int16]]) {
        let base = Date(timeIntervalSince1970: 0)
        var jobs: [Turn] = []
        var audio: [String: [Int16]] = [:]
        let them = CallAudio.load(id, "Them")
        for who in CallAudio.sides {
            guard var samples = who == "Them" ? them : CallAudio.load(id, who) else { continue }
            if who == "You", echoOn, let far = them { samples = EchoCanceller.clean(mic: samples, far: far) }
            audio[who] = samples
            let seg = Segmenter(floor: who == "You" ? 0.006 : 0.002)
            seg.base = base
            var voice = VoiceLevel()
            var first: [UUID: (Date, Int)] = [:]   // a turn's first piece: when, how long
            var kept = Set<UUID>()
            seg.onPiece = { s, d, turn in
                if who == "You" { guard voice.accept(s) else { return }; kept.insert(turn) }
                if first[turn] == nil { first[turn] = (d, s.count) }
            }
            seg.onTurnEnd = { turn, d, _, whole in
                if who == "You" { guard kept.remove(turn) != nil else { return } }
                let n = whole.isEmpty ? (first[turn]?.1 ?? 0) : whole.count
                first[turn] = nil
                let t = d.timeIntervalSince(base)
                if n > 0 { jobs.append(Turn(who: who, t: t, lo: max(0, Int(t * 16000 + 0.5)), n: n)) }
            }
            var i = 0
            while i < samples.count { autoreleasepool { seg.feed(Array(samples[i..<min(i + 16000, samples.count)])) }; i += 16000 }
            seg.flush()
        }
        jobs.sort { $0.t < $1.t }
        return (jobs, audio)
    }

    /// Transcribes a finished call again from its saved audio and replaces its lines. Each side is cut
    /// into turns the same way as during the call; every turn gets one pass. The old lines stay if
    /// the speech engine keeps failing.
    func retranscribe(_ id: UUID, quiet: Bool = false, by: String = "you", then: (() -> Void)? = nil) {
        guard let m = MeetingStore.shared.meetings.first(where: { $0.id == id }) else { then?(); return }
        guard rerunID == nil, speakersID == nil, splittingID == nil, !isRecording, !finishing else {
            let why = isRecording ? "Chinwag was recording a call; try again after it ends" : "Chinwag was busy with another call; try again in a few minutes"
            MeetingStore.shared.update(id) { $0.rerun = Meeting.Rerun(date: Date(), by: by, state: "busy", note: why) }
            then?(); return
        }
        guard !CallAudio.files(id).isEmpty else {
            MeetingStore.shared.update(id) { $0.rerun = Meeting.Rerun(date: Date(), by: by, state: "failed", note: "this call's audio isn't saved any more") }
            then?(); return
        }
        MeetingStore.shared.update(id) { $0.rerun = Meeting.Rerun(date: Date(), by: by, state: "running", before: m.score) }
        rerunID = id; rerunProgress = 0
        let vocabList = Settings.shared.vocab
        let echoOn = Settings.shared.echoCancel
        DispatchQueue.global(qos: .userInitiated).async {
            let (jobs, audio) = MeetingRecorder.cutTurns(id, echo: echoOn)
            var out = m
            out.lines = []
            var fails = 0
            var anyFailed = false
            for (n, job) in jobs.enumerated() {
                let seconds = Double(job.n) / 16000
                let context = (out.lines.last { $0.who == job.who && $0.last > job.t - 20 }?.text.split(separator: " ").suffix(25).joined(separator: " ")) ?? ""
                let prompt = context   // no vocabulary list: see pump()
                let done = DispatchSemaphore(value: 0)
                var raw: String?
                var unsure: [Doubt] = []
                autoreleasepool {
                    let side = audio[job.who] ?? []
                    let clip = Array(side[min(job.lo, side.count)..<min(job.lo + job.n, side.count)])
                    delegate.transcribeReply(Mic.wav(clip), prompt: prompt, attempt: 0, background: true) { r in
                        raw = r?.text; unsure = Doubts.lowConfidence(r?.words ?? []); done.signal()
                    }
                }
                done.wait()
                fails = raw == nil ? fails + 1 : 0
                if raw == nil { anyFailed = true }
                if fails >= 3 { break }
                let text = Cleanup.basic((raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines), vocab: vocabList, removeFillers: false)
                let echoOfContext = context.count > 0 && tokens(text).count >= 3 && context.lowercased().contains(text.lowercased().trimmingCharacters(in: .punctuationCharacters))
                if MeetingRecorder.keep(text, seconds: seconds) && !echoOfContext {
                    MeetingStore.insert(MeetingLine(t: job.t, who: job.who, text: text, e: job.t + seconds, doubts: unsure.isEmpty ? nil : unsure), into: &out)
                }
                let p = Double(n + 1) / Double(jobs.count)
                DispatchQueue.main.async { self.rerunProgress = p }
            }
            DispatchQueue.main.async {
                // Replace the transcript only if every part came through. A partial redo would
                // quietly lose lines the old transcript still has.
                let ok = !jobs.isEmpty && !anyFailed
                let store = MeetingStore.shared
                let current = store.meetings.first { $0.id == id } ?? m
                var replaced = false
                if ok {
                    // Keep the new transcript only if it's about as good or better: it covers at least
                    // as much of the call (2 points of slack) and keeps at least 90% of the words.
                    var candidate = current; candidate.lines = out.lines
                    let before = current.score, after = candidate.score
                    var why: String?
                    if after.coverage < before.coverage - 0.02 { why = "the new one covers less of the call" }
                    else if Double(after.words) < Double(before.words) * 0.9 { why = "the new one has fewer words" }
                    var useNew = why == nil
                    if !useNew && !quiet {
                        let a = NSAlert()
                        a.messageText = "Keep the old transcript?"
                        a.informativeText = "The new transcript looks worse: \(why!) (words \(before.words) → \(after.words), text covers \(Int(before.coverage * 100))% → \(Int(after.coverage * 100))% of the call)."
                        a.addButton(withTitle: "Keep the old one"); a.addButton(withTitle: "Use the new one")
                        useNew = a.runModal() == .alertSecondButtonReturn
                        if useNew { why = nil }
                    }
                    if useNew {
                        store.savePrevious(current)
                        store.update(id) { $0.lines = out.lines; $0.rerun = Meeting.Rerun(date: Date(), by: by, state: "new", before: before, after: after) }
                        replaced = true
                    } else {
                        store.update(id) { $0.rerun = Meeting.Rerun(date: Date(), by: by, state: "old", before: before, after: after, note: why) }
                    }
                } else {
                    let why = jobs.isEmpty ? "no speech was found in the saved audio" : "the speech engine didn't respond for part of the call"
                    store.update(id) { $0.rerun = Meeting.Rerun(date: Date(), by: by, state: "failed", before: current.score, note: why) }
                    if !quiet {
                        let a = NSAlert()
                        a.messageText = "Couldn't transcribe the call again"
                        a.informativeText = "The speech engine didn't respond for part of the call. The transcript was left as it was."
                        if jobs.isEmpty { a.informativeText = "No speech was found in the saved audio. The transcript was left as it was." }
                        a.runModal()
                    }
                }
                defer {
                    // The second engine goes over whichever transcript was kept.
                    let check = { self.secondOpinion(id, then: then) }
                    if replaced && Settings.shared.findSpeakers { self.findSpeakers(id, then: check) } else { check() }
                }
                debugLog("rerun \(id.uuidString.prefix(8)) turns=\(jobs.count) lines=\(out.lines.count) ok=\(ok)")
                self.rerunID = nil
            }
        }
    }

    /// Finds the separate people in the "Them" audio and labels each "Them" line Speaker 1, 2…
    /// A line where two people talk without a pause between them is split, and each part is
    /// transcribed again on its own. With only one person found, lines stay "Them".
    func findSpeakers(_ id: UUID, count: Int? = nil, then: (() -> Void)? = nil) {
        guard speakersID == nil, splittingID == nil, Speakers.available, let m = MeetingStore.shared.meetings.first(where: { $0.id == id }),
              m.lines.contains(where: { $0.who == "Them" }) else { then?(); return }
        speakersID = id
        let started = Date()
        let recognise = Settings.shared.recogniseVoices
        DispatchQueue.global(qos: .utility).async {
            // Pass 1, quick: who spoke when, a label for every line, guesses from known voices.
            var assign: [UUID: String] = [:]          // line → speaker key ("" = back to plain "Them")
            var mixed: [(line: MeetingLine, minority: Double)] = []   // lines where two people talk without a pause
            var found = 0
            var prints: [String: [Float]] = [:]       // speaker key → voiceprint, to recognise people
            let samples = CallAudio.load(id, "Them")
            // With a count from the user, the tool already makes exactly that many groups.
            let turns = samples.flatMap { s in Speakers.find(s, count: count).map { count == nil ? Speakers.merge($0, s) : $0 } }
            if let samples = samples, let turns = turns {
                found = Set(turns.map(\.speaker)).count
                if recognise && found > 0 {
                    for n in 1...found {
                        let ranges = turns.filter { found < 2 || $0.speaker == n }.map { ($0.start, $0.end) }
                        if let v = VoicePrint.shared.of(VoicePrint.audio(samples, ranges)) { prints[found < 2 ? "Them" : "S\(n)"] = v }
                    }
                }
                for l in m.lines where l.who == "Them" {
                    if found < 2 { assign[l.id] = ""; continue }
                    let a = l.t, b = max(l.last, l.t + 1)
                    var over: [Int: Double] = [:]
                    for t in turns where t.end > a && t.start < b { over[t.speaker, default: 0] += min(b, t.end) - max(a, t.start) }
                    if over.isEmpty {
                        // No speech found inside the line: take whoever talked closest to it. Leaving
                        // it as plain "Them" made one person show up under two or three labels.
                        let gap = { (t: Speakers.Turn) in t.end < a ? a - t.end : max(0, t.start - b) }
                        if let near = turns.min(by: { gap($0) < gap($1) }) { assign[l.id] = "S\(near.speaker)" }
                        continue
                    }
                    let ranked = over.sorted { $0.value > $1.value }
                    assign[l.id] = "S\(ranked[0].key)"
                    // Worth splitting only when the second person really talks in it, not a blip.
                    if ranked.count > 1, ranked[1].value >= 2, b - a >= 5 { mixed.append((l, ranked[1].value)) }
                }
                // A "speaker" with a sliver of the talk (under 3%, five lines or fewer) is nearly
                // always the same person on a different microphone moment: give those lines the
                // label of the lines around them. Down to one speaker, everything is plain "Them".
                if found >= 2 && count == nil {
                    var talk: [String: Double] = [:]
                    for t in turns { talk["S\(t.speaker)", default: 0] += t.end - t.start }
                    let total = max(1, talk.values.reduce(0, +))
                    let them = m.lines.filter { $0.who == "Them" }.sorted { $0.t < $1.t }
                    let lineCount = Dictionary(grouping: them.compactMap { assign[$0.id] }, by: { $0 }).mapValues(\.count)
                    let tiny = Set(talk.filter { $0.value / total < 0.03 && (lineCount[$0.key] ?? 0) <= 5 }.keys)
                    if !tiny.isEmpty && tiny.count < talk.count {
                        for (i, l) in them.enumerated() where tiny.contains(assign[l.id] ?? "") {
                            let before = them[..<i].reversed().lazy.compactMap { assign[$0.id] }.first { !tiny.contains($0) }
                            let after = them[(i + 1)...].lazy.compactMap { assign[$0.id] }.first { !tiny.contains($0) }
                            if let k = before ?? after { assign[l.id] = k }
                        }
                        mixed.removeAll { tiny.contains(assign[$0.line.id] ?? "") }
                        let left = Set(them.compactMap { assign[$0.id] }.filter { !$0.isEmpty })
                        debugLog("speakers folded \(tiny.count) tiny group(s), \(left.count) left")
                        if left.count < 2 { for l in them { assign[l.id] = "" }; mixed = [] }
                    }
                }
            }
            DispatchQueue.main.async {
                // Names the user set for this call's other keys ("You") aren't offered again.
                let current = MeetingStore.shared.meetings.first { $0.id == id }
                let taken = Set((current?.names ?? [:]).filter { !$0.key.hasPrefix("S") }.values.map { $0.lowercased() })
                let guesses = People.shared.guess(prints, skip: taken)
                MeetingStore.shared.update(id) { m in
                    // Speaker numbers start again from 1 on every run, so old names for them no
                    // longer fit. Names come back as guesses for voices Chinwag has learned.
                    if let n = m.names { let kept = n.filter { !$0.key.hasPrefix("S") }; m.names = kept.isEmpty ? nil : kept }
                    m.guesses = guesses.isEmpty ? nil : guesses
                    for i in m.lines.indices { if let k = assign[m.lines[i].id] { m.lines[i].speaker = k.isEmpty ? nil : k } }
                    m.guessFromInvite()   // a known voice wins; otherwise a one-to-one invite names "Them"
                    m.voices = turns == nil ? nil : found
                }
                debugLog("speakers \(id.uuidString.prefix(8)) took \(Int(Date().timeIntervalSince(started)))s found=\(found) labelled=\(assign.count) mixed=\(mixed.count) guessed=\(guesses.count)")
                self.speakersID = nil
                // Pass 2, slower, editing allowed: split the clearest mixed lines, at most 60.
                guard let samples = samples, let turns = turns, !mixed.isEmpty else { then?(); return }
                self.splittingID = id
                let todo = mixed.sorted { $0.minority > $1.minority }.prefix(60).map(\.line)
                DispatchQueue.global(qos: .utility).async {
                    var done = 0
                    for l in todo {
                        let parts = autoreleasepool { MeetingRecorder.split(l, turns: turns, samples: samples) }
                        guard let parts = parts, !parts.isEmpty else { continue }
                        done += 1
                        DispatchQueue.main.async {
                            MeetingStore.shared.update(id) { m in
                                // Only if the user hasn't changed or moved the line in the meantime.
                                guard let i = m.lines.firstIndex(where: { $0.id == l.id }), m.lines[i].text == l.text,
                                      m.lines[i].speaker == assign[l.id].flatMap({ $0.isEmpty ? nil : $0 }) else { return }
                                m.lines.remove(at: i)
                                for p in parts { m.lines.insert(p, at: m.lines.firstIndex { $0.t > p.t } ?? m.lines.count) }
                            }
                        }
                    }
                    DispatchQueue.main.async {
                        debugLog("speakers \(id.uuidString.prefix(8)) split=\(done) of \(mixed.count)")
                        self.splittingID = nil
                        then?()
                    }
                }
            }
        }
    }

    /// Cuts one line at the points where the speaker changes and transcribes each part again.
    /// Returns nil if a part fails, so the caller keeps the line whole.
    private static func split(_ l: MeetingLine, turns: [Speakers.Turn], samples: [Int16]) -> [MeetingLine]? {
        let a = l.t, b = max(l.last, l.t + 1)
        var parts: [(start: Double, end: Double, who: Int)] = []
        for t in turns where t.end > a && t.start < b {
            let s0 = max(a, t.start), e0 = min(b, t.end)
            if e0 - s0 < 0.5 { continue }   // a blip is not a change of speaker
            if let last = parts.last, last.who == t.speaker { parts[parts.count - 1].end = e0 } else { parts.append((s0, e0, t.speaker)) }
        }
        guard parts.count >= 2 else { return nil }
        // Cover the whole line: each part runs until the next one starts.
        // Cut at the quietest 50 ms within half a second of each change, so no word is cut in two.
        func quietest(near t: Double) -> Double {
            var best = t, low = Float.greatestFiniteMagnitude
            var x = t - 0.5
            while x <= t + 0.5 {
                let lo = max(0, Int(x * 16000)), hi = min(samples.count, lo + 800)
                if hi > lo {
                    var sum: Float = 0
                    for v in samples[lo..<hi] { let f = Float(v) / 32768; sum += f * f }
                    if sum < low { low = sum; best = x + 0.025 }
                }
                x += 0.05
            }
            return best
        }
        parts[0].start = a
        for i in 0..<parts.count - 1 {
            let cut = quietest(near: parts[i + 1].start)
            parts[i].end = cut; parts[i + 1].start = cut
        }
        parts[parts.count - 1].end = b
        var out: [MeetingLine] = []
        let vocab = Settings.shared.vocab
        for p in parts {
            let lo = max(0, Int((p.start - 0.03) * 16000)), hi = min(samples.count, Int((p.end + 0.03) * 16000))
            guard hi - lo > 8000 else { continue }
            let done = DispatchSemaphore(value: 0)
            var raw: String?
            delegate.transcribe(Mic.wav(Array(samples[lo..<hi])), prompt: "", attempt: 0, background: true) { raw = $0; done.signal() }
            done.wait()
            guard let r = raw else { return nil }
            let text = Cleanup.basic(r.trimmingCharacters(in: .whitespacesAndNewlines), vocab: vocab, removeFillers: false)
            if MeetingRecorder.keep(text, seconds: p.end - p.start) {
                out.append(MeetingLine(t: p.start, who: "Them", text: text, e: p.end, speaker: "S\(p.who)"))
            }
        }
        return out
    }

    /// Whisper invents short stock phrases from noise; drop those and non-speech markers.
    static func keep(_ text: String, seconds: Double) -> Bool {
        if text.isEmpty || text.hasPrefix("[") || text.hasPrefix("(") || text.hasPrefix("♪") || text.hasPrefix("*") { return false }
        // "Okay." and "Bye." used to be here, but they're real replies; the engine's own uncertainty
        // (App.speech) now catches the ones invented from noise.
        let stock: Set<String> = ["thank you.", "thank you", "thanks for watching!", "thanks for watching.", "you", ".", "so"]
        if seconds < 2.0 && stock.contains(text.lowercased()) { return false }
        // A line that is only "Um," or "Uh..." says nothing.
        let fillers: Set<String> = ["um", "uh", "erm", "er", "hmm", "mm", "ah", "oh"]
        let words = text.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
        if !words.isEmpty && words.allSatisfy({ fillers.contains($0) }) { return false }
        // Whisper also invents short scraps like "And the" from a breath or a click. A line of up to
        // three words that are all joining words carries no meaning, so it goes too.
        let joiners: Set<String> = ["and", "the", "a", "an", "but", "so", "or", "of", "to", "i", "it", "that", "then", "in", "is", "i'm", "it's", "we", "just"]
        if words.count <= 3 && !words.isEmpty && words.allSatisfy({ joiners.contains($0) || fillers.contains($0) }) { return false }
        return true
    }
}

// MARK: Noticing that a call has started

/// Every 2 s, asks Core Audio which apps are using a microphone. When a known call app starts, offers
/// to record. Nothing is recorded until the user says yes.
final class CallDetector {
    static let shared = CallDetector()
    /// Bundle-ID prefix → name. Browsers are checked for a call tab by window title.
    static let callApps: [(prefix: String, name: String, browser: Bool)] = [
        ("us.zoom.", "Zoom", false), ("com.microsoft.teams", "Microsoft Teams", false),
        ("net.whatsapp.", "WhatsApp", false), ("com.apple.FaceTime", "FaceTime", false),
        ("com.apple.avconferenced", "FaceTime", false), ("com.tinyspeck.slackmacgap", "Slack", false),
        ("com.hnc.Discord", "Discord", false), ("com.cisco.webex", "Webex", false), ("Cisco-Systems.Spark", "Webex", false),
        ("org.whispersystems.signal-desktop", "Signal", false), ("ru.keepcoder.Telegram", "Telegram", false),
        ("com.google.Chrome", "Chrome", true), ("com.apple.Safari", "Safari", true), ("com.apple.WebKit", "Safari", true),
        ("company.thebrowser.Browser", "Arc", true), ("com.microsoft.edgemac", "Edge", true),
        ("org.mozilla.firefox", "Firefox", true), ("com.brave.Browser", "Brave", true),
    ]
    private var timer: Timer?
    private var seen: [String: Int] = [:]       // app name → polls in a row it has held the mic
    private var prompted: Set<String> = []
    private var quietPolls = 0
    let prompt = CallPrompt()

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
    }

    /// Bundle IDs of every process currently capturing from a microphone.
    static func appsUsingMic() -> [String] {
        guard #available(macOS 14.4, *) else { return [] }
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        var out: [String] = []
        for id in ids {
            var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0
            var s = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, &running) == noErr, running != 0,
                  let bundle = Mic.cfString(id, kAudioProcessPropertyBundleID), !bundle.isEmpty else { continue }
            out.append(bundle)
        }
        return out
    }

    /// For a browser, look at its window titles to name the call (Meet, Teams, Zoom, WhatsApp).
    private func browserCallName(_ bundlePrefix: String, _ browser: String) -> String {
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.runningApplications.first(where: { ($0.bundleIdentifier ?? "") == bundlePrefix || ($0.localizedName ?? "") == browser }) else { return "\(browser)" }
        var windows: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute as CFString, &windows)
        for w in (windows as? [AXUIElement]) ?? [] {
            var t: CFTypeRef?
            AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t)
            let title = (t as? String ?? "").lowercased()
            if title.contains("meet") { return "Google Meet" }
            if title.contains("teams") { return "Microsoft Teams" }
            if title.contains("zoom") { return "Zoom" }
            if title.contains("whatsapp") { return "WhatsApp" }
        }
        return browser
    }

    private func poll() {
        let mine = Bundle.main.bundleIdentifier ?? "com.mcval.chinwag"
        let using = CallDetector.appsUsingMic().filter { !$0.hasPrefix(mine) }
        var active: [String: (prefix: String, browser: Bool)] = [:]
        for b in using {
            if let hit = CallDetector.callApps.first(where: { b.hasPrefix($0.prefix) }) { active[hit.name] = (hit.prefix, hit.browser) }
        }
        for name in Array(seen.keys) where active[name] == nil { seen[name] = nil; prompted.remove(name) }
        for name in active.keys { seen[name, default: 0] += 1 }

        let rec = MeetingRecorder.shared
        if rec.isRecording {
            // Recording was started for a call app: stop about 10 s after that app lets go of the mic.
            if let key = rec.sourceKey {
                quietPolls = active[key] == nil ? quietPolls + 1 : 0
                if quietPolls >= 5 { quietPolls = 0; rec.stop() }
            }
            return
        }
        quietPolls = 0
        guard Settings.shared.offerCallRecording, !rec.finishing else { return }
        // Held the mic for two polls in a row (about 4 s), and not asked about yet.
        guard let name = active.keys.sorted().first(where: { (seen[$0] ?? 0) >= 2 && !prompted.contains($0) }), let info = active[name] else { return }
        prompted.insert(name)
        let label = info.browser ? browserCallName(info.prefix, name) : name
        debugLog("call detected app=\(label)")
        prompt.show(app: label) { MeetingRecorder.shared.start(app: label, sourceKey: name) }
    }
}
