// --allow-cli: a local test channel over DistributedNotificationCenter, OFF unless the flag
// is given (any process of this user could otherwise drive VeloDive).
//
//   com.velodive.mac.command   userInfo: text, id, dryRun "1"/"0"   → run the request
//   com.velodive.mac.say-file  userInfo: path (16 kHz WAV), id, dryRun → transcribe, then run (full voice path)
//   com.velodive.mac.status                                          → write status.json
//   com.velodive.mac.handsfree userInfo: state "on"/"off"/"toggle", id → hands-free listening
//   com.velodive.mac.model     userInfo: action "use"/"cancel", model (name, id or Ollama tag), id,
//                           role "planner"/"clicker" (optional; default: the job it is good for)
//                           → what Settings › AI Model's buttons do: Use This Model, Download & Use, Cancel
//   com.velodive.mac.onboarding userInfo: action "show" / "next" / "back" / "close" /
//                           "choose:<local|chatGPT|apiKey>" / "page:<name>[:<choice>]" → drives the setup window
//
// Results: one JSON line per request appended to ~/Library/Logs/VeloDive/cli-results.jsonl
// (id, ok, text, summary, events with ms timings, and for an answer about files their paths and how many more fit); status in ~/Library/Logs/VeloDive/status.json.

import AppKit
import VeloDiveShared

final class CLIChannel {
    static let command = Notification.Name("com.velodive.mac.command")
    static let sayFile = Notification.Name("com.velodive.mac.say-file")
    static let status = Notification.Name("com.velodive.mac.status")
    static let handsFree = Notification.Name("com.velodive.mac.handsfree")
    static let model = Notification.Name("com.velodive.mac.model")
    static let onboarding = Notification.Name("com.velodive.mac.onboarding")
    private static let timeoutSeconds: TimeInterval = 600

    private weak var controller: VeloDiveAppController?
    private var observers: [NSObjectProtocol] = []

    init(controller: VeloDiveAppController) {
        self.controller = controller
    }

    func start() {
        let dnc = DistributedNotificationCenter.default()
        observers.append(dnc.addObserver(forName: CLIChannel.command, object: nil, queue: .main) { [weak self] n in
            self?.handleCommand(n.userInfo ?? [:])
        })
        observers.append(dnc.addObserver(forName: CLIChannel.sayFile, object: nil, queue: .main) { [weak self] n in
            self?.handleSayFile(n.userInfo ?? [:])
        })
        observers.append(dnc.addObserver(forName: CLIChannel.status, object: nil, queue: .main) { [weak self] _ in
            self?.writeStatus()
        })
        observers.append(dnc.addObserver(forName: CLIChannel.handsFree, object: nil, queue: .main) { [weak self] n in
            self?.handleHandsFree(n.userInfo ?? [:])
        })
        observers.append(dnc.addObserver(forName: CLIChannel.model, object: nil, queue: .main) { [weak self] n in
            self?.handleModel(n.userInfo ?? [:])
        })
        observers.append(dnc.addObserver(forName: CLIChannel.onboarding, object: nil, queue: .main) { [weak self] n in
            guard let c = self?.controller, let action = n.userInfo?["action"] as? String else { return }
            if action == "show" {
                c.showOnboarding()
            } else if action.hasPrefix("cursor:") {
                // cursor:x,y[,kind] moves the AI cursor there (global points; tests and screenshots)
                let parts = action.dropFirst(7).split(separator: ",").map(String.init)
                if parts.count >= 2, let x = Double(parts[0]), let y = Double(parts[1]) {
                    NotificationCenter.default.post(name: AICursorController.targetNotification, object: nil,
                                                    userInfo: ["x": x, "y": y, "kind": parts.count > 2 ? parts[2] : "click", "background": true])
                }
            } else if action.hasPrefix("hud:") {
                // hud:listening | hud:acting | hud:hide shows the listening window (screenshots)
                switch action.dropFirst(4) {
                case "listening": c.showHUD(.listening(hint: "Let go of \(c.store.talkKeyName) to send"))
                case "acting": c.showHUD(.acting(step: "Opening Safari", heard: "open safari and go to youtube.com"))
                default: c.hud.hide()
                }
            } else if action.hasPrefix("settings") {
                // settings[:<page>] opens Settings on that page (tests and screenshots)
                let page = action.split(separator: ":").dropFirst().first.flatMap { SettingsPane(rawValue: String($0)) }
                c.showSettings(pane: page)
            } else {
                c.onboarding?.testAction(action)
            }
        })
        Log.info("CLI test channel is ON (--allow-cli)", "cli")
        writeStatus()
    }

