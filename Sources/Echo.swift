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
    static func delay(mic: [Int16], far: [Int16]) -> Int? { measure(mic: mic, far: far)?.lag }

    /// The delay and how clearly it stands out (the weakest accepted peak over the typical value).
    static func measure(mic: [Int16], far: [Int16]) -> (lag: Int, strength: Float)? {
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
        var lags: [Int] = [], strengths: [Float] = []
        for (s, e) in starts.sorted(by: { $0.1 > $1.1 }).prefix(5) where e > 0 {
            let a = Array(m[s..<s + w + maxLag]), b = Array(f[s..<s + w])
            var c = [Float](repeating: 0, count: maxLag)
            vDSP_conv(a, 1, b, 1, &c, 1, vDSP_Length(maxLag), vDSP_Length(w))
            var mag = c.map(abs)
            var peak: Float = 0, at: vDSP_Length = 0
            vDSP_maxvi(mag, 1, &peak, &at, vDSP_Length(maxLag))
            mag.sort()
            let typical = mag[maxLag / 2]
            // Peaks near the end of the range (700 ms on) turned out to be something else on real calls.
            if typical > 0, peak / typical > 6, Int(at) * d < 11_200 { lags.append(Int(at) * d); strengths.append(peak / typical) }
        }
        guard let (lag, _) = agreed(lags) else { return nil }
        return (lag, strengths.min() ?? 0)
    }

    /// The value most readings agree on (within 10 ms), and how many do.
    static func agreed(_ readings: [Int]) -> (value: Int, count: Int)? {
        let groups = readings.map { c in readings.filter { abs($0 - c) <= 160 } }
        guard let best = groups.max(by: { $0.count < $1.count }) else { return nil }
        return (best.sorted()[best.count / 2], best.count)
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

/// Echo delays measured on finished calls, remembered for each output device (MacBook speakers,
/// a monitor, Bluetooth…). Each call logs one ("echo delay 300 ms on BuiltInSpeakerDevice, Teams")
/// so the spread across devices and apps can be seen, and live echo removal can start from it.
enum EchoDelays {
    /// Kept for the device and the app (the same MacBook speakers gave 150 ms in Google Meet and
    /// 310 ms in Teams), and for the device alone as a fallback.
    static func key(_ output: String, _ app: String? = nil) -> String { "echoDelay." + output + (app.map { "|" + $0 } ?? "") }
    static func remembered(_ output: String?, app: String? = nil) -> Int? {
        guard let o = output, !o.isEmpty else { return nil }
        let d = UserDefaults.standard
        return (app.flatMap { d.object(forKey: key(o, $0)) as? Int }) ?? d.object(forKey: key(o)) as? Int
    }
    /// Live removal follows the measured delay (tested on saved calls: see docs/plans/live-echo.md).
    /// `defaults write com.mcval.chinwag liveEchoTracking -bool false` goes back to the fixed 50 ms lead.
    static var track: Bool { UserDefaults.standard.object(forKey: "liveEchoTracking") as? Bool ?? true }

    /// The echo delay in each fifth of a call (a 30-second stretch from its middle), where clear.
    static func stretches(_ id: UUID, duration: Double) -> [Int] {
        var found: [Int] = []
        for k in 0..<5 {
            let mid = duration * (Double(k) + 0.5) / 5, a = max(0, mid - 15), b = min(duration, mid + 15)
            guard b - a >= 10,
                  let far = CallAudio.load(id, "Them", ranges: [(a, b)], limit: .infinity),
                  let mic = CallAudio.load(id, "You", ranges: [(a, b)], limit: .infinity),
                  let d = EchoCanceller.delay(mic: mic, far: far) else { continue }
            found.append(d)
        }
        return found
    }

    /// Measures a finished call's echo delay from its saved audio: a 30-second stretch from the
    /// middle of each fifth of the call, the median of those with a clear echo. In the background.
    static func measure(_ id: UUID, output: String?, app: String?, duration: Double) {
        guard let output = output, !output.isEmpty, duration >= 20 else { return }
        DispatchQueue.global(qos: .utility).async {
            let found = stretches(id, duration: duration)
            let name = "\(output)\(app.map { ", \($0)" } ?? "")"
            // At least two stretches agreeing, so one odd stretch isn't remembered for the device.
            guard let (d, n) = EchoCanceller.agreed(found), n >= 2 else { debugLog("echo delay unclear on \(name): \(found.map { "\($0 / 16)" })"); return }
            UserDefaults.standard.set(d, forKey: key(output))
            if let app = app { UserDefaults.standard.set(d, forKey: key(output, app)) }
            debugLog("echo delay \(d / 16) ms on \(name) (\(found.count) of 5 stretches: \(found.map { "\($0 / 16)" }.joined(separator: " ")))")
        }
    }
}

/// Live version: lines the mic and the computer audio up on the call's timeline (the same way the
/// saved files are), and lets a mic frame through only once the reference for it has arrived.
/// If the computer audio stops coming (tap off, device change), the mic carries on after 0.5 s.
///
/// With tracking on, the reference is shifted by the echo delay (as `clean` does), starting from
/// the delay remembered for the output device, and measured again from the last 15 s every 5 s.
/// A new value is taken only when the last three clear readings agree on a move of over 20 ms; the
/// canceller starts over when it moves by more than 100 ms or the output device changes.
final class LiveEcho {                           // used on the recorder's queue only
    private var ec = EchoCanceller()
    private let start: Date
    private let now: () -> Date
    private var far: [Int16] = [], farBase = 0   // far[0] is at timeline sample farBase
    private var mic: [Int16] = [], micBase = 0
    private var farEnd: Int { farBase + far.count }
    private(set) var frames = 0

    // Tracking.
    private let track: Bool
    private(set) var offset: Int                 // the reference is read this far ahead of the mic
    private(set) var delay: Int?
    private var readings: [Int] = []
    private var confirmed = false                // readings have agreed with the delay in use
    private var heard: [Int16] = [], heardBase = 0   // the raw mic, last 16 s, for measuring
    private var nextCheck = 5 * 16000
    private let queue: DispatchQueue?            // nil: measure inline (tests)
    private var checking = false
    private(set) var log: [String] = []

    init(start: Date, delay: Int? = nil, track: Bool = false, queue: DispatchQueue? = nil, now: @escaping () -> Date = Date.init) {
        self.start = start; self.now = now; self.track = track; self.queue = queue
        self.delay = track ? delay : nil
        offset = track ? LiveEcho.offset(for: delay) : EchoCanceller.lead
    }

    static func offset(for delay: Int?) -> Int { delay.map { 1408 - $0 } ?? EchoCanceller.lead }

    private func due(_ n: Int) -> Int { Int(now().timeIntervalSince(start) * 16000) - n }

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

    /// The output device changed: its echo is different, so start over from what's known for it.
    func outputChanged(delay d: Int?) {
        guard track else { return }
        delay = d; offset = LiveEcho.offset(for: d); readings = []; confirmed = false; ec = EchoCanceller()
        note("output changed, delay \(d.map { "\($0 / 16) ms" } ?? "unknown")")
    }

    private func note(_ s: String) { log.append(s); if queue != nil { debugLog("live echo " + s) } }

    private func drain(force: Bool) -> [Int16] {
        let n = EchoCanceller.frame
        var out: [Int16] = []
        while mic.count >= n {
            let need = micBase + n + offset
            let stalled = (micBase + mic.count) - farEnd > 8000
            guard farEnd >= need || stalled || force else { break }
            let a = micBase + offset - farBase
            let f = a >= 0 && a + n <= far.count ? Array(far[a..<a + n]) : [Int16](repeating: 0, count: n)
            let m = Array(mic[0..<n])
            out += ec.process(mic: m, far: f)
            if track { remember(m) }
            mic.removeFirst(n); micBase += n; frames += 1
        }
        if force && !mic.isEmpty { out += mic; micBase += mic.count; mic = [] }
        // Keep only the reference that can still be needed (and, when tracking, 16 s for measuring).
        let keep = micBase + min(offset, track ? -16 * 16000 : offset) - farBase
        if keep > 16000 { let drop = min(far.count, keep - 8000); far.removeFirst(drop); farBase += drop }
        return out
    }

    /// Keeps the raw mic for measuring, and measures every 5 s of it.
    private func remember(_ m: [Int16]) {
        if heard.isEmpty { heardBase = micBase }
        heard += m
        if heard.count > 20 * 16000 { let d = heard.count - 16 * 16000; heard.removeFirst(d); heardBase += d }   // in batches
        guard micBase - (nextCheck) >= 0, !checking else { return }
        nextCheck = micBase + 5 * 16000
        // The same stretch of both sides, on the timeline.
        let lo = max(heardBase, farBase), hi = min(heardBase + heard.count, farEnd)
        guard hi - lo >= 10 * 16000 else { return }
        let m = Array(heard[(lo - heardBase)..<(hi - heardBase)]), f = Array(far[(lo - farBase)..<(hi - farBase)])
        guard let q = queue else { take(EchoCanceller.measure(mic: m, far: f)); return }
        checking = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let d = EchoCanceller.measure(mic: m, far: f)
            q.async { self?.checking = false; self?.take(d) }
        }
    }

    private func take(_ r: (lag: Int, strength: Float)?) {
        if queue == nil { log.append(String(format: "  reading at %.0f s: %@", Double(micBase) / 16000, r.map { String(format: "%d ms, strength %.1f", $0.lag / 16, $0.strength) } ?? "none")) }
        // Peaks at the very end of the range are usually something else.
        guard let d = r?.lag else { return }
        readings = Array((readings + [d]).suffix(12))
        // The value most readings agree on (within 10 ms). Readings overlap (15 s every 5 s), so a
        // stray stretch shows up three or four times in a row: once a delay is confirmed, moving
        // needs 7 of the last 12 (a minute of audio); before that, 3.
        guard let (value, votes) = EchoCanceller.agreed(readings) else { return }
        let current = delay ?? 608
        if abs(value - current) <= 320 { if votes >= 3 { confirmed = true }; return }
        guard votes >= (confirmed ? 7 : 3) else { return }
        let jump = abs(value - current)
        delay = value; offset = LiveEcho.offset(for: value); confirmed = true
        if jump > 1600 { ec = EchoCanceller() }
        note("delay now \(value / 16) ms\(jump > 1600 ? ", started over" : "")")
    }
}

