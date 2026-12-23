// Test helpers for the drawing commands and the 5-second watch (21 Dec 2026). Neither posts an
// event or moves the pointer.
//   velodive-cli parse "<line>" ["<line>" …]   each planner line as VeloDive reads it (or why not)
//   velodive-cli watch [seconds] --out <file.jpg>   keeps pictures of the front app two a second
//                                                    and writes them as the model's grid picture
//   velodive-cli strokes --over <picture> --out <file.jpg> "<line>" …   draws the strokes those lines
//                                                    would make onto the picture (nothing is posted)
//   velodive-cli shot <app> --out <file.jpg>        a picture of that app's window, as the model
//                                                    sees it (even behind other windows)
//   velodive-cli speak [--male] [--out <folder>] "<text>" …   says it silently with VeloDive's voice: when its
//                                                    first sound came, and the sound as WAV files
//   velodive-cli ack "<words>" ["<words>" …]       whether VeloDive says "On it" at once, "Let me
//                                                    check", or waits for the brain (Acknowledgement)
//   velodive-cli shell "<command>" … [--run]        whether the model's run line would run (ShellGuard),
//                                                    and with --run its output, as the model gets it

import AVFoundation
import Foundation
import AppKit
import VeloDiveShared
import VeloDiveBrain
import VeloDiveControl
import VeloDiveSpeech
import ImageIO

enum CheckCommand {
    static func parse(_ raw: [String]) {
        guard !raw.isEmpty else { CLI.usageError("parse needs one or more lines, e.g. velodive-cli parse \"draw circle 500 500 100\"") }
        for whole in raw {
          let parts = BrainModule.replyParts(whole)
          if parts.count > 1 { print("\(whole)\n  splits into \(parts.count) lines:") }
          for line in parts {
            if let a = BrainModule.parseLine(line) {
                print("\(line)\n  -> \(Fmt.command(a))   [\(BrainModule.stepLabel(a))]")
            } else {
                print("\(line)\n  -> not a command")
            }
          }
        }
        exit(0)
    }

    /// velodive-cli sheet <folder or pattern> [from] [--out file.jpg]: the picture `look <folder>`
    /// sends the model (26 lettered thumbnails) and its list of names, without the app.
    static func sheet(_ raw: [String]) {
        var args = raw
        var out = NSTemporaryDirectory() + "velodive-sheet.jpg"
        if let i = args.firstIndex(of: "--out"), i + 1 < args.count { out = args[i + 1]; args.removeSubrange(i...(i + 1)) }
        guard let spec = args.first else { CLI.usageError("sheet needs a folder, e.g. velodive-cli sheet \"$HOME/Desktop/Screenshots\" [27]") }
        let from = args.count > 1 ? Int(args[1]) ?? 1 : 1
        let t0 = Date()
        let (s, problem) = ContactSheet.make(spec, from: from)
        guard let sheet = s else { print("not shown: \(problem ?? "?")"); exit(1) }
        try? sheet.jpeg.write(to: URL(fileURLWithPath: out))
        print("\(sheet.legend)\n\n\(sheet.jpeg.count / 1024) KB in \(Int(Date().timeIntervalSince(t0) * 1000)) ms -> \(out)")
        exit(0)
    }

    /// velodive-cli spoken "<text>": what the voice is given to read (numbers in words), and in which pieces.
    static func spoken(_ s: String) -> String {
        let t = SpokenText.forVoice(s)
        return t + "\n     " + SpokenText.pieces(t).map { $0.text }.joined(separator: " | ")
    }

