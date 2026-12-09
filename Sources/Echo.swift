import Accelerate
import AVFoundation
import Foundation

/// Takes the other side's voice out of your microphone when you're on speakers. Chinwag already
/// has the exact sound going to the speakers (the system-audio tap), so it can subtract it:
/// SpeexDSP's adaptive echo canceller learns how that sound reaches the mic, and its residual-echo
/// suppressor removes what's left. Gain control is off, and noise reduction is at its gentlest
/// (-5 dB): SpeexDSP only applies the residual-echo suppression when noise reduction is on.
/// Tuned on a real Mac mini speakers recording (echo 38 ms behind the reference): the canceller
/// alone took 8 dB off, with the suppressor 17.6 dB, and the speech engine heard nothing of the
/// other side. On a synthetic test your own voice changed by -0.4 dB, talking over them -1.4 dB.
final class EchoCanceller {
    static let frame = 320                       // 20 ms at 16 kHz
    private let st: OpaquePointer
    private let pp: OpaquePointer

    init(tailMs: Int = 300) {
        st = speex_echo_state_init(Int32(Self.frame), Int32(16 * tailMs))
        var rate: Int32 = 16000
        speex_echo_ctl(st, SPEEX_ECHO_SET_SAMPLING_RATE, &rate)
        pp = speex_preprocess_state_init(Int32(Self.frame), 16000)
        speex_preprocess_ctl(pp, SPEEX_PREPROCESS_SET_ECHO_STATE, UnsafeMutableRawPointer(st))
        var off: Int32 = 0, on: Int32 = 1
        speex_preprocess_ctl(pp, SPEEX_PREPROCESS_SET_AGC, &off)
        speex_preprocess_ctl(pp, SPEEX_PREPROCESS_SET_DEREVERB, &off)
        speex_preprocess_ctl(pp, SPEEX_PREPROCESS_SET_DENOISE, &on)
        var noise: Int32 = -5, echo: Int32 = -60
        speex_preprocess_ctl(pp, SPEEX_PREPROCESS_SET_NOISE_SUPPRESS, &noise)
        speex_preprocess_ctl(pp, SPEEX_PREPROCESS_SET_ECHO_SUPPRESS, &echo)
        speex_preprocess_ctl(pp, SPEEX_PREPROCESS_SET_ECHO_SUPPRESS_ACTIVE, &echo)
    }

    deinit {
        speex_echo_state_destroy(st)
        speex_preprocess_state_destroy(pp)
    }

    /// One 20 ms frame of microphone and of what was playing at that moment.
    func process(mic: [Int16], far: [Int16]) -> [Int16] {
        var out = [Int16](repeating: 0, count: Self.frame)
        mic.withUnsafeBufferPointer { m in far.withUnsafeBufferPointer { f in out.withUnsafeMutableBufferPointer { o in
            speex_echo_cancellation(st, m.baseAddress, f.baseAddress, o.baseAddress)
            _ = speex_preprocess_run(pp, o.baseAddress)
        } } }
        return out
    }

    /// The reference is given this far ahead of the mic. Timestamps come from when each chunk
    /// arrives, which can make the echo look early; the canceller can only model an echo that
    /// comes after its reference. 50 ms tested best (measured echo was 38 ms behind).
    static let lead = 800                        // 50 ms

    /// How far behind the computer audio its echo reaches the mic, in samples, measured from the
    /// audio itself. It isn't always the 38 ms the live canceller allows for: on a MacBook's
    /// speakers in a Teams call it was 300 ms (and drifted to 313 ms over the hour), past what the
    /// canceller can model, so it took almost nothing out. Correlates the two sides at 4 kHz over
    /// up to five 15-second stretches where the computer was loud, lags 0 to 800 ms, and takes the
    /// median of the stretches with a clear peak. Nil when no stretch has one (no echo to remove).
    static func delay(mic: [Int16], far: [Int16]) -> Int? {
        let d = 4, maxLag = 3200, win = 60_000              // at 4 kHz: 800 ms, 15 s
        func down(_ x: [Int16]) -> [Float] {
            var out = [Float](repeating: 0, count: x.count / d)
            x.withUnsafeBufferPointer { p in for i in 0..<out.count { var s = 0; for k in 0..<d { s += Int(p[i * d + k]) }; out[i] = Float(s) } }
            return out
        }
        let m = down(mic), f = down(far)
        let n = min(m.count - maxLag, f.count)
        guard n >= 16_000 else { return nil }                // under 4 s
        let w = min(win, n)
        // Candidate stretches, loudest computer audio first.
        var starts: [(Int, Float)] = []
        var s = 0
        while s + w <= n {
            var e: Float = 0; vDSP_svesq(Array(f[s..<s + w]), 1, &e, vDSP_Length(w))
            starts.append((s, e)); s += max(w / 2, 4000)
        }
        var lags: [Int] = []
        for (s, e) in starts.sorted(by: { $0.1 > $1.1 }).prefix(5) where e > 0 {
            let a = Array(m[s..<s + w + maxLag]), b = Array(f[s..<s + w])
            var c = [Float](repeating: 0, count: maxLag)
            vDSP_conv(a, 1, b, 1, &c, 1, vDSP_Length(maxLag), vDSP_Length(w))
            var mag = c.map(abs)
            var peak: Float = 0, at: vDSP_Length = 0
            vDSP_maxvi(mag, 1, &peak, &at, vDSP_Length(maxLag))
            mag.sort()
            let typical = mag[maxLag / 2]
            if typical > 0, peak / typical > 6 { lags.append(Int(at) * d) }
        }
        guard !lags.isEmpty else { return nil }
        return lags.sorted()[lags.count / 2]
    }

