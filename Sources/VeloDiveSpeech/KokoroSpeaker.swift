// VeloDive talks back (20 Dec 2026, the user: "make the ai chat back to me"). Since 22 Dec 2026 with
// Kokoro-82M (hexgrad, Apache 2.0): it starts in about half a second, where Caramel-2 took 2-9 s on the
// same lines, said wrong words, and needed Python and 2.6 GB.
//
// The engine is the one Muse Glimmer uses (llama.cpp's llama-server, ~/models/llama.cpp-b13546), with
// Kokoro's two files (~/models/Kokoro-82M-GGUF, 270 MB; Resources/LocalModels/kokoro.files). VeloDive
// starts it on 127.0.0.1:9934 when it isn't running; its warnings go to
// ~/Library/Logs/VeloDive/voice-server.log.
//
// Kokoro makes a whole piece of text before its first sound, about 8 times as fast as it is spoken, so
// a reply goes to it in pieces (SpokenText.pieces): the first one is short, and the next is made while
// one plays. Every piece is checked before it is heard: broken or silent sound is made again, the quiet
// at both ends is cut, and it is brought to the loudness of other apps' voices.
//
// Lines made ahead of time (prepare: the "On it" replies, 21 Dec 2026): made one at a time while
// nothing is said, kept in memory and on disk (~/Library/Caches/VeloDive/voice-clips, made again
// when the voice's files change), and played at once with no request, so they never wait for the
// voice or take the GPU from the brain while it starts on a request.
//
// Main queue only.

import AVFoundation
import Foundation
import VeloDiveShared

public final class KokoroSpeaker: NSObject, ReplySpeaking {
    public static let shared = KokoroSpeaker()

    /// Not 9932: a Caramel-2 server an older VeloDive left behind would answer there.
    static let port: Int = Int(ProcessInfo.processInfo.environment["VELODIVE_VOICE_PORT"] ?? "") ?? 9934
    static var base: URL { URL(string: "http://127.0.0.1:\(port)")! }
    static let rate: Double = 24_000

    public var available: Bool { LocalModel.lacking == nil && LocalModel.kokoro.isInstalled }
    public private(set) var isSpeaking = false
    public private(set) var outputLevel: Float = 0
    public var onSpeakingChanged: ((Bool) -> Void)?