    /// velodive-cli speak [--male] [--out <folder>] "<text>" …: says each text as a reply, silently, with
    /// VeloDive's own voice code; prints when its first sound came, and keeps the sound as WAV files.
    static func speak(_ raw: [String]) {
        let args = Args(raw, flags: ["--male"], values: ["--out"])
        let sp = KokoroSpeaker.shared
        guard sp.available else { print("the voice isn't installed (\(LocalModel.kokoro.folder))"); exit(1) }
        var left = args.positional, n = 0, sound: [Float] = [], asked = 0.0, first = 0.0
        sp.onSound = { if sound.isEmpty { first = nowMillis() - asked }; sound += $0 }
        func next() {
            guard !left.isEmpty else { sp.shutdown(); exit(0) }
            sound = []
            asked = nowMillis()
            sp.speak(SpokenText.forVoice(left[0]), voice: args.has("--male") ? ReplyVoice.male : ReplyVoice.female)
        }
        sp.onSpeakingChanged = { on in
            guard !on, !sound.isEmpty else { return }
            print("\(Int(first)) ms, \(String(format: "%.1f", Double(sound.count) / 24_000)) s: \(left.removeFirst())")
            if let dir = args.value("--out"), let f = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1),
               let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(sound.count)) {
                b.frameLength = b.frameCapacity
                for (i, x) in sound.enumerated() { b.floatChannelData![0][i] = x }
                let url = URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d.wav", n))
                try? AVAudioFile(forWriting: url, settings: f.settings).write(from: b)
            }
            n += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { next() }
        }
        sp.warmUp()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { next() }
        RunLoop.main.run()
        exit(1)
    }

    /// velodive-cli answer "<line>" …: after a `say`, is this line more of the answer or a command?
    static func answer(_ raw: [String]) {
        for r in raw { print("\(BrainModule.continuesAnswer(r) ? "answer " : "command")  \(r)") }
        exit(0)
    }

    /// velodive-cli typed "<request>": the text the done check looks for in the focused field.
    static func typed(_ raw: [String]) {
        for r in raw { print("\(r)\n  -> checks for: \(BrainModule.lastTypedText(r).map { "“\($0)”" } ?? "nothing")") }
        exit(0)
    }

    /// velodive-cli mail yes "<offer>" "<answer>" | mail done "<request>" "<link>" "<what the box holds>" | mail type <role> <height> "<text>"
    static func mail(_ a: [String]) {
        switch (a.first, a.count) {
        case ("yes", 3): print(BrainModule.agreed(a[2], offer: a[1], about: "Supabase Invoice 1207.pdf") ?? "has to be understood")
        case ("done", 4): print(BrainModule.emailRefused(a[1], link: a[2], box: a[3]) ?? "accepted")
        case ("type", 4): print(BrainModule.fitted(a[3], role: a[1], height: CGFloat(Double(a[2]) ?? 0)))
        default: CLI.usageError("mail needs yes, done or type, and what to check")
        }
        exit(0)
    }

    static func shell(_ raw: [String]) {
        // --asked "<request>" --said "<closing words>": the lines as one job, and how its end is judged.
        let args = Args(raw, flags: ["--run"], values: ["--asked", "--said"])
        let live = args.has("--run"), lines = args.positional
        let trail = BrainModule.FileTrail(request: args.value("--asked") ?? "")
        guard !lines.isEmpty else { CLI.usageError("shell needs a command, e.g. velodive-cli shell \"ls -1 ~/Desktop\" --run") }
        var refused = 0
        for c in lines {
            guard case .allow(let line, _) = ShellGuard.check(c) else {
                refused += 1
                print("✗ \(c)\n  -> refused: \(ShellGuard.refusal(c) ?? "")")
                continue
            }
            guard live else { print("✓ \(c)\n  -> would run: \(line)"); continue }
            let w = ShellWatch.around(c) { ShellRunner.run(line, timeout: ShellGuard.timeoutSeconds) }
            guard let r = w.result else { print("✗ \(c)\n  -> not run: \(w.refused ?? "")"); continue }
            let state = r.timedOut ? "timed out" : (r.launchError.map { "didn't start: \($0)" } ?? "exit \(r.exitCode)")
            print("✓ \(c)\n  -> \(state) in \(Int(r.millis)) ms")
            let out = ShellGuard.clipOutput(r.output)
            if !out.isEmpty { print(out.split(separator: "\n", omittingEmptySubsequences: false).map { "     " + $0 }.joined(separator: "\n")) }
            let ok = r.exitCode == 0 && !r.output.contains(" not overwritten")
            let told = trail.ran(c, ok: ok, changes: w.changes)
            if w.changes != nil { print("  -> " + (told ?? "no file changed")) }
        }
        if live, let said = args.value("--said") {
            print("done -> " + (trail.holds().map { "HELD: \($0)" } ?? "accepted"))
            print("done again -> " + (trail.holds().map { "HELD: \($0)" } ?? "accepted"))
            print("the person reads: \(trail.closing(said))")
        }
        exit(refused == lines.count ? 1 : 0)
    }

    static func ack(_ raw: [String]) {
        guard !raw.isEmpty else { CLI.usageError("ack needs words, e.g. velodive-cli ack \"open Safari\"") }
        for words in raw {
            switch Acknowledgement.kind(words) {
            case .act?: print("\(words)\n  -> at once: an instruction (“On it.”)")
            case .check?: print("\(words)\n  -> at once: a question (“Let me check.”)")
            case nil: print("\(words)\n  -> waits: the brain decides (“On it.” once understood, or its question)")
            }
        }
        exit(0)
    }

    static func strokes(_ raw: [String]) {
        let args = Args(raw, flags: [], values: ["--over", "--out"])
        guard let over = args.value("--over"), let out = args.value("--out"),
              let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: over) as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { CLI.usageError("strokes needs --over <picture> --out <file.jpg>") }
        let w = img.width, h = img.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setLineWidth(4); ctx.setLineCap(.round); ctx.setLineJoin(.round)
        ctx.setStrokeColor(CGColor(red: 0.85, green: 0.1, blue: 0.1, alpha: 1))
        var drawn = 0
        for line in args.positional {
            guard let a = BrainModule.parseLine(line),
                  let path = ControlModule.strokePath(a, frame: CGRect(x: 0, y: 0, width: w, height: h)) else {
                print("skipped: \(line)"); continue
            }
            ctx.beginPath()
            ctx.move(to: CGPoint(x: path[0].x, y: CGFloat(h) - path[0].y))   // picture y runs down
            for p in path.dropFirst() { ctx.addLine(to: CGPoint(x: p.x, y: CGFloat(h) - p.y)) }
            ctx.strokePath()
            drawn += 1
            print("\(Fmt.command(a)): \(path.count) points")
        }
        guard let outImg = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out) as CFURL, "public.jpeg" as CFString, 1, nil) else { exit(1) }
        CGImageDestinationAddImage(dest, outImg, nil)
        CGImageDestinationFinalize(dest)
        print("\(drawn) strokes -> \(out)")
        exit(0)
    }

    static func shot(_ raw: [String]) {
        let args = Args(raw, flags: [], values: ["--out", "--edge"])
        guard let out = args.value("--out") else { CLI.usageError("shot needs --out <file.jpg>") }
        let name = args.text.lowercased()
        guard let app = NSWorkspace.shared.runningApplications.first(where: { ($0.localizedName ?? "").lowercased() == name }) else {
            CLI.fail("\(args.text) is not running")
        }
        let reader = ControlModule.makeScreenReader()
        reader.windowScreenshot(pid: app.processIdentifier, maxLongEdge: Int(args.value("--edge") ?? "") ?? 1280) { shot in
            guard let s = shot else { CLI.fail("no picture (Screen Recording may be off for this terminal)") }
            do { try s.jpeg.write(to: URL(fileURLWithPath: out)) } catch { CLI.fail("could not write \(out): \(error)") }
            print("picture \(s.pixelWidth)x\(s.pixelHeight) of \(app.localizedName ?? "?") at \(Int(s.globalFrame.minX)),\(Int(s.globalFrame.minY)) "
                  + "\(Int(s.globalFrame.width))x\(Int(s.globalFrame.height)) pt -> \(out)")
            exit(0)
        }
    }

    static func watch(_ raw: [String]) {
        let args = Args(raw, flags: [], values: ["--out"])
        let seconds = Double(args.text).map { max(1, min(8, $0)) } ?? 5
        guard let out = args.value("--out") else { CLI.usageError("watch needs --out <file.jpg>") }
        _ = ControlModule.makeScreenReader()        // registers the recorder
        guard let watcher = ScreenWatch.shared else { CLI.fail("no recorder") }
        let since = nowMillis()
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        watcher.watch(pid: pid, seconds: seconds)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.4) {
            let m = watcher.motion(since: since)
            guard let g = watcher.grid(since: since) else {
                print("no grid: \(m.frames) pictures kept (Screen Recording may be off for this terminal)")
                exit(1)
            }
            do { try g.jpeg.write(to: URL(fileURLWithPath: out)) } catch { CLI.fail("could not write \(out): \(error)") }
            print("grid: \(g.frames) pictures over \(String(format: "%.1f", g.seconds)) s, \(g.changes) changed, "
                  + "\(g.jpeg.count / 1024) KB -> \(out)")
            exit(0)
        }
    }
}
