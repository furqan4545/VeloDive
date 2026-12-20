// Sayso talks back (20 Dec 2026, the user: "make the ai chat back to me"): Caramel-2
// (naklecha/caramel-2, Apache 2.0, a 1.1B text-to-speech model on MLX) speaks Sayso's questions,
// answers and short results.
//
// The model runs in Python, so a small local server keeps it loaded
// (~/models/caramel-tools/sayso_voice_server.py with ~/models/caramel-2/.venv/bin/python, on
// 127.0.0.1:9932; Sayso starts it when it isn't running, log in ~/Library/Logs/Sayso/caramel-server.log).
// POST /speak streams 48 kHz mono float samples while the model speaks, one sentence at a time;
// they are played here with AVAudioEngine as they arrive, so the voice starts in well under a
// second instead of after the whole reply is made. A new line or stop() cuts the old one off
// (the connection closes and the server stops making it).
//
// Main queue only (URLSession delivers on the main queue).

import AVFoundation
import Foundation
import SaysoShared

public final class CaramelSpeaker: NSObject, ReplySpeaking, URLSessionDataDelegate {
    public static let shared = CaramelSpeaker()

    static let port: Int = Int(ProcessInfo.processInfo.environment["SAYSO_VOICE_PORT"] ?? "") ?? 9932
    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    static var caramelDir: URL {
        if let d = ProcessInfo.processInfo.environment["CARAMEL_DIR"], !d.isEmpty { return URL(fileURLWithPath: d) }
        return home.appendingPathComponent("models/caramel-2")
    }
    static var python: URL { caramelDir.appendingPathComponent(".venv/bin/python") }
    static var script: URL { home.appendingPathComponent("models/caramel-tools/sayso_voice_server.py") }
    static var weights: URL { caramelDir.appendingPathComponent("weights/model.safetensors") }
    static var base: URL { URL(string: "http://127.0.0.1:\(port)")! }

    public var available: Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: CaramelSpeaker.python.path) && fm.fileExists(atPath: CaramelSpeaker.script.path)
            && fm.fileExists(atPath: CaramelSpeaker.weights.path)
    }
    public private(set) var isSpeaking = false
    public var onSpeakingChanged: ((Bool) -> Void)?

    private let audio = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
    private var wired = false
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 300
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }()

    /// Bumped by every speak() and stop(): late audio and callbacks of an older line are dropped.
    private var generation = 0
    private var task: URLSessionDataTask?
    private var leftover = Data()
    private var queuedBuffers = 0
    private var streamDone = false
    /// A line that waits for the server to finish loading (only the latest one; dropped when old).
    private var waiting: (text: String, voice: String, at: Double)?
    private var serverReady = false
    private var checking = false
    private var server: Process?
    private var launchedAt: Double = 0
    /// The line being said (put back to wait when the server answers with an error).
    private var current: (text: String, voice: String)?
    /// When the audio queued so far ends (main-queue clock, ms): the "still speaking" safety net.
    private var audioEndsAt: Double = 0
    /// Stops the output a few seconds after the last line (a running output keeps the Mac awake
    /// and Bluetooth headphones busy).
    private var idleTimer: Timer?

    private override init() {
        super.init()
        // A new output device (headphones in or out, AirPods switching) stops the engine by
        // itself: end the line cleanly, or queued audio would never play and "speaking" would
        // never end (hands-free stays paused while Sayso speaks).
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
    private func checkServer() {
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
        env["SAYSO_VOICE_PORT"] = String(CaramelSpeaker.port)
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Sayso")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let logURL = logs.appendingPathComponent("caramel-server.log")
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
        guard startAudio() else { return }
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

    private func startAudio() -> Bool {
        if !wired {
            audio.attach(player)
            audio.connect(player, to: audio.mainMixerNode, format: format)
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
        player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async { self?.bufferPlayed(gen) }
        }
        setSpeaking(true)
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
            // Sayso "speaking" (and hands-free paused) for good.
            let gen = generation
            let wait = max(0, audioEndsAt - nowMillis()) / 1000 + 2
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self = self, self.generation == gen, self.isSpeaking else { return }
                Log.info("voice: the line didn't report its end; done anyway", "speech")
                self.stop()
            }
        }
    }

    private func bufferPlayed(_ gen: Int) {
        guard gen == generation else { return }
        queuedBuffers = max(0, queuedBuffers - 1)
        if streamDone && queuedBuffers == 0 { setSpeaking(false) }
    }

    private func setSpeaking(_ on: Bool) {
        if !on {
            idleTimer?.invalidate()
            idleTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
                guard let self = self, !self.isSpeaking, self.task == nil, self.audio.isRunning else { return }
                self.player.stop()
                self.audio.stop()
            }
        }
        guard on != isSpeaking else { return }
        isSpeaking = on
        onSpeakingChanged?(on)
    }
}

extension SpeechModule {
    /// Sayso's spoken replies (Caramel-2).
    public static var replySpeaker: ReplySpeaking { return CaramelSpeaker.shared }
}