    /// Whole files, already lined up in time (as the call's saved audio is). For re-transcribing
    /// and playback. The reference is shifted so the echo lands where the canceller was tuned
    /// (88 ms after it: 38 ms echo plus the 50 ms lead), using the measured delay when there is one.
    static func clean(mic: [Int16], far: [Int16], lag: Int? = nil) -> [Int16] {
        let ec = EchoCanceller()
        let offset = (lag ?? delay(mic: mic, far: far)).map { 1408 - $0 } ?? lead
        var out = [Int16](); out.reserveCapacity(mic.count)
        let silent = [Int16](repeating: 0, count: frame)
        var i = 0
        while i + frame <= mic.count {
            let m = Array(mic[i..<i + frame])
            let a = i + offset
            let f = a >= 0 && a + frame <= far.count ? Array(far[a..<a + frame]) : silent
            out += ec.process(mic: m, far: f)
            i += frame
        }
        out += mic[i...]
        return out
    }
}

/// Live version: lines the mic and the computer audio up on the call's timeline (the same way the
/// saved files are), and lets a mic frame through only once the reference for it has arrived.
/// If the computer audio stops coming (tap off, device change), the mic carries on after 0.5 s.
final class LiveEcho {                           // used on the recorder's queue only
    private let ec = EchoCanceller()
    private let start: Date
    private var far: [Int16] = [], farBase = 0   // far[0] is at timeline sample farBase
    private var mic: [Int16] = [], micBase = 0
    private var farEnd: Int { farBase + far.count }
    private(set) var frames = 0

    init(start: Date) { self.start = start }

    private func due(_ n: Int) -> Int { Int(Date().timeIntervalSince(start) * 16000) - n }

    func feedFar(_ s: [Int16]) {
        let at = due(s.count)
        if at - farEnd > 8000 { far += [Int16](repeating: 0, count: at - farEnd) }
        far += s
    }

    /// Returns the mic audio that's ready, with the echo taken out.
    func feedMic(_ s: [Int16]) -> [Int16] {
        let at = due(s.count)
        if mic.isEmpty && micBase == 0 { micBase = max(0, at) }
        else if at - (micBase + mic.count) > 8000 { mic += [Int16](repeating: 0, count: at - (micBase + mic.count)) }
        mic += s
        return drain(force: false)
    }

    func flush() -> [Int16] { drain(force: true) }

    private func drain(force: Bool) -> [Int16] {
        let n = EchoCanceller.frame
        var out: [Int16] = []
        while mic.count >= n {
            let need = micBase + n + EchoCanceller.lead
            let stalled = (micBase + mic.count) - farEnd > 8000
            guard farEnd >= need || stalled || force else { break }
            let a = micBase + EchoCanceller.lead - farBase
            let f = a >= 0 && a + n <= far.count ? Array(far[a..<a + n]) : [Int16](repeating: 0, count: n)
            out += ec.process(mic: Array(mic[0..<n]), far: f)
            mic.removeFirst(n); micBase += n; frames += 1
        }
        if force && !mic.isEmpty { out += mic; micBase += mic.count; mic = [] }
        // Keep only the reference that can still be needed.
        let keep = micBase + EchoCanceller.lead - farBase
        if keep > 16000 { let drop = min(far.count, keep - 8000); far.removeFirst(drop); farBase += drop }
        return out
    }
}

/// Test hook: `--echo-test far.wav mic.wav out.wav` runs the canceller over two 16 kHz mono files.
enum EchoTest {
    static func read(_ path: String) -> [Int16]? {
        guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatInt16, interleaved: true),
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
              (try? f.read(into: buf)) != nil, let p = buf.int16ChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: p, count: Int(buf.frameLength)))
    }
    static func run(_ a: [String]) -> Never {
        guard a.count == 3, let far = read(a[0]), let mic = read(a[1]) else { print("usage: --echo-test far.wav mic.wav out.wav"); exit(1) }
        let t0 = Date()
        let out = EchoCanceller.clean(mic: mic, far: far)
        try? Mic.wav(out).write(to: URL(fileURLWithPath: a[2]))
        print(String(format: "processed %.1f s of audio in %.2f s", Double(mic.count) / 16000, Date().timeIntervalSince(t0)))
        exit(0)
    }
}
