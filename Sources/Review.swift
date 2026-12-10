import AVFoundation
import AppKit
import SwiftUI

/// A spot in a line worth checking: words the speech engine wasn't sure of, or where a second
/// engine heard something else. Never changes the text; it's shown so the user can listen.
struct Doubt: Codable, Hashable {
    var said: String      // the words as they appear in the line
    var alt: String?      // what the second engine heard instead, when it disagreed
    var p: Double?        // the engine's confidence in the words, when known (0–1)
    var key: Bool?        // a name or number in either reading (set when the doubt is made)
    var hint: Bool?       // alt is a name you know that sounds like it (see NameHints), not another engine's reading
    /// Names and numbers matter most.
    var important: Bool { key == true }
}

enum Doubts {
    /// Whisper's confidence below this is worth a look. Calibrated on a real call (see tools/eval).
    static let unsure = 0.35

    /// Words the engine was unsure of, as spans of the final text.
    static func lowConfidence(_ words: [Engine.Word]) -> [Doubt] {
        let toks = words.map(\.w)
        var out: [Doubt] = []
        var i = 0
        while i < words.count {
            guard words[i].p < unsure else { i += 1; continue }
            var j = i
            while j + 1 < words.count && words[j + 1].p < unsure { j += 1 }
            let said = toks[i...j].joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)
            if !said.isEmpty, !isFiller(said) {
                out.append(Doubt(said: said, alt: nil, p: words[i...j].map(\.p).min(), key: hasNameOrNumber(toks, i...j)))
            }
            i = j + 1
        }
        return out
    }

    static let fillers: Set<String> = ["um", "uh", "er", "erm", "ah", "mm", "hmm", "mhm", "oh", "like", "so", "yeah", "okay", "ok", "and", "the", "a", "i"]
    static func isFiller(_ s: String) -> Bool { norm(s).allSatisfy { fillers.contains($0) } }

    static func norm(_ s: String) -> [String] {
        s.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }.filter { !$0.isEmpty }
    }

    private static let numberWords: Set<String> = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty",
        "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "percent", "k"]

    /// Where a second engine's text disagrees with the line's text. Differences in fillers,
    /// punctuation, case, contractions ("that's" / "that is") and spelled-out numbers ("five" / "5")
    /// are ignored.
    static func disagreements(_ text: String, _ other: String) -> [Doubt] {
        // Each side: normalised words, each pointing at the token it came from (for display).
        func words(_ toks: [String]) -> [(n: String, i: Int)] {
            var out: [(n: String, i: Int)] = []
            for (i, w) in toks.enumerated() { for n in norm(w) where !fillers.contains(n) || n == "a" || n == "i" { out.append((n, i)) } }
            return out
        }
        let shown = text.split(separator: " ").map(String.init)
        let theirs = other.split(separator: " ").map(String.init)
        let a = words(shown), b = words(theirs)
        var out: [Doubt] = []
        for op in align(a.map(\.n), b.map(\.n)) where op.kind == .replace {
            let wa = a[op.a].map(\.n), wb = b[op.b].map(\.n)
            if expand(wa) == expand(wb) { continue }   // "light switch" / "lightswitch", "that's" / "that is"
            let numbersOnly = (wa + wb).allSatisfy { $0.allSatisfy(\.isNumber) || numberWords.contains($0) }
            let digitsA = wa.allSatisfy { w in w.allSatisfy(\.isNumber) }
            let digitsB = wb.allSatisfy { w in w.allSatisfy(\.isNumber) }
            if numbersOnly && digitsA != digitsB { continue }   // "five" / "5"
            let first = a[op.a.lowerBound].i, last = a[op.a.upperBound - 1].i
            let said = shown[first...last].joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)
            var alt = ""
            var altName = false
            if !op.b.isEmpty {
                let f = b[op.b.lowerBound].i, l = b[op.b.upperBound - 1].i
                alt = theirs[f...l].joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)
                altName = hasNameOrNumber(theirs, f...l)
            }
            out.append(Doubt(said: said, alt: alt, p: nil, key: hasNameOrNumber(shown, first...last) || altName))
        }
        return out
    }

    /// A digit, or a capitalised word that doesn't start a sentence (and isn't "I").
    static func hasNameOrNumber(_ toks: [String], _ r: ClosedRange<Int>) -> Bool {
        for i in r {
            let w = toks[i]
            if w.contains(where: \.isNumber) { return true }
            let core = w.trimmingCharacters(in: .punctuationCharacters)
            guard let c = core.first, c.isUppercase, core != "I", !core.hasPrefix("I'"), !core.hasPrefix("I’") else { continue }
            let startsSentence = i == 0 || (toks[i - 1].last.map { ".?!".contains($0) } ?? false)
            if !startsSentence { return true }
        }
        return false
    }

    /// Contractions spelled out, joined, for comparing.
    static func expand(_ ws: [String]) -> String {
        ws.map { w in
            var w = w
            for (end, full) in [("n't", " not"), ("'re", " are"), ("'m", " am"), ("'ll", " will"), ("'ve", " have"), ("'d", " would"), ("'s", " is")] where w.hasSuffix(end) {
                w = String(w.dropLast(end.count)) + full; break
            }
            return w
        }.joined(separator: " ").replacingOccurrences(of: " ", with: "")
    }

    /// Low-confidence spans plus engine disagreements, merged: a disagreement that covers an unsure
    /// span takes its confidence.
    static func merge(_ low: [Doubt], _ diff: [Doubt]) -> [Doubt]? {
        var out = diff
        for l in low {
            if let i = out.firstIndex(where: { $0.said.localizedCaseInsensitiveContains(l.said) || l.said.localizedCaseInsensitiveContains($0.said) }) {
                out[i].p = min(out[i].p ?? 1, l.p ?? 1)
            } else { out.append(l) }
        }
        return out.isEmpty ? nil : out
    }

    struct Op { enum Kind { case equal, replace }; var kind: Kind; var a: Range<Int>; var b: Range<Int> }

    /// Word alignment by edit distance. Inserts and deletes next to each other become one
    /// replacement; a lone insert or delete next to equal words is folded into a replacement too,
    /// so a dropped or added word shows up.
    static func align(_ a: [String], _ b: [String]) -> [Op] {
        let n = a.count, m = b.count
        if n == 0 { return [] }
        if m == 0 { return [Op(kind: .replace, a: 0..<n, b: 0..<0)] }
        var d = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { d[i][0] = i }
        for j in 0...m { d[0][j] = j }
        for i in 1...n { for j in 1...m { d[i][j] = min(d[i-1][j] + 1, d[i][j-1] + 1, d[i-1][j-1] + (a[i-1] == b[j-1] ? 0 : 1)) } }
        // Walk back: equal (=), or a change.
        var steps: [(Bool, Int, Int)] = []   // (equal, i, j) for each step, in reverse
        var i = n, j = m
        while i > 0 || j > 0 {
            if i > 0, j > 0, a[i-1] == b[j-1], d[i][j] == d[i-1][j-1] { steps.append((true, i-1, j-1)); i -= 1; j -= 1 }
            else if i > 0, j > 0, d[i][j] == d[i-1][j-1] + 1 { steps.append((false, i-1, j-1)); i -= 1; j -= 1 }
            else if i > 0, d[i][j] == d[i-1][j] + 1 { steps.append((false, i-1, -1)); i -= 1 }
            else { steps.append((false, -1, j-1)); j -= 1 }
        }
        steps.reverse()
        var ops: [Op] = []
        var k = 0
        var ai = 0, bi = 0
        while k < steps.count {
            if steps[k].0 { ops.append(Op(kind: .equal, a: ai..<ai+1, b: bi..<bi+1)); ai += 1; bi += 1; k += 1; continue }
            let a0 = ai, b0 = bi
            while k < steps.count && !steps[k].0 {
                if steps[k].1 >= 0 { ai += 1 }
                if steps[k].2 >= 0 { bi += 1 }
                k += 1
            }
            var ar = a0..<ai
            // Only an insertion (nothing in the line): attach the neighbouring line word so it can be shown.
            if ar.isEmpty { if a0 > 0 { ar = (a0 - 1)..<a0 } else if a0 < n { ar = a0..<(a0 + 1) } else { continue } }
            ops.append(Op(kind: .replace, a: ar, b: b0..<bi))
        }
        return ops
    }

    /// The line's text with doubtful words underlined.
    static func styled(_ text: String, _ doubts: [Doubt]?) -> AttributedString {
        var s = AttributedString(text)
        for d in doubts ?? [] where !d.said.isEmpty {
            guard let r = s.range(of: d.said, options: .caseInsensitive) else { continue }
            if d.important {
                s[r].backgroundColor = Color.orange.opacity(0.22)
                s[r].underlineStyle = Text.LineStyle(pattern: .solid, color: .orange)
            } else {
                s[r].underlineStyle = Text.LineStyle(pattern: .dot, color: .secondary)
            }
        }
        return s
    }

    static func help(_ doubts: [Doubt]?) -> String? {
        guard let doubts = doubts, !doubts.isEmpty else { return nil }
        return doubts.map { d in
            if d.hint == true, let alt = d.alt { return "“\(d.said)”: maybe “\(alt)”, a name you know" }
            if let alt = d.alt { return alt.isEmpty ? "“\(d.said)”: the second engine heard nothing here" : "“\(d.said)”: the second engine heard “\(alt)”" }
            return "“\(d.said)”: the speech engine wasn't sure"
        }.joined(separator: "\n") + "\nClick the time to listen."
    }
}

