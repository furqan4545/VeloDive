// VeloDive talks back (20 Dec 2026, the user: "make the ai chat back to me"): Caramel-2
// (naklecha/caramel-2, Apache 2.0, a 1.1B text-to-speech model on MLX) speaks VeloDive's questions,
// answers and short results.
//
// The model runs in Python, so a small local server keeps it loaded
// (~/models/caramel-tools/velodive_voice_server.py with ~/models/caramel-2/.venv/bin/python, on
// 127.0.0.1:9932; VeloDive starts it when it isn't running, log in ~/Library/Logs/VeloDive/caramel-server.log).
// POST /speak streams 48 kHz mono float samples while the model speaks, one sentence at a time;
// they are played here with AVAudioEngine as they arrive, so the voice starts in well under a
// second instead of after the whole reply is made. A new line or stop() cuts the old one off
// (the connection closes and the server stops making it).
//
// Lines made ahead of time (prepare: the "On it" replies, 21 Dec 2026): made one at a time while
// nothing is said, kept in memory and on disk (~/Library/Caches/VeloDive/voice-clips, made again
// when the voice model or its server script changes), and played at once with no request, so
// they never wait for the voice or take the GPU from the brain while it starts on a request.
//
// Main queue only (URLSession delivers on the main queue).

import AVFoundation
import Foundation
import VeloDiveShared

public final class CaramelSpeaker: NSObject, ReplySpeaking, URLSessionDataDelegate {
    public static let shared = CaramelSpeaker()

    static let port: Int = Int(ProcessInfo.processInfo.environment["VELODIVE_VOICE_PORT"] ?? "") ?? 9932
    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    static var caramelDir: URL {
        if let d = ProcessInfo.processInfo.environment["CARAMEL_DIR"], !d.isEmpty { return URL(fileURLWithPath: d) }
        return home.appendingPathComponent("models/caramel-2")
    }
    static var python: URL { caramelDir.appendingPathComponent(".venv/bin/python") }
    static var script: URL { home.appendingPathComponent("models/caramel-tools/velodive_voice_server.py") }
    static var weights: URL { caramelDir.appendingPathComponent("weights/model.safetensors") }
    static var base: URL { URL(string: "http://127.0.0.1:\(port)")! }

