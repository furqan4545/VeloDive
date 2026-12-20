// Online models in the app (Settings › Brain › Online Models): Sign in with ChatGPT, an OpenAI
// or Claude API key, Use, Sign Out / Remove Key. Connecting one makes it plan and click; removing
// the one in use hands both jobs back to the models on this Mac.

import AppKit
import VeloDiveShared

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
        let claude = provider == .claude
        alert.messageText = claude ? "Add a Claude API Key" : "Add an OpenAI API Key"
        alert.informativeText = (claude
            ? "Create a key at platform.claude.com › API Keys and paste it here. Requests are billed to that Claude Console account."
            : "Create a key at platform.openai.com › API keys and paste it here. Requests are billed to that OpenAI account.")
            + " VeloDive keeps the key on this Mac, readable only by your user account."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 22))
        field.placeholderString = claude ? "sk-ant-…" : "sk-…"
        field.setAccessibilityLabel(claude ? "Claude API key" : "OpenAI API key")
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
            if inUse {
                self.showSwitchNote("\(provider.title) removed. VeloDive uses the models on this Mac again.")
                self.rescanLLMs()   // the defaults take both jobs back
            }
        }
    }

    func useCloud(_ provider: CloudProvider) {
        guard let cloud = deps.cloud else { return }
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
        mergeCloudModels()
        useLLMs(planner: m, vision: m)
        showSwitchNote("Now using \(cloudName(m)) for planning and clicking.")
        Log.info("model: \(m.name) (\(provider.title)) now plans and clicks", "brain")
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
