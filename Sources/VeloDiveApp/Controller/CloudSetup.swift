// Online models in the app (Settings › AI Model › Online Models): Sign in with ChatGPT, an OpenAI
// or Claude API key, Use, Sign Out / Remove Key. Connecting one makes it plan and click; removing
// the one in use hands both jobs back to the models on this Mac.

import AppKit
import VeloDiveShared

/// What leaves this Mac with an online model. One sentence, so every place that offers one says the same.
enum OnlineWords {
    static func sent(to company: String) -> String {
        "Your words, screenshots, and the names and text of files VeloDive looks at go to \(company)."
    }
}

extension VeloDiveAppController {
    /// At launch: list the connected providers' models again (they change), quietly.
    func setUpCloud() {
        if let cloud = deps.cloud { ModelNames.cloudNamer = { [weak cloud] m in cloud?.displayName(m) ?? m.name } }
        guard let cloud = deps.cloud, CloudProvider.allCases.contains(where: { cloud.status($0).connected }) else { return }
        cloud.refreshModels { [weak self] _ in self?.mergeCloudModels() }
    }

    /// A saved Planner/Clicker id of an online provider that isn't connected any more (signed
    /// out in velodive-cli, file removed) is forgotten, so the models on this Mac take over.
    /// Called before each model choice (applyLLMChoice).
    func clearStaleCloudChoice() {
        for id in [settings.plannerModelID, settings.visionModelID].compactMap({ $0 }) {
            guard let kind = VeloDiveAppController.cloudKind(of: id), let p = CloudProvider(serverKind: kind) else { continue }
            let st = deps.cloud?.status(p)
            // Signed out, or the account doesn't offer that model any more.
            if st?.connected != true || st?.models.contains(where: { $0.id == id }) != true {
                if settings.plannerModelID == id { settings.plannerModelID = nil }
                if settings.visionModelID == id { settings.visionModelID = nil }
                Log.info("model: \(p.title) \(st?.connected == true ? "no longer offers that model" : "isn't connected any more"), back to the models on this Mac", "brain")
            }
        }
    }

    /// Before a request: an online model in use whose provider was signed out elsewhere (velodive-cli)
    /// hands both jobs back to the models on this Mac.
    func checkCloudModelConnected() {
        guard let cloud = deps.cloud else { return }
        let lost = [store.planner, store.vision].compactMap { $0 }.contains { m in
            guard let p = CloudProvider(serverKind: m.server) else { return false }
            return !cloud.status(p).connected
        }
        if lost {
            showSwitchNote("The online model was signed out. VeloDive uses the models on this Mac again.")
            rescanLLMs()
        }
    }

    /// The online kind a saved model id ("anthropic:claude-opus-5-5") belongs to, if any.
    static func cloudKind(of id: String) -> LLMServerKind? {
        guard let kind = id.split(separator: ":").first.flatMap({ LLMServerKind(rawValue: String($0)) }), kind.isCloud else { return nil }
        return kind
    }

    /// A "Now using …" line that goes away by itself (like a finished download's).
    private func showSwitchNote(_ text: String) {
        store.switchNote = text
        switchNoteTimer?.invalidate()
        switchNoteTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            self?.store.switchNote = nil
        }
    }

    func cloudStatus(_ provider: CloudProvider) -> CloudStatus? {
        return deps.cloud?.status(provider)
    }

    func cloudName(_ model: LLMModelInfo) -> String {
        return deps.cloud?.displayName(model) ?? model.name
    }

    func connectChatGPT(differentAccount: Bool) {
        guard let cloud = deps.cloud, store.cloudBusy == nil else { return }
        store.cloudErrors[.chatGPT] = nil
        store.cloudBusy = .chatGPT
        // This attempt's answer only: a cancelled one that finishes late is ignored.
        let token = CancelToken()
        let call = cloud.signInChatGPT(differentAccount: differentAccount, open: { url in
            guard !token.isCancelled else { return }
            NSWorkspace.shared.open(url)
        }, completion: { [weak self] result in
            guard !token.isCancelled else { return }
            self?.cloudConnected(.chatGPT, result, token: token)
        })
        token.setHandler { call.cancel() }
        cloudConnect = token
    }