    public var available: Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: CaramelSpeaker.python.path) && fm.fileExists(atPath: CaramelSpeaker.script.path)
            && fm.fileExists(atPath: CaramelSpeaker.weights.path)
    }
    public private(set) var isSpeaking = false
    public private(set) var outputLevel: Float = 0
    public var onSpeakingChanged: ((Bool) -> Void)?

    private let audio = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
    private var wired = false
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 300
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }()

    /// Bumped by every speak() and stop(): late audio and callbacks of an older line are dropped.
    var generation = 0
    var task: URLSessionDataTask?
    private var leftover = Data()
    var queuedBuffers = 0
    var streamDone = false
    /// A line that waits for the server to finish loading (only the latest one; dropped when old).
    var waiting: (text: String, voice: String, at: Double)?
    var serverReady = false
    private var checking = false
    private var server: Process?
    private var launchedAt: Double = 0
    /// The line being said (put back to wait when the server answers with an error).
    var current: (text: String, voice: String)?
    /// When the audio queued so far ends (main-queue clock, ms): the "still speaking" safety net.
    var audioEndsAt: Double = 0
    /// Stops the output a few seconds after the last line (a running output keeps the Mac awake
    /// and Bluetooth headphones busy).
    var idleTimer: Timer?

    /// When sound last came out (or the output was started): a line after a quiet spell gets a
    /// lead-in of silence, because an output waking up swallows its first fraction of a second
    /// (22 Dec 2026, the user: "half a word is cut off at the beginning of every sentence";
    /// several ready-made lines start with the voice right at their first sample).
    var lastSoundAt: Double = 0
    /// The first buffer of the streamed line being started still needs its lead-in.
    var leadInPending = false
    /// A request is running: the output stays on (holdOutput), so its replies start warm.
    var outputHeld = false
    /// The silence a line gets after a quiet spell, and how long "quiet" is.
    static let leadInSeconds: Double = 0.3
    static let coldAfterMillis: Double = 1500
    /// The output stops this long after the last line (a running output keeps the Mac awake and
    /// Bluetooth headphones busy); 4 s made nearly every reply start on a sleeping output.
    static let idleStopSeconds: Double = 20

    /// Lines made ahead of time: "voice␟text" -> 48 kHz mono samples (prepare).
    var clips: [String: [Float]] = [:]
    /// Lines still to make, in order, and failed tries per line.
    var toMake: [(text: String, voice: String)] = []
    var makeFailures: [String: Int] = [:]
    var making: URLSessionDataTask?
    /// Bumped when a making request is cancelled or replaced: its late answer is dropped.
    var makeID = 0
    var makeLater: DispatchWorkItem?
    /// The voice of the line being made (a voice switch cancels it).
    var makingVoice: String?
    /// A request is running: nothing is made (holdPreparing).
    var preparingHeld = false

    private override init() {
        super.init()
        // A new output device (headphones in or out, AirPods switching) stops the engine by
        // itself: end the line cleanly, or queued audio would never play and "speaking" would
        // never end (hands-free stays paused while VeloDive speaks).
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: audio, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            Log.info("voice: the audio output changed; the line was cut off", "speech")
            self.stop()
        }
    }

    // MARK: ReplySpeaking

    public func warmUp() {
        guard available else { return }
        checkServer()
    }

    public func speak(_ text: String, voice: String) {
        let line = CaramelSpeaker.speakable(text)
        guard !line.isEmpty else { return }
        guard available else {
            Log.info("speak: the Caramel-2 voice isn't installed (~/models/caramel-2); nothing said", "speech")
            return
        }
        stop()
        if let clip = clips[CaramelSpeaker.clipKey(line, voice)], play(clip, line: line, voice: voice) { return }
        if serverReady {
            send(line, voice: voice)
        } else {
            waiting = (line, voice, nowMillis())
            checkServer()
        }
    }

    public func stop() {
        generation += 1
        task?.cancel()
        task = nil
        waiting = nil
        current = nil
        leftover = Data()
        leadInPending = false
        queuedBuffers = 0
        streamDone = false
        if wired, audio.isRunning { player.stop() }
        setSpeaking(false)
    }

    public func shutdown() {
        stop()
        idleTimer?.invalidate(); idleTimer = nil
        if audio.isRunning { audio.stop() }
        if let p = server, p.isRunning { p.terminate() }
        server = nil
    }

    // MARK: Text

    /// What is worth saying out loud: no markup, no quotes around everything, at most ~80 words.
    static func speakable(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "#", with: "").replacingOccurrences(of: "\n", with: " ")
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = s.split(separator: " ")
        if words.count > 80 { s = words.prefix(80).joined(separator: " ") + "…" }
        return s
    }

    // MARK: Server

    /// Asks /health; starts the server when nothing answers; keeps asking until it is ready
    /// (loading takes a few seconds), then says the waiting line.
    func checkServer() {
        guard !checking else { return }
        checking = true
        var req = URLRequest(url: CaramelSpeaker.base.appendingPathComponent("health"))
        req.timeoutInterval = 1.5
        URLSession.shared.dataTask(with: req) { [weak self] data, _, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.checking = false
                let status = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["status"] as? String
                if status == "ok" {
                    if !self.serverReady { Log.info("voice: Caramel-2 is ready on 127.0.0.1:\(CaramelSpeaker.port)", "speech") }
                    self.serverReady = true
                    if let w = self.waiting {
                        self.waiting = nil
                        if nowMillis() - w.at < 45_000 { self.send(w.text, voice: w.voice) }
                    }
                    self.makeNext()
                    return
                }
                self.serverReady = false
                if status == nil, error != nil { self.launchServerIfNeeded() }
                // Still loading (or just launched): ask again shortly while something waits, or
                // while it was started a moment ago (warm-up).
                if self.waiting != nil || nowMillis() - self.launchedAt < 90_000 {
                    if let w = self.waiting, nowMillis() - w.at > 45_000 {
                        Log.info("voice: Caramel-2 wasn't ready in 45 s; that line was dropped", "speech")
                        self.waiting = nil
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.checkServer() }
                }
            }
        }.resume()
    }

    private func launchServerIfNeeded() {
        if let p = server, p.isRunning { return }
        guard nowMillis() - launchedAt > 60_000 else { return }     // a failed start isn't retried at once
        launchedAt = nowMillis()
        let p = Process()
        p.executableURL = CaramelSpeaker.python
        p.arguments = [CaramelSpeaker.script.path]
        var env = ProcessInfo.processInfo.environment
        env["VELODIVE_VOICE_PORT"] = String(CaramelSpeaker.port)
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        let logURL = Paths.logs.appendingPathComponent("caramel-server.log")   // Paths.logs moves the old folder first
        if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile()
            p.standardOutput = h
            p.standardError = h
        }
        do {
            try p.run()
            server = p
            Log.info("voice: started the Caramel-2 server (pid \(p.processIdentifier)); loading takes a few seconds", "speech")
        } catch {
            Log.error("voice: couldn't start the Caramel-2 server: \(error.localizedDescription)", "speech")
        }
    }

    // MARK: Playing

    private func send(_ text: String, voice: String) {
        idleTimer?.invalidate(); idleTimer = nil
        cancelMaking()      // a real line goes first; the ready-made one is made again later
        let cold = isCold()
        guard startAudio() else { return }
        leadInPending = cold
        current = (text, voice)
        audioEndsAt = nowMillis()
        var req = URLRequest(url: CaramelSpeaker.base.appendingPathComponent("speak"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["text": text, "voice": voice])
        leftover = Data()
        queuedBuffers = 0
        streamDone = false
        let t = session.dataTask(with: req)
        task = t
        t.resume()
        Log.info("voice: saying \(text.split(separator: " ").count) words", "speech")
    }

    func startAudio() -> Bool {
        if !wired {
            audio.attach(player)
            audio.connect(player, to: audio.mainMixerNode, format: format)
            // How loud it is (the setup window's waveform): RMS of each block, as 0...1 over -50...-10 dB.
            player.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
                guard let d = buf.floatChannelData?[0], buf.frameLength > 0 else { return }
                var sum: Float = 0
                for i in 0..<Int(buf.frameLength) { sum += d[i] * d[i] }
                let rms = (sum / Float(buf.frameLength)).squareRoot()
                let level = max(0, min(1, (20 * log10(max(rms, 1e-5)) + 50) / 40))
                DispatchQueue.main.async { self?.outputLevel = level }
            }
            wired = true
        }
        if !audio.isRunning {
            do { try audio.start() } catch {
                Log.error("voice: the speaker output couldn't start: \(error.localizedDescription)", "speech")
                return false
            }
        }
        if !player.isPlaying { player.play() }
        return true
    }

    /// Only a 200 carries audio: anything else (503 while the server loads) is never played as
    /// sound; the line waits for the server instead.
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard dataTask === task, let http = response as? HTTPURLResponse, http.statusCode != 200 else {
            completionHandler(.allow)
            return
        }
        completionHandler(.cancel)
        Log.info("voice: the server answered \(http.statusCode); waiting for it", "speech")
        let line = current
        task = nil
        serverReady = false
        stop()
        if let l = line { waiting = (l.text, l.voice, nowMillis()) }
        checkServer()
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard dataTask === task else { return }
        leftover.append(data)
        let usable = leftover.count / 4 * 4
        guard usable > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(usable / 4)) else { return }
        buf.frameLength = AVAudioFrameCount(usable / 4)
        leftover.withUnsafeBytes { raw in
            if let src = raw.baseAddress, let dst = buf.floatChannelData?[0] {
                memcpy(dst, src, usable)
            }
        }
        leftover.removeFirst(usable)
        let gen = generation
        queuedBuffers += 1
        audioEndsAt = max(audioEndsAt, nowMillis()) + Double(buf.frameLength) / 48.0
        // The engine stopped under it (a device change the notice hasn't reached yet): never call
        // play() on a stopped engine (it raises); end the line.
        guard audio.isRunning else { stop(); return }
        if !player.isPlaying { player.play() }
        if leadInPending {
            leadInPending = false
            scheduleLeadIn()
        }
        player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async { self?.bufferPlayed(gen) }
        }
        setSpeaking(true)
    }

    /// The output has been quiet (or off) long enough to have gone to sleep.
    func isCold() -> Bool {
        return !audio.isRunning || (!isSpeaking && nowMillis() - lastSoundAt > CaramelSpeaker.coldAfterMillis)
    }

    /// Silence ahead of a line, so the output is awake when the first word comes.
    func scheduleLeadIn() {
        let frames = AVAudioFrameCount(48_000 * CaramelSpeaker.leadInSeconds)
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        silence.frameLength = frames
        if let d = silence.floatChannelData?[0] { memset(d, 0, Int(frames) * 4) }
        player.scheduleBuffer(silence, completionHandler: nil)
        audioEndsAt = max(audioEndsAt, nowMillis()) + CaramelSpeaker.leadInSeconds * 1000
    }

    /// While a request runs, keep the output on so its replies don't start on a sleeping output;
    /// let go, and it stops idleStopSeconds after the last line.
    public func holdOutput(_ hold: Bool) {
        guard hold != outputHeld else { return }
        outputHeld = hold
        if hold {
            idleTimer?.invalidate(); idleTimer = nil
            if startAudio() { lastSoundAt = nowMillis() }
        } else if !isSpeaking {
            scheduleIdleStop()
        }
    }

    func scheduleIdleStop() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: CaramelSpeaker.idleStopSeconds, repeats: false) { [weak self] _ in
            guard let self = self, !self.isSpeaking, !self.outputHeld, self.task == nil, self.audio.isRunning else { return }
            self.player.stop()
            self.audio.stop()
        }
    }

    public func urlSession(_ session: URLSession, task t: URLSessionTask, didCompleteWithError error: Error?) {
        guard t === task else { return }
        task = nil
        streamDone = true
        if let e = error as NSError?, e.code != NSURLErrorCancelled {
            Log.info("voice: the line didn't finish (\(e.localizedDescription))", "speech")
            serverReady = false      // ask /health again next time
        }
        if queuedBuffers == 0 {
            setSpeaking(false)
        } else {
            // Safety net: "played" callbacks that never come (a stalled output) can't leave
            // VeloDive "speaking" (and hands-free paused) for good.
            let gen = generation
            let wait = max(0, audioEndsAt - nowMillis()) / 1000 + 2
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self = self, self.generation == gen, self.isSpeaking else { return }
                Log.info("voice: the line didn't report its end; done anyway", "speech")
                self.stop()
            }
        }
    }

    func bufferPlayed(_ gen: Int) {
        lastSoundAt = nowMillis()
        guard gen == generation else { return }
        queuedBuffers = max(0, queuedBuffers - 1)
        if streamDone && queuedBuffers == 0 { setSpeaking(false) }
    }

    func setSpeaking(_ on: Bool) {
        if !on, !toMake.isEmpty, !preparingHeld { scheduleMake(after: 2) }
        if !on {
            lastSoundAt = nowMillis()
            if !outputHeld { scheduleIdleStop() } else { idleTimer?.invalidate(); idleTimer = nil }
        }
        if !on { outputLevel = 0 }
        guard on != isSpeaking else { return }
        isSpeaking = on
        onSpeakingChanged?(on)
    }
}

