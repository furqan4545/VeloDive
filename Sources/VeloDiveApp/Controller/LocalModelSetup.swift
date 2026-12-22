// Downloading the two models VeloDive is made for from the AI Model page: Muse Glimmer (longer jobs)
// and Kinglet (short commands); and Kokoro, the voice of its replies, from the voice step. Contents/Resources/LocalModels/setup.sh does the work; it is copied
// to ~/models/.velodive first, so an app that is moved or updated meanwhile doesn't pull it away.
// Its lines ("STEP 2/3 …", "GOT <bytes> <all bytes>", "ERROR why", "DONE") show in
// store.modelInstalls. A download that stopped goes on from where it was the next time; one that a
// quit stopped (macOS quits VeloDive for Screen Recording during setup) goes on by itself at the
// next start.

import AppKit
import VeloDiveShared

extension VeloDiveAppController {
    /// Which of them are on this Mac, and what a stopped download left.
    func refreshLocalModels() {
        let here = Set(LocalModel.allCases.filter { $0.isInstalled })
        store.localModels = here
        store.modelParts = Dictionary(uniqueKeysWithValues: LocalModel.allCases.filter { !here.contains($0) }.map { ($0, $0.bytesHere) })
    }

    func installLocalModel(_ m: LocalModel) {
        guard modelInstallProcesses[m] == nil else { return }
        refreshLocalModels()
        guard !store.localModels.contains(m) else { return }
        let fm = FileManager.default
        let setup = URL(fileURLWithPath: LocalModel.models + "/.velodive/setup-\(m.rawValue)")
        guard let res = Bundle.main.resourceURL?.appendingPathComponent("LocalModels"),
              fm.fileExists(atPath: res.appendingPathComponent("setup.sh").path) else {
            store.modelInstalls[m] = .init(error: "This copy of VeloDive is missing its model installer. Download VeloDive again.")
            return
        }
        do {
            try fm.createDirectory(at: setup.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: setup)
            try fm.copyItem(at: res, to: setup)
        } catch {
            store.modelInstalls[m] = .init(error: "Couldn't write to ~/models: \(error.localizedDescription)")
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // -f: without the person's own ~/.zshenv.
        p.arguments = ["-f", setup.appendingPathComponent("setup.sh").path, m.rawValue]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env.merge(VeloDiveAppController.proxyEnvironment()) { mine, _ in mine }
        let models = URL(fileURLWithPath: LocalModel.models).resolvingSymlinksInPath()
        if let free = try? models.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
            env["VELODIVE_FREE_BYTES"] = String(free)
        }
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        let reader = out.fileHandleForReading
        var buffer = Data()             // the reading queue's only
        var last = ""                   // the main queue's: the script's last word that isn't progress
        let take: (Data) -> Void = { [weak self] d in
            buffer.append(d)
            var lines: [String] = []
            while let nl = buffer.firstIndex(of: 0x0A) {
                lines.append(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
                buffer.removeSubrange(buffer.startIndex...nl)
            }
            guard !lines.isEmpty else { return }
            DispatchQueue.main.async {
                for l in lines where !l.isEmpty {
                    if !l.hasPrefix("GOT "), !l.hasPrefix("STEP ") { last = l }
                    self?.localModelLine(l, for: m)
                }
            }
        }
        // A download of an hour: the Mac doesn't fall asleep in the middle of it.
        let awake = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Downloading \(m.name)")
        reader.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { take(d) }
        }
        p.terminationHandler = { [weak self] proc in
            reader.readabilityHandler = nil
            take(reader.readDataToEndOfFile() + Data([0x0A]))
            DispatchQueue.main.async {
                ProcessInfo.processInfo.endActivity(awake)
                self?.localModelEnded(m, status: proc.terminationStatus, said: last)
            }
        }
        store.modelInstalls[m] = .init()
        do {
            try p.run()
        } catch {
            ProcessInfo.processInfo.endActivity(awake)
            store.modelInstalls[m] = .init(error: "Couldn't start the installer: \(error.localizedDescription)")
            return
        }
        modelInstallProcesses[m] = p
        setUnfinished(m, true)
        if m == .glimmer {
            let free = store.planner == nil || store.planner?.isCloud == true
            glimmerTakesOverFrom = free ? .some(store.planner?.id) : nil
        }
        Log.info("\(m.name): downloading into \(m.folder)", "brain")
    }