    private let audio = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: KokoroSpeaker.rate, channels: 1, interleaved: false)!
    private var wired = false

    /// What is left to say of a line: its pieces not made yet.
    struct Line {
        var pieces: [SpokenText.Piece]
        let voice: String
        let askedAt = nowMillis()
    }

    /// Bumped by every speak() and stop(): late sound and callbacks of an older line are dropped.
    var generation = 0
    /// The line being said, and the request making its next piece.
    var line: Line?
    var task: URLSessionDataTask?
    var queuedBuffers = 0
    /// Every piece of the line is made; it ends when the last one has played.
    var allMade = false
    /// A line that waits for the server to finish loading (only the latest one; dropped when old).
    var waiting: Line?
    var serverReady = false
    /// Since when the line being said waits for the server to come back (0: it doesn't).
    private var stalledAt: Double = 0
    private var checking = false
    private var server: Process?
    private var launchedAt: Double = 0
    private var restartedAt: Double = 0
    /// When the audio queued so far ends (main-queue clock, ms): the "still speaking" safety net.
    var audioEndsAt: Double = 0
    /// Stops the output a few seconds after the last line (a running output keeps the Mac awake
    /// and Bluetooth headphones busy).
    var idleTimer: Timer?

    /// When the output was last started: until it has run for leadInSeconds, a line gets silence
    /// first, because an output waking up swallows its first fraction of a second (22 Dec 2026, the
    /// user: "half a word is cut off at the beginning of every sentence"; several ready-made lines
    /// start with the voice right at their first sample). The time a piece takes to make counts.
    var outputOnAt: Double = 0
    /// The line being started hasn't had its first sound yet.
    var leadInPending = false
    /// A request is running: the output stays on (holdOutput), so its replies start warm.
    var outputHeld = false
    static let leadInSeconds: Double = 0.3
    /// The output stops this long after the last line (a running output keeps the Mac awake and
    /// Bluetooth headphones busy); 4 s made nearly every reply start on a sleeping output.
    static let idleStopSeconds: Double = 20

    /// Lines made ahead of time: "voice␟text" -> samples (prepare).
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

    /// velodive-cli speak: nothing is heard, and every piece's sound goes here instead.
    public var onSound: (([Float]) -> Void)? { didSet { audio.mainMixerNode.outputVolume = onSound == nil ? 1 : 0 } }

    // MARK: ReplySpeaking

    public func warmUp() {
        guard available else { return }
        checkServer()
    }

    public func speak(_ text: String, voice: String) {
        let said = KokoroSpeaker.speakable(text)
        guard !said.isEmpty else { return }
        guard available else {
            Log.info("speak: VeloDive's voice isn't installed (\(LocalModel.kokoro.folder)); nothing said", "speech")
            return
        }
        stop()
        if let clip = clips[KokoroSpeaker.clipKey(said, voice)], play(clip, line: said) { return }
        let pieces = SpokenText.pieces(said)
        guard !pieces.isEmpty else { return }
        Log.info("voice: saying \(said.split(separator: " ").count) words", "speech")
        let l = Line(pieces: pieces, voice: voice)
        if serverReady {
            say(l)
        } else {
            waiting = l
            checkServer()
        }
    }

    public func stop() {
        generation += 1
        task?.cancel()
        task = nil
        waiting = nil
        line = nil
        stalledAt = 0
        leadInPending = false
        queuedBuffers = 0
        allMade = false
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

    /// What is worth saying out loud: no markup, no quotes around everything. All of it, however long.
    static func speakable(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "#", with: "").replacingOccurrences(of: "\n", with: " ")
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s
    }

    // MARK: Server

    /// Asks the server for its voices; starts it when nothing answers; keeps asking until it is ready
    /// (loading takes a second or two), then says the waiting line.
    func checkServer() {
        guard !checking else { return }
        checking = true
        var req = URLRequest(url: KokoroSpeaker.base.appendingPathComponent("props"))
        req.timeoutInterval = 1.5
        URLSession.shared.dataTask(with: req) { [weak self] data, _, error in
            let answer = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ready = (answer?["voices"] as? [String])?.contains(ReplyVoice.female) == true
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.checking = false
                if ready {
                    self.becameReady()
                    return
                }
                self.serverReady = false
                if error != nil { self.launchServerIfNeeded() }
                // Still loading (or just launched): ask again shortly while something waits, or
                // while it was started a moment ago (warm-up).
                if self.waiting != nil || self.stalledAt > 0 || nowMillis() - self.launchedAt < 60_000 {
                    if let w = self.waiting, nowMillis() - w.askedAt > 45_000 {
                        Log.info("voice: the voice wasn't ready in 45 s; that line was dropped", "speech")
                        self.waiting = nil
                        self.onSpeakingChanged?(false)      // nothing will be said: whoever waits for it goes on
                    }
                    if self.stalledAt > 0, nowMillis() - self.stalledAt > 45_000 {
                        Log.info("voice: the voice didn't come back in 45 s; the rest of that line was dropped", "speech")
                        self.stalledAt = 0
                        self.line = nil
                        self.finishLine()
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.checkServer() }
                }
            }
        }.resume()
    }

    private func becameReady() {
        let first = !serverReady
        serverReady = true
        launchedAt = 0      // it started well: if it ever dies, it is started again at once
        if first { Log.info("voice: ready on 127.0.0.1:\(KokoroSpeaker.port)", "speech") }
        if stalledAt > 0 {
            stalledAt = 0
            makePiece()
        } else if let w = waiting {
            waiting = nil
            say(w)
        } else if first {
            // Its very first words take longer than later ones: said to nobody now, not in a reply.
            _ = make("Ready.", voice: ReplyVoice.female) { _ in }
        }
        makeNext()
    }

    private func launchServerIfNeeded() {
        if let p = server, p.isRunning { return }
        guard nowMillis() - launchedAt > 60_000 else { return }     // one that never got ready isn't tried again at once
        launchedAt = nowMillis()
        let files = LocalModel.voiceFiles.map { LocalModel.kokoro.folder + "/" + $0 }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: LocalModel.kokoro.script)
        p.arguments = ["-m", files[0], "--mmproj", files[1], "--host", "127.0.0.1", "--port", String(KokoroSpeaker.port),
                       "-np", "1", "-ngl", "999", "--cache-ram", "0", "--no-ui", "--no-slots", "--offline", "-lv", "2"]
        // Warnings only, from this start on: what is said never goes into it.
        let logURL = Paths.logs.appendingPathComponent("voice-server.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        if let h = try? FileHandle(forWritingTo: logURL) {
            p.standardOutput = h
            p.standardError = h
        }
        do {
            try p.run()
            server = p
            Log.info("voice: started its server (pid \(p.processIdentifier))", "speech")
        } catch {
            Log.error("voice: couldn't start its server: \(error.localizedDescription)", "speech")
        }
    }

    /// The server answers but makes no sound any more (out of graphics memory, it refuses everything until
    /// it is started again; or it hangs): a new one. false: that was just done, and isn't what helps.
    private func restartServer(_ why: String) -> Bool {
        guard nowMillis() - restartedAt > 60_000 else { return false }
        restartedAt = nowMillis()
        Log.error("voice: its server makes no sound (\(why)); starting it again", "speech")
        serverReady = false
        launchedAt = 0
        let p = Process()       // by its port: it may be one an earlier VeloDive started
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-9", "-f", "llama-server .*--port \(KokoroSpeaker.port) "]
        if (try? p.run()) != nil { p.waitUntilExit() }
        server?.waitUntilExit()
        server = nil
        return true
    }

    // MARK: Making sound

    enum Made { case sound([Float]), notReady, failed(String) }

    /// Makes one piece of text. `done` comes on the main queue, not at all when the task is cancelled.
    func make(_ text: String, voice: String, speed: Double = 1, done: @escaping (Made) -> Void) -> URLSessionDataTask {
        var req = URLRequest(url: KokoroSpeaker.base.appendingPathComponent("tts"))
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["input": text, "voice": voice, "response_format": "pcm",
                                                                    "speed": speed, "seed": 1])
        let t = URLSession.shared.dataTask(with: req) { data, response, error in
            if (error as NSError?)?.code == NSURLErrorCancelled { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let made: Made
            if (error as NSError?)?.code == NSURLErrorTimedOut { made = .failed("no answer in 30 s") }
            else if error != nil || status == 503 { made = .notReady }
            else if status != 200 { made = .failed("HTTP \(status)") }
            else if let s = KokoroSpeaker.finished(data ?? Data()) { made = .sound(s) }
            else { made = .failed("silent") }
            DispatchQueue.main.async { done(made) }
        }
        t.resume()
        return t
    }

    /// The samples ready to play: the quiet at both ends cut (0.3-0.7 s of it), and as loud as other
    /// apps' voices (Kokoro speaks about 8 dB below them). nil when there is no voice in it: some builds
    /// of the model give nothing but broken numbers for some sentences, so every piece is checked.
    static func finished(_ d: Data) -> [Float]? {
        let n = d.count / 4
        guard n > 2_400 else { return nil }
        var s = [Float](repeating: 0, count: n)
        _ = s.withUnsafeMutableBytes { d.copyBytes(to: $0, count: n * 4) }
        var peak: Float = 0
        for x in s {
            guard x.isFinite else { return nil }
            peak = max(peak, abs(x))
        }
        guard peak > 0.02, let first = s.firstIndex(where: { abs($0) > 0.004 }),
              let last = s.lastIndex(where: { abs($0) > 0.004 }) else { return nil }
        let from = max(0, first - Int(rate * 0.05)), to = min(n, last + Int(rate * 0.05))
        guard to - from > 2_400 else { return nil }
        let gain = min(2.5, 0.89 / peak)
        var out = s[from..<to].map { $0 * gain }
        let fade = 240      // 10 ms at each end: no click
        for i in 0..<fade {
            let g = Float(i) / Float(fade)
            out[i] *= g
            out[out.count - 1 - i] *= g
        }
        return out
    }

    // MARK: Playing

    private func say(_ l: Line) {
        idleTimer?.invalidate(); idleTimer = nil
        cancelMaking()      // a real line goes first; the ready-made one is made again later
        guard startAudio() else { onSpeakingChanged?(false); return }
        leadInPending = true
        line = l
        audioEndsAt = nowMillis()
        queuedBuffers = 0
        allMade = false
        makePiece()
    }

    /// Makes the line's next piece and plays it after the ones before it.
    private func makePiece(again: Bool = false) {
        guard let l = line else { return }
        guard let piece = l.pieces.first else {
            line = nil
            finishLine()
            return
        }
        let gen = generation
        // A piece without sound: once more, a little slower, which gives the model other numbers to work with.
        task = make(piece.text, voice: l.voice, speed: again ? 0.95 : 1) { [weak self] made in
            guard let self = self, gen == self.generation else { return }
            self.task = nil
            switch made {
            case .sound(let samples):
                if self.queuedBuffers == 0, !self.isSpeaking {
                    Log.info("voice: first sound after \(Int(nowMillis() - l.askedAt)) ms", "speech")
                }
                self.line?.pieces.removeFirst()
                guard self.play(samples, pause: piece.pause) else { return }
                self.makePiece()
            case .failed(let why):
                if again, self.restartServer(why) {
                    self.stalledAt = nowMillis()
                    self.checkServer()
                    return
                }
                Log.error("voice: a piece of \(piece.text.count) characters didn't come out (\(why))\(again ? "; left out" : "; once more")", "speech")
                if again { self.line?.pieces.removeFirst() }
                self.makePiece(again: !again)
            case .notReady:
                // What is made already goes on playing; the rest follows when the server is back.
                Log.info("voice: its server doesn't answer; waiting for it", "speech")
                self.serverReady = false
                self.stalledAt = nowMillis()
                self.checkServer()
            }
        }
    }

    /// Queues a piece's sound, and the quiet after it. false: the output is gone, and the line with it.
    private func play(_ samples: [Float], pause: Double) -> Bool {
        let quiet = Int(KokoroSpeaker.rate * pause)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count + quiet)),
              let dst = buf.floatChannelData?[0] else { return true }
        buf.frameLength = buf.frameCapacity
        samples.withUnsafeBufferPointer { if let s = $0.baseAddress { memcpy(dst, s, samples.count * 4) } }
        memset(dst + samples.count, 0, quiet * 4)
        onSound?(samples + [Float](repeating: 0, count: quiet))
        // The engine stopped under it (a device change the notice hasn't reached yet): never call
        // play() on a stopped engine (it raises); end the line.
        guard audio.isRunning else { stop(); return false }
        if !player.isPlaying { player.play() }
        let gen = generation
        queuedBuffers += 1
        audioEndsAt = max(audioEndsAt, nowMillis()) + Double(buf.frameLength) / KokoroSpeaker.rate * 1000
        if leadInPending {
            leadInPending = false
            scheduleLeadIn()
        }
        player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async { self?.bufferPlayed(gen) }
        }
        setSpeaking(true)
        return true
    }

    /// Every piece is made: the line ends with the last one's sound.
    private func finishLine() {
        allMade = true
        if queuedBuffers == 0 {
            // Not one sound came: whoever waits for the line is told all the same.
            if isSpeaking { setSpeaking(false) } else { onSpeakingChanged?(false) }
        } else {
            endAnyway(after: max(0, audioEndsAt - nowMillis()) / 1000 + 2)
        }
    }

    /// Safety net: "played" callbacks that never come (a stalled output) can't leave VeloDive
    /// "speaking" (and hands-free paused) for good.
    private func endAnyway(after seconds: Double) {
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self = self, self.generation == gen, self.isSpeaking else { return }
            Log.info("voice: the line didn't report its end; done anyway", "speech")
            self.stop()
        }
    }

    func startAudio() -> Bool {
        if !wired {
            audio.attach(player)
            audio.connect(player, to: audio.mainMixerNode, format: format)
            // How loud it is (the setup window's waveform): RMS of each block, as 0...1 over -50...-10 dB.
            // And what it is, by the clock: hands-free takes it out of what the microphone hears (OwnVoice.swift).
            player.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, time in
                OwnVoice.shared.played(buf, at: time, delay: self?.audio.outputNode.presentationLatency ?? 0)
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
            outputOnAt = nowMillis()
            do { try audio.start() } catch {
                Log.error("voice: the speaker output couldn't start: \(error.localizedDescription)", "speech")
                return false
            }
        }
        if !player.isPlaying { player.play() }
        return true
    }

    /// Silence ahead of a line when the output was only just started, so it is awake when the first word comes.
    func scheduleLeadIn() {
        let seconds = KokoroSpeaker.leadInSeconds - (nowMillis() - outputOnAt) / 1000
        guard seconds > 0.01 else { return }
        let frames = AVAudioFrameCount(KokoroSpeaker.rate * min(seconds, KokoroSpeaker.leadInSeconds))
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        silence.frameLength = frames
        if let d = silence.floatChannelData?[0] { memset(d, 0, Int(frames) * 4) }
        player.scheduleBuffer(silence, completionHandler: nil)
        audioEndsAt = max(audioEndsAt, nowMillis()) + seconds * 1000
    }

    /// While a request runs, keep the output on so its replies don't start on a sleeping output;
    /// let go, and it stops idleStopSeconds after the last line.
    public func holdOutput(_ hold: Bool) {
        guard hold != outputHeld else { return }
        outputHeld = hold
        if hold {
            idleTimer?.invalidate(); idleTimer = nil
            _ = startAudio()
        } else if !isSpeaking {
            scheduleIdleStop()
        }
    }

    func scheduleIdleStop() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: KokoroSpeaker.idleStopSeconds, repeats: false) { [weak self] _ in
            guard let self = self, !self.isSpeaking, !self.outputHeld, self.task == nil, self.audio.isRunning else { return }
            self.player.stop()
            self.audio.stop()
        }
    }

    func bufferPlayed(_ gen: Int) {
        guard gen == generation else { return }
        queuedBuffers = max(0, queuedBuffers - 1)
        if allMade && queuedBuffers == 0 { setSpeaking(false) }
    }

    func setSpeaking(_ on: Bool) {
        if !on, !toMake.isEmpty, !preparingHeld { scheduleMake(after: 2) }
        if !on {
            if !outputHeld { scheduleIdleStop() } else { idleTimer?.invalidate(); idleTimer = nil }
        }
        if !on { outputLevel = 0 }
        guard on != isSpeaking else { return }
        isSpeaking = on
        onSpeakingChanged?(on)
    }
}

