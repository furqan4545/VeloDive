// velodive-cli plan "<text>" [--run] [--mode background|foreground] [--planner NAME]
//                         [--vision NAME|none] [--front APP] [--confirm yes|no|ask] [--timeout S]
//                         [--understand] [--after "<words>" [--after-meant "<meaning>"]
//                          [--after-done "<step> | <step>"] [--stopped]]
// --understand: the understanding step runs in a dry run too. --after: the request starts right
// after <words> were cut off (CutOff.swift), talked over, or stopped on purpose with --stopped.
// Runs the real agent (BrainModule.makeAgent) on a request with the real screen reader.
// Dry run by default: a DryRunExecutor answers every action and nothing is posted.
// --run uses the real executor, with the Esc-twice stop switch and Ctrl-C to stop.
// Every agent event prints as it happens, with milliseconds since the start.

import Foundation
import AppKit
import VeloDiveShared
import VeloDiveBrain
import VeloDiveControl

enum PlanCommand {
    /// --still: the live view of the screen says "nothing changed" after every action (tests the
    /// pointer fallback; the command line has no live view of its own).
    private static var seesNothing = false
    /// --after: the cut-off request the run starts after.
    private static var pendingCutOff: (words: String, meant: String?, done: [String], resumable: Bool)?

    static func run(_ raw: [String]) {
        let args = Args(raw, flags: ["--run", "--understand", "--stopped", "--quick", "--no-quick", "--still"],
                        values: ["--mode", "--planner", "--vision", "--front", "--confirm", "--timeout",
                                 "--after", "--after-meant", "--after-done"])
        if args.has("--understand") { BrainModule.understandDryRuns(true) }
        if args.has("--still") { seesNothing = true }
        if args.has("--quick") { BrainModule.quickDryRuns(true) }
        BrainModule.underPointProvider = { ControlModule.controlsUnder($0, pid: $1) }
        if !args.has("--no-quick") { BrainModule.quickScreenProvider = { ControlModule.quickScreen(pid: $0, completion: $1) } }
        if let words = args.value("--after"), !words.isEmpty {
            let done = (args.value("--after-done") ?? "").components(separatedBy: " | ")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            pendingCutOff = (words, args.value("--after-meant"), done, !args.has("--stopped"))
        }
        let text = args.text
        guard !text.isEmpty else { CLI.usageError("plan needs a request, e.g. velodive-cli plan \"open safari\"") }
        let live = args.has("--run")
        let settings = Settings.shared
        var mode = settings.actMode
        if let m = args.value("--mode") {
            guard let parsed = ActMode(rawValue: m.lowercased()) else {
                CLI.usageError("--mode must be background or foreground")
            }
            mode = parsed
        }
        let confirm = (args.value("--confirm") ?? (live ? "ask" : "yes")).lowercased()
        guard ["yes", "no", "ask"].contains(confirm) else { CLI.usageError("--confirm must be yes, no or ask") }
        if confirm == "no" { BrainModule.alwaysAskRisky = true }
        let timeout = args.double("--timeout", in: 1...3600) ?? 120

        CLI.note(live
            ? "Running for real in \(mode.rawValue) mode. Press Esc twice or Ctrl-C to stop."
            : "Dry run: nothing will be pressed, typed or opened. Add --run to act for real.")

        // 1. Find the local models (planner + vision), like the app does.
        let scanStart = nowMillis()
        let scanner = BrainModule.makeLLMScanner()
        CLI.keep.append(scanner)
        scanner.scan { report in
            let scanMillis = nowMillis() - scanStart
            let planner = choose(args.value("--planner"), saved: settings.plannerModelID,
                                 fallback: report.bestPlanner, in: report.models, needsVision: false)
            let visionFallback = settings.useVisionFallback ? report.bestVision : nil
            let vision = choose(args.value("--vision"), saved: settings.visionModelID,
                                fallback: visionFallback, in: report.models, needsVision: true)
            if planner == nil {
                CLI.note("No local model found: only instant commands will work. (velodive-cli scan shows what was found.)")
            }
            // 2. Optionally bring an app to the front, then 3. run the agent.
            bringToFront(args.value("--front")) {
                start(text: text, live: live, mode: mode, confirm: confirm, timeout: timeout,
                      planner: planner, vision: vision, scanMillis: scanMillis)
            }
        }
    }

