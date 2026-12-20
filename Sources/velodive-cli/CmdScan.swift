// velodive-cli scan: what VeloDive finds on this Mac, before it ever offers a download.
// Speech models (SpeechModule scanner) and local AI servers/models (BrainModule scanner)
// are scanned at the same time; each part reports its own time.

import Foundation
import VeloDiveShared
import VeloDiveSpeech
import VeloDiveBrain

enum ScanCommand {
    private struct SpeechPart {
        var engineAvailable: Bool
        var libDir: String?
        var models: [SpeechModelInfo]
        var best: SpeechModelInfo?
        var apple: SpeechModelInfo?
        var catalog: [SpeechDownloadOption]
        var millis: Double
    }

    static func run(_ raw: [String]) {
        let args = Args(raw, flags: ["--speech", "--llm"])
        let wantSpeech = args.has("--speech") || !args.has("--llm")
        let wantLLM = args.has("--llm") || !args.has("--speech")
        if !args.positional.isEmpty { CLI.usageError("scan takes no words, only --speech or --llm") }

        var speech: SpeechPart?
        var llm: (report: LLMScanReport, millis: Double)?
        var pending = (wantSpeech ? 1 : 0) + (wantLLM ? 1 : 0)
        let libDir = Env.prepareTranscribeDir()

        func partDone() {
            pending -= 1
            if pending == 0 { report(speech: speech, llm: llm) }
        }

        if wantSpeech {
            DispatchQueue.global(qos: .userInitiated).async {
                let t0 = nowMillis()
                let scanner = SpeechModule.makeScanner()
                let models = scanner.scan()
                let part = SpeechPart(engineAvailable: SpeechModule.engineAvailable, libDir: libDir,
                                      models: models, best: scanner.best(from: models),
                                      apple: SpeechModule.appleBuiltInModel(),
                                      catalog: SpeechModule.catalog, millis: nowMillis() - t0)
                DispatchQueue.main.async {
                    speech = part
                    partDone()
                }
            }
        }
        if wantLLM {
            let t0 = nowMillis()
            let scanner = BrainModule.makeLLMScanner()
            CLI.keep.append(scanner)
            scanner.scan { r in
                llm = (r, nowMillis() - t0)
                partDone()
            }
            CLI.after(10) { CLI.fail("The local model scan didn't finish within 10 s.", code: 1) }
        }
    }

    private static func report(speech: SpeechPart?, llm: (report: LLMScanReport, millis: Double)?) {
        if CLI.json {
            var out: [String: Any] = ["ok": true]
            if let s = speech {
                out["speech"] = dict([
                    ("engineAvailable", s.engineAvailable), ("libDir", s.libDir),
                    ("scanMillis", Fmt.ms(s.millis)), ("models", s.models.map(Fmt.speechModel)),
                    ("best", s.best.map(Fmt.speechModel)), ("appleBuiltIn", s.apple.map(Fmt.speechModel)),
                    ("catalog", s.catalog.map(Fmt.download)),
                ])
            }
            if let l = llm {
                let r = l.report
                out["llm"] = dict([
                    ("scanMillis", Fmt.ms(l.millis)), ("servers", r.servers.map(Fmt.server)),
                    ("models", r.models.map(Fmt.llmModel)), ("bestPlanner", r.bestPlanner.map(Fmt.llmModel)),
                    ("bestVision", r.bestVision.map(Fmt.llmModel)), ("suggestions", r.suggestions.map(Fmt.suggestion)),
                ])
            }
            CLI.emit(out)
            CLI.finish(0)
        }

        if let s = speech {
            CLI.out("Speech engine: " + (s.engineAvailable
                ? "transcribe.cpp loads (\(s.libDir ?? "found by SpeechModule"))"
                : "transcribe.cpp can't load here, so VeloDive uses Apple's on-device speech"))
            let runnable = s.models.filter { $0.runnable }
            let other = s.models.filter { !$0.runnable }
            CLI.out("Speech models on this Mac (scan took \(Fmt.msText(s.millis))):")
            if runnable.isEmpty { CLI.out("  none VeloDive can run") }
            for m in runnable {
                CLI.out((m.id == s.best?.id ? "  * " : "    ") + Fmt.speechModelLine(m))
            }
            if !other.isEmpty {
                CLI.out("  Found but not runnable by VeloDive:")
                for m in other { CLI.out("    " + Fmt.speechModelLine(m)) }
            }
            if let best = s.best { CLI.out("  Best: \(best.name)") }
            CLI.out("  Apple on-device speech: " + (s.apple.map { "\($0.name) (fallback)" } ?? "not available on this Mac"))
            if !s.catalog.isEmpty {
                CLI.out("Download options (offered only when nothing runnable is found):")
                for o in s.catalog {
                    CLI.out("  \(o.recommended ? "*" : "-") \(o.name)  \(Fmt.bytes(o.sizeBytes))  \(o.blurb)")
                }
            }
        }
        if let l = llm {
            let r = l.report
            if speech != nil { CLI.out() }
            CLI.out("Local AI servers (scan took \(Fmt.msText(l.millis))):")
            for s in r.servers {
                var line = "  \(s.kind.rawValue)  \(s.baseURL)  " + (s.running ? "running" : "not running")
                if !s.running, let app = s.installedAppPath { line += " (installed: \(app))" }
                CLI.out(line)
            }
            if r.servers.isEmpty { CLI.out("  none found") }
            CLI.out("Local models:")
            if r.models.isEmpty { CLI.out("  none") }
            for m in r.models { CLI.out("  " + Fmt.llmModelLine(m)) }
            CLI.out("  Planner: " + (r.bestPlanner?.id ?? "none (instant commands still work)"))
            CLI.out("  Vision:  " + (r.bestVision?.id ?? "none"))
            for s in r.suggestions {
                CLI.out("  Suggestion: \(s.name) (ollama pull \(s.ollamaTag), \(Fmt.bytes(s.sizeBytes))): \(s.why)")
            }
        }
        CLI.finish(0)
    }
}
