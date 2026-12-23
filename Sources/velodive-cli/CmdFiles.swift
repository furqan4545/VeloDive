// velodive-cli find / read / file-words / risky: the file finder and the file reader by themselves,
// no AI model needed. The list is the app's own (loaded, or made when there is none yet).

import Foundation
import VeloDiveShared
import VeloDiveFiles
import VeloDiveBrain
import VeloDiveControl

enum FilesCommand {
    /// find "supabase invoice pdf from last month"
    static func find(_ raw: [String]) {
        let args = Args(raw, flags: [], values: ["--top", "--in"])
        let top = args.value("--top").flatMap { Int($0) } ?? 10
        let what = args.text
        guard !what.isEmpty else { CLI.usageError("find needs words, e.g. velodive-cli find \"lease pdf from last month\"") }
        let t0 = nowMillis()
        let request = FileRequest.parse(what, now: Date(), isApp: { _ in false }) ?? FileRequest.parse("find the file " + what, now: Date(), isApp: { _ in false })
        guard let r = request else { CLI.fail("those words aren't about a file") }
        let parsed = nowMillis() - t0
        let finder = args.value("--in").map(madeUp) ?? FileFinder.shared
        CLI.keep.append(finder)
        finder.start(allFolders: Settings.shared.filesListed || args.value("--in") != nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let ready = finder.waitUntilUsable(seconds: 60)
            if args.value("--in") != nil { while !finder.status.finished, nowMillis() - t0 < 60_000 { usleep(50_000) } }
            let loaded = nowMillis() - t0 - parsed
            var s = r.search
            s.limit = max(s.limit, top)
            let f = finder.search(s)
            let status = finder.status
            DispatchQueue.main.async {
                if CLI.json {
                    CLI.emit(["ok": ready, "fits": f.fits, "clear": f.clear, "total": f.total, "millis": f.millis, "names": status.count,
                              "files": f.files.prefix(top).map { ["path": $0.path, "fit": $0.fit] as [String: Any] }])
                    CLI.finish(f.files.isEmpty ? 1 : 0)
                }
                CLI.out("Looking for: \(r.search.inWords())\(r.understood ? "" : "   (not every word placed: the AI would help)")")
                CLI.out(String(format: "words %.1f ms, list %@ %.0f ms (%d names%@), search %.1f ms", parsed, ready ? "ready after" : "NOT ready after", loaded,
                               status.count, status.finished ? "" : ", unfinished", f.millis))
                CLI.out(f.fits ? "\(f.total) fit\(f.clear ? ", one clearly" : "")" : f.files.isEmpty ? "nothing, not even close" : "nothing fits; the closest:")
                for (i, x) in f.files.prefix(top).enumerated() { CLI.out(String(format: "%3d. %.2f  ", i + 1, x.fit) + "\(x.name)  (\(x.place))") }
                CLI.finish(f.files.isEmpty ? 1 : 0)
            }
        }
    }