    /// Downloads a quit, a restart or a crash stopped: on again, from where they were.
    func resumeLocalModelInstalls() {
        for m in LocalModel.allCases where unfinished.contains(m.rawValue) {
            if m.isInstalled { setUnfinished(m, false) } else { installLocalModel(m) }
        }
    }

    private static let unfinishedKey = "brain.unfinishedDownloads"
    private var unfinished: [String] { settings.defaults.stringArray(forKey: VeloDiveAppController.unfinishedKey) ?? [] }
    private func setUnfinished(_ m: LocalModel, _ on: Bool) {
        settings.defaults.set(unfinished.filter { $0 != m.rawValue } + (on ? [m.rawValue] : []), forKey: VeloDiveAppController.unfinishedKey)
    }

    /// The proxy set in System Settings, for curl and uv: they only know the environment's.
    static func proxyEnvironment() -> [String: String] {
        guard let s = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return [:] }
        func address(_ on: CFString, _ host: CFString, _ port: CFString) -> String? {
            guard (s[on as String] as? NSNumber)?.boolValue == true, let h = s[host as String] as? String, !h.isEmpty,
                  let p = s[port as String] as? NSNumber else { return nil }
            return "\(h):\(p.intValue)"
        }
        var env: [String: String] = [:]
        if let a = address(kCFNetworkProxiesHTTPSEnable, kCFNetworkProxiesHTTPSProxy, kCFNetworkProxiesHTTPSPort) {
            env["https_proxy"] = "http://\(a)"
        } else if let a = address(kCFNetworkProxiesSOCKSEnable, kCFNetworkProxiesSOCKSProxy, kCFNetworkProxiesSOCKSPort) {
            env["all_proxy"] = "socks5h://\(a)"
        }
        if !env.isEmpty, let direct = s[kCFNetworkProxiesExceptionsList as String] as? [String], !direct.isEmpty {
            env["no_proxy"] = direct.map { $0.hasPrefix("*") ? String($0.dropFirst()) : $0 }.joined(separator: ",")
        }
        return env
    }

    /// The person's Cancel.
    func cancelLocalModelInstall(_ m: LocalModel) {
        setUnfinished(m, false)
        if m == .kokoro { settings.defaults.set(true, forKey: VeloDiveAppController.newVoiceDeclinedKey) }
        stopLocalModelInstall(m)
    }

    /// Stops the installer; when VeloDive quits, the next start goes on with it.
    func stopLocalModelInstall(_ m: LocalModel) {
        guard let p = modelInstallProcesses[m] else { store.modelInstalls[m] = nil; return }
        modelInstallsCancelled.insert(m)
        // The script first, so it doesn't try again, then what it runs (curl, uv).
        let killer = Process()
        killer.executableURL = URL(fileURLWithPath: "/bin/zsh")
        killer.arguments = ["-c", "t() { local k=($(/usr/bin/pgrep -P $1)); kill -TERM $1 2>/dev/null; for c in $k; do t $c; done }; t \(p.processIdentifier)"]
        try? killer.run()
    }

    private func localModelLine(_ line: String, for m: LocalModel) {
        guard var i = store.modelInstalls[m], i.active else { return }
        if line.hasPrefix("STEP ") {
            // "STEP 2/3 Downloading"
            let parts = line.dropFirst(5).split(separator: " ", maxSplits: 1)
            i.step = parts.first.flatMap { Int($0.prefix { $0 != "/" }) } ?? 0
            i.text = (parts.count > 1 ? String(parts[1]) : "") + "…"
            i.waitingFor = nil
            Log.info("\(m.name): \(line)", "brain")
        } else if line.hasPrefix("GOT ") {
            let n = line.dropFirst(4).split(separator: " ").compactMap { Int64($0) }
            if n.count == 2 {
                if n[0] > i.got { i.waitingFor = nil }
                i.got = n[0]; i.total = n[1]
            }
        } else if line.hasPrefix("WAIT ") {
            if i.waitingFor == nil { Log.info("\(m.name): can't reach \(line.dropFirst(5)), trying again", "brain") }
            i.waitingFor = String(line.dropFirst(5))
        }
        store.modelInstalls[m] = i
    }

    private func localModelEnded(_ m: LocalModel, status: Int32, said: String) {
        modelInstallProcesses[m] = nil
        refreshLocalModels()
        if modelInstallsCancelled.remove(m) != nil {
            store.modelInstalls[m] = nil
            Log.info("\(m.name): download stopped", "brain")
            return
        }
        setUnfinished(m, false)
        // The page shows it too; the HUD is for when VeloDive's windows aren't in front.
        let tell = { (title: String, detail: String, glyph: Glyph) in
            if !NSApp.isActive { self.showHUD(.notice(title, detail: detail, glyph: glyph), hideAfter: 6) }
        }
        guard status == 0, store.localModels.contains(m) else {
            let why = said.hasPrefix("ERROR ") ? String(said.dropFirst(6)) : "The installer stopped. Try again."
            store.modelInstalls[m]?.error = why
            Log.error("\(m.name): download failed (\(status)): \(said)", "brain")
            tell("\(m.name) didn't download", why, .warning)
            return
        }
        store.modelInstalls[m] = nil
        Log.info("\(m.name): installed", "brain")
        switch m {
        case .kinglet:
            setQuickPicks(true)
            tell("\(m.name) is ready", store.seesScreen ? "Short commands like “new tab” go to it now."
                 : "It does short commands. To see your screen and do longer jobs, add a model that can see in Settings › AI Model.", .check)
        case .glimmer:
            store.glimmerGaveUpAt = -1e12
            glimmerIsNew = true
            if let before = glimmerTakesOverFrom, before == store.planner?.id { useGlimmer() } else { rescanLLMs() }
        case .kokoro:
            settings.defaults.removeObject(forKey: VeloDiveAppController.newVoiceDeclinedKey)
            if OldVoice.isHere {
                // The same person's replies, with the voice they had picked (female or male).
                talkBackSettingChanged()
                OldVoice.putInTrash()
                tell("VeloDive has a new voice", "It answers much sooner. The old one is in the Trash.", .check)
            } else {
                useReplyVoice(ReplyVoice.female)
                playVoiceSample(ReplyVoice.female)
            }
        }
    }

    func useGlimmer() {
        if let g = store.llmReport.flatMap({ ModelRoles.glimmer($0) }) { useForEverything(g); return }
        // Not running: saved as the choice, and the scan starts its server (startGlimmerIfNeeded).
        let id = "\(LLMServerKind.llamaCpp.rawValue):muse-glimmer-1.5-30b"
        // An online model was at work: it goes on if Glimmer can't start (glimmerSettled).
        if store.planner?.isCloud == true {
            beforeGlimmer = (settings.defaults.string(forKey: BrainModeKeys.mode), settings.plannerModelID, settings.visionModelID)
        }
        settings.defaults.set(BrainMode.local.rawValue, forKey: BrainModeKeys.mode)
        settings.plannerModelID = id
        settings.visionModelID = id
        store.glimmerGaveUpAt = -1e12
        glimmerAsked = true
        rescanLLMs()
    }

    /// A start of Glimmer's server ended: it answers, or VeloDive gave up on it.
    func glimmerSettled(here: Bool) {
        let before = beforeGlimmer, new = glimmerIsNew
        beforeGlimmer = nil
        glimmerIsNew = false
        if here {
            if new, !NSApp.isActive {
                showHUD(.notice("Muse Glimmer is ready", detail: "Ask for longer jobs, like cleaning up your Desktop.", glyph: .check), hideAfter: 6)
            }
            return
        }
        var detail = "Open Settings › AI Model to try again."
        if let b = before {
            settings.defaults.set(b.mode, forKey: BrainModeKeys.mode)
            settings.plannerModelID = b.planner
            settings.visionModelID = b.vision
            store.brainModeTick += 1
            detail = "VeloDive goes on with the online model you used before."
            rescanLLMs()
        }
        if !NSApp.isActive { showHUD(.notice("Muse Glimmer didn't start", detail: detail, glyph: .warning), hideAfter: 6) }
    }

    /// The model in use couldn't answer (BrainModule.modelFailed). When Muse Glimmer's server is gone, or stuck
    /// after running out of graphics memory (it then refuses everything until it is started again), it is
    /// started again. What to tell the person; nil: not that.
    public func modelFailed(_ model: LLMModelInfo, _ why: String) -> String? {
        guard model.isMuseGlimmer, model.server == .llamaCpp, LocalModel.glimmer.isInstalled else { return nil }
        let low = why.lowercased()
        let stuck = low.contains("compute error") || low.contains("failed to process")
        guard stuck || low.contains("isn't running") || low.contains("couldn't talk to") else { return nil }
        if !store.startingGlimmer, !restartingGlimmer {
            Log.error("Muse Glimmer's server \(stuck ? "is stuck" : "is gone") (\(why)): starting it again", "brain")
            restartingGlimmer = true
            DispatchQueue.global().async { [weak self] in
                if stuck { VeloDiveAppController.stopGlimmerServer() }
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.restartingGlimmer = false
                    self.store.glimmerGaveUpAt = -1e12
                    self.glimmerAsked = true
                    self.startLLMSetup()
                }
            }
        }
        return stuck ? "Muse Glimmer ran out of memory, so I'm starting it again. Quit big apps, then say it again in half a minute."
                     : "Muse Glimmer had stopped, so I'm starting it again. Say it again in half a minute."
    }

    /// Ends every server that has Muse Glimmer loaded and waits until it is gone.
    private static func stopGlimmerServer() {
        func run(_ tool: String, _ arguments: [String]) -> Int32 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = arguments
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return -1 }
            p.waitUntilExit()
            return p.terminationStatus
        }
        let its = ["-f", "^[^ ]*llama-server .*Muse-Glimmer"]
        _ = run("/usr/bin/pkill", its)
        for i in 0..<50 where run("/usr/bin/pgrep", its) == 0 {
            if i == 40 { _ = run("/usr/bin/pkill", ["-KILL"] + its) }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// No model can answer right now: why, and what to do (BrainModule.noModelMessage).
    public var noModelMessage: String {
        func percent(_ f: Double) -> String { "\(Int((max(0, min(1, f)) * 100).rounded(.down)))%" }
        let open = "Open Settings › AI Model"
        if store.startingGlimmer || restartingGlimmer { return "Muse Glimmer is starting. Say it again in a moment." }
        if let i = store.modelInstalls[.glimmer] {
            if i.error != nil { return "Muse Glimmer didn't finish downloading. \(open) to go on." }
            return "Muse Glimmer is still downloading\(i.total > 0 ? " (\(percent(Double(i.got) / Double(i.total))))" : ""). Longer requests work when it's here."
        }
        if let p = store.pull, p.active { return "\(p.name) is still downloading (\(percent(p.fraction))). Longer requests work when it's here." }
        if store.localModels.contains(.glimmer), settings.plannerModelID == noModelID, store.localModels.contains(.kinglet), settings.quickPicks {
            return "Kinglet only does short commands. This needs a model that can see your screen. \(open) to pick Muse Glimmer."
        }
        if store.localModels.contains(.glimmer) {
            return store.glimmerGaveUpAt > 0 ? "Muse Glimmer didn't start. \(open) to try again." : "Muse Glimmer isn't running. \(open) to use it."
        }
        if (store.modelParts[.glimmer] ?? 0) > 50_000_000 { return "Muse Glimmer's download stopped half way. \(open) to go on." }
        if store.localModels.contains(.kinglet), settings.quickPicks {
            let like = LocalModel.glimmer.missingMemory(besideGlimmer: false, memory: store.memory) == nil ? ", like Muse Glimmer" : ""
            return "Kinglet only does short commands. This needs a model that can see your screen\(like). \(open) to add one."
        }
        return "There's no AI model for that yet. Short commands like “open Safari” still work. \(open) to get one."
    }

    public func quickPicksFailed(_ failed: Bool) { store.kingletFailed = failed }

    func setQuickPicks(_ on: Bool) {
        settings.quickPicks = on
        deps.agent.quickPicksChanged()
        store.notify()
        Log.info("Kinglet: \(on ? "on" : "off")", "brain")
    }
}
