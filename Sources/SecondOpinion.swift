import Foundation

/// After a call, a second speech engine (NVIDIA Parakeet, through whisper.cpp's parakeet-cli)
/// listens to each line again. Where it hears different words, the line gets a Doubt with the
/// other reading, so the user knows which spots to listen to. The text itself never changes.
///
/// Why two engines: on a real call (see tools/eval), Whisper got names and numbers right that
/// Parakeet missed, and Parakeet got everyday words right that Whisper missed. Where they
/// disagree is where the errors are; where they agree, both are usually right.
enum SecondOpinion {
    static let modelName = "ggml-parakeet-tdt-0.6b-v3-q8_0.bin"
    static let source = URL(string: "https://huggingface.co/ggml-org/parakeet-GGUF/resolve/main/\(modelName)")!
    static let sha256 = "4d64e9e96c2792186d072fde0034df0ad670cf680a2f53069052ead827fd600e"
    static let bytes: Int64 = 668_757_119
    static var modelFile: String { "\(modelDir)/\(modelName)" }
    static var hasModel: Bool { FileManager.default.fileExists(atPath: modelFile) }
    static var hasTool: Bool { Parakeet.bin != nil }
    static var available: Bool { hasTool && hasModel }

    /// Second readings for these lines, in order ("" where nothing was heard).
    static func listen(_ id: UUID, lines: [MeetingLine], echo: Bool) -> [String] {
        let them = CallAudio.load(id, "Them")
        var audio: [String: [Int16]] = [:]
        if let t = them { audio["Them"] = t }
        if var you = CallAudio.load(id, "You") {
            if echo, let far = them { you = EchoCanceller.clean(mic: you, far: far) }
            audio["You"] = you
        }
        let clips = lines.map { l -> [Int16] in
            guard let side = audio[l.who] else { return [] }
            let lo = max(0, Int((l.t - 0.1) * 16000)), hi = min(side.count, Int((l.last + 0.3) * 16000))
            return lo < hi ? Array(side[lo..<hi]) : []
        }
        return Parakeet.transcribe(clips, model: modelFile).map(\.text)
    }
}

extension MeetingRecorder {
    /// Runs the second engine over a finished call and marks the lines where it disagrees. Lines
    /// the user edited meanwhile are left alone. Calls `then` when done (or straight away when the
    /// setting is off, the engine isn't installed, or the audio is gone).
    func secondOpinion(_ id: UUID, then: (() -> Void)? = nil) {
        // Without the second engine, names you know can still be suggested.
        if !(Settings.shared.secondOpinion && SecondOpinion.available) { nameHints(id); then?(); return }
        guard checkingID == nil,
              let m = MeetingStore.shared.meetings.first(where: { $0.id == id }), !m.lines.isEmpty,
              !CallAudio.files(id).isEmpty else { then?(); return }
        checkingID = id
        let lines = m.lines
        let names = NameHints.names(for: m)
        let echo = Settings.shared.echoCancel
        let started = Date()
        DispatchQueue.global(qos: .utility).async {
            let heard = SecondOpinion.listen(id, lines: lines, echo: echo)
            DispatchQueue.main.async {
                var flagged = 0, repunctuated = 0
                if heard.count == lines.count {
                    MeetingStore.shared.update(id) { meeting in
                        for (l, other) in zip(lines, heard) {
                            guard let i = meeting.lines.firstIndex(where: { $0.id == l.id }), meeting.lines[i].text == l.text else { continue }
                            let own = (meeting.lines[i].doubts ?? []).filter { $0.alt == nil }
                            // Run-on lines get the second engine's punctuation where both heard the same words.
                            var text = Punctuate.fixI(l.text)
                            if Punctuate.isRunOn(text) && !other.isEmpty { text = Punctuate.from(text, other: other); repunctuated += 1 }
                            meeting.lines[i].text = text
                            // A very short line the second engine heard nothing in is usually a
                            // backchannel it skipped, not an error.
                            let diff = other.isEmpty && text.split(separator: " ").count <= 3 ? [] : Doubts.disagreements(text, other)
                            var doubts = Doubts.merge(own, diff) ?? []
                            doubts += NameHints.suggest(text, doubts: doubts, names: names).filter { h in !doubts.contains { $0.said == h.said && $0.alt?.lowercased() == h.alt?.lowercased() } }
                            meeting.lines[i].doubts = doubts.isEmpty ? nil : doubts
                            flagged += diff.count
                        }
                        meeting.checked = Date()
                    }
                }
                debugLog(String(format: "second opinion %@: %d lines, %d disagreements, %d punctuated, %.0f s", String(id.uuidString.prefix(8)), lines.count, flagged, repunctuated, Date().timeIntervalSince(started)))
                self.checkingID = nil
                then?()
            }
        }
    }
}

extension MeetingRecorder {
    /// Marks words that sound like a name you know, on every line (see NameHints).
    func nameHints(_ id: UUID) {
        guard let m = MeetingStore.shared.meetings.first(where: { $0.id == id }) else { return }
        let names = NameHints.names(for: m)
        guard !names.isEmpty else { return }
        MeetingStore.shared.update(id) { meeting in
            for i in meeting.lines.indices {
                let kept = (meeting.lines[i].doubts ?? []).filter { $0.hint != true }
                let hints = NameHints.suggest(meeting.lines[i].text, doubts: kept, names: names)
                let all = kept + hints
                meeting.lines[i].doubts = all.isEmpty ? nil : all
            }
        }
    }
}

/// Downloads the second engine's model (about 670 MB) when the user turns the setting on.
final class SecondModelDownload: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = SecondModelDownload()
    @Published var progress: Double?
    @Published var failed = false
    private var task: URLSessionDownloadTask?

    func start() {
        guard task == nil, !SecondOpinion.hasModel else { return }
        progress = 0; failed = false
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        task = session.downloadTask(with: SecondOpinion.source)
        task?.resume()
        debugLog("second model download start")
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite t: Int64) {
        let p = Double(w) / Double(t > 0 ? t : SecondOpinion.bytes)
        DispatchQueue.main.async { if abs((self.progress ?? 0) - p) > 0.005 { self.progress = p } }
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, Updater.sha256(of: location) == SecondOpinion.sha256 else { fail("status=\(status) or hash mismatch"); return }
        let dest = URL(fileURLWithPath: SecondOpinion.modelFile)
        try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)
        do { try FileManager.default.moveItem(at: location, to: dest) } catch { fail("move: \(error.localizedDescription)"); return }
        debugLog("second model download done")
        task = nil
        DispatchQueue.main.async { self.progress = nil }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        Net.count(task)
        if let e = error { fail(e.localizedDescription) }
    }

    private func fail(_ why: String) {
        debugLog("second model download failed: \(why)")
        task = nil
        DispatchQueue.main.async { self.progress = nil; self.failed = true }
    }
}