    func stop() {
        observers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        observers.removeAll()
    }

    // MARK: - Requests

    private func handleCommand(_ info: [AnyHashable: Any]) {
        guard let c = controller else { return }
        let record = Record(info)
        guard let text = info["text"] as? String, !text.isEmpty else {
            record.finish(ok: false, summary: "No text given")
            return
        }
        record.text = text
        record.add("received", "typed")
        // A plain "yes"/"no" answers a pending confirmation (lets tests drive confirmations).
        if c.pendingConfirmation != nil, SpeechGate.confirmationAnswer(text) != .other {
            let yes = SpeechGate.confirmationAnswer(text) == .yes
            c.answerConfirmation(yes, by: "cli")
            record.finish(ok: true, summary: "Answered the confirmation: \(yes ? "yes" : "no")")
            return
        }
        // velodive-cli send --speak: this request's reply is spoken like a voice request's (tests).
        c.cliSpeaks = (info["speak"] as? String) == "1"
        run(text, record: record, dryRun: record.dryRun)
    }

    private func handleSayFile(_ info: [AnyHashable: Any]) {
        guard let c = controller else { return }
        let record = Record(info)
        guard let path = info["path"] as? String else {
            record.finish(ok: false, summary: "No path given")
            return
        }
        record.add("received", "say-file")
        let samples: [Float]
        do {
            samples = try WAVReader.read16kMono(URL(fileURLWithPath: path))
        } catch {
            record.finish(ok: false, summary: "Couldn't read the WAV file: \(error.localizedDescription)")
            return
        }
        record.add("audio", String(format: "%.2f s", SpeechGate.seconds(samples)))
        if SpeechGate.check(samples) != .speech {
            record.finish(ok: false, summary: "Didn’t catch that (too short or silent)")
            return
        }
        guard let engine = c.engine, c.store.engineState == .ready else {
            record.finish(ok: false, summary: "No voice model is loaded (\(c.store.engineState))")
            return
        }
        let t0 = nowMillis()
        engine.transcribe(samples: samples) { [weak self] result in
            switch result {
            case .failure(let e):
                record.finish(ok: false, summary: "Transcription failed: \(e.localizedDescription)")
            case .success(let raw):
                let text = SpeechGate.cleanTranscript(raw)
                record.text = text
                record.add("transcribed", "\(Int(nowMillis() - t0)) ms")
                guard !text.isEmpty else { record.finish(ok: false, summary: "Didn’t catch that"); return }
                c.store.lastHeard = text
                c.cliSpeaks = (info["speak"] as? String) == "1"      // velodive-cli say-file --speak
                self?.run(text, record: record, dryRun: record.dryRun)
            }
        }
    }

    /// Turns hands-free listening on or off, then reports what actually happened (the mic may
    /// be refused) once the listener had a moment to start.
    private func handleHandsFree(_ info: [AnyHashable: Any]) {
        guard let c = controller else { return }
        let record = Record(info)
        let state = ((info["state"] as? String) ?? "").lowercased()
        let on: Bool
        switch state {
        case "on", "1", "true", "yes": on = true
        case "off", "0", "false", "no": on = false
        case "toggle", "": on = !c.store.handsFreeListening
        default:
            record.finish(ok: false, summary: "Unknown state \"\(state)\" (use on, off or toggle)")
            return
        }
        record.text = "handsfree \(on ? "on" : "off")"
        record.add("received", "handsfree \(on ? "on" : "off")")
        c.setHandsFree(on, announce: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let c = self?.controller else { return }
            let listening = c.store.handsFreeListening
            record.add("state", listening ? "listening" : "off")
            let ok = listening == on
            var summary = "Hands-free listening is \(listening ? "on" : "off")"
            if !ok {
                summary += on ? (c.store.handsFreeAvailable ? " (the microphone didn't start: \(c.deps.permissions.state(.microphone).rawValue))"
                                                             : " (not available in this build)") : ""
            }
            record.finish(ok: ok, summary: summary)
            self?.writeStatus()
        }
    }

