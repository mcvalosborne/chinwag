import Foundation

/// A voiceprint: 192 numbers that describe how someone sounds (NeMo TitaNet, through the
/// sherpa-onnx library in Application Support/Chinwag/speakers/lib). Two prints of the same person
/// point the same way; `similarity` near 1 means the same voice.
final class VoicePrint {
    static let shared = VoicePrint()
    private let q = DispatchQueue(label: "chinwag.voiceprint")
    private var ext: OpaquePointer?
    private var tried = false

    private typealias Create = @convention(c) (UnsafeRawPointer) -> OpaquePointer?
    private typealias Stream = @convention(c) (OpaquePointer) -> OpaquePointer?
    private typealias Accept = @convention(c) (OpaquePointer, Int32, UnsafePointer<Float>, Int32) -> Void
    private typealias Finish = @convention(c) (OpaquePointer) -> Void
    private typealias Ready = @convention(c) (OpaquePointer, OpaquePointer) -> Int32
    private typealias Compute = @convention(c) (OpaquePointer, OpaquePointer) -> UnsafePointer<Float>?
    private typealias Dim = @convention(c) (OpaquePointer) -> Int32
    private typealias FreeVec = @convention(c) (UnsafePointer<Float>) -> Void
    private var fStream: Stream!, fAccept: Accept!, fFinish: Finish!, fReady: Ready!, fCompute: Compute!, fDim: Dim!, fFree: FreeVec!, fFreeStream: Finish!

    /// Loaded the first time it's needed. The library is opened at run time, so Chinwag still runs
    /// when the speaker tools aren't installed.
    private func load() -> Bool {
        if tried { return ext != nil }
        tried = true
        let lib = Speakers.dir.appendingPathComponent("lib/libsherpa-onnx-c-api.dylib").path
        guard let h = dlopen(lib, RTLD_NOW) else { debugLog("voiceprint: can't open library"); return false }
        func sym<T>(_ name: String, _: T.Type) -> T? { dlsym(h, name).map { unsafeBitCast($0, to: T.self) } }
        guard let create = sym("SherpaOnnxCreateSpeakerEmbeddingExtractor", Create.self),
              let st = sym("SherpaOnnxSpeakerEmbeddingExtractorCreateStream", Stream.self),
              let ac = sym("SherpaOnnxOnlineStreamAcceptWaveform", Accept.self),
              let fi = sym("SherpaOnnxOnlineStreamInputFinished", Finish.self),
              let re = sym("SherpaOnnxSpeakerEmbeddingExtractorIsReady", Ready.self),
              let co = sym("SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding", Compute.self),
              let di = sym("SherpaOnnxSpeakerEmbeddingExtractorDim", Dim.self),
              let fr = sym("SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding", FreeVec.self),
              let fs = sym("SherpaOnnxDestroyOnlineStream", Finish.self) else { debugLog("voiceprint: missing functions"); return false }
        fStream = st; fAccept = ac; fFinish = fi; fReady = re; fCompute = co; fDim = di; fFree = fr; fFreeStream = fs
        // SherpaOnnxSpeakerEmbeddingExtractorConfig: { const char *model; int32 num_threads; int32 debug; const char *provider; }
        let model = strdup(Speakers.dir.appendingPathComponent("embedding.onnx").path)!
        let provider = strdup("cpu")!
        let cfg = UnsafeMutableRawPointer.allocate(byteCount: 24, alignment: 8)
        cfg.storeBytes(of: UnsafePointer(model), toByteOffset: 0, as: UnsafePointer<CChar>.self)
        cfg.storeBytes(of: Int32(2), toByteOffset: 8, as: Int32.self)
        cfg.storeBytes(of: Int32(0), toByteOffset: 12, as: Int32.self)
        cfg.storeBytes(of: UnsafePointer(provider), toByteOffset: 16, as: UnsafePointer<CChar>.self)
        ext = create(UnsafeRawPointer(cfg))
        cfg.deallocate(); free(model); free(provider)
        if ext == nil { debugLog("voiceprint: model failed to load") }
        return ext != nil
    }

    /// The voiceprint of some 16 kHz audio of one person, or nil if there's too little of it.
    /// Long audio is taken 8 s at a time and the prints averaged: the model's memory grows with
    /// the length of what it's given (about 940 MB for 60 s at once, 280 MB for 8 s).
    func of(_ samples: [Int16]) -> [Float]? {
        let chunk = 8 * 16000
        guard samples.count > chunk + chunk / 2 else { return one(samples) }
        var sum: [Float]?
        var i = 0
        while i + 3 * 16000 <= samples.count {
            if let v = autoreleasepool(invoking: { one(Array(samples[i..<min(i + chunk, samples.count)])) }) {
                sum = sum.map { zip($0, v).map { $0.0 + $0.1 } } ?? v
            }
            i += chunk
        }
        return sum.map(VoicePrint.unit)
    }

