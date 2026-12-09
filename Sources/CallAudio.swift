import AVFoundation

/// Call audio, one file per side ("You" = the microphone, "Them" = what the computer played), so a
/// call can be transcribed again later and the other side can be split into separate speakers.
/// During the call each side is written as 16 kHz WAV, which survives a crash. When the call is
/// done it is packed into AAC (.m4a, about 14 MB per side per hour) and the WAV is deleted.
/// Files live in ~/Library/Application Support/Chinwag/meetings/audio, named <meeting id>-you/-them.
enum CallAudio {
    static let dir = MeetingStore.shared.dir.appendingPathComponent("audio")
    static let sides = ["You", "Them"]

    static func url(_ id: UUID, _ who: String, _ ext: String) -> URL {
        dir.appendingPathComponent("\(id.uuidString)-\(who.lowercased()).\(ext)")
    }

    /// The saved files for a meeting, packed or not.
    static func files(_ id: UUID) -> [URL] {
        sides.flatMap { w in ["m4a", "wav"].map { url(id, w, $0) } }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func delete(_ id: UUID) {
        for f in files(id) { try? FileManager.default.removeItem(at: f) }
    }

    /// A WAV left by a crash still says it holds no audio: its sizes are only written when the
    /// file is closed. Set them from the real file size so the audio can be read.
    static func repair(_ wav: URL) {
        guard let h = try? FileHandle(forUpdating: wav) else { return }
        defer { try? h.close() }
        let total = (try? h.seekToEnd()) ?? 0
        guard total > 44, (try? h.seek(toOffset: 0)) != nil, let head = try? h.read(upToCount: 4096), head.count >= 12 else { return }
        let bytes = [UInt8](head)
        func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        // Walk the chunks to the "data" one.
        var i = 12
        while i + 8 <= bytes.count {
            let id = String(bytes: bytes[i..<i + 4], encoding: .ascii) ?? ""
            let size = Int(UInt32(bytes[i + 4]) | UInt32(bytes[i + 5]) << 8 | UInt32(bytes[i + 6]) << 16 | UInt32(bytes[i + 7]) << 24)
            if id == "data" {
                let real = UInt32(min(UInt64(UInt32.max), total - UInt64(i + 8)) & ~1)
                guard size != Int(real) else { return }
                try? h.seek(toOffset: 4); h.write(u32(UInt32(min(UInt64(UInt32.max), total - 8))))
                try? h.seek(toOffset: UInt64(i + 4)); h.write(u32(real))
                debugLog("repaired \(wav.lastPathComponent): \(real / 32000) s")
                return
            }
            i += 8 + size + (size & 1)
        }
    }

    /// WAV → AAC for both sides. Runs off the main thread.
    static func pack(_ id: UUID, then: (() -> Void)? = nil) {
        DispatchQueue.global(qos: .utility).async {
            defer { then?() }
            for w in sides {
                let wav = url(id, w, "wav"), m4a = url(id, w, "m4a")
                guard FileManager.default.fileExists(atPath: wav.path) else { continue }
                repair(wav)
                if convert(wav, to: m4a) { try? FileManager.default.removeItem(at: wav) }
                else { try? FileManager.default.removeItem(at: m4a) }
            }
        }
    }

    private static func convert(_ src: URL, to dst: URL) -> Bool {
        guard let input = try? AVAudioFile(forReading: src) else { return false }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000,
                                       AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32000]
        guard let output = try? AVAudioFile(forWriting: dst, settings: settings, commonFormat: input.processingFormat.commonFormat,
                                            interleaved: input.processingFormat.isInterleaved),
              let buf = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 160_000) else { return false }
        var frames: AVAudioFramePosition = 0
        do {
            while input.framePosition < input.length {
                try input.read(into: buf)
                if buf.frameLength == 0 { break }
                try output.write(from: buf)
                frames += AVAudioFramePosition(buf.frameLength)
            }
        } catch { return false }
        return frames > 0   // an empty result would replace real audio with nothing
    }

    /// Only the given stretches (seconds) of one side's audio, joined, up to `limit` seconds: for
    /// learning a voice without reading the whole call into memory.
    static func load(_ id: UUID, _ who: String, ranges: [(Double, Double)], limit: Double = 60) -> [Int16]? {
        for ext in ["wav", "m4a"] {
            let u = url(id, who, ext)
            guard FileManager.default.fileExists(atPath: u.path) else { continue }
            if ext == "wav" { repair(u) }
            guard let f = try? AVAudioFile(forReading: u, commonFormat: .pcmFormatInt16, interleaved: true),
                  f.processingFormat.sampleRate == 16000 else { continue }
            var out: [Int16] = []
            for (a, b) in ranges.sorted(by: { ($0.1 - $0.0) > ($1.1 - $1.0) }) where b - a >= 1 {
                let lo = AVAudioFramePosition(a * 16000), n = AVAudioFrameCount(min(b - a, limit) * 16000)
                guard lo < f.length, let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: n) else { continue }
                f.framePosition = lo
                guard (try? f.read(into: buf, frameCount: n)) != nil, let p = buf.int16ChannelData?[0] else { continue }
                out.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(buf.frameLength)))
                if Double(out.count) / 16000 >= limit { break }
            }
            return out
        }
        return nil
    }

    /// One side's audio as 16 kHz samples, from whichever file exists.
    static func load(_ id: UUID, _ who: String) -> [Int16]? {
        // The WAV first: while it's being packed, the .m4a beside it is only half written.
        for ext in ["wav", "m4a"] {
            let u = url(id, who, ext)
            if ext == "wav" { repair(u) }
            guard FileManager.default.fileExists(atPath: u.path),
                  let f = try? AVAudioFile(forReading: u, commonFormat: .pcmFormatInt16, interleaved: true),
                  f.processingFormat.sampleRate == 16000,
                  let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 160_000) else { continue }
            var out: [Int16] = []
            out.reserveCapacity(Int(f.length))
            while f.framePosition < f.length {
                guard (try? f.read(into: buf)) != nil, buf.frameLength > 0, let p = buf.int16ChannelData?[0] else { break }
                out.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(buf.frameLength)))
            }
            return out
        }
        return nil
    }

    /// At launch: pack WAVs left behind by a crash, and delete audio older than the setting allows.
    static func tidy(days: Int, except current: UUID?) {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let all = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            let cutoff = Date().addingTimeInterval(-Double(max(days, 0)) * 86400)
            var leftover = Set<UUID>()
            for f in all {
                guard let id = UUID(uuidString: String(f.lastPathComponent.prefix(36))), id != current else { continue }
                let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
                if days >= 0 && date < cutoff { try? fm.removeItem(at: f); continue }
                if f.pathExtension == "wav" { leftover.insert(id) }
            }
            for id in leftover {
                for w in sides { repair(url(id, w, "wav")) }
                pack(id)
            }
        }
    }
}

/// Writes one side of a call to a WAV file. Each chunk is placed at its time in the call: if the
/// side went quiet (a device switch, the mic paused), the gap is filled with silence so both files
/// line up with the transcript's timestamps.
final class CallAudioWriter {
    private var file: AVAudioFile?
    private var written = 0
    private let start: Date

    init?(_ url: URL, start: Date) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        guard let f = try? AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true) else { return nil }
        file = f
        self.start = start
    }

    func write(_ samples: [Int16]) {
        guard let f = file else { return }
        let due = Int(Date().timeIntervalSince(start) * 16000) - samples.count
        if due - written > 8000 { append(f, [Int16](repeating: 0, count: due - written)) }
        append(f, samples)
    }

    private func append(_ f: AVAudioFile, _ s: [Int16]) {
        guard !s.isEmpty, let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(s.count)),
              let p = buf.int16ChannelData?[0] else { return }
        s.withUnsafeBufferPointer { p.update(from: $0.baseAddress!, count: s.count) }
        buf.frameLength = AVAudioFrameCount(s.count)
        if (try? f.write(from: buf)) != nil { written += s.count }
    }

    /// Finishes the file (the WAV header is completed when the file object goes away).
    func close() { file = nil }
}
