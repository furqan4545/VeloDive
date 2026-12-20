// velodive-cli transcribe <audio> [--model <path>|apple] [--runs N]
// Loads a speech model with SpeechModule (the same engine the app uses), turns the file into
// text, and reports load time (which includes the engine's warm-up) and each run's time.
// --runs N repeats the transcription to show warm speed (the brief's budget: < 150 ms for 5 s).

import Foundation
import VeloDiveShared
import VeloDiveSpeech

enum TranscribeCommand {
    static func run(_ raw: [String]) {
        let args = Args(raw, values: ["--model", "--runs"])
        guard args.positional.count == 1 else {
            CLI.usageError("transcribe needs one audio file, e.g. velodive-cli transcribe hello.wav")
        }
        let path = absolute(args.positional[0])
        let runs = args.int("--runs", in: 1...50) ?? 1
        let libDir = Env.prepareTranscribeDir()

        // Decoding and model scanning are file work: keep them off the main queue.
        DispatchQueue.global(qos: .userInitiated).async {
            let audio: LoadedAudio
            do { audio = try AudioIO.load16kMono(path: path) } catch { CLI.fail("\(error)", code: 2) }
            let model = pickModel(args.value("--model"))
            DispatchQueue.main.async { transcribe(audio, model: model, runs: runs, libDir: libDir) }
        }
    }

    private static func transcribe(_ audio: LoadedAudio, model: SpeechModelInfo, runs: Int, libDir: String?) {
        if model.format == .appleBuiltIn {
            CLI.note("Note: Apple's speech needs Speech Recognition permission; macOS may refuse it for a bare command-line tool. The app's say-file path always works.")
        }
        let engine = SpeechModule.makeEngine(for: model)
        CLI.keep.append(engine)
        CLI.note("Loading \(model.name) with \(engine.displayName)…")
        let loadStart = nowMillis()
        engine.load(model: model) { result in
            let loadMillis = nowMillis() - loadStart
            if case .failure(let error) = result {
                CLI.fail("Couldn't load \(model.name): \(error.localizedDescription)")
            }
            var times: [Double] = []
            var lastText = ""
            func next() {
                let t0 = nowMillis()
                engine.transcribe(samples: audio.samples) { r in
                    let millis = nowMillis() - t0
                    switch r {
                    case .failure(let error):
                        CLI.fail("Transcription failed: \(error.localizedDescription)")
                    case .success(let text):
                        times.append(millis)
                        lastText = text
                        if !CLI.json {
                            CLI.note("  run \(times.count): \(Fmt.msText(millis))")
                        }
                        if times.count < runs { next() } else {
                            report(audio: audio, model: model, engine: engine.displayName, libDir: libDir,
                                   loadMillis: loadMillis, runs: times, text: lastText)
                        }
                    }
                }
            }
            next()
        }
    }

    private static func report(audio: LoadedAudio, model: SpeechModelInfo, engine: String, libDir: String?,
                               loadMillis: Double, runs: [Double], text: String) {
        let warm = runs.count > 1 ? runs.dropFirst().min() : nil
        if CLI.json {
            CLI.emit(dict([
                ("ok", true), ("text", text), ("model", Fmt.speechModel(model)), ("engine", engine),
                ("libDir", libDir), ("audioSeconds", (audio.seconds * 100).rounded() / 100),
                ("sourceSampleRate", audio.sourceRate), ("sourceChannels", audio.sourceChannels),
                ("loadMillis", Fmt.ms(loadMillis)), ("runMillis", runs.map(Fmt.ms)),
                ("bestWarmMillis", warm.map(Fmt.ms)),
            ]))
            CLI.finish(0)
        }
        let source = audio.sourceRate == AudioIO.rate && audio.sourceChannels == 1
            ? "16 kHz mono"
            : "converted from \(Fmt.num(audio.sourceRate / 1000)) kHz, \(audio.sourceChannels) channel(s)"
        CLI.out("Model:  \(model.name)" + (model.path.isEmpty ? "" : "  \(model.path)"))
        CLI.out("Engine: \(engine)")
        CLI.out("Audio:  \(String(format: "%.2f", audio.seconds)) s (\(source))")
        CLI.out("Load:   \(Fmt.msText(loadMillis)) (includes the engine's warm-up)")
        for (i, t) in runs.enumerated() {
            let speed = audio.seconds > 0 ? String(format: "%.3f× real time", t / 1000 / audio.seconds) : ""
            CLI.out("Run \(i + 1):  \(Fmt.msText(t))  \(speed)")
        }
        CLI.out("Text:   \(text.isEmpty ? "(nothing heard)" : Fmt.quote(text, max: 2000))")
        CLI.finish(0)
    }

    /// --model <file> (GGUF or whisper.cpp ggml .bin), --model apple, or the scanner's best pick
    /// (falling back to Apple's on-device speech). Runs on a background queue.
    private static func pickModel(_ choice: String?) -> SpeechModelInfo {
        if let choice = choice {
            if choice.lowercased() == "apple" {
                guard let apple = SpeechModule.appleBuiltInModel() else {
                    CLI.fail("Apple's on-device speech isn't available on this Mac.", code: 2)
                }
                return apple
            }
            return modelFromFile(absolute(choice))
        }
        let scanner = SpeechModule.makeScanner()
        if let best = scanner.best(from: scanner.scan()) { return best }
        if let apple = SpeechModule.appleBuiltInModel() { return apple }
        CLI.fail("No speech model found on this Mac. Pass one with --model <file.gguf>, or download one in VeloDive's setup.", code: 2)
    }

    /// Describes a model file given on the command line. Checks the header so a wrong file
    /// fails here with a clear message instead of deep inside the engine.
    private static func modelFromFile(_ path: String) -> SpeechModelInfo {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { CLI.fail("No model file at \(path).", code: 2) }
        var magic = [UInt8](repeating: 0, count: 4)
        if let h = FileHandle(forReadingAtPath: path) {
            let d = h.readData(ofLength: 4)
            h.closeFile()
            magic = Array(d) + [UInt8](repeating: 0, count: max(0, 4 - d.count))
        }
        let format: SpeechModelFormat
        if magic == Array("GGUF".utf8) {
            format = .gguf
        } else if magic == [0x6C, 0x6D, 0x67, 0x67] {   // 0x67676d6c little-endian: legacy whisper.cpp
            format = .ggmlBin
        } else {
            CLI.fail("\(path) isn't a GGUF or whisper.cpp ggml model.", code: 2)
        }
        let name = URL(fileURLWithPath: path).lastPathComponent
        let lower = name.lowercased()
        let family = ["parakeet", "whisper", "moonshine", "canary"].first { lower.contains($0) } ?? "unknown"
        let attributes = try? fm.attributesOfItem(atPath: path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        return SpeechModelInfo(id: path, name: name, family: family, path: path, sizeBytes: size,
                               format: format, source: "command line", runnable: true)
    }

    static func absolute(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return expanded }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(expanded).standardizedFileURL.path
    }
}
