import Foundation

/// Test bench: transcribes a saved call again with a chosen engine and settings, and writes the
/// lines to a file, without touching the call, the app's settings or the app's own engine.
///
///   Chinwag --eval <call id> [--engine whisper|parakeet] [--model file] [--vocab file]
///                            [--prefix text]
///                            [--from secs] [--to secs] [--out file]
///
/// The call is cut into turns exactly as "transcribe again" cuts it. Whisper runs in its own
/// whisper-server on port 8179; Parakeet runs through parakeet-cli on all turns at once.
/// Output is tab-separated: start, side, lowest word confidence (or -), text, word:confidence list.
/// Score it with tools/eval/score.py. Keep outputs next to the call (they hold call content).
enum Eval {
    static let port = Int(ProcessInfo.processInfo.environment["CHINWAG_EVAL_PORT"] ?? "") ?? 8179

    static func run(_ args: [String]) -> Never {
        func opt(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        // `--eval <id> --doubts`: what the second opinion would mark on the saved transcript, without saving.
        if args.contains("--doubts"), let id = opt("--eval").flatMap(UUID.init(uuidString:)),
           let m = MeetingStore.shared.meetings.first(where: { $0.id == id }) {
            let started = Date()
            // `--cache file`: keep the second engine's readings, so the rules can be tried again quickly.
            var heard: [String]
            if let c = opt("--cache"), let d = FileManager.default.contents(atPath: c), let h = try? JSONDecoder().decode([String].self, from: d), h.count == m.lines.count {
                heard = h
            } else {
                heard = SecondOpinion.listen(id, lines: m.lines, echo: Settings.shared.echoCancel)
                if let c = opt("--cache") { try? JSONEncoder().encode(heard).write(to: URL(fileURLWithPath: c)) }
            }
            var all = 0, important = 0, lines = 0
            var runOn = 0, fixed = 0
            var punct = ""
            for (l, other) in zip(m.lines, heard) {
                if Punctuate.isRunOn(l.text) {
                    runOn += 1
                    let p = Punctuate.from(Punctuate.fixI(l.text), other: other)
                    if !Punctuate.isRunOn(p) { fixed += 1 }
                    if punct.isEmpty || punct.count < 2000 { punct += "  before: \(l.text.prefix(160))\n  after:  \(p.prefix(160))\n" }
                }
                let diff = other.isEmpty && l.text.split(separator: " ").count <= 3 ? [] : Doubts.disagreements(l.text, other)
                all += diff.count
                let imp = diff.filter(\.important)
                important += imp.count
                if !imp.isEmpty { lines += 1 }
                for d in imp { print(String(format: "%7.1f %-4@ %@  →  %@", l.t, l.who, d.said, d.alt ?? "")) }
            }
            // `--names file`: which names you know would be suggested where (instead of the app's list).
            let names = opt("--names").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }.map { t in
                t.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }.flatMap { $0.split(separator: " ").map(String.init) }.filter { $0.count >= 4 }
            } ?? NameHints.names(for: m)
            var hints = 0
            for (l, other) in zip(m.lines, heard) {
                let d = Doubts.disagreements(l.text, other)
                for h in NameHints.suggest(l.text, doubts: d, names: names) { hints += 1; print(String(format: "  hint %7.1f %@  →  maybe %@", l.t, h.said, h.alt ?? "")) }
            }
            print("name hints \(hints) from \(names.count) names")
            print(punct)
            print("run-on lines \(runOn), no longer run-on after punctuation \(fixed)")
            print("lines \(m.lines.count), disagreements \(all), names/numbers \(important) on \(lines) lines, \(Int(Date().timeIntervalSince(started))) s")
            exit(0)
        }
        guard let idText = opt("--eval"), let id = UUID(uuidString: idText) else {
            FileHandle.standardError.write("usage: Chinwag --eval <call id> [--engine whisper|parakeet] [--model file] [--vocab file] [--from s] [--to s] [--out file]\n".data(using: .utf8)!)
            exit(2)
        }
        let engine = opt("--engine") ?? "whisper"
        let from = Double(opt("--from") ?? "") ?? 0
        let to = Double(opt("--to") ?? "") ?? .infinity
        let vocab = opt("--vocab").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") } ?? []
        let out = opt("--out")

        let started = Date()
        let (all, audio) = MeetingRecorder.cutTurns(id, echo: Settings.shared.echoCancel)
        let turns = all.filter { $0.t + Double($0.n) / 16000 >= from && $0.t <= to }
        guard !turns.isEmpty else { FileHandle.standardError.write("no turns (is the call's audio saved?)\n".data(using: .utf8)!); exit(1) }
        func clip(_ t: MeetingRecorder.Turn) -> [Int16] {
            let side = audio[t.who] ?? []
            return Array(side[min(t.lo, side.count)..<min(t.lo + t.n, side.count)])
        }