    /// "use <model>": a catalog model that is here, or any installed model → switch (as the
    /// Model menu does, with its "Now using" notice); a catalog model that isn't here → Download
    /// & Use (progress in status.json brain.pull, then the switch). "cancel": stop the download.
    private func handleModel(_ info: [AnyHashable: Any]) {
        guard let c = controller else { return }
        let record = Record(info)
        let s = c.store
        let action = ((info["action"] as? String) ?? "").lowercased()
        let name = ((info["model"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        let askedRole = (info["role"] as? String).flatMap { r -> ModelRole? in
            switch r.lowercased() {
            case "planner", "planning", "plan": return .planner
            case "clicker", "clicking", "click", "vision": return .clicker
            default: return nil
            }
        }
        record.text = "model \(action) \(name)\(askedRole.map { " as \($0.rawValue)" } ?? "")".trimmingCharacters(in: .whitespaces)
        record.add("received", record.text)
        func inUse() -> String {
            return s.activeModel.map { ModelNames.display($0, catalog: s.modelCatalog) } ?? "no model"
        }
        func roleName(_ r: ModelRole) -> String {
            return s.model(for: r).map { ModelRoles.name($0, catalog: s.modelCatalog) } ?? "none"
        }
        defer { writeStatus() }
        switch action {
        case "cancel":
            guard let p = s.pull, p.active else {
                record.finish(ok: false, summary: "No download is running (using \(inUse()))")
                return
            }
            c.cancelPull()
            record.finish(ok: true, summary: "Stopped downloading \(p.name) at \(p.caption); still using \(inUse())")
        case "use":
            let key = name.lowercased()
            if let choice = s.modelCatalog.first(where: { $0.id.lowercased() == key || $0.name.lowercased() == key
                                                          || ModelNames.sameTag($0.ollamaTag, name) }) {
                if let have = s.installed(choice) {
                    let role = askedRole ?? ModelRoles.goodFor(have)
                    c.useModelFromMenu(have, for: role)
                    record.finish(ok: s.model(for: role)?.id == have.id,
                                  summary: "\(choice.name) is now the \(role.title.lowercased()) (planner \(roleName(.planner)), clicker \(roleName(.clicker)))")
                } else if let p = s.pull, p.active {
                    record.finish(ok: false, summary: "\(p.name) is still downloading (\(p.caption)); one download at a time")
                } else {
                    c.downloadAndUse(choice, for: askedRole ?? ModelRoles.goodFor(choice))
                    record.add("pull", choice.ollamaTag)
                    record.finish(ok: s.pull?.active == true,
                                  summary: s.pull?.active == true
                                      ? "Downloading \(choice.name) (\(ModelNames.size(choice.sizeBytes))); VeloDive switches to it when it's done. Still using \(inUse()) meanwhile"
                                      : "Couldn't start downloading \(choice.name)")
                }
            } else if let m = s.llmReport?.models.first(where: { ModelNames.sameTag($0.name, name) || $0.id.lowercased() == key }) {
                let role = askedRole ?? ModelRoles.goodFor(m)
                c.useModelFromMenu(m, for: role)
                record.finish(ok: s.model(for: role)?.id == m.id,
                              summary: "\(ModelNames.display(m, catalog: s.modelCatalog)) is now the \(role.title.lowercased()) (planner \(roleName(.planner)), clicker \(roleName(.clicker)))")
            } else {
                let names = s.modelCatalog.map { $0.name } + (s.llmReport?.models.map { $0.name } ?? [])
                record.finish(ok: false, summary: "No model called \"\(name)\". Choices: \(names.joined(separator: ", "))")
            }
        default:
            record.finish(ok: false, summary: "Unknown action \"\(action)\" (use: use <model> or cancel)")
        }
    }

    private func run(_ text: String, record: Record, dryRun: Bool) {
        guard let c = controller else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + CLIChannel.timeoutSeconds) {
            record.finish(ok: false, summary: "No result within \(Int(CLIChannel.timeoutSeconds)) s")
        }
        c.runRequest(text, origin: .cli(id: record.id), dryRun: dryRun) { event in
            switch event {
            case .started: record.add("started", "")
            case .instant(let d): record.add("instant", d)
            case .thinking(let d): record.add("thinking", d)
            case .step(let a, _): record.add("step", a.humanDescription)
            case .result(let a, let r):
                var detail = "\(a.humanDescription): \(r.ok ? "ok" : "failed") — \(r.message)"
                if let f = r.fallback { detail += " (\(f))" }
                record.add("result", detail, ms: r.millis)
            case .needsConfirmation(let prompt, _): record.add("confirm", prompt)
            case .said(let s): record.add("said", s)
            case .asked(let s): record.add("asked", s)
            case .aloud: break
            case .answered(let s, let offer): record.add("answered", s + " " + offer)
            case .files(let files, let more): record.add(files: files.map(\.path), more: more)
            case .timing(let label, let ms): record.add("timing", label, ms: ms)
            case .finished(let ok, let summary): record.finish(ok: ok, summary: summary)
            }
        }
    }

    // MARK: - Status

    func writeStatus() {
        guard let c = controller else { return }
        let s = c.store
        var perms: [String: String] = [:]
        for p in Permission.allCases { perms[p.rawValue] = c.deps.permissions.state(p).rawValue }
        let engineState: String
        switch s.engineState {
        case .none: engineState = "none"
        case .loading: engineState = "loading"
        case .ready: engineState = "ready"
        case .failed(let m): engineState = "failed: \(m)"
        }
        var aiView: Any = NSNull()
        if let p = c.aiViewFeed?.current {
            var d: [String: Any] = [
                "caption": p.caption,
                "frame": [p.frame.origin.x, p.frame.origin.y, p.frame.width, p.frame.height].map { Int($0) },
                "thumbnailPixels": [p.image.width, p.image.height],
                "ageMs": Int(nowMillis() - p.receivedAt),
                "decodeMs": Int(c.aiViewFeed?.lastDecodeMillis ?? 0),
                "shownInHUD": c.hud.view.aiView != nil && c.hud.isVisible,
            ]
            if let t = p.target { d["target"] = [Int(t.x), Int(t.y)] }
            aiView = d
        }
        var status: [String: Any] = [
            "time": ISO8601DateFormatter().string(from: Date()),
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "phase": "\(c.phase)",
            "statusLine": s.statusLine,
            "agentRunning": c.deps.agent.isRunning,
            "voice": [
                "model": s.activeSpeech?.name ?? NSNull(),
                "id": s.activeSpeech?.id ?? NSNull(),
                "source": s.activeSpeech?.source ?? NSNull(),
                "engine": c.engine?.displayName ?? NSNull(),
                "state": engineState,
                "found": s.speechModels.count,
                "runnable": s.speechModels.filter { $0.runnable }.count,
                "download": s.download.map { ["id": $0.option.id, "fraction": $0.fraction] } ?? NSNull(),
            ] as [String: Any],
            "brain": [
                "scan": "\(s.llmScan)",
                "planner": s.planner?.id ?? NSNull(),
                "vision": s.vision?.id ?? NSNull(),
                "models": s.llmReport?.models.map { $0.id } ?? [],
                "inUse": s.activeModel.map { ModelNames.display($0, catalog: s.modelCatalog) } ?? NSNull(),
                "catalog": s.modelCatalog.map { ["name": $0.name, "tag": $0.ollamaTag,
                                                 "installed": s.installed($0) != nil, "default": $0.isDefault] as [String: Any] },
                "pull": s.pull.map { ["name": $0.name, "tag": $0.tag, "caption": $0.caption, "fraction": $0.fraction,
                                      "finished": $0.finished, "error": $0.error ?? NSNull()] as [String: Any] } ?? NSNull(),
                "switchNote": s.switchNote ?? NSNull(),
                "stats": s.modelStats.mapValues { ["runs": $0.runs, "worked": $0.worked, "failed": $0.failed,
                                                   "steps": $0.steps, "avgStepMs": Int($0.averageStepMillis ?? 0)] },
                // Who does what: the Planner (plans the steps) and the Clicker (looks and clicks).
                "roles": Dictionary(uniqueKeysWithValues: ModelRole.allCases.map { r -> (String, Any) in
                    guard let m = s.model(for: r) else { return (r.rawValue, NSNull()) }
                    return (r.rawValue, ["id": m.id, "name": ModelRoles.name(m, catalog: s.modelCatalog),
                                         "goodFor": ModelRoles.goodFor(m).rawValue, "canSee": m.vision,
                                         "line": "\(r.title): \(ModelRoles.name(m, catalog: s.modelCatalog))"] as [String: Any])
                }),
                "modelAtWork": c.roleFeed?.current?.line ?? NSNull(),
                "roleStats": s.roleStats.mapValues { ["runs": $0.runs, "worked": $0.worked, "failed": $0.failed,
                                                      "steps": $0.steps, "avgStepMs": Int($0.averageStepMillis ?? 0)] },
            ] as [String: Any],
            "permissions": perms,
            "talkKeys": ["hint": s.talkHint, "problems": s.hotKeyProblems,
                         "combo": c.talkKeys?.talkCombo.display ?? NSNull(),
                         "trigger": c.settings.talkTrigger.rawValue] as [String: Any],
            "handsFree": [
                "enabled": c.settings.handsFree,
                "listening": s.handsFreeListening,
                "paused": c.listener?.isPaused ?? false,
                "available": s.handsFreeAvailable,
                "wakeWord": c.settings.wakeWord,
                "busy": c.handsFreeBusy,
                "queued": c.handsFreeQueue.count,
            ] as [String: Any],
            "settings": [
                "actMode": c.settings.actMode.rawValue,
                "confirmRisky": c.settings.confirmRisky,
                "showHUD": c.settings.showHUD,
                "onboardingDone": c.settings.onboardingDone,
                "useVisionFallback": c.settings.useVisionFallback,
                "screenSharing": c.settings.screenSharing.rawValue,
                "screenScope": c.settings.screenScope.rawValue,
                "visionImageSize": c.settings.visionImageSize,
                "handsFree": c.settings.handsFree,
            ] as [String: Any],
            // The HUD's "AI is viewing" row: the latest picture the AI was given this run.
            "aiView": aiView,
        ]
        for (key, value) in c.statusExtras?() ?? [:] { status[key] = value }
        let url = Paths.logs.appendingPathComponent("status.json")
        if let data = try? JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - One request's record

    final class Record {
        let id: String
        let dryRun: Bool
        var text = ""
        private let start = nowMillis()
        private var events: [[String: Any]] = []
        /// The files the window shows under the answer or question.
        private var files: (paths: [String], more: Int)?
        private var done = false

        init(_ info: [AnyHashable: Any]) {
            id = (info["id"] as? String) ?? UUID().uuidString
            dryRun = (info["dryRun"] as? String) == "1"
        }

        func add(_ type: String, _ detail: String, ms: Double? = nil) {
            var e: [String: Any] = ["t": Int(nowMillis() - start), "type": type, "detail": detail]
            if let m = ms { e["ms"] = Int(m.rounded()) }
            events.append(e)
        }

        func add(files paths: [String], more: Int) {
            files = (paths, more)
            events.append(["t": Int(nowMillis() - start), "type": "files", "detail": "\(paths.count) files, \(more) more",
                           "paths": paths, "more": more])
        }

        func finish(ok: Bool, summary: String) {
            guard !done else { return }
            done = true
            var line: [String: Any] = ["id": id, "ok": ok, "text": text, "summary": summary, "dryRun": dryRun,
                                       "totalMs": Int(nowMillis() - start), "events": events]
            if let f = files { line["files"] = f.paths; line["more"] = f.more }
            guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
            data.append(0x0A)
            let url = Paths.logs.appendingPathComponent("cli-results.jsonl")
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(data)
                h.closeFile()
            }
            Log.info("cli request \(id) finished: \(ok ? "ok" : "failed")", "cli")
        }
    }
}