    private func one(_ samples: [Int16]) -> [Float]? {
        guard samples.count >= 16000 * 2 else { return nil }
        return q.sync {
            guard load(), let e = ext, let s = fStream(e) else { return nil }
            defer { fFreeStream(s) }
            let f = samples.map { Float($0) / 32768 }
            f.withUnsafeBufferPointer { fAccept(s, 16000, $0.baseAddress!, Int32(f.count)) }
            fFinish(s)
            guard fReady(e, s) != 0, let v = fCompute(e, s) else { return nil }
            defer { fFree(v) }
            return VoicePrint.unit(Array(UnsafeBufferPointer(start: v, count: Int(fDim(e)))))
        }
    }

    static func unit(_ v: [Float]) -> [Float] {
        let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
        return n > 0 ? v.map { $0 / n } : v
    }

    static func similarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return -1 }
        return zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    }

    /// Up to `limit` seconds of one person's audio, from the stretches where they talk.
    static func audio(_ samples: [Int16], _ ranges: [(Double, Double)], limit: Double = 60) -> [Int16] {
        var out: [Int16] = []
        for (a, b) in ranges.sorted(by: { ($0.1 - $0.0) > ($1.1 - $1.0) }) where b - a >= 1 {
            let lo = max(0, Int(a * 16000)), hi = min(samples.count, Int(b * 16000))
            if hi > lo { out += samples[lo..<hi] }
            if Double(out.count) / 16000 >= limit { break }
        }
        return out
    }
}

/// People the user has named in calls: offered when naming a speaker, and, once Chinwag has heard
/// them, recognised by voice in later calls. Kept in ~/Library/Application Support/Chinwag/people.json.
final class People: ObservableObject {
    struct Person: Codable, Identifiable {
        var name: String
        var voice: [Float]?       // average voiceprint
        var heard = 0             // how many calls the voiceprint was learned from
        var used = Date()
        var id: String { name.lowercased() }
    }

    static let shared = People()
    @Published private(set) var all: [Person] = []
    /// The same voice scores about 0.9 on clean audio; most different people stay under 0.4, but
    /// similar voices can reach 0.6. A guess also needs a clear lead over the next-best person.
    static let match: Float = 0.65
    static let lead: Float = 0.08
    private let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Chinwag/people.json")

    private init() {
        if let d = try? Data(contentsOf: url), let p = try? JSONDecoder().decode([Person].self, from: d) { all = p }
        // Names given in calls before this list existed (or while it was missing) join it too.
        var added = false
        for m in MeetingStore.shared.meetings {
            for n in (m.names ?? [:]).values where !n.isEmpty && !all.contains(where: { $0.id == n.lowercased() }) && !["you", "them"].contains(n.lowercased()) {
                all.append(Person(name: n, used: m.start)); added = true
            }
        }
        if added { save() }
    }

    /// Names, most recently used first.
    var names: [String] { all.sorted { $0.used > $1.used }.map(\.name) }

    private func save() {
        guard !Settings.snapshotMode else { return }
        try? JSONEncoder().encode(all).write(to: url, options: .atomic)
    }

    /// Main thread. Adds the name if it's new, and learns the voice if one is given.
    func remember(_ name: String, voice: [Float]? = nil) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !["you", "them"].contains(name.lowercased()) else { return }
        var p = all.first { $0.id == name.lowercased() } ?? Person(name: name)
        p.used = Date()
        if let v = voice, Settings.shared.recogniseVoices {
            if let old = p.voice, old.count == v.count {
                let n = Float(p.heard)
                p.voice = VoicePrint.unit(zip(old, v).map { ($0.0 * n + $0.1) / (n + 1) })
            } else { p.voice = v }
            p.heard += 1
        }
        all.removeAll { $0.id == p.id }
        all.append(p)
        save()
    }

    func forget(_ name: String) { all.removeAll { $0.id == name.lowercased() }; save() }
    func forgetVoices() { for i in all.indices { all[i].voice = nil; all[i].heard = 0 }; save() }

    /// Best name for each voiceprint, each person used at most once, or none if nobody is close.
    func guess(_ prints: [String: [Float]], skip: Set<String>) -> [String: String] {
        guard Settings.shared.recogniseVoices else { return [:] }
        var pairs: [(key: String, name: String, score: Float)] = []
        for (k, v) in prints {
            let scored = all.filter { !skip.contains($0.id) && $0.voice != nil }
                .map { (key: k, name: $0.name, score: VoicePrint.similarity(v, $0.voice!)) }.sorted { $0.score > $1.score }
            // Too close to call between two people: no guess for this voice.
            if scored.count > 1 && scored[0].score - scored[1].score < People.lead { continue }
            if let best = scored.first { pairs.append(best) }
        }
        var out: [String: String] = [:]
        var used = Set<String>()
        for x in pairs.sorted(by: { $0.score > $1.score }) where x.score >= People.match && out[x.key] == nil && !used.contains(x.name.lowercased()) {
            out[x.key] = x.name
            used.insert(x.name.lowercased())
            debugLog(String(format: "voice guess %@ = %.2f", x.key, x.score))
        }
        return out
    }
}