        var rows: [(t: Double, who: String, conf: Double?, text: String, words: [Engine.Word])] = []
        switch engine {
        case "parakeet":
            let model = opt("--model") ?? "\(modelDir)/ggml-parakeet-tdt-0.6b-v3-f16.bin"
            let texts = Parakeet.transcribe(turns.map(clip), model: model)
            for (t, r) in zip(turns, texts) {
                let text = Cleanup.basic(r.text, vocab: [], removeFillers: false)
                if MeetingRecorder.keep(text, seconds: Double(t.n) / 16000) { rows.append((t.t, t.who, r.minConf, text, [])) }
            }
        default:
            let model = opt("--model") ?? modelPath
            guard let server = startServer(model) else { FileHandle.standardError.write("whisper-server didn't start\n".data(using: .utf8)!); exit(1) }
            defer { server.terminate() }
            // A vocabulary goes in front of the context, as dictation does it.
            let prefix = [opt("--prefix") ?? "", vocab.isEmpty ? "" : vocab.joined(separator: ", ")].filter { !$0.isEmpty }.joined(separator: " ")
            for (n, t) in turns.enumerated() {
                let context = (rows.last { $0.who == t.who && $0.t > t.t - 20 }?.text.split(separator: " ").suffix(25).joined(separator: " ")) ?? ""
                let prompt = [prefix, context].filter { !$0.isEmpty }.joined(separator: ". ")
                guard let r = request(Mic.wav(clip(t)), prompt: prompt) else { FileHandle.standardError.write("engine failed at \(t.t)\n".data(using: .utf8)!); continue }
                let text = Cleanup.basic(r.text, vocab: [], removeFillers: false)
                let said = text.lowercased().trimmingCharacters(in: .punctuationCharacters)
                let echo = context.split(separator: " ").count > 0 && said.split(separator: " ").count >= 3 && context.lowercased().contains(said)
                if MeetingRecorder.keep(text, seconds: Double(t.n) / 16000) && !echo { rows.append((t.t, t.who, r.minConf, text, r.words)) }
                if n % 25 == 0 { FileHandle.standardError.write("\(n)/\(turns.count)\n".data(using: .utf8)!) }
            }
            server.terminate()
        }
        var lines = "# eval engine=\(engine) model=\((opt("--model") ?? "default")) vocab=\(vocab.count) prefix=\(opt("--prefix") != nil) turns=\(turns.count) secs=\(Int(Date().timeIntervalSince(started)))\n"
        for r in rows {
            // Fifth column: every word with its confidence (word:p|word:p), for calibrating.
            let words = r.words.map { "\($0.w.replacingOccurrences(of: "|", with: "")):\(String(format: "%.2f", $0.p))" }.joined(separator: "|")
            lines += String(format: "%.1f\t%@\t%@\t%@\t%@\n", r.t, r.who, r.conf.map { String(format: "%.2f", $0) } ?? "-", r.text.replacingOccurrences(of: "\t", with: " "), words)
        }
        if let out = out { try? lines.write(toFile: out, atomically: true, encoding: .utf8) } else { print(lines, terminator: "") }
        FileHandle.standardError.write("done: \(rows.count) lines in \(Int(Date().timeIntervalSince(started))) s\n".data(using: .utf8)!)
        exit(0)
    }

    static func startServer(_ model: String) -> Process? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: serverBin)
        p.arguments = ["-m", model, "--host", "127.0.0.1", "--port", "\(port)", "-t", "\(max(4, ProcessInfo.processInfo.activeProcessorCount - 2))", "-nt"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        for _ in 0..<120 {   // up to a minute to load the model
            Thread.sleep(forTimeInterval: 0.5)
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!); req.timeoutInterval = 1
            if sync(req) != nil { return p }
        }
        p.terminate(); return nil
    }

    static func sync(_ req: URLRequest) -> Data? {
        let done = DispatchSemaphore(value: 0)
        var out: Data?
        URLSession.shared.dataTask(with: req) { d, r, _ in if r != nil { out = d ?? Data() }; done.signal() }.resume()
        done.wait()
        return out
    }

    static func request(_ wav: Data, prompt: String) -> Engine.Reply? {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/inference")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        let (body, type) = Engine.form(wav, prompt: prompt, language: Settings.shared.language)
        req.setValue(type, forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        return sync(req).flatMap { Engine.reply(from: $0) }
    }
}

/// Shared bits of talking to whisper-server.
enum Engine {
    struct Reply { var text: String; var minConf: Double?; var words: [Word] }
    struct Word: Codable, Hashable { var w: String; var p: Double }

