// Finding, choosing and loading models: speech (scan → saved/best/Apple → load + warm) and
// local LLMs (scan → saved/best → clients → agent.setModels → warm up), plus the one
// speech download and the one Ollama pull at a time. Everything slow runs off the main thread.

import AppKit
import VeloDiveShared

/// Stored in plannerModelID / visionModelID when the user explicitly chose "None".
let noModelID = "none"
/// Set once the default model (GUI-Owl) has replaced an old saved qwen4 default (applyLLMChoice).
let guiOwlDefaultAppliedKey = "ui.guiOwlDefaultApplied"
/// Set once a small model saved for both jobs has handed planning to the big model (applyLLMChoice).
let roleSplitAppliedKey = "ui.modelRoleSplitApplied"
/// Set once Muse Glimmer has taken both jobs over from a saved Qwen model (applyLLMChoice).
let glimmerDefaultAppliedKey = "ui.glimmerDefaultApplied"
/// Optional path of the script that serves Muse Glimmer (startGlimmerIfNeeded); empty = the usual one.
let glimmerServerScriptKey = "brain.glimmerServerScript"

extension VeloDiveAppController: AppModel {
    var memoryStatus: String { return deps.agent.memoryStatus }

    func showMemory() {
        guard let url = deps.agent.memoryReadableFile() else { return }
        NSWorkspace.shared.open(url)
    }

    func forgetMemory() {
        deps.agent.forgetMemory()
    }

    var permissions: PermissionChecking { deps.permissions }

    // MARK: - Speech

