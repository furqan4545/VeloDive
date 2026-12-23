// VeloDive --check-hands-free <sound> (debug builds; scripts/check-hands-free.py runs it on every case): the app's
// own hands-free code on a recording, played at real speed in place of the microphone. No window opens, no
// microphone, no AI: it prints when the listening window would show and go, and what would be asked for.
//
//   --mine <sound>    the person's voice, as Teach VeloDive My Voice learns it ("Only Listen to My Voice" on)
//   --model <file>    the speech model
//   --wake <word>     the wake word
//   --speaking <text> VeloDive is reading this out when the recording begins (nothing is heard)

#if DEBUG
import AppKit
import VeloDiveShared

public enum HandsFreeCheck {
    private final class Agent: AgentRunning {
        var isRunning: Bool { return false }
        var asked: ((String) -> Void)?
        func run(text: String, mode: ActMode, dryRun: Bool, onEvent: @escaping (AgentEvent) -> Void) {
            asked?(text)
            onEvent(.finished(success: true, summary: "Done"))
        }
        func cancel() {}
        func quickPicksChanged() {}
        func setModels(planner: LLMClient?, vision: LLMClient?) {}
    }

    /// A voice that takes its time and makes no sound.
    private final class Speaker: ReplySpeaking {
        var available: Bool { return true }
        private(set) var isSpeaking = false
        var onSpeakingChanged: ((Bool) -> Void)?
        func warmUp() {}
        func speak(_ text: String, voice: String) { stop(); isSpeaking = true; onSpeakingChanged?(true) }
        func speakNow(_ text: String, voice: String) -> Bool { return false }
        func stop() { if isSpeaking { isSpeaking = false; onSpeakingChanged?(false) } }
        func shutdown() { stop() }
    }

    public static func run(deps real: AppDependencies, model: SpeechModelInfo, seconds: Double,
                           mine: [Float]?, wake: String?, speaking: String? = nil) -> [String] {
        var lines: [String] = []
        let suite = "com.velodive.mac.check-hands-free.\(getpid())"
        guard let defaults = UserDefaults(suiteName: suite) else { return ["no settings"] }
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        settings.talkBack = speaking != nil
        settings.talkBackAcknowledge = false
        settings.wakeWord = wake ?? ""
        if let m = mine {
            guard let print = real.voice?.voiceprint(m) else { return ["no voiceprint: \(real.voice?.problem ?? "too short")"] }
            settings.voicePrint = print
            settings.voicePrintCount = 1
            settings.voiceOnlyMine = true
        }
        var deps = real
        let agent = Agent()
        let permissions = FakePermissions()
        permissions.allGranted()
        deps.agent = agent
        deps.permissions = permissions
        let speaker = Speaker()
        deps.speaker = speaking == nil ? nil : speaker
        deps.cloud = nil

        let c = VeloDiveAppController(deps: deps, settings: settings)
        var began = 0.0
        func at() -> String { return String(format: "%.2f", (nowMillis() - began) / 1000) }
        // The window itself: every state that would come up, and when "Listening" goes again.
        var showing = false
        c.hudTrace = { s in
            if case .listening = s {
                if !showing { lines.append("window \(at())") }
                showing = true
            } else if case .problem(let p) = s {
                lines.append("problem \(at()) \(p)")
            }
        }
        agent.asked = { lines.append("asked \(at()) \($0)"); showing = false }

        c.loadEngine(model)
        wait(20) { c.store.engineState != .loading }
        guard c.store.engineState == .ready else { return ["the speech model didn't load"] }
        // The first transcription after loading is slow; the app has done one long before.
        var warm = false
        c.engine?.transcribe(samples: mine ?? [Float](repeating: 0.01, count: 16_000)) { _ in warm = true }
        wait(10) { warm }

        settings.handsFree = true
        began = nowMillis()
        c.applyHandsFree()
        if let s = speaking {
            c.setUpTalkBack()
            wait(2) { c.store.handsFreeListening }
            c.phase = .finished
            c.speakReply(s)
        }
        var reading = speaker.isSpeaking
        let end = began + seconds * 1000
        while nowMillis() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            if reading, !speaker.isSpeaking {
                reading = false
                lines.append("quiet \(at())")
            }
            if showing, !c.handsFreeShowsListening {
                showing = false
                lines.append("gone \(at())")
            }
        }
        c.stopHandsFreeForQuit()
        return lines
    }

    private static func wait(_ most: Double, _ done: () -> Bool) {
        let end = nowMillis() + most * 1000
        while !done(), nowMillis() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }
}
#endif