// MARK: - Lines made ahead of time

extension KokoroSpeaker {
    static func clipKey(_ text: String, _ voice: String) -> String { voice + "\u{1F}" + text }

    public func prepare(_ lines: [String], voice: String) {
        guard available else { return }
        // Only the voice in use: another voice's lines (a switch) go, and the one being made stops.
        toMake.removeAll { $0.voice != voice }
        if let v = makingVoice, v != voice { cancelMaking() }
        for raw in lines {
            let text = KokoroSpeaker.speakable(raw)
            guard !text.isEmpty else { continue }
            let key = KokoroSpeaker.clipKey(text, voice)
            if clips[key] != nil || toMake.contains(where: { $0.text == text && $0.voice == voice }) { continue }
            if let saved = KokoroSpeaker.loadClip(text, voice) { clips[key] = saved; continue }
            makeFailures[key] = nil
            toMake.append((text, voice))
        }
        guard !toMake.isEmpty else { return }
        Log.info("voice: making \(toMake.count) short lines ahead of time", "speech")
        // A moment first: a voice sample asked for right after choosing the voice goes first.
        if making == nil { scheduleMake(after: 3) }
    }

    public func isPrepared(_ text: String, voice: String) -> Bool {
        return clips[KokoroSpeaker.clipKey(KokoroSpeaker.speakable(text), voice)] != nil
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
        let said = KokoroSpeaker.speakable(text)
        guard !said.isEmpty, available else { return false }
        // Not made yet: nothing. Said live it would come late and hold up the request's own reply.
        guard let clip = clips[KokoroSpeaker.clipKey(said, voice)] else { return false }
        stop()
        return play(clip, line: said)
    }