    func askForCloudKey(_ provider: CloudProvider) {
        guard provider != .chatGPT, deps.cloud != nil, store.cloudBusy == nil else { return }
        let alert = NSAlert()
        let article = provider == .openAI || provider == .openRouter ? "an" : "a"
        alert.messageText = "Add \(article) \(provider.title) API Key"
        let account: String
        switch provider {
        case .claude: account = "Claude Console account"
        case .openRouter: account = "OpenRouter account (one key works for every model there)"
        case .deepSeek: account = "DeepSeek account"
        default: account = "OpenAI account"
        }
        alert.informativeText = "Create a key at \(provider.keySite) and paste it here. Requests are billed to that \(account). "
            + OnlineWords.sent(to: provider.company)
            + " VeloDive keeps the key on this Mac, readable only by your user account."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 22))
        switch provider {
        case .claude: field.placeholderString = "sk-ant-…"
        case .openRouter: field.placeholderString = "sk-or-…"
        default: field.placeholderString = "sk-…"
        }
        field.setAccessibilityLabel("\(provider.title) API key")
        alert.accessoryView = field
        alert.addButton(withTitle: "Add Key")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.checkCloudKey(field.stringValue, for: provider)
        }
        if let window = NSApp.keyWindow, window.isVisible {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    func addCloudKey(_ key: String, for provider: CloudProvider) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard provider != .chatGPT, !key.isEmpty, deps.cloud != nil, store.cloudBusy == nil else { return }
        checkCloudKey(key, for: provider)
    }

    private func checkCloudKey(_ key: String, for provider: CloudProvider) {
        guard let cloud = deps.cloud else { return }
        store.cloudErrors[provider] = nil
        store.cloudBusy = provider
        let token = CancelToken()
        let check = cloud.addKey(key, for: provider) { [weak self] result in
            guard !token.isCancelled else { return }
            self?.cloudConnected(provider, result, token: token)
        }
        token.setHandler { check.cancel() }
        cloudConnect = token
    }

    private func cloudConnected(_ provider: CloudProvider, _ result: Result<CloudStatus, Error>, token: CancelToken) {
        if cloudConnect === token { cloudConnect = nil }
        if store.cloudBusy == provider { store.cloudBusy = nil }
        switch result {
        case .failure(let e):
            Log.info("cloud: \(provider.title) not connected: \(e.localizedDescription)", "brain")
            store.cloudErrors[provider] = e.localizedDescription
        case .success(let st):
            store.cloudErrors[provider] = nil
            if st.defaultModel == nil {
                store.cloudErrors[provider] = "Connected, but \(provider.title) didn't list its models yet. Click Use \(provider.title) to try again."
            } else {
                useCloud(provider)
            }
        }
    }

    func cancelCloudConnect() {
        cloudConnect?.cancel()
        cloudConnect = nil
        store.cloudBusy = nil
    }

    func disconnectCloud(_ provider: CloudProvider) {
        guard let cloud = deps.cloud, store.cloudBusy == nil else { return }
        // Any model of this kind, listed or not, is this provider's.
        let kind = provider.serverKind
        store.cloudErrors[provider] = nil
        cloud.disconnect(provider, waitForRevoke: false) { [weak self] _ in
            guard let self = self else { return }
            let inUse = self.store.planner?.server == kind || self.store.vision?.server == kind
            if let id = self.settings.plannerModelID, VeloDiveAppController.cloudKind(of: id) == kind { self.settings.plannerModelID = nil }
            if let id = self.settings.visionModelID, VeloDiveAppController.cloudKind(of: id) == kind { self.settings.visionModelID = nil }
            self.mergeCloudModels()
            guard inUse else { return }
            // Online was chosen and another account is connected: it takes over. Else this Mac does.
            if self.brainModeSetting == .online,
               let other = CloudProvider.allCases.first(where: { $0 != provider && cloud.status($0).connected && cloud.status($0).defaultModel != nil }) {
                self.useCloud(other)
                self.showSwitchNote("\(provider.title) removed. Now using \(other.title).")
            } else {
                self.showSwitchNote("\(provider.title) removed. VeloDive uses the models on this Mac again.")
                self.rescanLLMs()   // the defaults take both jobs back
            }
        }
    }

    // MARK: - On this Mac or online

    /// Online when an online model is at work, or when the person chose Online (still adding a key).
    var brainMode: BrainMode {
        if store.planner?.isCloud == true || store.vision?.isCloud == true { return .online }
        return settings.defaults.string(forKey: BrainModeKeys.mode) == BrainMode.online.rawValue ? .online : .local
    }

    /// What the person chose last (the models at work may differ for a moment).
    var brainModeSetting: BrainMode {
        return settings.defaults.string(forKey: BrainModeKeys.mode) == BrainMode.online.rawValue ? .online : .local
    }

    func setBrainMode(_ mode: BrainMode) {
        settings.defaults.set(mode.rawValue, forKey: BrainModeKeys.mode)
        store.brainModeTick += 1
        switch mode {
        case .online:
            guard store.planner?.isCloud != true, let cloud = deps.cloud else { return }
            mergeCloudModels()
            let online = cloud.models
            let lastP = settings.defaults.string(forKey: BrainModeKeys.lastPlanner)
            let lastC = settings.defaults.string(forKey: BrainModeKeys.lastClicker)
            if let p = online.first(where: { $0.id == lastP }) {
                // The online models used last time, when still offered.
                let c = online.first(where: { $0.id == lastC && $0.vision }) ?? (p.vision ? p : online.first { $0.vision })
                pinCloudModel(p)
                if let c = c { pinCloudModel(c) }
                useLLMs(planner: p, vision: c)
                showSwitchNote("Now using \(cloudName(p)) online.")
            } else if let first = CloudProvider.allCases.first(where: { cloud.status($0).connected && cloud.status($0).defaultModel != nil }) {
                useCloud(first)
            }
            // Nothing connected yet: the Online side shows the accounts to connect.
        case .local:
            let p = store.planner, c = store.vision
            guard p?.isCloud == true || c?.isCloud == true else { return }
            if let p = p, p.isCloud { settings.defaults.set(p.id, forKey: BrainModeKeys.lastPlanner) }
            if let c = c, c.isCloud { settings.defaults.set(c.id, forKey: BrainModeKeys.lastClicker) }
            // Online ids and a "none" left by an online setup give way to this Mac's defaults.
            if p?.isCloud == true || settings.plannerModelID == noModelID { settings.plannerModelID = nil }
            if c?.isCloud == true || settings.visionModelID == noModelID { settings.visionModelID = nil }
            showSwitchNote("Back to the models on this Mac.")
            if let report = store.llmReport { applyLLMChoice(report) }   // at once, from the last scan
            rescanLLMs()
        }
    }

    /// Every model the provider offers, searchable; the one picked plans and clicks (or only plans
    /// when it can't see the screen).
    func chooseCloudModel(_ provider: CloudProvider) {
        guard let cloud = deps.cloud else { return }
        let entries = cloud.catalog(provider)
        guard !entries.isEmpty else {
            store.cloudErrors[provider] = "\(provider.title) hasn't listed its models yet. Remove the key and add it again."
            return
        }
        let current = store.planner.flatMap { $0.server == provider.serverKind ? $0.name : nil }
        ModelPickerSheet.present(title: "Choose a \(provider.title) Model", entries: entries, selected: current) { [weak self] id in
            guard let self = self, let m = cloud.addModel(id, for: provider) else { return }
            self.mergeCloudModels()
            self.settings.defaults.set(BrainMode.online.rawValue, forKey: BrainModeKeys.mode)
            if m.vision {
                self.useLLMs(planner: m, vision: m)
                self.showSwitchNote("Now using \(self.cloudName(m)) for planning and clicking.")
            } else {
                // Plans from the app's list of buttons; the Clicker keeps a model that sees.
                let clicker = self.store.vision.flatMap { $0.isCloud && $0.vision ? $0 : nil }
                    ?? cloud.models.first { $0.vision && $0.server == provider.serverKind }
                    ?? cloud.models.first { $0.vision }
                self.useLLMs(planner: m, vision: clicker)
                self.showSwitchNote("\(self.cloudName(m)) can't see the screen: it plans, and \(clicker.map { self.cloudName($0) } ?? "no model") clicks.")
            }
        }
    }

    /// Keeps an online model that is put to work in its account's menus, even when the account's
    /// list of top models changes (OpenRouter's newest models move every week).
    func pinCloudModel(_ m: LLMModelInfo) {
        guard let p = CloudProvider(serverKind: m.server) else { return }
        _ = deps.cloud?.addModel(m.name, for: p)
    }

    /// A Clicker for an online Planner: itself when it sees, else an online model that sees.
    private func onlineClicker(for m: LLMModelInfo, _ provider: CloudProvider) -> LLMModelInfo? {
        if m.vision { return m }
        let online = deps.cloud?.models ?? []
        return store.vision.flatMap { $0.isCloud && $0.vision ? $0 : nil }
            ?? online.first { $0.vision && $0.server == provider.serverKind }
            ?? online.first { $0.vision }
    }

    func useCloud(_ provider: CloudProvider) {
        guard let cloud = deps.cloud else { return }
        settings.defaults.set(BrainMode.online.rawValue, forKey: BrainModeKeys.mode)
        guard let m = cloud.status(provider).defaultModel else {
            // Not listed yet (a network blip at sign-in): list again, then use it.
            guard store.cloudBusy == nil else { return }
            store.cloudBusy = provider
            cloud.refreshModels { [weak self] failed in
                guard let self = self, self.store.cloudBusy == provider else { return }   // Cancel was clicked
                self.store.cloudBusy = nil
                if cloud.status(provider).defaultModel != nil {
                    self.store.cloudErrors[provider] = nil
                    self.useCloud(provider)
                } else {
                    self.store.cloudErrors[provider] = failed[provider] ?? "\(provider.title) listed no models for this account."
                }
            }
            return
        }
        pinCloudModel(m)
        mergeCloudModels()
        let clicker = onlineClicker(for: m, provider)
        useLLMs(planner: m, vision: clicker)
        if clicker?.id == m.id {
            showSwitchNote("Now using \(cloudName(m)) for planning and clicking.")
        } else {
            showSwitchNote("\(cloudName(m)) can't see the screen: it plans, and \(clicker.map { cloudName($0) } ?? "no model") clicks.")
        }
        Log.info("model: \(m.name) (\(provider.title)) now plans; clicker \(clicker?.name ?? "none")", "brain")
    }

    /// The scan's online models as the accounts are now (no new scan of this Mac needed). A model
    /// in use that isn't offered any more (the list changed, the provider went away) is replaced
    /// by the usual choice.
    func mergeCloudModels() {
        guard var report = store.llmReport, let cloud = deps.cloud else { return }
        let online = cloud.models
        report.models = report.models.filter { !$0.isCloud } + online
        store.llmReport = report
        let gone: (LLMModelInfo?) -> Bool = { m in
            guard let m = m, m.isCloud else { return false }
            return !online.contains { $0.id == m.id }
        }
        if gone(store.planner) || gone(store.vision) {
            for (id, isPlanner) in [(settings.plannerModelID, true), (settings.visionModelID, false)] {
                guard let id = id, VeloDiveAppController.cloudKind(of: id) != nil, !online.contains(where: { $0.id == id }) else { continue }
                if isPlanner { settings.plannerModelID = nil } else { settings.visionModelID = nil }
            }
            rescanLLMs()
        }
    }
}

/// Settings keys for Settings › AI Model's This Mac / Online choice.
enum BrainModeKeys {
    static let mode = "brain.mode"
    static let lastPlanner = "brain.lastCloudPlanner"
    static let lastClicker = "brain.lastCloudClicker"
}
