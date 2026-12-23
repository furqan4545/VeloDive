// Hands-free listening: the microphone stays open and VoiceActivityDetector cuts the stream
// into finished phrases (ContinuousListening).
//
// Audio path: AVAudioEngine input in the hardware's own format -> AVAudioSinkNode (every
// ~10 ms I/O cycle; input tap as a fallback) -> AVAudioConverter to 16 kHz mono Float32 on
// the audio thread -> VAD on its own serial queue -> levels / speech start / phrases on main.
// The same mic fixes as AudioRecorder (hardware input format, channel 0 of discrete layouts,
// tap removed when a start fails, rebuild on AVAudioEngineConfigurationChange).
// Added for an always-open mic: a watchdog restarts the engine when audio stops arriving
// (sleep/wake, a device that vanished without a configuration notice).
//
// pause() keeps the engine running and drops audio (push to talk records meanwhile);
// resume() starts from a clean VAD state (the noise floor is kept) that first waits for a
// moment of quiet, so the end of a sentence said past the talk key's release is not heard as
// a new request. stop() closes the mic.
// Every start/stop/pause/resume bumps an epoch: audio, levels and phrases from an older
// epoch are dropped, so nothing is delivered after pause() or stop() returns.
//
// Failure: the contract has no error callback. When the mic can't start (after retries), or
// the watchdog's restarts bring no sound back, isRunning turns false on its own; the app
// polls it and says so.

import AVFoundation
import CoreAudio
import Foundation
import VeloDiveShared

final class HandsFreeListener: ContinuousListening {
    var onLevel: ((Float) -> Void)?
    var onSpeechStart: (() -> Void)?
    var onSoFar: (([Float], Bool) -> Void)?
    var onUtterance: (([Float]) -> Void)?

    private let audioQueue = DispatchQueue(label: "com.velodive.speech.handsfree.mic", qos: .userInteractive)
    private let vadQueue = DispatchQueue(label: "com.velodive.speech.handsfree.vad", qos: .userInitiated)

    // audioQueue only.
    private var engine: AVAudioEngine?
    private var sink: AVAudioNode?
    private var tapInstalled = false
    private var useTapFallback = false
    private var configObserver: NSObjectProtocol?
    private var rebuildTimes: [Double] = []
    private var startFailures = 0
    private var watchdog: DispatchSourceTimer?
    private var silentRestarts = 0         // watchdog restarts in a row that brought no audio back

    /// Quiet needed after start/resume before a phrase can begin (see VoiceActivityDetector).
    static let resumeQuietMillis = 300
    /// Watchdog restarts with no audio coming back before the mic is given up on (~16 s).
    static let maxSilentRestarts = 3

    // Guarded by `lock` (caller's thread, audio thread, queues).
    private let lock = NSLock()
    private var running = false
    private var paused = false
    private var epoch = 0
    private var session = 0                // bumped by start(), stop() and a failed start only
    private var lastAudioAt = 0.0          // nowMillis() of the last I/O cycle
    private var lastRestartAt = 0.0        // nowMillis() of the last (re)start of the engine
    private var authCache: AVAuthorizationStatus?
    private var inputDeviceCache: Bool?
    private var activity: NSObjectProtocol?  // App Nap opt-out while the mic is open

    // vadQueue only.
    private let vad = VoiceActivityDetector()
    private var vadEpoch = -1

    // While VeloDive speaks (23 Dec 2026, the user: "when I interrupt with a new command, it should stop reading, and
    // listen"): a second engine whose input leaves out everything the Mac plays (Apple's voice processing, as in
    // FaceTime; measured here: VeloDive's voice comes in at -30 dBFS on the plain microphone and under -80 on this one).
    // Only then, and `paused` stays on meanwhile: it takes over a second to start, turns other sound down a
    // little, and the voice check knows the person from the plain microphone. It has a detector of its own: its
    // quiet is far quieter than the room's.
    private var voiceEngine: AVAudioEngine?          // audioQueue only
    private let voiceVAD = VoiceActivityDetector()   // vadQueue only
    private var voiceVADEpoch = -1                   // vadQueue only
    private var overVoice = false                    // guarded by `lock`
    private var resumeAfterPhrase = false            // guarded by `lock`
    private var overVoiceAudioAt = 0.0               // guarded by `lock`

