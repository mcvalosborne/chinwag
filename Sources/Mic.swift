import AVFoundation
import AppKit
import CoreAudio

struct MicDevice: Hashable { let id: AudioDeviceID; let uid: String; let name: String }

/// Microphone capture via AVAudioEngine, converted to 16 kHz mono Int16 for whisper.
/// USB/Bluetooth mics can take ~1s to wake, so the engine can be kept running between dictations
/// ("warm"). While warm, only the last 0.3s of audio is kept in memory (a pre-roll, so the first
/// word isn't clipped); nothing is saved or sent anywhere until you press the hotkey.
final class Mic {
    static let shared = Mic()
    private var engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private let q = DispatchQueue(label: "chinwag.mic")
    private var samples: [Int16] = []
    private var preroll: [Int16] = []
    private var capturing = false
    private var idleTimer: Timer?
    private let prerollMax = 4800   // 0.3s at 16 kHz
    var onLevel: ((CGFloat) -> Void)?
    /// While a call is being recorded, every chunk of mic audio also goes here.
    /// Set on the main thread, called on the audio thread: guarded by a lock.
    var meetingSink: (([Int16]) -> Void)? {
        get { sinkLock.lock(); defer { sinkLock.unlock() }; return _sink }
        set { sinkLock.lock(); _sink = newValue; sinkLock.unlock() }
    }
    private var _sink: (([Int16]) -> Void)?
    private let sinkLock = NSLock()
    private var meetingActive = false
    private var retries = 0
    private var retryPending = false
    // Watching for a mic that has gone quiet or moved (see watch and devicesChanged). All on `q`.
    private var using: AudioDeviceID = 0      // the mic the engine was last started on
    private var lastAudio = 0.0               // when audio last arrived, or the engine was last rebuilt
    private var rebuilds = 0                  // rebuilds in a row that brought no audio
    private var letEngineChoose = false       // the other way of reaching the default mic, tried on alternate rebuilds
    private var checkPending = false
    private var watchdog: DispatchSourceTimer?