/// Where playback is, in seconds from the start of the call. Kept apart from LinePlayer so only
/// the line being played redraws as it ticks, not the whole transcript.
final class PlayClock: ObservableObject {
    static let shared = PlayClock()
    @Published var now: Double?
}

/// Plays a call from a clicked line onwards, line after line, until clicked again. The mic has the
/// echo taken out, and while one side talks the other is turned down, so each line is clear.
/// Audio is mixed in stretches of `chunk` seconds; the next is made while the current one plays.
final class LinePlayer: ObservableObject {
    static let shared = LinePlayer()
    @Published var playing: UUID?   // the line being heard now
    @Published var advanced: UUID?  // set when playback moves on to a line by itself, to scroll to it
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var session: UUID?      // the latest click, so a slow load can't play a stale stretch
    private var meeting: Meeting?
    private var chunkStart = 0.0
    private var callEnd = 0.0
    private var next: (from: Double, to: Double, data: [Int16])?
    private var waiting = false

    static let settle = 4.0         // seconds of audio the echo canceller hears before the stretch
    static let otherSide: Float = 0.2
    static let chunk = 40.0

    func canPlay(_ id: UUID) -> Bool { CallAudio.files(id).contains { $0.pathExtension == "m4a" } }

    func toggle(_ m: Meeting, _ l: MeetingLine) {
        if playing == l.id { stop(); return }
        stop()
        let s = UUID(); session = s
        meeting = m; playing = l.id
        callEnd = (m.lines.map { LinePlayer.end(of: $0, in: m) }.max() ?? l.last) + 1.0
        let from = max(0, l.t - 0.4)
        load(from: from, s) { [weak self] from, data in self?.start(from: from, data: data) }
    }