// MARK: - Lines made ahead of time

extension CaramelSpeaker {
    static func clipKey(_ text: String, _ voice: String) -> String { voice + "\u{1F}" + text }

    public func prepare(_ lines: [String], voice: String) {
        guard available else { return }
        // Only the voice in use: another voice's lines (a switch) go, and the one being made stops.
        toMake.removeAll { $0.voice != voice }
        if let v = makingVoice, v != voice { cancelMaking() }
        for raw in lines {
            let text = CaramelSpeaker.speakable(raw)
            guard !text.isEmpty else { continue }
            let key = CaramelSpeaker.clipKey(text, voice)
            if clips[key] != nil || toMake.contains(where: { $0.text == text && $0.voice == voice }) { continue }
            if let saved = CaramelSpeaker.loadClip(text, voice) { clips[key] = saved; continue }
            makeFailures[key] = nil
            toMake.append((text, voice))
        }
        guard !toMake.isEmpty else { return }
        Log.info("voice: making \(toMake.count) short lines ahead of time", "speech")
        // A moment first: a voice sample asked for right after choosing the voice goes first.
        if making == nil { scheduleMake(after: 3) }
    }

    public func isPrepared(_ text: String, voice: String) -> Bool {
        return clips[CaramelSpeaker.clipKey(CaramelSpeaker.speakable(text), voice)] != nil
    }

