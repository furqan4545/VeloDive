// Microphone capture for push to talk: AVAudioEngine input in the hardware's own format,
// converted once (AVAudioConverter) straight to 16 kHz mono Float32.
//
// Capture path: an AVAudioSinkNode on the input node (macOS 10.15+), which hands over every
// I/O cycle (~10 ms). An input tap delivers 100 ms buffers on macOS, so at key release up to
// 100 ms of the last word was still in flight and lost; with the sink at most ~10 ms is.
// If the sink path can't start, the recorder falls back to an input tap.
//
// Mic fixes adapted from Freefall (MIT): app/Sources/FreefallClient/Audio.swift
//   - use the INPUT HARDWARE format (#1207: 48 kHz mic + 44.1 kHz speaker crashed installTap),
//   - discrete multi-channel layouts take channel 0 (a mono downmix came out as zeros),
//   - remove the tap when engine.start() fails (a leftover tap crashes the next start).
// Added here: engine prepared ahead of time, start()/stop() never block the caller (the
// permission and device checks are cached; the engine starts on its own queue), rebuild on
// AVAudioEngineConfigurationChange (device switched, AirPods changing mode), 60 s cap.
//
// Threads: engine work on a private serial queue; audio arrives on the I/O thread (sink) or
// AVAudioEngine's tap thread; the sample buffer is shared under a lock; levels go to main.

import AVFoundation
import CoreAudio
import CTranscribe
import Foundation
import VeloDiveShared

final class AudioRecorder: AudioCapturing {
    var onLevel: ((Float) -> Void)?