    private func load(from: Double, _ s: UUID, then: @escaping (Double, [Int16]) -> Void) {
        guard let m = meeting else { return }
        let to = min(from + LinePlayer.chunk, callEnd)
        guard to > from + 0.05 else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let data = LinePlayer.mix(m, from: from, to: to)
            DispatchQueue.main.async {
                guard self.session == s else { return }
                then(from, data)
            }
        }
    }

    private func start(from: Double, data: [Int16]) {
        guard let s = session else { return }
        guard !data.isEmpty, let p = try? AVAudioPlayer(data: Mic.wav(data)) else { stop(); return }
        player = p; chunkStart = from; waiting = false
        p.prepareToPlay(); p.play()
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in self?.tick() }
        }
        // Make the next stretch now, so it's ready when this one ends.
        next = nil
        let to = from + Double(data.count) / 16000
        if to < callEnd - 0.05 {
            load(from: to, s) { [weak self] f, d in
                guard let self = self else { return }
                self.next = (f, f + Double(d.count) / 16000, d)
                if self.waiting { self.start(from: f, data: d) }
            }
        }
    }

    private func tick() {
        guard let p = player, let m = meeting else { return }
        if p.isPlaying {
            let t = chunkStart + p.currentTime
            PlayClock.shared.now = t
            // The line being heard: the last one started by now, unless it ended a while ago.
            if let l = m.lines.last(where: { $0.t <= t + 0.1 }), t <= LinePlayer.end(of: l, in: m) + 1.5,
               l.id != playing {
                playing = l.id; advanced = l.id
            }
        } else if let n = next {
            next = nil
            start(from: n.from, data: n.data)
        } else if chunkStart + p.duration >= callEnd - 0.1 {
            stop()
        } else {
            waiting = true
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        player?.stop(); player = nil
        session = nil; next = nil; waiting = false; meeting = nil
        playing = nil
        PlayClock.shared.now = nil
    }

    /// When a line's words end: its last piece, or else the next line's start, at most 0.45 s a word.
    static func end(of l: MeetingLine, in m: Meeting) -> Double {
        if let e = l.e, e > l.t { return e }
        let words = Double(max(1, l.text.split(separator: " ").count))
        let guess = l.t + words * 0.45
        let nextT = m.lines.first { $0.t > l.t }?.t ?? guess
        return max(l.t + 0.5, min(guess, nextT))
    }

    /// The call from `from` to `to`: both sides, the mic cleaned, the side not talking turned down.
    static func mix(_ m: Meeting, from: Double, to: Double) -> [Int16] {
        let spans = m.lines.filter { $0.t < to && end(of: $0, in: m) > from }.map { ($0.t, end(of: $0, in: m), $0.who) }
        return mix(m.id, from: from, to: to) { t in
            let here = spans.filter { $0.0 - 0.3 <= t && t <= $0.1 + 0.3 }
            let you = here.contains { $0.2 == "You" }, them = here.contains { $0.2 != "You" }
            if you && !them { return (1, otherSide) }
            if them && !you { return (otherSide, 1) }
            return (1, 1)
        }
    }

    /// One line's span with one side talking (`--line-mix`); "mic" gives the cleaned mic alone.
    static func mix(_ id: UUID, from: Double, to: Double, talking: String) -> [Int16] {
        let g: (Float, Float) = talking == "Them" ? (otherSide, 1) : talking == "mic" ? (1, 0) : (1, otherSide)
        return mix(id, from: from, to: to) { _ in g }
    }

    /// Both sides from `from` to `to`, 16 kHz, the mic with the echo taken out. `gains(t)` gives
    /// the (you, them) volume at t, eased across each 20 ms so a change doesn't click.
    static func mix(_ id: UUID, from: Double, to: Double, gains: (Double) -> (Float, Float)) -> [Int16] {
        let w0 = max(0, from - settle)
        let lead = Double(EchoCanceller.lead) / 16000
        let far = CallAudio.load(id, "Them", ranges: [(w0, to + lead)], limit: .infinity) ?? []
        var mic = CallAudio.load(id, "You", ranges: [(w0, to)], limit: .infinity) ?? []
        if !mic.isEmpty && !far.isEmpty { mic = EchoCanceller.clean(mic: mic, far: far, lag: lag(id, near: from)) }
        let skip = Int((from - w0) * 16000), n = Int((to - from) * 16000)
        func cut(_ s: [Int16]) -> ArraySlice<Int16> { s.count > skip ? s[skip..<min(s.count, skip + n)] : [] }
        let you = cut(mic), them = cut(far.count > skip + n ? Array(far[0..<(skip + n)]) : far)
        let count = max(you.count, them.count)
        var out = [Int16](repeating: 0, count: count)
        let block = 320
        var prev = gains(from)
        var b = 0
        while b < count {
            let g = gains(from + Double(b) / 16000)
            let e = min(count, b + block)
            for i in b..<e {
                let k = Float(i - b) / Float(e - b)
                let gy = prev.0 + (g.0 - prev.0) * k, gt = prev.1 + (g.1 - prev.1) * k
                var v: Float = 0
                if i < you.count { v += Float(you[you.startIndex + i]) * gy }
                if i < them.count { v += Float(them[them.startIndex + i]) * gt }
                out[i] = Int16(max(-32768, min(32767, v)))
            }
            prev = g; b = e
        }
        return out
    }

    /// The call's echo delay, measured once from a minute around the first line played. A clip is
    /// often too short, or too quiet on the computer side, to measure on its own.
    private static var lags: [UUID: Int?] = [:]
    private static let lagLock = NSLock()
    static func lag(_ id: UUID, near t: Double) -> Int? {
        lagLock.lock(); if let l = lags[id] { lagLock.unlock(); return l }; lagLock.unlock()
        let a = max(0, t - 30), b = t + 30
        guard let far = CallAudio.load(id, "Them", ranges: [(a, b + 1)], limit: .infinity),
              let mic = CallAudio.load(id, "You", ranges: [(a, b)], limit: .infinity) else { return nil }
        let l = EchoCanceller.delay(mic: mic, far: far)
        debugLog("playback echo delay \(l.map { "\($0 / 16) ms" } ?? "none")")
        lagLock.lock(); lags[id] = .some(l); lagLock.unlock()
        return l
    }
}