    private init() {
        // object is nil, not the engine: the engine is replaced after a failed start (see ensureRunning).
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
            // Input device changed (e.g. headphones plugged in): rebuild on the new device.
            guard let self = self else { return }
            let from = note.object as AnyObject?
            self.q.async {
                guard from === self.engine else { return }
                self.restart()
            }
        }
        // macOS can move a running engine to a newly connected headset without stopping it or posting
        // the notification above. The tap then stays set up for the old mic and hears nothing. So
        // watch the devices directly, and check that audio really is arriving.
        for sel in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, q) { [weak self] _, _ in self?.devicesChanged() }
        }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in self?.watch() }
        t.resume()
        watchdog = t
    }

    private var wanted: Bool { Settings.shared.micMode == "always" || capturing || meetingActive }

    /// A device came, went or became the default. Several of these arrive together, so wait for them
    /// to settle, then rebuild if the mic to use is no longer the one in use. On `q`.
    private func devicesChanged() {
        guard !checkPending else { return }
        checkPending = true
        q.asyncAfter(deadline: .now() + 0.5) {
            self.checkPending = false
            guard self.using != 0, let want = Mic.wantedDevice(), want != self.using else { return }
            self.rebuilds = 0
            self.letEngineChoose = false
            self.rebuild("mic changed")
        }
    }

    /// Once a second: if the mic is needed but no audio has come for a while, start again with a new
    /// engine. Waits 3 s, then longer each time up to a minute, so a dead mic isn't retried nonstop. On `q`.
    private func watch() {
        let now = ProcessInfo.processInfo.systemUptime
        guard wanted, using != 0 else { lastAudio = now; return }
        guard now - lastAudio > min(60, 3 * pow(2, Double(rebuilds))) else { return }
        rebuilds = min(rebuilds + 1, 10)
        letEngineChoose.toggle()
        rebuild("no audio")
    }

    /// Replaces the engine: one that has been moved between devices keeps the old device's format. On `q`.
    private func rebuild(_ why: String) {
        if let e = ChinwagTry({ self.engine.inputNode.removeTap(onBus: 0); self.engine.stop() }) {
            NSLog("Chinwag: mic stop raised \(e.name.rawValue): \(e.reason ?? "")")
        }
        engine = AVAudioEngine()
        lastAudio = ProcessInfo.processInfo.systemUptime
        startIfWanted()
        let f = engine.isRunning ? engine.inputNode.outputFormat(forBus: 0) : nil
        debugLog("mic rebuilt (\(why)) try=\(rebuilds) device=\(using) rate=\(Int(f?.sampleRate ?? 0)) ch=\(f?.channelCount ?? 0) own=\(letEngineChoose) running=\(engine.isRunning)")
    }

    /// Keeps the mic running for the length of a call recording.
    func setMeeting(_ on: Bool) {
        q.async {
            self.meetingActive = on
            if on { self.startIfWanted() }
        }
        if !on { scheduleIdle() }
    }

    /// Call on launch and whenever the setting changes.
    func applyMode() {
        q.async {
            if Settings.shared.micMode == "always" { self.startIfWanted() }
            else if !self.capturing && !self.meetingActive && Settings.shared.micMode == "off" { self.engine.stop() }
        }
    }

    /// Call when the chosen microphone changes: rebuild the engine on the new device.
    func deviceChanged() {
        q.async {
            self.preroll = []
            self.rebuilds = 0
            self.letEngineChoose = false
            self.rebuild("mic picked")
        }
    }

    /// Stops the engine and, if the mic is needed, starts it again on the current device. On `q`.
    private func restart() {
        if let e = ChinwagTry({ self.engine.inputNode.removeTap(onBus: 0); self.engine.stop() }) {
            NSLog("Chinwag: mic stop raised \(e.name.rawValue): \(e.reason ?? "")")
            engine = AVAudioEngine()
        }
        startIfWanted()
    }

    /// Starts the mic if a dictation, a call or the "always" setting needs it. A device that has
    /// only just connected (Bluetooth headsets especially) can refuse for a moment, so a failed
    /// start is tried again each second, five times. On `q`.
    private func startIfWanted() {
        guard wanted else { retries = 0; return }
        do { try ensureRunning(); retries = 0 } catch {
            NSLog("Chinwag: mic start failed: \(error.localizedDescription)")
            guard retries < 5 else { retries = 0; return }
            guard !retryPending else { return }
            retries += 1
            retryPending = true
            q.asyncAfter(deadline: .now() + 1) {
                self.retryPending = false
                self.startIfWanted()
            }
        }
    }

    /// Points the engine at the mic picked in Settings, or the system default if none is picked
    /// or the picked one is unplugged.
    private func selectDevice() {
        guard let want = Mic.wantedDevice() else { return }
        using = want
        // A new engine opens the default mic by itself.
        if letEngineChoose && want == Mic.defaultInput() { return }
        guard let au = engine.inputNode.audioUnit else { return }
        var cur: AudioDeviceID = 0
        var sz = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioUnitGetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &cur, &sz)
        guard cur != want else { return }
        var d = want
        let err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &d, sz)
        NSLog("Chinwag: mic device set to \(want) (status \(err))")
    }

    /// The mic picked in Settings if it is connected, or the system default.
    private static func wantedDevice() -> AudioDeviceID? {
        let uid = Settings.shared.micDevice
        return (uid.isEmpty ? nil : inputDevices().first { $0.uid == uid }?.id) ?? defaultInput()
    }

    /// Every connected device that has an input channel.
    static func inputDevices() -> [MicDevice] {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        var out: [MicDevice] = []
        for id in ids {
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
            var s: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &s) == noErr, s > 0 else { continue }
            let buf = UnsafeMutableRawPointer.allocate(byteCount: Int(s), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { buf.deallocate() }
            guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, buf) == noErr else { continue }
            let list = UnsafeMutableAudioBufferListPointer(buf.assumingMemoryBound(to: AudioBufferList.self))
            var channels = 0
            for b in list { channels += Int(b.mNumberChannels) }
            guard channels > 0, let uid = cfString(id, kAudioDevicePropertyDeviceUID), let name = cfString(id, kAudioObjectPropertyName),
                  !name.hasPrefix("CADefaultDeviceAggregate") else { continue }
            out.append(MicDevice(id: id, uid: uid, name: name))
        }
        return out
    }

    static func cfString(_ id: AudioDeviceID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v: Unmanaged<CFString>?
        var s = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, &v) == noErr, let r = v else { return nil }
        return r.takeRetainedValue() as String
    }

    private static func defaultInput() -> AudioDeviceID? {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id: AudioDeviceID = 0
        var s = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s, &id) == noErr, id != 0 else { return nil }
        return id
    }

    private func ensureRunning() throws {
        if engine.isRunning { return }
        var failure: Error?
        // AVAudioEngine reports some problems by raising an NSException, not by throwing. The usual
        // one: a device change leaves the engine holding the old device's format, and installTap
        // refuses it. Uncaught, that ends the app, so it is caught here and turned into an error.
        let raised = ChinwagTry {
            self.selectDevice()
            let input = self.engine.inputNode
            let hw = input.inputFormat(forBus: 0), bus = input.outputFormat(forBus: 0)
            guard hw.sampleRate > 0, hw.channelCount > 0, bus.sampleRate > 0, bus.channelCount > 0 else {
                failure = NSError(domain: "Chinwag", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone"])
                return
            }
            input.removeTap(onBus: 0)
            // format nil: the tap takes whatever format the device has now. process() converts it.
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buf, _ in self?.process(buf) }
            self.engine.prepare()
            do { try self.engine.start() } catch { failure = error }
        }
        if let raised = raised {
            // The engine is in an unknown state: start the next attempt with a new one.
            engine = AVAudioEngine()
            throw NSError(domain: "Chinwag", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(raised.name.rawValue): \(raised.reason ?? "no reason given")"])
        }
        if let failure = failure { throw failure }
    }

    private func process(_ buf: AVAudioPCMBuffer) {
        // Built here from the audio that actually arrives, so it always matches the current device.
        if converter?.inputFormat != buf.format { converter = AVAudioConverter(from: buf.format, to: outFormat) }
        guard let conv = converter else { return }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * 16000 / buf.format.sampleRate + 64)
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
        let chunk = Array(UnsafeBufferPointer(start: p, count: n))
        meetingSink?(chunk)
        q.async {
            self.lastAudio = ProcessInfo.processInfo.systemUptime
            if self.rebuilds > 0 { self.rebuilds = 0; debugLog("mic audio back") }
            if self.capturing && !self.testFeed {
                self.samples.append(contentsOf: chunk)
                var sum: Float = 0
                for s in chunk { let f = Float(s) / 32768; sum += f * f }
                let db = 20 * log10(max(sqrt(sum / Float(n)), 1e-6))
                let level = CGFloat(max(0, min(1, (db + 50) / 50)))
                DispatchQueue.main.async { self.onLevel?(level) }
            } else {
                self.preroll.append(contentsOf: chunk)
                if self.preroll.count > self.prerollMax { self.preroll.removeFirst(self.preroll.count - self.prerollMax) }
            }
        }
    }

    /// Starts capturing. Returns immediately; if the mic was cold it wakes in the background.
    func start() {
        DispatchQueue.main.async { self.idleTimer?.invalidate() }
        q.async {
            self.samples = self.engine.isRunning ? self.preroll : []
            self.preroll = []
            self.capturing = true
            self.startIfWanted()
        }
    }

    /// Stops capturing and returns the audio as a 16 kHz mono WAV, plus its length in seconds.
    func stop() -> (wav: Data, seconds: Double) {
        let s = stopSamples()
        return (Mic.wav(s), Double(s.count) / 16000)
    }

    /// Stops capturing and returns the raw 16 kHz samples.
    func stopSamples() -> [Int16] {
        let s: [Int16] = q.sync {
            capturing = false
            let s = samples
            samples = []
            return s
        }
        scheduleIdle()
        return s
    }

    var testFeed = false   // test hook: ignore the real mic while dictation is fed from a file
    /// Test hook: add audio as if the mic had heard it.
    func injectForTest(_ s: [Int16]) {
        q.async {
            guard self.capturing, !s.isEmpty else { return }
            self.samples.append(contentsOf: s)
            var sum: Float = 0
            for x in s { let f = Float(x) / 32768; sum += f * f }
            let db = 20 * log10(max(sqrt(sum / Float(s.count)), 1e-6))
            let level = CGFloat(max(0, min(1, (db + 50) / 50)))
            DispatchQueue.main.async { self.onLevel?(level) }
        }
    }

    /// A copy of what's been recorded so far, from sample `from` on. Used to send long dictation
    /// in pieces while the user is still talking.
    func recorded(from: Int) -> [Int16] {
        q.sync { from < samples.count ? Array(samples[from...]) : [] }
    }

    private func scheduleIdle() {
        DispatchQueue.main.async {
            self.idleTimer?.invalidate()
            switch Settings.shared.micMode {
            case "always": return
            case "off": self.q.async { if !self.capturing && !self.meetingActive { self.engine.stop() } }
            default:   // "warm": keep ready for 5 minutes after the last dictation
                self.idleTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: false) { _ in
                    self.q.async { if !self.capturing && !self.meetingActive { self.engine.stop(); self.preroll = [] } }
                }
            }
        }
    }

    static func wav(_ s: [Int16]) -> Data {
        var d = Data()
        func str(_ v: String) { d.append(v.data(using: .ascii)!) }
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        let bytes = UInt32(s.count * 2)
        str("RIFF"); u32(36 + bytes); str("WAVE")
        str("fmt "); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        str("data"); u32(bytes)
        if !s.isEmpty { s.withUnsafeBufferPointer { p in d.append(UnsafeBufferPointer(start: UnsafeRawPointer(p.baseAddress!).assumingMemoryBound(to: UInt8.self), count: s.count * 2)) } }
        return d
    }
}