    func startSpeechSetup() {
        store.speechScan = .scanning
        refreshStatus()
        let scanner = deps.speechScanner
        let appleProvider = deps.appleSpeechModel
        let engineAvailable = deps.speechEngineAvailable
        let t0 = nowMillis()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let models = scanner.scan()
            // Every runnable model, best first: if one fails to load, the next is tried.
            var ranked: [SpeechModelInfo] = []
            var rest = models.filter { $0.runnable }
            while let b = scanner.best(from: rest), rest.contains(where: { $0.id == b.id }) {
                ranked.append(b)
                rest.removeAll { $0.id == b.id }
            }
            let apple = appleProvider()
            let canRun = engineAvailable()
            DispatchQueue.main.async {
                guard let self = self else { return }
                Log.info("speech scan: \(models.count) found (\(models.filter { $0.runnable }.count) runnable) in \(Int(nowMillis() - t0)) ms", "speech")
                self.store.speechModels = models
                self.store.appleModel = apple
                self.store.speechEngineAvailable = canRun
                self.store.speechScan = .done
                if self.engine == nil && self.store.engineState != .loading {
                    self.pickSpeechModel(models: models, ranked: ranked, apple: apple)
                }
                self.refreshStatus()
            }
        }
    }

    func rescanSpeechModels() {
        guard store.speechScan != .scanning else { return }
        startSpeechSetup()
    }

    /// Saved model if it's still there, else the best runnable, else Apple's, else none. The
    /// rest of that list is the fallback order when a model doesn't load.
    private func pickSpeechModel(models: [SpeechModelInfo], ranked: [SpeechModelInfo], apple: SpeechModelInfo?) {
        var saved: SpeechModelInfo?
        if let s = settings.speechModel {
            saved = s.format == .appleBuiltIn ? apple : models.first { $0.id == s.id && $0.runnable }
            if saved == nil { Log.info("saved voice model is gone: \(s.name)", "speech") }
        }
        var candidates: [SpeechModelInfo] = []
        for m in [saved].compactMap({ $0 }) + ranked + [apple].compactMap({ $0 })
            where !candidates.contains(where: { $0.id == m.id }) {
            candidates.append(m)
        }
        if let first = candidates.first {
            loadEngine(first, fallbacks: Array(candidates.dropFirst()))
        } else {
            store.activeSpeech = nil
            store.engineState = .none
            Log.info("no runnable voice model on this Mac", "speech")
        }
    }

    /// Loads `model` in a new engine; the old one keeps working until the new one is ready,
    /// and keeps working if the new one fails. With no old engine, a failure moves on to
    /// `fallbacks`. `save`: the user chose it, so remember it once it has loaded.
    func loadEngine(_ model: SpeechModelInfo, save: Bool = false, fallbacks: [SpeechModelInfo] = []) {
        engineGeneration += 1
        let gen = engineGeneration
        store.activeSpeech = model
        store.engineState = .loading
        refreshStatus()
        let newEngine = deps.makeSpeechEngine(model)
        let t0 = nowMillis()
        newEngine.load(model: model) { [weak self] result in
            guard let self = self else { return }
            guard gen == self.engineGeneration else { newEngine.unload(); return }
            switch result {
            case .success:
                let old = self.engine
                self.engine = newEngine
                self.engineModel = model
                if let o = old, o !== newEngine { self.retireEngine(o) }
                self.store.engineState = .ready
                if self.store.speechLoadError?.id == model.id { self.store.speechLoadError = nil }
                if save { self.settings.speechModel = model }
                Log.info("voice model ready: \(model.name) via \(newEngine.displayName) in \(Int(nowMillis() - t0)) ms", "speech")
                self.flushPendingSamples()
            case .failure(let e):
                let message = ProblemText.settingsNamesForThisMac(e.localizedDescription)
                Log.error("voice model failed to load: \(model.name): \(e.localizedDescription)", "speech")
                self.store.speechLoadError = (model.id, message)
                if self.settings.speechModel?.id == model.id {
                    // Don't pick it again at every launch only to fail; it can be chosen again.
                    self.settings.speechModel = nil
                }
                if self.engine != nil, let working = self.engineModel {
                    // The engine already loaded still works: the switch just didn't happen.
                    self.store.activeSpeech = working
                    self.store.engineState = .ready
                    self.flushPendingSamples()
                } else if let next = fallbacks.first {
                    Log.info("trying \(next.name) instead", "speech")
                    self.loadEngine(next, fallbacks: Array(fallbacks.dropFirst()))
                    return
                } else {
                    self.store.engineState = .failed(message)
                    if let p = self.pendingSamples {
                        self.pendingSamples = nil
                        if p.generation == self.talkGeneration {
                            // An answer can't be heard: put the question back (its clock was
                            // paused while the user spoke). A request gets the problem.
                            if p.answering { self.resumeConfirmation() }
                            else { self.showProblem(ProblemText.voiceModelFailed(message)) }
                        }
                    }
                }
            }
            self.refreshStatus()
        }
    }

    /// Unloads a replaced engine, unless the latest transcription (push to talk or hands-free)
    /// is still running on it: engines drop the answer of a transcription they're unloaded
    /// under, which would lose the command and leave "Transcribing" up. Then it goes when that
    /// transcription ends (releaseRetiredEngines).
    private func retireEngine(_ old: SpeechEngine) {
        if activeTranscription?.engine === old || handsFreeEngineInUse?.engine === old {
            retiredEngines.append(old)
        } else {
            old.unload()
        }
    }

    func useSpeechModel(_ model: SpeechModelInfo) {
        guard model.runnable else { return }
        if store.activeSpeech == model && store.engineState == .ready {
            settings.speechModel = model
            return
        }
        loadEngine(model, save: true)
    }

    func startDownload(_ option: SpeechDownloadOption) {
        guard store.download == nil, store.speechEngineAvailable else { return }
        downloadToken += 1
        let token = downloadToken
        store.downloadError = nil
        store.download = ModelStore.Download(option: option, fraction: 0, received: 0, total: option.sizeBytes)
        Log.info("download started: \(option.name) (\(option.sizeBytes) bytes)", "speech")
        downloadHandle = deps.downloader.download(option, progress: { [weak self] fraction, received, total in
            guard let self = self, token == self.downloadToken else { return }
            self.store.download = ModelStore.Download(option: option, fraction: fraction, received: received,
                                                      total: total > 0 ? total : option.sizeBytes)
        }, completion: { [weak self] result in
            guard let self = self, token == self.downloadToken else { return }
            self.downloadHandle = nil
            self.store.download = nil
            switch result {
            case .success(let info):
                Log.info("download finished: \(info.name)", "speech")
                var models = self.store.speechModels.filter { $0.id != info.id }
                models.insert(info, at: 0)
                self.store.speechModels = models
                if info.runnable {
                    self.useSpeechModel(info)
                } else {
                    // Say so instead of quietly doing nothing.
                    self.store.downloadError = (option.id, info.note ?? "VeloDive's speech engine can't run it on this Mac.")
                }
            case .failure(let e):
                Log.error("download failed: \(option.name): \(e.localizedDescription)", "speech")
                self.store.downloadError = (option.id, e.localizedDescription)
            }
        })
    }

    func cancelDownload() {
        downloadToken += 1
        downloadHandle?.cancel()
        downloadHandle = nil
        store.download = nil
    }

    // MARK: - Local LLMs

    func startLLMSetup() {
        store.llmScan = .scanning
        refreshLocalModels()
        lastLLMScan = nowMillis()
        llmScanGeneration += 1
        let generation = llmScanGeneration
        let t0 = nowMillis()
        deps.llmScanner.scan { [weak self] report in
            guard let self = self else { return }
            Log.info("llm scan: \(report.models.count) models, \(report.servers.filter { $0.running }.count) servers running, in \(Int(nowMillis() - t0)) ms", "brain")
            // Only the newest scan answers: an older one finishing late must not undo it.
            guard generation == self.llmScanGeneration else { return }
            self.store.llmReport = report
            self.store.llmScan = .done
            self.applyLLMChoice(report)
            self.finishPendingSwitch(report, scan: generation)
            self.startGlimmerIfNeeded(report)
        }
    }

    func rescanLLMs() {
        guard store.llmScan != .scanning else { return }
        startLLMSetup()
    }

    /// Saved Planner/Clicker ids; else the defaults: the Planner is the biggest installed model
    /// that can see and plan, the Clicker the catalog default or the small model in use (GUI-Owl).
    /// Muse Glimmer, when here, does both jobs (ModelRoles.glimmer). With only one capable model,
    /// it does both jobs.
    func applyLLMChoice(_ report: LLMScanReport) {
        clearStaleCloudChoice()
        // Once, when Muse Glimmer is first here: it plans and clicks, taking over from a saved Qwen
        // model (the Qwen models were removed from this Mac for it). Choosing another model
        // later sticks (the flag is set).
        if let g = ModelRoles.glimmer(report), !settings.defaults.bool(forKey: glimmerDefaultAppliedKey) {
            settings.defaults.set(true, forKey: glimmerDefaultAppliedKey)
            let replaceable: (String?) -> Bool = { $0 == nil || $0!.lowercased().contains("qwen") }
            if replaceable(settings.plannerModelID) { settings.plannerModelID = g.id }
            if replaceable(settings.visionModelID) { settings.visionModelID = g.id }
            Log.info("model: \(g.name) now plans and clicks", "brain")
        }
        // The default counts only when the server says it can see (its image reader arrived).
        let preferred = store.modelCatalog.first { $0.isDefault }.flatMap { c in report.models.first { c.matches($0) && $0.vision } }
        // Once, when the default (GUI-Owl) is here: a qwen4 id saved before GUI-Owl became the
        // default was the old default, not the user's pick, so the default takes over. Choosing
        // qwen4 again later sticks (the flag is set).
        if preferred != nil, !settings.defaults.bool(forKey: guiOwlDefaultAppliedKey) {
            settings.defaults.set(true, forKey: guiOwlDefaultAppliedKey)
            let oldDefault: (String?) -> Bool = { $0?.lowercased().contains("qwen4") == true }
            if oldDefault(settings.visionModelID) || oldDefault(settings.plannerModelID) {
                Log.info("model: the old default (qwen4) was saved, switching to the default \(preferred?.name ?? "")", "brain")
                if oldDefault(settings.visionModelID) { settings.visionModelID = nil }
                if oldDefault(settings.plannerModelID) { settings.plannerModelID = nil }
            }
        }
        let bigPlanner = ModelRoles.defaultPlanner(report)
        // Once, when two jobs became two models: one small model saved for both jobs (the old
        // "one model in memory" choice) keeps clicking, and the big model takes over planning.
        if let big = bigPlanner, !settings.defaults.bool(forKey: roleSplitAppliedKey) {
            settings.defaults.set(true, forKey: roleSplitAppliedKey)
            if let id = settings.plannerModelID, id != noModelID, id == settings.visionModelID,
               let both = report.models.first(where: { $0.id == id }), ModelRoles.goodFor(both) == .clicker, big.id != id {
                settings.plannerModelID = big.id
                Log.info("model roles: \(big.name) plans, \(both.name) clicks", "brain")
            }
        }
        let clickerDefault = ModelRoles.defaultClicker(report, catalog: store.modelCatalog) ?? preferred ?? report.bestVision
        let vision: LLMModelInfo?
        if settings.visionModelID == noModelID {
            vision = nil
        } else {
            vision = report.models.first { $0.id == settings.visionModelID && $0.vision } ?? clickerDefault
        }
        let planner: LLMModelInfo?
        if settings.plannerModelID == noModelID {
            planner = nil
        } else {
            planner = report.models.first { $0.id == settings.plannerModelID } ?? bigPlanner ?? vision ?? report.bestPlanner
        }
        setLLMs(planner: planner, vision: vision)
    }

    private func setLLMs(planner: LLMModelInfo?, vision: LLMModelInfo?) {
        let plannerChanged = plannerClient?.model != planner
        if plannerChanged { plannerClient = planner.map { deps.makeLLMClient($0) } }
        var clickerChanged = false
        if let v = vision, v == planner {
            visionClient = plannerClient   // one model in memory for both jobs
        } else if visionClient?.model != vision {
            visionClient = vision.map { deps.makeLLMClient($0) }
            clickerChanged = true
        }
        // Two models: load the Clicker too, so its first look isn't a cold load.
        // Not while Muse Glimmer, the saved choice, is still starting: what stands in for it would take
        // the memory Glimmer needs. It still answers when asked.
        let standIn = settings.plannerModelID?.lowercased().contains("glimmer") == true && planner?.isMuseGlimmer != true
            && planner?.isCloud != true && store.localModels.contains(.glimmer)
        if clickerChanged, !standIn, let v = visionClient, v !== plannerClient, settings.useVisionFallback { v.warmUp() }
        store.planner = planner
        store.vision = vision
        applyAgentModels()
        if plannerChanged, let p = plannerClient {
            if !standIn {
                lastWarmUp = nowMillis()
                p.warmUp()
            }
            Log.info("planner \(p.model.name), vision \(vision?.name ?? "none")", "brain")
        }
    }

    func applyAgentModels() {
        deps.agent.setModels(planner: plannerClient, vision: settings.useVisionFallback ? visionClient : nil)
    }

    func useLLMs(planner: LLMModelInfo?, vision: LLMModelInfo?) {
        settings.plannerModelID = planner?.id ?? noModelID
        settings.visionModelID = vision?.id ?? noModelID
        setLLMs(planner: planner, vision: vision)
    }

    /// Switches `model` in for the job it is good for (Settings › AI Model's main button, the CLI).
    func useModel(_ model: LLMModelInfo) {
        useModel(model, for: ModelRoles.goodFor(model))
    }

    /// Switches `model` in for one job; the other job keeps its model. A model that can't see
    /// the screen can't click.
    func useModel(_ model: LLMModelInfo, for role: ModelRole) {
        if model.isCloud { pinCloudModel(model) }   // stays in the menus when the list changes
        switch role {
        case .planner:
            useLLMs(planner: model, vision: store.vision)
        case .clicker:
            guard model.vision else { return }
            useLLMs(planner: store.planner, vision: model)
        }
        Log.info("model: \(model.name) is now the \(role.title.lowercased())", "brain")
    }

    /// The status menu's Planner / Clicker submenus: switch and say so (the menu closes, so
    /// the HUD tells).
    func useModelFromMenu(_ model: LLMModelInfo, for role: ModelRole? = nil) {
        let role = role ?? ModelRoles.goodFor(model)
        let already = store.model(for: role)?.id == model.id
        useModel(model, for: role)
        guard !already else { return }
        let name = ModelRoles.name(model, catalog: store.modelCatalog)
        showHUD(.notice("\(role == .planner ? "Planning" : "Clicking") with \(name) now", detail: nil, glyph: .check), hideAfter: 2.5)
    }

    /// The short name of the model that gets the pictures ("GUI-Owl"), for the HUD.
    var viewingModelShortName: String? {
        guard let m = store.vision ?? store.planner else { return nil }
        return ModelNames.short(m, catalog: store.modelCatalog)
    }

    /// Loads the planner while the user is still talking (cold load is seconds; warm is fast).
    func warmPlannerIfNeeded() {
        let now = nowMillis()
        if let p = plannerClient {
            if now - lastWarmUp > 20_000 {
                lastWarmUp = now
                p.warmUp()
                if let v = visionClient, v !== p, settings.useVisionFallback { v.warmUp() }   // the Clicker
            }
        } else if now - lastLLMScan > 60_000, store.llmScan != .scanning {
            startLLMSetup()   // maybe Ollama was started since launch
        }
        // The saved Planner isn't the one in use (its server was still starting, e.g. Muse Glimmer
        // loading): look again, at most once a minute.
        if plannerClient != nil, let want = settings.plannerModelID, want != noModelID, store.planner?.id != want,
           now - lastLLMScan > 60_000, store.llmScan != .scanning {
            startLLMSetup()
        }
    }

    private var ollamaBaseURL: String {
        store.llmReport?.servers.first { $0.kind == .ollama }?.baseURL ?? "http://127.0.0.1:11434"
    }

    /// Downloads `choice` with Ollama (one download at a time; it keeps going with Settings
    /// closed), then gives it the job it is good for and says so. Progress lives in store.pull.
    func downloadAndUse(_ choice: ModelChoice) {
        downloadAndUse(choice, for: ModelRoles.goodFor(choice))
    }

    /// The same, for `role` (Planner or Clicker).
    func downloadAndUse(_ choice: ModelChoice, for role: ModelRole) {
        startPull(choice, role: role, switchWhenDone: true)
    }

    /// Downloads `choice` and only adds it to the list: the model in use stays in use until the
    /// person clicks Use (the setup window's Download while a model already works).
    func downloadOnly(_ choice: ModelChoice) {
        guard !store.pullBusy, store.installed(choice) == nil else { return }
        startPull(choice, role: .planner, switchWhenDone: false)
    }

    private func startPull(_ choice: ModelChoice, role: ModelRole, switchWhenDone: Bool) {
        guard !store.pullBusy else { return }
        if let have = store.installed(choice) {   // already here: just switch
            useModel(have, for: role)
            return
        }
        pendingEverything = false
        pullToken += 1
        let token = pullToken
        let tag = choice.ollamaTag
        pendingSwitch = nil
        store.switchNote = nil
        // The models at work now: if they change while it downloads (the person picks another,
        // or Muse Glimmer finishes loading), the download doesn't take over when it's done.
        let startPlanner = store.planner?.id, startVision = store.vision?.id
        store.pull = ModelStore.Pull(tag: tag, name: choice.name, status: "Starting…",
                                     fraction: 0, finished: false, error: nil)
        Log.info("pull started: \(tag)", "brain")
        pullHandle = deps.puller.pull(tag: tag, baseURL: ollamaBaseURL, progress: { [weak self] status, fraction in
            guard let self = self, token == self.pullToken, self.store.pull?.active == true else { return }
            self.store.pull?.status = status
            self.store.pull?.fraction = fraction
        }, completion: { [weak self] result in
            guard let self = self, token == self.pullToken else { return }
            self.pullHandle = nil
            switch result {
            case .success:
                Log.info("pull finished: \(tag)", "brain")
                if !switchWhenDone {
                    self.pendingEverything = false
                    self.store.pull = nil
                    self.store.switchNote = "Downloaded \(choice.name). Click Use to switch to it."
                    self.startLLMSetup()
                    return
                }
                guard self.store.planner?.id == startPlanner, self.store.vision?.id == startVision else {
                    self.pendingEverything = false
                    self.store.pull = nil
                    self.store.switchNote = "Downloaded \(choice.name). It's in the list if you want to use it."
                    self.startLLMSetup()
                    return
                }
                self.store.pull?.finished = true
                self.store.pull?.fraction = 1
                self.store.pull?.status = "Downloaded"
                // The user asked for this model in this job: it takes the job once the scan lists it.
                let id = "\(LLMServerKind.ollama.rawValue):\(tag)"
                if role == .planner { self.settings.plannerModelID = id } else { self.settings.visionModelID = id }
                self.pendingSwitch = (tag: tag, name: choice.name, scan: self.llmScanGeneration + 1, role: role)
                self.startLLMSetup()
            case .failure(let e):
                Log.error("pull failed: \(tag): \(e.localizedDescription)", "brain")
                self.store.pull?.error = e.localizedDescription
            }
        })
    }

    /// After a download: the first scan started after it decides. Listed → it's in use now
    /// (applyLLMChoice read the saved ids) and VeloDive says so; not listed → a plain problem.
    private func finishPendingSwitch(_ report: LLMScanReport, scan: Int) {
        guard let p = pendingSwitch, scan >= p.scan else { return }
        pendingSwitch = nil
        guard let m = report.models.first(where: { $0.server == .ollama && ModelNames.sameTag($0.name, p.tag) }) else {
            store.pull?.finished = false
            store.pull?.error = ModelSetupText.notListed
            // Look Again (the next scan) can still finish the switch.
            pendingSwitch = (tag: p.tag, name: p.name, scan: llmScanGeneration + 1, role: p.role)
            return
        }
        // e.g. the saved id was spelled differently
        if store.model(for: p.role)?.id != m.id { useModel(m, for: p.role) }
        if pendingEverything {
            pendingEverything = false
            useForEverything(m)
        }
        store.pull = nil
        let note = "Now \(p.role == .planner ? "planning" : "clicking") with \(p.name)"
        store.switchNote = note
        switchNoteTimer?.invalidate()
        switchNoteTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            self?.store.switchNote = nil
        }
        Log.info("switched to \(m.name) after its download", "brain")
        showHUD(.notice(note, detail: "Its runs show in Settings › AI Model, next to the others.", glyph: .check),
                hideAfter: 4)
    }

    /// The setup window's Use: this model plans, and clicks too when it can see the screen (one
    /// model for every step, as VeloDive runs Muse Glimmer).
    func useForEverything(_ model: LLMModelInfo) {
        defer { Log.info("model: \(model.name) now does every step it can", "brain") }
        if model.isCloud {
            pinCloudModel(model)
            useLLMs(planner: model, vision: model.vision ? model : store.vision)
            return
        }
        settings.defaults.set(BrainMode.local.rawValue, forKey: BrainModeKeys.mode)
        if model.vision { useLLMs(planner: model, vision: model); return }
        // It can't see: it plans, and a model on this Mac that sees clicks (never an online one,
        // never a saved "none").
        settings.plannerModelID = model.id
        if settings.visionModelID == noModelID || store.vision?.isCloud == true { settings.visionModelID = nil }
        let clicker = store.vision?.isCloud == false ? store.vision
            : store.llmReport.flatMap { ModelRoles.defaultClicker($0, catalog: store.modelCatalog) }
        setLLMs(planner: model, vision: clicker)
    }

    /// Downloads any Ollama model by name ("qwen3.5:9b", or a Hugging Face GGUF as
    /// "hf.co/user/repo:Q4_K_M"), then uses it for every step it can do.
    func downloadAndUseForEverything(_ choice: ModelChoice) {
        guard !store.pullBusy else { return }
        if let have = store.installed(choice) { useForEverything(have); return }
        downloadAndUse(choice, for: .planner)
        if store.pull?.active == true, store.pull.map({ ModelNames.sameTag($0.tag, choice.ollamaTag) }) == true {
            pendingEverything = true
        }
    }

    func cancelPull() {
        pullToken += 1
        pullHandle?.cancel()
        pullHandle = nil
        pendingSwitch = nil
        pendingEverything = false
        store.pull = nil
    }

    /// Opens Ollama in the background, then rescans until it answers (up to ~15 s).
    func startOllama() {
        let path = store.llmReport?.servers.first { $0.kind == .ollama }?.installedAppPath ?? "/Applications/Ollama.app"
        let url = URL(fileURLWithPath: path)
        store.startingOllama = true
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            DispatchQueue.main.async {
                if let e = error { Log.error("couldn't open Ollama: \(e.localizedDescription)", "brain") }
            }
        }
        var tries = 0
        ollamaPollTimer?.invalidate()
        ollamaPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            tries += 1
            let running = self.store.llmReport?.servers.contains { $0.kind == .ollama && $0.running } == true
            if running || tries > 10 {
                timer.invalidate()
                self.store.startingOllama = false
                return
            }
            self.rescanLLMs()
        }
    }

    /// The script that serves Muse Glimmer with llama-server on 127.0.0.1:9931
    /// (brain.glimmerServerScript, else ~/models/glimmer-tools/glimmer-server.sh).
    private var glimmerServerScript: String {
        if let custom = settings.defaults.string(forKey: glimmerServerScriptKey), !custom.isEmpty {
            return (custom as NSString).expandingTildeInPath
        }
        return NSHomeDirectory() + "/models/glimmer-tools/glimmer-server.sh"
    }

    /// Starts Muse Glimmer's server in the background when Glimmer is meant to be the brain (it is
    /// saved, nothing is saved, or the saved model is gone) and no llama.cpp server answers, then
    /// rescans until Glimmer is listed (it loads in about 10 s; up to 5 minutes from a slow disk). The server keeps
    /// running after VeloDive quits, so opencode can use it too. Its log:
    /// ~/Library/Logs/VeloDive/glimmer-server.log. A server that is still loading doesn't answer the
    /// scan, so a running one is looked for by name first: two copies don't fit in memory.
    private func startGlimmerIfNeeded(_ report: LLMScanReport) {
        guard !store.startingGlimmer, ModelRoles.glimmer(report) == nil,
              nowMillis() - store.glimmerGaveUpAt > 600_000,   // a failed start: wait 10 minutes
              glimmerAsked || !report.servers.contains(where: { $0.kind == .llamaCpp && $0.running }) else { return }
        let saved = settings.plannerModelID
        guard saved != noModelID else { return }
        // Glimmer is meant: saved, nothing saved, or the saved model is gone. A model whose own
        // server isn't answering yet (Ollama still starting at login, LM Studio closed) isn't gone:
        // the user's choice sticks.
        let wanted: Bool = {
            guard let id = saved else { return true }
            if report.models.contains(where: { $0.id == id }) { return false }
            if id.lowercased().contains("glimmer") { return true }
            let kind = id.split(separator: ":").first.flatMap { LLMServerKind(rawValue: String($0)) }
            // An online model that isn't listed is gone (connected providers are always listed).
            if let k = kind, k.isCloud { return true }
            return report.servers.contains { $0.kind == kind && $0.running }
        }()
        let script = glimmerServerScript
        guard wanted, FileManager.default.isExecutableFile(atPath: script) else { return }
        store.startingGlimmer = true
        glimmerAsked = false
        var loaded = [store.planner, store.vision].compactMap { $0 }.filter { $0.server == .ollama }
        if loaded.count == 2, loaded[0] == loaded[1] { loaded.removeLast() }
        let unload = loaded
        DispatchQueue.global().async { [weak self] in
            // Ollama keeps the model VeloDive used so far in memory for half an hour: Glimmer needs the room.
            for m in unload {
                guard let url = URL(string: m.baseURL + "/api/generate") else { continue }
                var r = URLRequest(url: url, timeoutInterval: 3)
                r.httpMethod = "POST"
                r.httpBody = try? JSONSerialization.data(withJSONObject: ["model": m.name, "keep_alive": 0])
                let done = DispatchSemaphore(value: 0)
                URLSession.shared.dataTask(with: r) { _, _, _ in done.signal() }.resume()
                _ = done.wait(timeout: .now() + 3)
            }
            let pgrep = Process()
            pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            pgrep.arguments = ["-f", "^[^ ]*llama-server .*Muse-Glimmer"]     // the server itself, not a command that names it
            let found = Pipe()
            pgrep.standardOutput = found
            pgrep.standardError = FileHandle.nullDevice
            var running: pid_t?
            if (try? pgrep.run()) != nil {
                let out = String(decoding: found.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                pgrep.waitUntilExit()
                running = out.split(separator: "\n").first.flatMap { pid_t($0) }
            }
            let alreadyRunning = running != nil
            var server: Process?
            if !alreadyRunning {
                let logPath = Paths.logs.appendingPathComponent("glimmer-server.log").path
                if !FileManager.default.fileExists(atPath: logPath) {
                    FileManager.default.createFile(atPath: logPath, contents: nil)
                }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                p.arguments = ["-f", script]        // without the person's own ~/.zshenv
                p.standardInput = FileHandle.nullDevice
                // Appended, so an earlier failure stays readable.
                if let log = FileHandle(forWritingAtPath: logPath) {
                    log.seekToEndOfFile()
                    log.write(Data("\n=== started by VeloDive, \(Date()) ===\n".utf8))
                    p.standardOutput = log
                    p.standardError = log
                }
                do {
                    try p.run()
                    server = p
                } catch {
                    Log.error("couldn't start Muse Glimmer (\(script)): \(error.localizedDescription)", "brain")
                }
            }
            let launched = server
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard launched != nil || alreadyRunning else {
                    self.store.startingGlimmer = false
                    self.store.glimmerGaveUpAt = nowMillis()
                    self.glimmerSettled(here: false)
                    return
                }
                Log.info(alreadyRunning ? "Muse Glimmer's server is still loading; waiting for it"
                                        : "started Muse Glimmer's server (\(script)); waiting for it", "brain")
                var tries = 0
                Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
                    guard let self = self else { timer.invalidate(); return }
                    tries += 1
                    let here = self.store.llmReport.flatMap { ModelRoles.glimmer($0) } != nil
                    let exited = launched.map { !$0.isRunning } ?? false
                    if !here, let pid = running, kill(pid, 0) != 0 {
                        // It wasn't loading, it was on its way out (22 Dec 2026): start a new one.
                        timer.invalidate()
                        Log.info("the Muse Glimmer server that was running is gone; starting one", "brain")
                        self.store.startingGlimmer = false
                        self.glimmerAsked = true
                        if let r = self.store.llmReport { self.startGlimmerIfNeeded(r) }
                        return
                    }
                    if here || exited || tries > 150 {
                        timer.invalidate()
                        self.store.startingGlimmer = false
                        if !here {
                            // A later scan (warmPlannerIfNeeded) still picks up a server that loads slowly.
                            self.store.glimmerGaveUpAt = nowMillis()
                            Log.error("Muse Glimmer's server \(exited ? "stopped" : "didn't answer within 5 minutes"); see ~/Library/Logs/VeloDive/glimmer-server.log", "brain")
                        }
                        self.glimmerSettled(here: here)
                        return
                    }
                    self.rescanLLMs()
                }
            }
        }
    }

    // MARK: - Permissions

    func requestPermission(_ p: Permission) {
        let state = deps.permissions.state(p)
        // Microphone, Accessibility and Screen Recording always ask again: the request clears
        // VeloDive's own refused or stale entry first (Permissions.request), so macOS's prompt
        // comes back and this copy is listed fresh. 1.0.1 still opened System Settings for an
        // Accessibility it had asked about before, so a switch left on for the old dev build
        // stayed on and nothing changed (22 Dec 2026). Speech Recognition can't be reset that way.
        if state == .denied, p == .speechRecognition {
            deps.permissions.openSettings(for: p)
            return
        }
        deps.permissions.request(p) { [weak self] newState in
            guard let self = self else { return }
            Log.info("permission \(p.rawValue): \(newState.rawValue)", "app")
            if p == .microphone && newState == .granted { self.prepareRecorderIfAllowed() }
            if p == .accessibility { self.talkKeys?.apply() }
            self.store.notify()
        }
        // Only macOS's own prompt shows: its Open System Settings button goes to the pane with
        // VeloDive already in the list. Opening the pane at the same time showed it before
        // VeloDive was listed.
    }

    func openPermissionSettings(_ p: Permission) {
        deps.permissions.openSettings(for: p)
    }

    // MARK: - Small actions the windows call

    func talkKeysChanged() { talkKeys?.apply() }

    func setTalkKeysPaused(_ paused: Bool) {
        if paused { talkKeys?.stop() } else { talkKeys?.apply() }
    }

    func finishOnboarding() {
        settings.onboardingDone = true
        onboarding?.close()
    }
}

/// Words shared by the setup window and Settings.
enum ModelSetupText {
    static let notListed = "It downloaded, but Ollama doesn't list it yet. Click Look Again in a moment."
}