/// Marks the word being heard in a line as it plays. There are no word times saved, so each word
/// gets a share of the line's time in proportion to its length.
enum Karaoke {
    static func styled(_ base: AttributedString, text: String, from t0: Double, to t1: Double, now: Double?) -> AttributedString {
        guard let now = now, now >= t0 - 0.2, now <= t1 + 0.3, base.characters.count == text.count else { return base }
        var words: [(Int, Int)] = []          // character offsets of each word
        var i = 0, startW: Int?
        for c in text {
            if c.isWhitespace { if let s = startW { words.append((s, i)); startW = nil } }
            else if startW == nil { startW = i }
            i += 1
        }
        if let s = startW { words.append((s, i)) }
        guard !words.isEmpty else { return base }
        let weights = words.map { Double($0.1 - $0.0) + 1.5 }
        let total = weights.reduce(0, +)
        let at = max(0, min(1, (now - t0) / max(0.3, t1 - t0))) * total
        var acc = 0.0, k = words.count - 1
        for (j, w) in weights.enumerated() { acc += w; if acc >= at { k = j; break } }
        var s = base
        let a = s.characters.index(s.startIndex, offsetBy: words[k].0)
        let b = s.characters.index(s.startIndex, offsetBy: words[k].1)
        s[a..<b].backgroundColor = Brand.accent.opacity(0.28)
        return s
    }
}