/// Test hook: `--live-echo-test <meeting id> <fixed|track> out.wav [delay ms]` feeds a saved call
/// through the live canceller in 10 ms pieces as if it were happening (with the pieces arriving
/// a little early or late), and writes the cleaned mic. For checking live tracking offline.
enum LiveEchoTest {
    static func run(_ a: [String]) -> Never {
        guard a.count >= 3, let id = UUID(uuidString: a[0]), let mic = CallAudio.load(id, "You"), let far = CallAudio.load(id, "Them") else {
            print("usage: --live-echo-test <meeting id> <fixed|track> out.wav [starting delay ms]"); exit(1)
        }
        let start = Date(timeIntervalSince1970: 0)
        var clock = start
        let e = LiveEcho(start: start, delay: a.count > 3 ? Int(a[3]).map { $0 * 16 } : nil, track: a[1] == "track", now: { clock })
        var out: [Int16] = []
        out.reserveCapacity(mic.count)
        let piece = 160
        var rng = SystemRandomNumberGenerator()
        var i = 0
        let t0 = Date()
        while i < max(mic.count, far.count) {
            // Each side's piece arrives when it's due, give or take 5 ms.
            let t = Double(i + piece) / 16000
            if i < far.count { clock = start.addingTimeInterval(t + Double.random(in: -0.005...0.005, using: &rng)); e.feedFar(Array(far[i..<min(i + piece, far.count)])) }
            if i < mic.count { clock = start.addingTimeInterval(t + Double.random(in: -0.005...0.005, using: &rng)); out += e.feedMic(Array(mic[i..<min(i + piece, mic.count)])) }
            i += piece
        }
        out += e.flush()
        try? Mic.wav(out).write(to: URL(fileURLWithPath: a[2]))
        for l in e.log { print(l) }
        print(String(format: "processed %.0f s in %.1f s, delay at the end %@", Double(mic.count) / 16000, Date().timeIntervalSince(t0), e.delay.map { "\($0 / 16) ms" } ?? "fixed 50 ms lead"))
        exit(0)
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