    static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                            channels: 1, interleaved: false)!
    static let maxSamples = 60 * 16_000           // 60 s cap
    private static let levelWindow = 800          // 50 ms at 16 kHz -> ~20 meter updates a second

    private let audioQueue = DispatchQueue(label: "com.velodive.speech.mic", qos: .userInteractive)

    // audioQueue only.
    private var engine: AVAudioEngine?
    private var sink: AVAudioNode?
    private var tapInstalled = false
    private var useTapFallback = false     // for the current engine only; a rebuild tries the sink again
    private var configObserver: NSObjectProtocol?
    private var rebuildTimes: [Double] = []
    private var retriedStartID = 0         // recording that already had its one start retry

    // Guarded by `lock` (shared with the audio thread and the caller's thread).
    private let lock = NSLock()
    private var running = false
    private var recordingID = 0       // bumped by start() and stop(); stale audio is dropped
    private var samples: [Float] = []
    private var capped = false
    private var authCache: AVAuthorizationStatus?    // refreshed off the caller's thread
    private var inputDeviceCache: Bool?

    init() {
        // The first permission query (~20 ms) and CoreAudio call (~45 ms) are slow: pay them
        // here, in the background, so start() on the main thread stays under a millisecond.
        audioQueue.async { self.refreshCachedChecks() }
    }

    deinit {
        if let obs = configObserver { NotificationCenter.default.removeObserver(obs) }
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    /// Builds and prepares the engine in the background so start() is quick. Skipped while the
    /// microphone isn't allowed yet (preparing must never be what triggers the system prompt);
    /// call it again once access is granted.
    func prepare() {
        audioQueue.async {
            self.refreshCachedChecks()
            guard self.cachedAuth() == .authorized else {
                Log.debug("mic not allowed yet: engine not prepared", "speech")
                return
            }
            _ = self.buildEngineIfNeeded()
        }
    }

    /// Returns at once; the engine starts on the audio queue. Throws only for problems already
    /// known (microphone access denied, no input device). Starting while running is a no-op.
    func start() throws {
        var auth = cachedAuth()
        if auth == .denied || auth == .restricted {
            auth = AVCaptureDevice.authorizationStatus(for: .audio)   // error path only: re-check
            setCachedAuth(auth)
            if auth == .denied || auth == .restricted {
                throw VeloDiveError("VeloDive can't hear you — turn on VeloDive in System Settings › Privacy & Security › Microphone.")
            }
        }
        lock.lock()
        let knownNoDevice = inputDeviceCache == false
        lock.unlock()
        if knownNoDevice && !Self.hasDefaultInputDevice() {
            throw VeloDiveError("No microphone found. Connect one, or pick an input in System Settings › Sound.")
        }

        lock.lock()
        if running { lock.unlock(); return }
        running = true
        recordingID += 1
        let id = recordingID
        samples = []
        samples.reserveCapacity(Self.maxSamples)   // no reallocation on the audio thread
        capped = false
        lock.unlock()

        let requestedAt = nowMillis()
        audioQueue.async { self.startEngine(id: id, requestedAt: requestedAt) }
    }

    /// A copy of everything heard so far; recording goes on (copy-on-write: cheap here).
    func snapshot() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return running ? samples : []
    }

    /// Stops at once and returns everything heard since start() (all but the last I/O cycle,
    /// ~10 ms). The engine itself is stopped on the audio queue.
    func stop() -> [Float] {
        lock.lock()
        guard running else { lock.unlock(); return [] }
        running = false
        recordingID += 1
        let out = samples                // copy-on-write: O(1) here
        samples = []
        lock.unlock()
        audioQueue.async {
            self.stopEngine()
            self.refreshCachedChecks()   // notices a revoked permission before the next press
        }
        Log.info(String(format: "mic stopped: %.2f s captured", Double(out.count) / 16_000), "speech")
        return out
    }

    // MARK: - Engine (audioQueue)

    private func buildEngineIfNeeded() -> AVAudioEngine? {
        if let e = engine { return e }
        let t0 = nowMillis()
        let e = AVAudioEngine()
        let input = e.inputNode
        let format = Self.inputFormat(input)
        guard format.sampleRate > 0, format.channelCount > 0,
              let capture = Capture(inputFormat: format) else {
            Log.error("mic: the input device reports no usable format", "speech")
            return nil
        }
        if !useTapFallback {
            let node = AVAudioSinkNode { [weak self] _, frameCount, bufferList -> OSStatus in
                guard let self = self, let buffer = capture.copyIn(bufferList, frames: frameCount) else { return noErr }
                self.handle(buffer, capture: capture)
                return noErr
            }
            e.attach(node)
            if let why = VDCatch({ e.connect(input, to: node, format: format) }) {
                Log.error("mic: the microphone changed while it was being set up (\(why))", "speech")
                e.detach(node)
                return nil
            }
            sink = node
        } else {
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                self?.handle(buffer, capture: capture)
            }
            tapInstalled = true
        }
        currentCapture = capture
        e.prepare()
        // A device switch often posts several notices in a row. They are queued before the
        // first rebuild runs, so each one checks it is still about the current engine:
        // otherwise a late notice for the old engine would tear down the fresh one.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: e, queue: nil) { [weak self, weak e] _ in
            guard let self = self, let changed = e else { return }
            self.audioQueue.async {
                guard self.engine === changed else { return }
                self.rebuildAfterConfigurationChange()
            }
        }
        engine = e
        Log.info(String(format: "mic engine ready (%@): %.0f Hz, %d ch, in %.0f ms", useTapFallback ? "input tap" : "sink node",
                        format.sampleRate, Int(format.channelCount), nowMillis() - t0), "speech")
        return e
    }

    private var currentCapture: Capture?    // audioQueue only

    private func startEngine(id: Int, requestedAt: Double) {
        guard isCurrent(id) else { return }            // stop() came first
        // A retry or a delayed rebuild can arrive after another path already restarted this
        // recording; begin() must not reset the capture while audio is flowing.
        if let e = engine, e.isRunning, currentCapture?.id == id { return }
        guard let engine = buildEngineIfNeeded(), let capture = currentCapture else {
            if retriedStartID != id, Self.hasDefaultInputDevice() {
                // Often only for a moment: the microphone is changing its format.
                retriedStartID = id
                audioQueue.asyncAfter(deadline: .now() + 0.3) { self.startEngine(id: id, requestedAt: requestedAt) }
                return
            }
            failStart(id, "no usable input device")
            return
        }
        capture.begin(id: id, requestedAt: requestedAt)
        do {
            try engine.start()
        } catch {
            if !useTapFallback {
                Log.error("mic: sink node failed to start (\(error.localizedDescription)); retrying with an input tap", "speech")
                teardownEngine()
                useTapFallback = true
                return startEngine(id: id, requestedAt: requestedAt)
            }
            // A tap left in place makes the next start install a second one and crash.
            teardownEngine()
            // Both paths failed: the device is the problem (busy, switching, just removed),
            // not the sink node, so the next engine tries the sink again.
            useTapFallback = false
            if retriedStartID != id {
                // Often momentary (a Bluetooth headset changing mode): one more try.
                retriedStartID = id
                Log.error("mic failed to start (\(error.localizedDescription)); trying again in 0.3 s", "speech")
                audioQueue.asyncAfter(deadline: .now() + 0.3) { self.startEngine(id: id, requestedAt: requestedAt) }
                return
            }
            failStart(id, error.localizedDescription)
            return
        }
        Log.debug(String(format: "mic engine running %.0f ms after start()", nowMillis() - requestedAt), "speech")
    }

    private func stopEngine() {
        guard let e = engine else { return }
        e.stop()       // releases the input device (the mic indicator goes off)
        e.prepare()    // ready for the next start()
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
        currentCapture = nil
        engine = nil
    }

    /// The input device or its format changed and the engine stopped itself. Build a fresh
    /// one; if a recording is in progress, keep its samples and continue it.
    private func rebuildAfterConfigurationChange() {
        let now = nowMillis()
        rebuildTimes = rebuildTimes.filter { now - $0 < 3_000 } + [now]
        teardownEngine()
        useTapFallback = false      // a new device may well take the sink node
        guard rebuildTimes.count <= 4 else {
            // Still flapping: let it settle, then rebuild once (and resume a recording in
            // progress, which would otherwise capture nothing until the key is released).
            Log.error("mic: audio configuration keeps changing; rebuilding in 1 s", "speech")
            audioQueue.asyncAfter(deadline: .now() + 1) {
                guard self.engine == nil else { return }   // a later change already rebuilt it
                self.resumeAfterRebuild(at: nowMillis())
            }
            return
        }
        Log.info("mic: audio input changed; rebuilding the engine", "speech")
        resumeAfterRebuild(at: now)
    }

    private func resumeAfterRebuild(at now: Double) {
        refreshCachedChecks()
        lock.lock()
        let wasRunning = running
        let id = recordingID
        lock.unlock()
        if wasRunning {
            Log.info("mic: resuming the recording on the new input", "speech")
            startEngine(id: id, requestedAt: now)
        } else {
            _ = buildEngineIfNeeded()
        }
    }

    private func failStart(_ id: Int, _ why: String) {
        lock.lock()
        if recordingID == id { running = false }
        lock.unlock()
        Log.error("mic failed to start: \(why)", "speech")
    }

    private func refreshCachedChecks() {
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        let device = Self.hasDefaultInputDevice()
        lock.lock(); authCache = auth; inputDeviceCache = device; lock.unlock()
    }

    private func cachedAuth() -> AVAuthorizationStatus {
        lock.lock()
        let cached = authCache
        lock.unlock()
        if let c = cached { return c }
        let fresh = AVCaptureDevice.authorizationStatus(for: .audio)   // only before init's refresh ran
        setCachedAuth(fresh)
        return fresh
    }

    private func setCachedAuth(_ s: AVAuthorizationStatus) {
        lock.lock(); authCache = s; lock.unlock()
    }

    // MARK: - Audio thread

    /// Conversion state for one engine; touched only by the audio thread after begin().
    private final class Capture {
        let inputFormat: AVAudioFormat
        let converter: AVAudioConverter
        let ioBuffer: AVAudioPCMBuffer          // reused for every sink-node I/O cycle
        var levelCarry: [Float] = []
        var id = 0
        var requestedAt = 0.0
        var firstBufferLogged = false

        init?(inputFormat: AVAudioFormat) {
            guard let c = AudioRecorder.makeConverter(from: inputFormat),
                  let b = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 8_192) else { return nil }
            self.inputFormat = inputFormat
            self.converter = c
            self.ioBuffer = b
            levelCarry.reserveCapacity(4 * AudioRecorder.levelWindow)
        }

        /// Copies one I/O cycle into `ioBuffer` (no allocation; the no-copy wrapper is macOS 12+).
        func copyIn(_ list: UnsafePointer<AudioBufferList>, frames: AVAudioFrameCount) -> AVAudioPCMBuffer? {
            let n = min(frames, ioBuffer.frameCapacity)
            guard n > 0 else { return nil }
            let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
            let dst = UnsafeMutableAudioBufferListPointer(ioBuffer.mutableAudioBufferList)
            // Bytes per frame of one buffer in the list (all channels when interleaved).
            let bytesPerFrame = Int(inputFormat.streamDescription.pointee.mBytesPerFrame)
            let room = Int(n) * bytesPerFrame        // fits: n <= frameCapacity
            for i in 0..<min(src.count, dst.count) {
                guard let from = src[i].mData, let to = dst[i].mData else { continue }
                memcpy(to, from, min(Int(src[i].mDataByteSize), room))
            }
            ioBuffer.frameLength = n
            return ioBuffer
        }

        /// Called on the audio queue before engine.start(), while no audio is flowing.
        func begin(id: Int, requestedAt: Double) {
            self.id = id
            self.requestedAt = requestedAt
            firstBufferLogged = false
            levelCarry.removeAll(keepingCapacity: true)
            converter.reset()
        }
    }

    private func handle(_ buffer: AVAudioPCMBuffer, capture: Capture) {
        let converted = Self.convert(buffer, with: capture.converter)
        guard !converted.isEmpty else { return }

        lock.lock()
        guard running, recordingID == capture.id else { lock.unlock(); return }
        let room = Self.maxSamples - samples.count
        if room >= converted.count {
            samples.append(contentsOf: converted)
        } else if room > 0 {
            samples.append(contentsOf: converted.prefix(room))
        }
        let justCapped = room < converted.count && !capped
        if justCapped { capped = true }
        lock.unlock()

        if !capture.firstBufferLogged {
            capture.firstBufferLogged = true
            let since = nowMillis() - capture.requestedAt, frames = Int(buffer.frameLength)
            Log.debug(String(format: "mic: first audio %.0f ms after start(), %d frames per buffer", since, frames), "speech")
        }
        if justCapped { Log.info("mic: 60 s limit reached; later audio is dropped", "speech") }
        emitLevels(converted, capture: capture)
    }

    /// One meter value per 50 ms of audio; when a buffer holds several (the tap's 100 ms),
    /// they are spread over time so the HUD moves smoothly.
    private func emitLevels(_ chunk: [Float], capture: Capture) {
        capture.levelCarry.append(contentsOf: chunk)
        guard capture.levelCarry.count >= Self.levelWindow else { return }
        var levels: [Float] = []
        var start = 0
        capture.levelCarry.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            while buf.count - start >= Self.levelWindow {
                levels.append(AudioAnalysis.meterLevel(db: AudioAnalysis.rmsDB(base + start, count: Self.levelWindow)))
                start += Self.levelWindow
            }
        }
        capture.levelCarry.removeFirst(start)
        let id = capture.id
        for (i, level) in levels.enumerated() {
            let deliver = { [weak self] in
                guard let self = self, self.isCurrent(id) else { return }
                self.onLevel?(level)
            }
            if i == 0 {
                DispatchQueue.main.async(execute: deliver)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05 * Double(i), execute: deliver)
            }
        }
    }

    private func isCurrent(_ id: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running && recordingID == id
    }

    // MARK: - Format helpers

    /// The input hardware's own format; the node's output format only when the hardware
    /// reports none. Adapted from Freefall (MIT): Audio.swift MicStreamer.tapFormat (#1207).
    static func inputFormat(_ input: AVAudioInputNode) -> AVAudioFormat {
        let hw = input.inputFormat(forBus: 0)
        return hw.sampleRate > 0 && hw.channelCount > 0 ? hw : input.outputFormat(forBus: 0)
    }

    /// Adapted from Freefall (MIT): Audio.swift PCMConverter.init (discrete layout -> channel 0).
    static func makeConverter(from input: AVAudioFormat) -> AVAudioConverter? {
        guard let c = AVAudioConverter(from: input, to: outputFormat) else { return nil }
        if input.channelCount > 1,
           input.channelLayout?.layoutTag == (kAudioChannelLayoutTag_DiscreteInOrder | input.channelCount) {
            c.channelMap = [0]
        }
        return c
    }

    /// One buffer to 16 kHz mono. The converter is reused, so resampler state carries across
    /// buffers. Adapted from Freefall (MIT): Audio.swift PCMConverter.convert.
    static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter) -> [Float] {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return [] }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return [] }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if fed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, let ch = out.floatChannelData?[0], out.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
    }

    /// CoreAudio check (no engine, no prompt): is there a default input device at all?
    /// ~45 ms the first time in a process, microseconds after.
    static func hasDefaultInputDevice() -> Bool {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: 0)   // "main" element (the 10.15 name is deprecated)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown
    }
}