    /// Plays a ready-made line at once (after stop()).
    func play(_ samples: [Float], line said: String) -> Bool {
        idleTimer?.invalidate(); idleTimer = nil
        guard !samples.isEmpty, startAudio(),
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return false }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let s = src.baseAddress, let d = buf.floatChannelData?[0] { memcpy(d, s, samples.count * 4) }
        }
        let gen = generation
        queuedBuffers = 1
        allMade = true
        audioEndsAt = nowMillis()
        scheduleLeadIn()
        audioEndsAt += Double(samples.count) / KokoroSpeaker.rate * 1000
        player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async { self?.bufferPlayed(gen) }
        }
        if !player.isPlaying { player.play() }
        setSpeaking(true)
        Log.info("voice: saying \(said.split(separator: " ").count) words (made ahead)", "speech")
        endAnyway(after: max(0, audioEndsAt - nowMillis()) / 1000 + 2)
        return true
    }

    /// Makes the next waiting line: one request at a time, only while the voice is loaded and
    /// nothing is being said (it never holds up a real reply).
    func makeNext() {
        makeLater?.cancel(); makeLater = nil
        guard making == nil, !preparingHeld, let next = toMake.first else { return }
        guard serverReady, line == nil, waiting == nil, !isSpeaking else {
            if !serverReady { checkServer() }
            scheduleMake(after: 1.5)
            return
        }
        makeID += 1
        let id = makeID
        let t0 = nowMillis()
        let key = KokoroSpeaker.clipKey(next.text, next.voice)
        let text = SpokenText.pieces(next.text).map { $0.text }.joined(separator: " ")
        makingVoice = next.voice
        making = make(text, voice: next.voice) { [weak self] made in
            guard let self = self, id == self.makeID else { return }    // cancelled or replaced
            self.making = nil
            self.makingVoice = nil
            let i = self.toMake.firstIndex { $0.text == next.text && $0.voice == next.voice }
            switch made {
            case .sound(let samples):
                self.clips[key] = samples
                KokoroSpeaker.saveClip(samples, next.text, next.voice)
                if let i = i { self.toMake.remove(at: i) }
                Log.debug("voice: made “\(next.text)” ahead (\(String(format: "%.1f", Double(samples.count) / KokoroSpeaker.rate)) s) in \(Int(nowMillis() - t0)) ms", "speech")
                self.makeNext()
            case .notReady:
                // No server (crashed, killed): find it or start it again; that isn't the line's fault.
                self.serverReady = false
                self.checkServer()
                self.scheduleMake(after: 2)
            case .failed(let why):
                let fails = (self.makeFailures[key] ?? 0) + 1
                self.makeFailures[key] = fails
                if fails == 2, self.restartServer(why) { self.checkServer() }
                if fails >= 3, let i = i {
                    self.toMake.remove(at: i)
                    Log.info("voice: couldn't make “\(next.text)” ahead (\(why)); it is said live instead", "speech")
                }
                self.scheduleMake(after: 5)
            }
        }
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

    /// Changes when the voice's files change (or how lines are finished: the "1"), so old lines are made again.
    static let clipVersion: String = "1-" + LocalModel.voiceFiles.map { name in
        let a = try? FileManager.default.attributesOfItem(atPath: LocalModel.kokoro.folder + "/" + name)
        let date = Int((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        return "\((a?[.size] as? NSNumber)?.intValue ?? 0)-\(date)"
    }.joined(separator: "-")

    static func clipURL(_ text: String, _ voice: String) -> URL {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325       // FNV-1a: the same name in every run
        for b in (clipVersion + "\u{1F}" + voice + "\u{1F}" + text).utf8 { h ^= UInt64(b); h = h &* 0x0000_0100_0000_01b3 }
        let v = voice.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return clipDir.appendingPathComponent("\(v)-\(String(h, radix: 16)).f32")
    }

    static func loadClip(_ text: String, _ voice: String) -> [Float]? {
        guard let d = try? Data(contentsOf: clipURL(text, voice)), d.count >= 2_400 * 4, d.count % 4 == 0 else { return nil }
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
    /// VeloDive's spoken replies (Kokoro).
    public static var replySpeaker: ReplySpeaking { return KokoroSpeaker.shared }
}