/// A line's text, with the word being heard marked while it plays.
struct PlayingLineText: View {
    let base: AttributedString
    let text: String
    let from: Double
    let to: Double
    @ObservedObject var clock = PlayClock.shared
    var body: some View { Text(Karaoke.styled(base, text: text, from: from, to: to, now: clock.now)) }
}

/// Adds punctuation to run-on lines (long stretches with no full stops, lowercase "i"), copied from
/// a second engine's reading of the same audio. Only where both engines heard the same word, only
/// adding (a stop or comma Whisper left out, a capital after a new stop), never changing a word.
enum Punctuate {
    /// A line reads as a run-on when it has fewer than one sentence end per 25 words.
    static func isRunOn(_ text: String) -> Bool {
        let words = text.split(separator: " ").count
        let stops = text.filter { ".?!".contains($0) }.count
        return words >= 20 && Double(stops) < Double(words) / 25
    }

    /// "i", "i'm", "i've"… as a word → "I", "I'm", "I've".
    static func fixI(_ text: String) -> String {
        text.split(separator: " ", omittingEmptySubsequences: false).map { w -> String in
            let core = w.trimmingCharacters(in: .punctuationCharacters)
            guard core == "i" || core.hasPrefix("i'") || core.hasPrefix("i’") else { return String(w) }
            return w.replacingOccurrences(of: core, with: "I" + core.dropFirst())
        }.joined(separator: " ")
    }

    static func from(_ text: String, other: String) -> String {
        var shown = text.split(separator: " ").map(String.init)
        let theirs = other.split(separator: " ").map(String.init)
        // One normalised word per token; tokens that aren't exactly one word ("twenty-five") are skipped.
        func one(_ toks: [String]) -> [(n: String, i: Int)] {
            toks.enumerated().compactMap { i, t in let n = Doubts.norm(t); return n.count == 1 ? (n[0], i) : nil }
        }
        let a = one(shown), b = one(theirs)
        let ops = Doubts.align(a.map(\.n), b.map(\.n))
        let ends: Set<Character> = [".", "?", "!", ","]
        for op in ops where op.kind == .equal {
            let i = a[op.a.lowerBound].i, j = b[op.b.lowerBound].i
            guard i < shown.count - 1 else { continue }   // the line's own ending stays
            let mine = shown[i], other = theirs[j]
            guard let mark = other.last, ends.contains(mark), !(mine.last.map { ends.contains($0) } ?? false) else { continue }
            shown[i] = mine + String(mark)
            // A new sentence: capitalise the next word.
            if mark != ",", let next = shown[i + 1].first, next.isLowercase {
                shown[i + 1] = next.uppercased() + shown[i + 1].dropFirst()
            }
        }
        return fixI(shown.joined(separator: " "))
    }
}