    public func holdPreparing(_ hold: Bool) {
        guard hold != preparingHeld else { return }
        preparingHeld = hold
        if hold {
            makeLater?.cancel(); makeLater = nil
        } else if !toMake.isEmpty {
            scheduleMake(after: 2)
        }
    }

    public func cancelPreparing() {
        toMake.removeAll()
        cancelMaking()
        makeLater?.cancel(); makeLater = nil
    }

    public func speakNow(_ text: String, voice: String) -> Bool {
        let line = CaramelSpeaker.speakable(text)
        guard !line.isEmpty, available else { return false }
        // Not made yet: nothing. Said live it would come 1-3 s late (the server makes a whole
        // sentence before its first sound) and hold up the request's own reply.
        guard let clip = clips[CaramelSpeaker.clipKey(line, voice)] else { return false }
        stop()
        return play(clip, line: line, voice: voice)
    }

    /// Plays a ready-made line at once (after stop()).
    func play(_ samples: [Float], line: String, voice: String) -> Bool {
        idleTimer?.invalidate(); idleTimer = nil
        let cold = isCold()
        guard !samples.isEmpty, startAudio(),
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return false }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let s = src.baseAddress, let d = buf.floatChannelData?[0] { memcpy(d, s, samples.count * 4) }
        }
        current = (line, voice)
        let gen = generation
        queuedBuffers = 1
        streamDone = true
        audioEndsAt = nowMillis()
        if cold { scheduleLeadIn() }
        let seconds = Double(samples.count) / 48_000 + (cold ? CaramelSpeaker.leadInSeconds : 0)
        audioEndsAt += Double(samples.count) / 48.0
        player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async { self?.bufferPlayed(gen) }
        }
        if !player.isPlaying { player.play() }
        setSpeaking(true)
        Log.info("voice: saying \(line.split(separator: " ").count) words (made ahead)", "speech")
        // Safety net, as for a streamed line: a "played" callback that never comes can't leave
        // VeloDive "speaking" (and hands-free paused) for good.
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 2) { [weak self] in
            guard let self = self, self.generation == gen, self.isSpeaking else { return }
            Log.info("voice: the line didn't report its end; done anyway", "speech")
            self.stop()
        }
        return true
    }

    /// Makes the next waiting line: one request at a time, only while the voice is loaded and
    /// nothing is being said (it never holds up a real reply).
    func makeNext() {
        makeLater?.cancel(); makeLater = nil
        guard making == nil, !preparingHeld, let next = toMake.first else { return }
        guard serverReady, task == nil, waiting == nil, !isSpeaking else {
            if !serverReady { checkServer() }
            scheduleMake(after: 1.5)
            return
        }
        var req = URLRequest(url: CaramelSpeaker.base.appendingPathComponent("speak"))
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["text": next.text, "voice": next.voice])
        makeID += 1
        let id = makeID
        let t0 = nowMillis()
        let t = URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self = self, id == self.makeID else { return }    // cancelled or replaced
                self.making = nil
                self.makingVoice = nil
                let key = CaramelSpeaker.clipKey(next.text, next.voice)
                let i = self.toMake.firstIndex { $0.text == next.text && $0.voice == next.voice }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if error == nil, status == 200, let d = data, d.count >= 4_800 * 4 {      // at least 0.1 s of sound
                    let n = d.count / 4
                    var samples = [Float](repeating: 0, count: n)
                    _ = samples.withUnsafeMutableBytes { d.copyBytes(to: $0, count: n * 4) }
                    self.clips[key] = samples
                    CaramelSpeaker.saveClip(samples, next.text, next.voice)
                    if let i = i { self.toMake.remove(at: i) }
                    Log.debug("voice: made “\(next.text)” ahead (\(String(format: "%.1f", Double(samples.count) / 48_000)) s) in \(Int(nowMillis() - t0)) ms", "speech")
                    self.makeNext()
                    return
                }
                // Still loading (503), or no server (crashed, killed): find it or start it again;
                // that isn't the line's fault.
                if status == 503 || error != nil {
                    self.serverReady = false
                    self.checkServer()
                    self.scheduleMake(after: 2)
                    return
                }
                let fails = (self.makeFailures[key] ?? 0) + 1
                self.makeFailures[key] = fails
                if fails >= 3, let i = i {
                    self.toMake.remove(at: i)
                    Log.info("voice: couldn't make “\(next.text)” ahead (\(error?.localizedDescription ?? "HTTP \(status)")); it is said live instead", "speech")
                }
                self.scheduleMake(after: 5)
            }
        }
        making = t
        makingVoice = next.voice
        t.resume()
    }

    func scheduleMake(after seconds: Double) {
        guard !toMake.isEmpty, makeLater == nil, !preparingHeld else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.makeLater = nil
            self.makeNext()
        }
        makeLater = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    func cancelMaking() {
        guard let m = making else { return }
        makeID += 1
        m.cancel()
        making = nil
        makingVoice = nil
    }

    // MARK: On disk

    static var clipDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VeloDive/voice-clips", isDirectory: true)
    }

    /// Changes when the voice model or its server script changes, so old lines are made again.
    static let clipVersion: String = {
        func stamp(_ u: URL) -> String {
            let a = try? FileManager.default.attributesOfItem(atPath: u.path)
            let size = (a?[.size] as? NSNumber)?.intValue ?? 0
            let date = Int((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
            return "\(size)-\(date)"
        }
        return stamp(weights) + "-" + stamp(script)
    }()

    static func clipURL(_ text: String, _ voice: String) -> URL {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325       // FNV-1a: the same name in every run
        for b in (clipVersion + "\u{1F}" + voice + "\u{1F}" + text).utf8 { h ^= UInt64(b); h = h &* 0x0000_0100_0000_01b3 }
        let v = voice.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return clipDir.appendingPathComponent("\(v)-\(String(h, radix: 16)).f32")
    }

    static func loadClip(_ text: String, _ voice: String) -> [Float]? {
        guard let d = try? Data(contentsOf: clipURL(text, voice)), d.count >= 4_800 * 4, d.count % 4 == 0 else { return nil }
        let n = d.count / 4
        var samples = [Float](repeating: 0, count: n)
        _ = samples.withUnsafeMutableBytes { d.copyBytes(to: $0, count: n * 4) }
        return samples
    }

    static func saveClip(_ samples: [Float], _ text: String, _ voice: String) {
        let url = clipURL(text, voice)
        let d = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.createDirectory(at: clipDir, withIntermediateDirectories: true)
            try? d.write(to: url, options: .atomic)
        }
    }
}

extension SpeechModule {
    /// VeloDive's spoken replies (Caramel-2).
    public static var replySpeaker: ReplySpeaking { return CaramelSpeaker.shared }
}