    #if DEBUG
    /// Tests (SpeechModule.makeListener(playing:)): this recording in place of the microphone.
    private var recording: [Float]?
    private var player: DispatchSourceTimer?

    init(playing samples: [Float]) { recording = samples }

    /// 20 ms every 20 ms, kept to the clock; silence once the recording is over.
    private func play(_ samples: [Float]) {
        lock.lock(); let e = epoch; lock.unlock()
        let began = nowMillis()
        var sent = 0
        let t = DispatchSource.makeTimerSource(queue: audioQueue)
        t.schedule(deadline: .now(), repeating: .milliseconds(20))
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            let due = Int((nowMillis() - began) * 16)
            while sent + 320 <= due {
                let chunk = (sent..<(sent + 320)).map { $0 < samples.count ? samples[$0] : 0 }
                sent += 320
                self.lock.lock(); self.lastAudioAt = nowMillis(); self.lock.unlock()
                self.lock.lock(); let now = self.epoch, over = self.overVoice; self.lock.unlock()
                self.vadQueue.async { self.process(chunk, epoch: over ? now : e, over: over) }
            }
        }
        t.resume()
        player = t
    }
    #endif

    init() {
        // The first permission query and CoreAudio call are slow (~20 / ~45 ms): pay them in
        // the background so start() on the main thread stays quick.
        audioQueue.async { self.refreshCachedChecks() }
    }

    deinit {
        if let obs = configObserver { NotificationCenter.default.removeObserver(obs) }
        watchdog?.cancel()
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
    }

    // MARK: ContinuousListening

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    var isPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return paused
    }

    /// Returns at once; the engine starts on the audio queue. Throws only for problems already
    /// known (microphone access denied, no input device). Starting while running is a no-op.
    func start() throws {
        #if DEBUG
        if recording != nil {
            lock.lock(); authCache = .authorized; inputDeviceCache = true; lock.unlock()
        }
        #endif
        var auth = cachedAuth()
        if auth == .denied || auth == .restricted {
            auth = AVCaptureDevice.authorizationStatus(for: .audio)
            lock.lock(); authCache = auth; lock.unlock()
            if auth == .denied || auth == .restricted {
                throw VeloDiveError("VeloDive can't hear you — turn on VeloDive in System Settings › Privacy & Security › Microphone.")
            }
        }
        lock.lock()
        let knownNoDevice = inputDeviceCache == false
        lock.unlock()
        if knownNoDevice && !AudioRecorder.hasDefaultInputDevice() {
            throw VeloDiveError("No microphone found. Connect one, or pick an input in System Settings › Sound.")
        }

        lock.lock()
        if running { lock.unlock(); return }
        running = true
        paused = false
        epoch += 1
        session += 1
        let s = session
        lastAudioAt = nowMillis()
        lastRestartAt = lastAudioAt
        // Hands-free often runs with no VeloDive window on screen, which makes the app eligible for
        // App Nap (throttled queues, coalesced timers): late levels and slow phrases.
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Listening hands-free")
        }
        lock.unlock()
        audioQueue.async {
            guard self.isCurrentSession(s) else { return }   // stop() came first
            self.startFailures = 0
            self.silentRestarts = 0
            #if DEBUG
            if let r = self.recording { self.play(r); return }
            #endif
            self.startEngine(session: s)
            if self.isCurrentSession(s) { self.startWatchdog(session: s) }
        }
        Log.info("hands-free listening on", "speech")
    }

    func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        paused = false
        overVoice = false
        resumeAfterPhrase = false
        epoch += 1
        session += 1
        let ended = activity
        activity = nil
        lock.unlock()
        if let a = ended { ProcessInfo.processInfo.endActivity(a) }
        audioQueue.async {
            #if DEBUG
            self.player?.cancel()
            if self.recording != nil { return }
            #endif
            self.stopWatchdog()
            self.stopVoiceEngine()
            self.teardownEngine()     // releases the input device (the mic indicator goes off)
            self.refreshCachedChecks()
        }
        Log.info("hands-free listening off", "speech")
    }

    func pause() {
        lock.lock()
        let over = overVoice
        guard running, !paused || over else { lock.unlock(); return }
        paused = true
        overVoice = false
        resumeAfterPhrase = false
        epoch += 1
        lock.unlock()
        if over { audioQueue.async { self.stopVoiceEngine() } }
        Log.debug("hands-free paused", "speech")
    }

    func resume() {
        lock.lock()
        guard running, paused else { lock.unlock(); return }
        if overVoice {
            // The person may be in the middle of what they cut in with: that phrase first.
            resumeAfterPhrase = true
            lock.unlock()
            // (A phrase of an earlier reply doesn't count: the detector is only emptied by this one's first sound.)
            vadQueue.async {
                self.lock.lock(); let e = self.epoch; self.lock.unlock()
                if self.voiceVADEpoch != e || !self.voiceVAD.inSpeech { self.endOverVoice() }
            }
            return
        }
        paused = false
        epoch += 1
        lock.unlock()
        Log.debug("hands-free resumed", "speech")
    }

    func hearOverVoice() {
        if #available(macOS 10.15, *) {} else { return }
        lock.lock()
        guard running, paused, !overVoice else { lock.unlock(); return }
        overVoice = true
        resumeAfterPhrase = false
        epoch += 1
        let e = epoch
        lock.unlock()
        // "Opened it." is over before anybody cuts in.
        audioQueue.asyncAfter(deadline: .now() + 0.6) {
            #if DEBUG
            if self.recording != nil { return }
            #endif
            self.startVoiceEngine(epoch: e)
        }
    }

    /// Nothing more is coming on the second engine: back to the plain microphone, if that was asked for.
    private func endOverVoice() {
        lock.lock()
        guard overVoice, resumeAfterPhrase else { lock.unlock(); return }
        overVoice = false
        resumeAfterPhrase = false
        paused = false
        epoch += 1
        lock.unlock()
        audioQueue.async { self.stopVoiceEngine() }
        Log.debug("hands-free resumed", "speech")
    }

    private func isOverVoice(_ e: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running && overVoice && epoch == e
    }

    /// audioQueue. A problem here only means that the person can't cut in by voice this time.
    private func startVoiceEngine(epoch e: Int) {
        guard isOverVoice(e), voiceEngine == nil else { return }
        let t0 = nowMillis()
        let v = AVAudioEngine()
        let input = v.inputNode
        do { try input.setVoiceProcessingEnabled(true) } catch {
            Log.info("hands-free: no listening while VeloDive speaks (\(error.localizedDescription))", "speech")
            return
        }
        input.isVoiceProcessingAGCEnabled = false
        if #available(macOS 14.0, *) {
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        let format = input.outputFormat(forBus: 0)
        // Its first channel is the cleaned one; the others are the bare microphones.
        guard format.sampleRate > 0, format.channelCount > 0,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
              let capture = ListenCapture(inputFormat: mono) else { return }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self = self, let from = buffer.floatChannelData?[0],
                  let one = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength), let to = one.floatChannelData?[0] else { return }
            one.frameLength = buffer.frameLength
            memcpy(to, from, Int(buffer.frameLength) * MemoryLayout<Float>.size)
            let chunk = AudioRecorder.convert(one, with: capture.converter)
            guard !chunk.isEmpty, self.isOverVoice(e) else { return }
            self.lock.lock(); self.overVoiceAudioAt = nowMillis(); self.lock.unlock()
            self.vadQueue.async { self.process(chunk, epoch: e, over: true) }
        }
        v.prepare()
        do { try v.start() } catch {
            input.removeTap(onBus: 0)
            Log.info("hands-free: no listening while VeloDive speaks (\(error.localizedDescription))", "speech")
            return
        }
        voiceEngine = v
        guard isOverVoice(e) else { stopVoiceEngine(); return }      // the reply was over first
        Log.debug("hands-free: listening while VeloDive speaks, ready in \(Int(nowMillis() - t0)) ms", "speech")
    }

    /// audioQueue.
    private func stopVoiceEngine() {
        guard let v = voiceEngine else { return }
        voiceEngine = nil
        v.inputNode.removeTap(onBus: 0)
        v.stop()
    }

    // MARK: - Engine (audioQueue)

    private func buildEngineIfNeeded() -> AVAudioEngine? {
        if let e = engine { return e }
        let t0 = nowMillis()
        let e = AVAudioEngine()
        let input = e.inputNode
        let format = AudioRecorder.inputFormat(input)
        guard format.sampleRate > 0, format.channelCount > 0,
              let capture = ListenCapture(inputFormat: format) else {
            Log.error("hands-free: the input device reports no usable format", "speech")
            return nil
        }
        if !useTapFallback {
            let node = AVAudioSinkNode { [weak self] _, frameCount, bufferList -> OSStatus in
                guard let self = self, let buffer = capture.copyIn(bufferList, frames: frameCount) else { return noErr }
                self.handle(buffer, capture: capture)
                return noErr
            }
            e.attach(node)
            e.connect(input, to: node, format: format)
            sink = node
        } else {
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                self?.handle(buffer, capture: capture)
            }
            tapInstalled = true
        }
        e.prepare()
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: e, queue: nil) { [weak self, weak e] _ in
            guard let self = self, let changed = e else { return }
            self.audioQueue.async {
                guard self.engine === changed else { return }   // a late notice for an old engine
                self.rebuildAfterConfigurationChange()
            }
        }
        engine = e
        Log.info(String(format: "hands-free mic ready (%@): %.0f Hz, %d ch, in %.0f ms",
                        useTapFallback ? "input tap" : "sink node", format.sampleRate,
                        Int(format.channelCount), nowMillis() - t0), "speech")
        return e
    }

    /// `session` ties retries to one start(): a retry still pending from before a stop() and a
    /// new start() must not count against (or give up on) the new one.
    private func startEngine(session s: Int) {
        guard isCurrentSession(s) else { return }
        if let e = engine, e.isRunning { return }
        guard let e = buildEngineIfNeeded() else {
            failStart(session: s, "no usable input device")
            return
        }
        do {
            try e.start()
            startFailures = 0
            lock.lock(); lastAudioAt = nowMillis(); lastRestartAt = lastAudioAt; lock.unlock()
        } catch {
            if !useTapFallback {
                Log.error("hands-free: sink node failed to start (\(error.localizedDescription)); retrying with an input tap", "speech")
                teardownEngine()
                useTapFallback = true
                return startEngine(session: s)
            }
            teardownEngine()          // a tap left in place crashes the next start
            useTapFallback = false    // the device was the problem, not the sink node
            startFailures += 1
            if startFailures <= 3 {
                Log.error("hands-free mic failed to start (\(error.localizedDescription)); trying again in 0.5 s", "speech")
                audioQueue.asyncAfter(deadline: .now() + 0.5) { self.startEngine(session: s) }
                return
            }
            failStart(session: s, error.localizedDescription)
        }
    }

    private func teardownEngine() {
        if let obs = configObserver { NotificationCenter.default.removeObserver(obs) }
        configObserver = nil
        if let e = engine {
            e.stop()
            if tapInstalled { e.inputNode.removeTap(onBus: 0) }
            if let s = sink { e.detach(s) }
        }
        tapInstalled = false
        sink = nil
        engine = nil
    }

    private func rebuildAfterConfigurationChange() {
        let now = nowMillis()
        rebuildTimes = rebuildTimes.filter { now - $0 < 3_000 } + [now]
        teardownEngine()
        useTapFallback = false
        refreshCachedChecks()
        let s = currentSession()
        guard rebuildTimes.count <= 4 else {
            Log.error("hands-free: audio configuration keeps changing; rebuilding in 1 s", "speech")
            audioQueue.asyncAfter(deadline: .now() + 1) {
                guard self.engine == nil else { return }
                if self.isCurrentSession(s) { self.startEngine(session: s) }
            }
            return
        }
        Log.info("hands-free: audio input changed; rebuilding the engine", "speech")
        if isCurrentSession(s) { startEngine(session: s) } else { _ = buildEngineIfNeeded() }
    }

    /// The mic can't be used: listening ends by itself and isRunning turns false (the app
    /// notices and says so). Only for the start() it belongs to.
    private func failStart(session s: Int, _ why: String) {
        lock.lock()
        guard running, session == s else { lock.unlock(); return }
        running = false
        paused = false
        epoch += 1
        session += 1
        let ended = activity
        activity = nil
        lock.unlock()
        if let a = ended { ProcessInfo.processInfo.endActivity(a) }
        stopWatchdog()
        teardownEngine()           // releases the device (and the mic indicator)
        refreshCachedChecks()      // so the next start() can say "no microphone" right away
        Log.error("hands-free mic failed to start: \(why)", "speech")
    }

    /// Restarts the engine when no audio has arrived for 3 s while listening (the engine can
    /// stop on sleep/wake or when a device disappears without a configuration notice). After
    /// a few restarts in a row that bring no sound back, the mic is given up on (failStart).
    private func startWatchdog(session s: Int) {
        stopWatchdog()
        let t = DispatchSource.makeTimerSource(queue: audioQueue)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in
            guard let self = self, self.isCurrentSession(s) else { return }
            self.lock.lock()
            let now = nowMillis()
            let silentFor = now - self.lastAudioAt
            let heardSinceRestart = self.lastAudioAt > self.lastRestartAt
            let stuck = self.overVoice && self.resumeAfterPhrase && now - self.overVoiceAudioAt > 1_500
            self.lock.unlock()
            // The second microphone went away in the middle of a phrase: its end never comes.
            if stuck {
                Log.info("hands-free: the microphone used while VeloDive speaks went quiet; back to the usual one", "speech")
                self.endOverVoice()
            }
            if heardSinceRestart { self.silentRestarts = 0 }
            guard silentFor > 3_000 else { return }
            if self.silentRestarts >= HandsFreeListener.maxSilentRestarts {
                self.failStart(session: s, String(format: "no sound from the microphone for %.0f s after %d restarts",
                                                  silentFor / 1000, self.silentRestarts))
                return
            }
            self.silentRestarts += 1
            Log.error(String(format: "hands-free: no audio for %.1f s; restarting the mic", silentFor / 1000), "speech")
            self.teardownEngine()
            self.useTapFallback = false
            self.refreshCachedChecks()
            self.lock.lock(); self.lastAudioAt = nowMillis(); self.lastRestartAt = self.lastAudioAt; self.lock.unlock()
            self.startEngine(session: s)
        }
        t.resume()
        watchdog = t
    }

    private func stopWatchdog() {
        watchdog?.cancel()
        watchdog = nil
    }

    private func refreshCachedChecks() {
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        let device = AudioRecorder.hasDefaultInputDevice()
        lock.lock(); authCache = auth; inputDeviceCache = device; lock.unlock()
    }

    private func isCurrentSession(_ s: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running && session == s
    }

    private func currentSession() -> Int {
        lock.lock(); defer { lock.unlock() }
        return session
    }

    private func cachedAuth() -> AVAuthorizationStatus {
        lock.lock()
        let cached = authCache
        lock.unlock()
        if let c = cached { return c }
        let fresh = AVCaptureDevice.authorizationStatus(for: .audio)
        lock.lock(); authCache = fresh; lock.unlock()
        return fresh
    }

    // MARK: - Audio thread

    /// Conversion state for one engine; used only by the audio thread.
    private final class ListenCapture {
        let inputFormat: AVAudioFormat
        let converter: AVAudioConverter
        let ioBuffer: AVAudioPCMBuffer

        init?(inputFormat: AVAudioFormat) {
            guard let c = AudioRecorder.makeConverter(from: inputFormat),
                  let b = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 8_192) else { return nil }
            self.inputFormat = inputFormat
            self.converter = c
            self.ioBuffer = b
        }

        /// Copies one I/O cycle into `ioBuffer` (no allocation).
        func copyIn(_ list: UnsafePointer<AudioBufferList>, frames: AVAudioFrameCount) -> AVAudioPCMBuffer? {
            let n = min(frames, ioBuffer.frameCapacity)
            guard n > 0 else { return nil }
            let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
            let dst = UnsafeMutableAudioBufferListPointer(ioBuffer.mutableAudioBufferList)
            let bytesPerFrame = Int(inputFormat.streamDescription.pointee.mBytesPerFrame)
            let room = Int(n) * bytesPerFrame
            for i in 0..<min(src.count, dst.count) {
                guard let from = src[i].mData, let to = dst[i].mData else { continue }
                memcpy(to, from, min(Int(src[i].mDataByteSize), room))
            }
            ioBuffer.frameLength = n
            return ioBuffer
        }
    }

    private func handle(_ buffer: AVAudioPCMBuffer, capture: ListenCapture) {
        // Convert even while paused: the resampler keeps its state continuous.
        let converted = AudioRecorder.convert(buffer, with: capture.converter)
        lock.lock()
        lastAudioAt = nowMillis()
        let live = running && !paused
        let e = epoch
        lock.unlock()
        guard live, !converted.isEmpty else { return }
        vadQueue.async { self.process(converted, epoch: e) }
    }

    // MARK: - VAD (vadQueue)

    private func isLive(_ e: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running && (!paused || overVoice) && epoch == e
    }

    private func process(_ chunk: [Float], epoch e: Int, over: Bool = false) {
        guard isLive(e) else { return }
        let vad = over ? voiceVAD : self.vad
        if over {
            if voiceVADEpoch != e { vad.reset(keepFloor: false); voiceVADEpoch = e }
        } else if vadEpoch != e {
            // After start/resume: no half phrase from before, and speech still going right now
            // (the end of a sentence said past the talk key's release) waits for a pause.
            vad.reset(keepFloor: true, holdUntilQuietMillis: HandsFreeListener.resumeQuietMillis)
            vadEpoch = e
        }
        var levels = 0
        vad.process(chunk) { event in
            switch event {
            case .level(let level):
                let delay = 0.05 * Double(levels)   // tap buffers hold several: spread them
                levels += 1
                let deliver = { [weak self] in
                    guard let self = self, self.isLive(e) else { return }
                    self.onLevel?(level)
                }
                if delay == 0 { DispatchQueue.main.async(execute: deliver) }
                else { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: deliver) }
            case .speechStart:
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.isLive(e) else { return }
                    self.onSpeechStart?()
                }
            case .soFar(let samples, let whole):
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.isLive(e) else { return }
                    self.onSoFar?(samples, whole)
                }
            case .utterance(let samples, _, _, let reason):
                let seconds = Double(samples.count) / AudioAnalysis.sampleRate
                Log.info(String(format: "hands-free phrase: %.2f s (%@, noise floor %.0f dBFS)",
                                seconds, reason.rawValue, vad.floorDB), "speech")
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.isLive(e) else { return }
                    self.onUtterance?(samples)
                }
            case .dropped(let speechMs, let voicedMs):
                Log.debug("hands-free: ignored a \(speechMs) ms sound (\(voicedMs) ms voiced)", "speech")
            }
        }
        // After its events are on their way: they belong to this epoch, and the next one drops them.
        if over, !vad.inSpeech { DispatchQueue.main.async { self.vadQueue.async { if !vad.inSpeech { self.endOverVoice() } } } }
    }
}