    // MARK: Running the agent

    private static func start(text: String, live: Bool, mode: ActMode, confirm: String, timeout: Double,
                              planner: LLMModelInfo?, vision: LLMModelInfo?, scanMillis: Double) {
        let plannerClient = planner.map { BrainModule.makeClient(for: $0) }
        var visionClient: LLMClient?
        if let v = vision {
            visionClient = (v.id == planner?.id) ? plannerClient : BrainModule.makeClient(for: v)
        }
        plannerClient?.warmUp()
        if let v = visionClient, v !== plannerClient { v.warmUp() }

        let screen = ControlModule.makeScreenReader()
        let executor: ActionExecuting = live ? ControlModule.makeExecutor() : DryRunExecutor()
        let agent = seesNothing
            ? BrainModule.makeAgent(screen: screen, executor: executor, settings: Settings.shared, settler: nil, screenChanged: { false }, nothingMoved: { _ in true })
            : BrainModule.makeAgent(screen: screen, executor: executor, settings: Settings.shared)
        agent.setModels(planner: plannerClient, vision: visionClient)
        if let c = pendingCutOff {
            BrainModule.pretendCutOff(agent, words: c.words, meant: c.meant, done: c.done, resumable: c.resumable)
            CLI.out("Cut off 3 s ago: \(Fmt.quote(c.words, max: 200))\(c.done.isEmpty ? "" : ", done: " + c.done.joined(separator: "; "))"
                    + (c.resumable ? " (talked over)" : " (stopped on purpose)"))
        }
        CLI.keep.append(contentsOf: [screen, executor, agent] as [AnyObject])
        if let c = plannerClient { CLI.keep.append(c) }
        if let c = visionClient { CLI.keep.append(c) }

        CLI.out("Request: \(Fmt.quote(text, max: 200))")
        CLI.out("Planner: \(planner?.id ?? "none")   Vision: \(vision?.id ?? "none")   "
                + "Mode: \(mode.rawValue)\(live ? "" : " (dry run)")   Model scan: \(Fmt.msText(scanMillis))")

        let runStart = nowMillis()
        var events: [[String: Any]] = []

        func stop(_ why: String, code: Int32) -> Never {
            agent.cancel()
            executor.cancelAll()
            finish(ok: false, summary: why, events: events, text: text, live: live, mode: mode,
                   planner: planner, vision: vision, scanMillis: scanMillis, total: nowMillis() - runStart, code: code)
        }

        // Stop switches: Ctrl-C always; Esc twice (and real input in foreground mode) when live.
        signal(SIGINT, SIG_IGN)
        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler { stop("Stopped with Ctrl-C.", code: 130) }
        sigint.resume()
        CLI.keep.append(sigint as AnyObject)
        if live {
            let guardian = ControlModule.makeInputGuard()
            guardian.onKill = { stop("Stopped: Esc pressed twice.", code: 1) }
            if mode == .foreground {
                guardian.onUserInput = { stop("Stopped: you used the mouse or keyboard.", code: 1) }
            }
            CLI.keep.append(guardian)
            // A moment's grace so the Return that started this command isn't taken as input.
            CLI.after(0.3) { guardian.start() }
        }
        CLI.after(timeout) { stop("Stopped after \(Fmt.num(timeout)) s without finishing.", code: 1) }

        agent.run(text: text, mode: mode, dryRun: !live) { event in
            let t = nowMillis() - runStart
            let (kind, line, eventFields) = Fmt.event(event)
            var fields = eventFields
            fields["kind"] = kind
            fields["t"] = Fmt.ms(t)

            if case .needsConfirmation(let prompt, let reply) = event {
                Confirm.ask(prompt, policy: confirm, live: live) { yes in
                    var f = fields
                    f["answer"] = yes ? "yes" : "no"
                    events.append(f)
                    CLI.out(Fmt.eventLine(at: t, kind: kind, text: line + " -> " + (yes ? "yes" : "no")))
                    reply(yes)
                }
                return
            }
            events.append(fields)
            CLI.out(Fmt.eventLine(at: t, kind: kind, text: line))
            if case .finished(let ok, let summary) = event {
                finish(ok: ok, summary: summary, events: events, text: text, live: live, mode: mode,
                       planner: planner, vision: vision, scanMillis: scanMillis, total: t, code: ok ? 0 : 1)
            }
        }
    }