    static func form(_ wav: Data, prompt: String, language: String) -> (Data, String) {
        let b = "chinwag-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(b)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("response_format", "verbose_json")
        field("temperature", "0.0")
        field("language", language)
        if !prompt.isEmpty { field("prompt", prompt) }
        body.append("--\(b)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wav)
        body.append("\r\n--\(b)--\r\n".data(using: .utf8)!)
        return (body, "multipart/form-data; boundary=\(b)")
    }

    /// Text (with App.speech's noise filter) and per-word confidence from a verbose_json reply.
    static func reply(from data: Data) -> Reply? {
        guard let text = App.speech(from: data), !text.hasPrefix("{\"error\"") else { return nil }
        return Reply(text: text, minConf: nil, words: []).withWords(from: data)
    }

    /// Whisper splits words into tokens (" No" + "vo"); joins them back into words, each with the
    /// lowest confidence of its tokens.
    static func words(from data: Data) -> [Word] {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let segs = j["segments"] as? [[String: Any]] else { return [] }
        var out: [Word] = []
        for s in segs {
            for t in (s["words"] as? [[String: Any]]) ?? [] {
                guard let w = t["word"] as? String, let p = t["probability"] as? Double else { continue }
                if w.hasPrefix("[") || w.hasPrefix("<|") { continue }
                let piece = w.trimmingCharacters(in: .whitespaces)
                if piece.isEmpty { continue }
                let joinsPrevious = !w.hasPrefix(" ") && !out.isEmpty && !(piece.first.map { $0.isPunctuation } ?? false)
                if joinsPrevious { out[out.count - 1].w += piece; out[out.count - 1].p = min(out[out.count - 1].p, p) }
                else if piece.allSatisfy({ $0.isPunctuation }), !out.isEmpty { out[out.count - 1].w += piece }
                else { out.append(Word(w: piece, p: p)) }
            }
        }
        return out
    }
}

extension Engine.Reply {
    func withWords(from data: Data) -> Engine.Reply {
        var r = self
        r.words = text.isEmpty ? [] : Engine.words(from: data)
        r.minConf = r.words.map(\.p).min()
        return r
    }
}

/// NVIDIA Parakeet TDT through whisper.cpp's parakeet-cli. It has no server, so a batch of clips
/// goes through one run of the tool (the model loads once).
enum Parakeet {
    static let bin = [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/parakeet-cli").path, "/opt/homebrew/bin/parakeet-cli", "/usr/local/bin/parakeet-cli"].first { FileManager.default.isExecutableFile(atPath: $0) }

    struct Result { var text: String; var minConf: Double? }

    static func transcribe(_ clips: [[Int16]], model: String) -> [Result] {
        guard let bin = bin else { return clips.map { _ in Result(text: "", minConf: nil) } }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chinwag-parakeet-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var files: [String] = []
        for (i, c) in clips.enumerated() {
            let f = dir.appendingPathComponent(String(format: "%05d.wav", i)).path
            // Parakeet needs a little room at the edges, like any model; pad 0.2 s of silence.
            let pad = [Int16](repeating: 0, count: 3200)
            try? Mic.wav(pad + c + pad).write(to: URL(fileURLWithPath: f))
            files.append(f)
        }
        var results = [Result](repeating: Result(text: "", minConf: nil), count: clips.count)
        // A few hundred files per run keeps the argument list short.
        for start in stride(from: 0, to: files.count, by: 200) {
            let chunk = Array(files[start..<min(start + 200, files.count)])
            let p = Process()
            p.executableURL = URL(fileURLWithPath: bin)
            p.arguments = ["-m", model, "-ps", "-otxt"] + chunk
            // Text goes to <file>.txt; the per-token detail (--print-segments) comes on stderr.
            let pipe = Pipe()
            p.standardOutput = FileHandle.nullDevice; p.standardError = pipe
            guard (try? p.run()) != nil else { continue }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let confs = confidences(String(decoding: data, as: UTF8.self), count: chunk.count)
            for (k, f) in chunk.enumerated() {
                let text = (try? String(contentsOfFile: f + ".txt", encoding: .utf8)) ?? ""
                results[start + k] = Result(text: text.trimmingCharacters(in: .whitespacesAndNewlines), minConf: k < confs.count ? confs[k] : nil)
            }
        }
        return results
    }

    /// The lowest word-token confidence for each file, from --print-segments output: a
    /// "Processing file:" line per file, then token lines with p=….
    static func confidences(_ out: String, count: Int) -> [Double?] {
        var res: [Double?] = []
        var current: Double? = nil
        var inFile = false
        for line in out.split(separator: "\n") {
            if line.hasPrefix("Processing file:") {
                if inFile { res.append(current) }
                inFile = true; current = nil
            } else if let r = line.range(of: " p=") {
                let num = line[r.upperBound...].prefix { $0 == "." || $0.isNumber }
                // Skip punctuation tokens ("," "."): only words count.
                let token = line.split(separator: "\"").dropFirst().first.map(String.init) ?? ""
                let isWord = token.contains { $0.isLetter || $0.isNumber }
                if let p = Double(num), isWord { current = min(current ?? 1, p) }
            }
        }
        if inFile { res.append(current) }
        return res
    }
}