    /// --in <folder>: a list of that folder only, kept beside nothing of the app's.
    private static func madeUp(_ folder: String) -> FileFinder {
        let root = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath).path
        let store = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("velodive-cli-\(getpid()).index")
        return FileFinder(store: store, roots: [root])
    }

    /// talk --in <folder> "find the lease" "the second one" "click:1" "point:2" "away:" "move:1" "this one": a whole
    /// conversation about files, one request after the other. Nothing is opened. With --planner the AI
    /// helps as in the app; without it only the code answers.
    static func talk(_ raw: [String]) {
        let args = Args(raw, flags: [], values: ["--in", "--planner"])
        let turns = args.positional
        guard let folder = args.value("--in"), !turns.isEmpty else { CLI.usageError("talk needs --in <folder> and what is said") }
        let finder = madeUp(folder)
        BrainModule.useFinder(finder)
        finder.start(allFolders: true)
        CLI.keep.append(finder)
        let screen = ControlModule.makeScreenReader(), executor = DryRunExecutor()
        let agent = BrainModule.makeAgent(screen: screen, executor: executor, settings: Settings.shared)
        CLI.keep.append(contentsOf: [screen, executor, agent] as [AnyObject])
        var shown: [FoundFile] = []
        var all: [[String: Any]] = []

        func turn(_ i: Int) {
            guard i < turns.count else {
                if CLI.json { CLI.emit(["turns": all]) }
                CLI.finish(0)
            }
            var words = turns[i]
            if words.hasPrefix("point:"), let n = Int(words.dropFirst(6)) {
                agent.pointAt(file: shown.indices.contains(n - 1) ? shown[n - 1].path : nil)
                turn(i + 1)
                return
            }
            // The window with the files is gone, and another app is in front.
            if words == "away:" { agent.filesOnShow(false); turn(i + 1); return }
            // The person moved that file (or, with "lose:", threw it away) since it was found: only in the made-up folder.
            if words.hasPrefix("move:") || words.hasPrefix("lose:"), let n = Int(words.dropFirst(5)), shown.indices.contains(n - 1) {
                let from = shown[n - 1].path, away = URL(fileURLWithPath: words.hasPrefix("move:") ? (folder as NSString).expandingTildeInPath + "/Moved here" : NSTemporaryDirectory() + "velodive-lost-\(getpid())")
                try? FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
                try? FileManager.default.moveItem(atPath: from, toPath: away.appendingPathComponent((from as NSString).lastPathComponent).path)
                CLI.after(2.5) { turn(i + 1) }
                return
            }
            if words.hasPrefix("click:"), let n = Int(words.dropFirst(6)), shown.indices.contains(n - 1) {
                agent.choose(file: shown[n - 1].path)
                words = "Open " + shown[n - 1].name
            }
            CLI.out("\n> " + words)
            let t0 = nowMillis()
            var said = "", asked = "", aloud = "", steps: [String] = [], files: [String] = [], more = 0, over = false
            // Nothing was about a file: the app would now look at the screen and think. Not here.
            CLI.after(args.value("--planner") == nil ? 12 : 90) { if !over { agent.cancel() } }
            agent.run(text: words, mode: .background, dryRun: false) { e in
                let (kind, line, _) = Fmt.event(e)
                if !over { CLI.out(Fmt.eventLine(at: nowMillis() - t0, kind: kind, text: line)) }
                switch e {
                case .step(let a, _): steps.append(Fmt.command(a))
                case .files(let f, let m): shown = f; files = f.map(\.name); more = m
                case .said(let s): said = s
                case .aloud(let s): aloud = s
                case .asked(let q): asked = q
                case .answered(let t, let offer): said = t; asked = t + " " + offer
                case .needsConfirmation(_, let reply): steps.append("ASKS FIRST"); reply(false)
                case .finished(let ok, let summary):
                    guard !over else { return }
                    over = true
                    all.append(["words": words, "ok": ok, "summary": summary, "said": said, "asked": asked, "aloud": aloud, "steps": steps,
                                "files": files, "more": more, "millis": nowMillis() - t0])
                    CLI.after(0.05) { turn(i + 1) }
                default: break
                }
            }
        }
        let go = {
            DispatchQueue.global().async {
                _ = finder.waitUntilUsable(seconds: 30)
                DispatchQueue.main.async { turn(0) }
            }
        }
        guard let name = args.value("--planner")?.lowercased() else { agent.setModels(planner: nil, vision: nil); go(); return }
        let scanner = BrainModule.makeLLMScanner()
        CLI.keep.append(scanner)
        scanner.scan { report in
            guard let m = report.models.first(where: { $0.name.lowercased().hasPrefix(name) || $0.id.lowercased().hasPrefix(name) }) else { CLI.fail("no model called \(name)", code: 2) }
            let client = BrainModule.makeClient(for: m)
            CLI.keep.append(client)
            agent.setModels(planner: client, vision: m.vision ? client : nil)
            go()
        }
    }

    /// read ~/Downloads/lease.pdf "when does it end?"
    static func read(_ raw: [String]) {
        guard let first = raw.first else { CLI.usageError("read needs a file, e.g. velodive-cli read ~/Downloads/lease.pdf") }
        let path = URL(fileURLWithPath: (first as NSString).expandingTildeInPath).path
        let question = raw.dropFirst().joined(separator: " ")
        DispatchQueue.global(qos: .userInitiated).async {
            let t = FileReader.read(path: path, limit: 60_000, seconds: 60)
            let text = question.isEmpty ? t.text : FileReader.excerpt(t.text, for: question, limit: 6000)
            DispatchQueue.main.async {
                if CLI.json {
                    CLI.emit(["ok": !t.text.isEmpty, "how": t.how.rawValue, "pages": t.pages, "cut": t.cut, "millis": t.millis, "text": text, "problem": t.problem ?? ""])
                } else {
                    CLI.note(String(format: "%.0f ms, %@, %d pages, %d letters%@", t.millis, t.how.rawValue, t.pages, t.text.count, t.cut ? " (cut)" : ""))
                    CLI.out(t.text.isEmpty ? (t.problem ?? "no text") : text)
                }
                CLI.finish(t.text.isEmpty ? 1 : 0)
            }
        }
    }

    /// file-words scripts/file-word-cases.tsv: what the words mean, against what they should.
    static func words(_ raw: [String]) {
        guard let path = raw.first, let all = try? String(contentsOfFile: path, encoding: .utf8) else { CLI.usageError("file-words needs the case file") }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US")
        calendar.firstWeekday = 1
        guard let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 14)) else { CLI.fail("no date") }
        var right = 0, count = 0, slowest = 0.0
        for line in all.components(separatedBy: "\n") where !line.hasPrefix("#") && !line.isEmpty {
            let c = line.components(separatedBy: "\t")
            guard c.count == 3 else { CLI.out("BAD LINE \(line)"); count += 1; continue }
            count += 1
            let t0 = nowMillis()
            let got = FileRequest.caseLine(c[0], c[1], now: now, calendar: calendar)
            slowest = max(slowest, nowMillis() - t0)
            if got == c[2] { right += 1 } else { CLI.out("BAD \(c[0]): \(c[1])\n  want \(c[2])\n  got  \(got)") }
        }
        CLI.out(String(format: "%d of %d right, slowest %.1f ms", right, count, slowest))
        CLI.finish(right == count ? 0 : 1)
    }

    /// risky "did that work?" "Send Sam the message": would VeloDive ask before doing the second?
    static func risky(_ raw: [String]) {
        guard raw.count == 2 else { CLI.usageError("risky needs what was said and what it was understood as") }
        CLI.out(BrainModule.asksBeforeAnswering(said: raw[0], meant: raw[1]) ? "asks" : "goes on")
        CLI.finish(0)
    }
}
