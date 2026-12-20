// velodive-cli voice --enroll <audio>... [--check <audio>...] [--saved]
// The voiceprint check of "Only listen to my voice", on recordings: makes a voiceprint from the
// --enroll files (as Teach VeloDive My Voice does), then prints how close each --check file is and
// whether Normal / Loose / Strict would let it through. --saved checks against the voiceprint the
// app saved instead of --enroll files. Prints the time each voiceprint takes.

import Foundation
import VeloDiveShared
import VeloDiveSpeech

enum VoiceCommand {
    static func run(_ raw: [String]) {
        var enroll: [String] = []
        var check: [String] = []
        var useSaved = false
        var list: Int = 0   // 1 enroll, 2 check
        for a in raw {
            switch a {
            case "--enroll": list = 1
            case "--check": list = 2
            case "--saved": useSaved = true
            default:
                if list == 1 { enroll.append(a) } else if list == 2 { check.append(a) }
                else { CLI.usageError("voice needs --enroll <audio>... and/or --check <audio>...") }
            }
        }
        guard (!enroll.isEmpty || useSaved), !check.isEmpty || !enroll.isEmpty else {
            CLI.usageError("voice needs --enroll <audio>... (or --saved) and --check <audio>...")
        }
        let matcher = SpeechModule.voiceMatcher
        let t0 = nowMillis()
        guard matcher.available else {
            CLI.out("Voice check unavailable: \(matcher.problem ?? "unknown reason")")
            CLI.finish(1)
        }
        CLI.out("Voice model loaded in \(Fmt.msText(nowMillis() - t0)).")

        var print: [Float]? = nil
        var count = 0
        if useSaved {
            let s = Settings(defaults: Paths.sharedDefaults)
            print = s.voicePrint
            count = s.voicePrintCount
            CLI.out(print == nil ? "No saved voiceprint." : "Saved voiceprint: \(count) phrase(s).")
        }
        for f in enroll {
            guard let samples = load(f) else { continue }
            let t = nowMillis()
            guard let v = matcher.voiceprint(samples) else { CLI.out("  enroll \(name(f)): too short"); continue }
            print = VoicePrintMath.adding(v, to: print, count: count)
            count += 1
            CLI.out("  enroll \(name(f)): \(seconds(samples)) s, voiceprint in \(Fmt.msText(nowMillis() - t))")
        }
        guard let p = print else { CLI.out("No voiceprint to check against."); CLI.finish(1) }
        if check.isEmpty { CLI.finish(0) }
        CLI.out("Match (cosine) and what each strictness does:")
        for f in check {
            guard let samples = load(f) else { continue }
            let t = nowMillis()
            guard let v = matcher.voiceprint(samples) else { CLI.out("  \(name(f)): too short to tell"); continue }
            let m = VoicePrintMath.similarity(v, p)
            let secs = Double(samples.count) / 16_000
            let verdicts = Settings.VoiceStrictness.allCases.map { st -> String in
                let need = VoiceGateRule.threshold(st, seconds: secs)
                return "\(st.title) \(m >= need ? "✓" : "✗")"
            }.joined(separator: "  ")
            CLI.out(String(format: "  %@: %.3f  (%@ s, %@)  %@", name(f), m, seconds(samples), Fmt.msText(nowMillis() - t), verdicts))
        }
        CLI.finish(0)
    }

    private static func load(_ path: String) -> [Float]? {
        do {
            return try SpeechModule.loadAudio(contentsOf: URL(fileURLWithPath: path))
        } catch {
            CLI.out("  \(name(path)): couldn't read (\(error.localizedDescription))")
            return nil
        }
    }

    private static func name(_ p: String) -> String { (p as NSString).lastPathComponent }
    private static func seconds(_ s: [Float]) -> String { String(format: "%.1f", Double(s.count) / 16_000) }
}