    private static func finish(ok: Bool, summary: String, events: [[String: Any]], text: String, live: Bool,
                               mode: ActMode, planner: LLMModelInfo?, vision: LLMModelInfo?,
                               scanMillis: Double, total: Double, code: Int32) -> Never {
        if CLI.json {
            CLI.emit(dict([
                ("ok", ok), ("summary", summary), ("request", text), ("dryRun", !live), ("mode", mode.rawValue),
                ("planner", planner?.id), ("vision", vision?.id), ("modelScanMillis", Fmt.ms(scanMillis)),
                ("totalMillis", Fmt.ms(total)), ("events", events),
            ]))
        } else {
            CLI.out((ok ? "Done" : "Not done") + " in \(Fmt.msText(total)): \(summary)")
        }
        CLI.finish(code)
    }

    // MARK: Models

    /// --planner/--vision NAME (exact name or id, then name prefix; "none" for no model),
    /// else the model saved in VeloDive's settings, else the scanner's pick.
    private static func choose(_ name: String?, saved: String?, fallback: LLMModelInfo?,
                               in models: [LLMModelInfo], needsVision: Bool) -> LLMModelInfo? {
        if let name = name {
            let n = name.lowercased()
            if n == "none" { return nil }
            guard let m = models.first(where: { $0.name.lowercased() == n || $0.id.lowercased() == n })
                    ?? models.first(where: { $0.name.lowercased().hasPrefix(n) }) else {
                CLI.fail("No local model called \"\(name)\". Run velodive-cli scan to see the models found.", code: 2)
            }
            if needsVision && !m.vision {
                CLI.fail("\(m.name) can't see images (its server doesn't list vision). Pick a vision model or --vision none.", code: 2)
            }
            return m
        }
        if let s = saved, let m = models.first(where: { $0.id == s }), !needsVision || m.vision { return m }
        return fallback
    }

    // MARK: Front app

    /// Opens/activates an app through LaunchServices (works from a background process on every
    /// macOS version), then waits for it to settle before the agent reads the screen.
    private static func bringToFront(_ name: String?, then: @escaping () -> Void) {
        guard let name = name else { then(); return }
        let running = Env.runningApp(named: name)
        guard let url = running?.bundleURL ?? Env.installedApp(named: name) else {
            CLI.fail("No app called \"\(name)\" is running or installed.", code: 2)
        }
        CLI.note("Bringing \(running?.localizedName ?? url.deletingPathExtension().lastPathComponent) to the front…")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            DispatchQueue.main.async {
                if let error = error { CLI.fail("Couldn't open \(name): \(error.localizedDescription)", code: 2) }
                CLI.after(running == nil ? 1.0 : 0.4, then)
            }
        }
    }
}

// MARK: - Confirmation

/// Answers the agent's "ask first" questions. yes/no are fixed answers; ask reads y/n from the
/// terminal for 15 s (a timeout is a no, as in the app). Each reply is given exactly once.
enum Confirm {
    static func ask(_ prompt: String, policy: String, live: Bool, reply: @escaping (Bool) -> Void) {
        switch policy {
        case "yes":
            if live { CLI.note("Confirming automatically (--confirm yes): \(prompt)") }
            reply(true)
        case "no":
            reply(false)
        default:
            guard isatty(STDIN_FILENO) == 1 else {
                CLI.note("VeloDive asks: \(prompt) - no terminal to answer from, so the answer is no.")
                reply(false)
                return
            }
            var answered = false
            func answer(_ yes: Bool) {
                guard !answered else { return }
                answered = true
                reply(yes)
            }
            CLI.note("VeloDive asks: \(prompt)\nConfirm? [y/N] (15 s) ")
            DispatchQueue.global(qos: .userInitiated).async {
                let line = readLine(strippingNewline: true)?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
                DispatchQueue.main.async { answer(line == "y" || line == "yes") }
            }
            CLI.after(15) {
                if !answered { CLI.note("No answer in 15 s: not confirmed.") }
                answer(false)
            }
        }
    }
}
