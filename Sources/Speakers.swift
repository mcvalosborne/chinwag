import Foundation

/// Tells apart the people on the other side of a call, after the call, with sherpa-onnx
/// (pyannote segmentation + NeMo TitaNet speaker embeddings). Runs on this Mac. install.sh puts the
/// tool and its two models in ~/Library/Application Support/Chinwag/speakers.
enum Speakers {
    /// The disk-image build carries the tools in Contents/Resources/speakers; install.sh puts them
    /// in Application Support.
    static let dir: URL = {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/speakers")
        if FileManager.default.fileExists(atPath: bundled.appendingPathComponent("embedding.onnx").path) { return bundled }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Chinwag/speakers")
    }()
    static var tool: URL { dir.appendingPathComponent("bin/sherpa-onnx-offline-speaker-diarization") }

    static var available: Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: tool.path)
            && fm.fileExists(atPath: dir.appendingPathComponent("segmentation.onnx").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("embedding.onnx").path)
    }

    /// Writes 16 kHz samples as a WAV a piece at a time, so an hour of audio isn't copied whole.
    static func write(_ s: [Int16], to url: URL) -> Bool {
        guard FileManager.default.createFile(atPath: url.path, contents: Mic.wav([]).prefix(40)),
              let h = try? FileHandle(forWritingTo: url) else { return false }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        var size = UInt32(s.count * 2).littleEndian
        h.write(Data(bytes: &size, count: 4))
        var i = 0
        while i < s.count {
            autoreleasepool {
                let end = min(i + 160_000, s.count)
                s[i..<end].withUnsafeBufferPointer { h.write(Data(buffer: $0)) }
                i = end
            }
        }
        // Fix the RIFF size now that the data is in.
        var riff = UInt32(36 + s.count * 2).littleEndian
        try? h.seek(toOffset: 4); h.write(Data(bytes: &riff, count: 4))
        return true
    }

    /// The tool splits one person into many when the audio is rough (a compressed Meet call gave 31
    /// "speakers" for one person). Join groups that sound alike, by voiceprint, and fold groups with
    /// only a few seconds of talk into the closest-sounding one. Renumbers 1, 2, 3… by first talk.
    /// How alike two groups must sound to be joined. On a real call, big groups of the same person
    /// scored 0.90+ and small pieces (under ~40 s, rougher prints) 0.60–0.81; different people 0.21
    /// or less. Two similar synthetic voices with about a minute each scored 0.68, so groups that
    /// both have plenty of audio need a higher bar.
    static func sameVoice(_ shorter: Double) -> Float { shorter >= 45 ? 0.78 : 0.6 }
    static func merge(_ turns: [Turn], _ samples: [Int16]) -> [Turn] {
        var groups: [Int: [Turn]] = Dictionary(grouping: turns, by: \.speaker)
        guard groups.count > 1 else { return turns }
        func talk(_ g: [Turn]) -> Double { g.reduce(0) { $0 + $1.end - $1.start } }
        var prints: [Int: [Float]] = [:]
        for (k, g) in groups {
            let clip = VoicePrint.audio(samples, g.map { ($0.start, $0.end) }, limit: 30)
            if let v = autoreleasepool(invoking: { VoicePrint.shared.of(clip) }) { prints[k] = v }
        }
        guard !prints.isEmpty else { return turns }
        func join(_ from: Int, into to: Int) {
            let a = talk(groups[to] ?? []), b = talk(groups[from] ?? [])
            groups[to, default: []] += (groups[from] ?? []).map { Turn(start: $0.start, end: $0.end, speaker: to) }
            groups[from] = nil
            if let p = prints[to], let q = prints[from] {
                prints[to] = VoicePrint.unit(zip(p, q).map { ($0.0 * Float(a) + $0.1 * Float(b)) / Float(max(a + b, 1)) })
            }
            prints[from] = nil
        }
        // 1. Groups with too little audio for a print go to whoever talked most.
        let biggest = { groups.max { talk($0.value) < talk($1.value) }!.key }
        for k in Array(groups.keys) where prints[k] == nil && groups.count > 1 {
            let to = biggest(); if to != k { join(k, into: to) }
        }
        // 2. Join the two closest-sounding groups while they sound like the same person.
        while groups.count > 1 {
            var best: (Int, Int, Float, Float)?      // the pair furthest over its bar
            let keys = Array(prints.keys).sorted()
            for i in keys.indices { for j in keys.indices where j > i {
                let s = VoicePrint.similarity(prints[keys[i]]!, prints[keys[j]]!)
                let over = s - sameVoice(min(talk(groups[keys[i]]!), talk(groups[keys[j]]!)))
                if over > (best?.3 ?? -2) { best = (keys[i], keys[j], s, over) }
            } }
            guard let (a, b, s, over) = best, over >= 0 else { break }
            debugLog(String(format: "speakers merge %d+%d %.2f", a, b, s))
            talk(groups[a]!) >= talk(groups[b]!) ? join(b, into: a) : join(a, into: b)
        }
        // 3. A group with under 30 s of talk that sounds somewhat like someone is more likely a stray
        // piece of them (prints from short audio are rougher) than a new person.
        for (k, g) in groups.sorted(by: { talk($0.value) < talk($1.value) }) where groups.count > 1 && talk(g) < 30 {
            guard let p = prints[k], let (to, s) = prints.filter({ $0.key != k }).map({ ($0.key, VoicePrint.similarity(p, $0.value)) }).max(by: { $0.1 < $1.1 }),
                  s >= 0.35 else { continue }
            debugLog(String(format: "speakers fold %d into %d %.2f", k, to, s))
            join(k, into: to)
        }
        let all = groups.values.flatMap { $0 }.sorted { $0.start < $1.start }
        var number: [Int: Int] = [:]
        return all.map { t in
            if number[t.speaker] == nil { number[t.speaker] = number.count + 1 }
            return Turn(start: t.start, end: t.end, speaker: number[t.speaker]!)
        }
    }

    /// One stretch of one person talking, in seconds from the start of the audio.
    struct Turn { var start: Double; var end: Double; var speaker: Int }

    /// Who spoke when. `count` is how many people there are, if known; otherwise the tool decides.
    /// Speakers are numbered 1, 2, 3… in the order they first talk. Blocking: call off the main thread.
    static func find(_ samples: [Int16], count: Int?) -> [Turn]? {
        guard available, !samples.isEmpty else { return nil }
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("chinwag-speakers-\(UUID().uuidString).wav")
        guard write(samples, to: wav) else { return nil }
        defer { try? FileManager.default.removeItem(at: wav) }
        let p = Process()
        p.executableURL = tool
        var args = ["--segmentation.pyannote-model=\(dir.appendingPathComponent("segmentation.onnx").path)",
                    "--embedding.model=\(dir.appendingPathComponent("embedding.onnx").path)",
                    "--embedding.num-threads=4", "--segmentation.num-threads=2"]
        if let n = count, n > 0 { args.append("--clustering.num-clusters=\(n)") }
        else { args.append("--clustering.cluster-threshold=0.5") }
        p.arguments = args + [wav.path]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else {
            debugLog("speakers failed status=\(p.terminationStatus)")
            return nil
        }
        // Lines look like "12.181 -- 14.645 speaker_01".
        var raw: [(Double, Double, String)] = []
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ")
            guard f.count == 4, f[1] == "--", let a = Double(f[0]), let b = Double(f[2]), f[3].hasPrefix("speaker_") else { continue }
            raw.append((a, b, String(f[3])))
        }
        raw.sort { $0.0 < $1.0 }
        var number: [String: Int] = [:]
        return raw.map { a, b, s in
            if number[s] == nil { number[s] = number.count + 1 }
            return Turn(start: a, end: b, speaker: number[s]!)
        }
    }
}