/// Suggests a name you know where the transcript has a word that sounds like it ("Marlo" when
/// your vocabulary has "Marlow"). Names come from your vocabulary, people you've named, the
/// calendar invite and the call's title. Only suggests: the text isn't changed.
///
/// Why not give the names to the speech engine instead: tried on a real call (tools/eval), a name
/// list in Whisper's prompt fixed some names but broke everyday words and added a name where none
/// was said.
enum NameHints {
    static func names(for m: Meeting) -> [String] {
        let generic: Set<String> = ["call", "meeting", "google", "meet", "zoom", "teams", "sync", "weekly", "catch", "chat", "intro", "and", "with", "the"]
        var out = Settings.shared.vocab.map(\.word) + People.shared.names + (m.invited ?? []) + Array(m.names?.values ?? [:].values)
        out += m.title.split(separator: " ").map(String.init).filter { w in w.first?.isUppercase == true && !generic.contains(w.lowercased()) }
        // One entry per word of a name ("Acme Robotics" → both), long enough to compare.
        var seen = Set<String>(), words: [String] = []
        for n in out { for w in n.split(whereSeparator: { !$0.isLetter }) where w.count >= 4 {
            let s = String(w); if seen.insert(s.lowercased()).inserted { words.append(s) }
        } }
        return words
    }

    /// A rough sound key: vowels after the first letter become "a", a few spellings that sound
    /// alike are merged, and doubled letters are collapsed.
    static func key(_ word: String) -> String {
        var s = word.lowercased().filter(\.isLetter)
        for (a, b) in [("ph", "f"), ("ck", "k"), ("gh", "g"), ("qu", "kw"), ("x", "ks"), ("c", "k"), ("q", "k"), ("z", "s"), ("y", "i")] { s = s.replacingOccurrences(of: a, with: b) }
        var out = ""
        for (i, ch) in s.enumerated() {
            var c = ch
            if i > 0 && "aeiou".contains(c) { c = "a" }
            if i > 0 && c == "h" { continue }
            if out.last != c { out.append(c) }
        }
        return out
    }

    /// In the Mac's English dictionary.
    static func isWord(_ w: String) -> Bool {
        let checker = NSSpellChecker.shared
        return checker.checkSpelling(of: w, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
    }

    static func similar(_ a: String, _ b: String) -> Double {
        let x = Array(key(a)), y = Array(key(b))
        guard x.count >= 3, y.count >= 3 else { return 0 }
        var d = Array(0...y.count)
        for i in 1...x.count {
            var prev = d[0]; d[0] = i
            for j in 1...y.count { let t = d[j]; d[j] = min(d[j] + 1, d[j - 1] + 1, prev + (x[i - 1] == y[j - 1] ? 0 : 1)); prev = t }
        }
        return 1 - Double(d[y.count]) / Double(max(x.count, y.count))
    }

    /// Suggestions for one line: words that are capitalised mid-sentence, or already in doubt, and
    /// sound like a known name without being it.
    static func suggest(_ text: String, doubts: [Doubt]?, names: [String]) -> [Doubt] {
        guard !names.isEmpty else { return [] }
        let toks = text.split(separator: " ").map(String.init)
        let doubtful = Set((doubts ?? []).flatMap { Doubts.norm($0.said) })
        var out: [Doubt] = []
        for (i, t) in toks.enumerated() {
            let w = t.trimmingCharacters(in: .punctuationCharacters)
            guard w.count >= 3 else { continue }
            let midCapital = w.first?.isUppercase == true && i > 0 && !(toks[i - 1].last.map { ".?!".contains($0) } ?? false)
            guard midCapital || doubtful.contains(w.lowercased()) else { continue }
            // An ordinary word ("there", "machine") isn't a misheard name, unless it's capitalised mid-sentence.
            if !midCapital && isWord(w.lowercased()) { continue }
            if names.contains(where: { $0.caseInsensitiveCompare(w) == .orderedSame }) { continue }
            if let best = names.map({ ($0, similar(w, $0)) }).max(by: { $0.1 < $1.1 }), best.1 >= 0.8,
               !out.contains(where: { $0.said == w }) {
                out.append(Doubt(said: w, alt: best.0, p: nil, key: true, hint: true))
            }
        }
        return out
    }
}
