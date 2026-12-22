// --render-ui <dir>: draws every onboarding step (with its variants), every settings pane,
// every HUD state and the Command panel to PNGs, in light and dark appearance, using fake
// data. Touches no real dependency and needs no permission; settings go to a throwaway
// UserDefaults suite that is deleted afterwards.
//
// NSVisualEffectView can't be captured offscreen, so the HUD and Command panel are drawn
// with their solid (Reduce Transparency) background, over a neutral backdrop.

import AppKit
import VeloDiveShared

enum UIRenderer {
    /// Renders everything into `dir`; returns how many PNGs were written.
    static func renderAll(to dir: URL) -> Int {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // One fixed throwaway suite, emptied before and after (a per-run name would leave a
        // new plist in ~/Library/Preferences every time).
        let suite = "com.velodive.mac.render-ui"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            CFPreferencesAppSynchronize(suite as CFString)
        }
        var count = 0
        for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            guard let appearance = NSAppearance(named: appearanceName) else { continue }
            NSApp.appearance = appearance
            count += renderOnboarding(dir, suffix: name, appearance: appearance, suite: suite)
            count += renderSettings(dir, suffix: name, appearance: appearance, suite: suite)
            count += renderHUD(dir, suffix: name, appearance: appearance)
            count += renderFiles(dir, suffix: name, appearance: appearance)
            count += renderCommandPanel(dir, suffix: name, appearance: appearance)
        }
        NSApp.appearance = nil
        return count
    }

    // MARK: - Onboarding

    private static func renderOnboarding(_ dir: URL, suffix: String, appearance: NSAppearance, suite: String) -> Int {
        var n = 0
        typealias Page = OnboardingWindowController.Page
        let flash = LLMModelInfo(server: .openRouter, baseURL: "https://openrouter.ai/api/v1", name: "deepseek/deepseek-flash", vision: true)
        let gpt = LLMModelInfo(server: .chatGPT, baseURL: "https://chatgpt.com/backend-api/codex", name: "gpt-6.3-astra", vision: true)
        let variants: [(String, Page, BrainChoice, (FakeModel) -> Void)] = [
            ("onboarding-1-brain", .brain, .local, { _ in }),
            ("onboarding-1-brain-apikey", .brain, .apiKey, { _ in }),
            ("onboarding-2-local-found", .setup, .local, { m in m.fillBrainFound() }),
            ("onboarding-2-local-pulling", .setup, .local, { m in m.fillBrainSuggest(pulling: true) }),
            // Muse Glimmer and Kinglet: both here, one off, coming down, stopped, too big for this Mac.
            ("onboarding-2-pair-here", .setup, .local, { m in m.fillBrainFound(); m.store.pull = nil }),
            ("onboarding-2-pair-kinglet-off", .setup, .local, { m in m.fillBrainFound(); m.store.pull = nil; m.settings.quickPicks = false }),
            ("onboarding-2-pair-none", .setup, .local, { m in m.fillBrainNothing(); m.settings.quickPicks = true }),
            ("onboarding-2-pair-downloading", .setup, .local, { m in
                m.fillBrainNothing()
                m.store.modelInstalls = [.glimmer: .init(step: 2, text: "Downloading…", got: 8_100_000_000, total: 19_252_438_134),
                                         .kinglet: .init(step: 1, text: "Installing Python and its packages…")]
            }),
            ("onboarding-2-pair-failed", .setup, .local, { m in
                m.fillBrainNothing()
                m.store.modelInstalls = [.glimmer: .init(error: "The internet connection stopped. Try again, and it goes on from here.")]
                m.store.modelParts = [.glimmer: 8_100_000_000, .kinglet: 1_200_000_000]
            }),
            ("onboarding-2-pair-waiting", .setup, .local, { m in
                m.fillBrainNothing()
                m.store.modelInstalls = [.glimmer: .init(step: 2, text: "Downloading…", got: 8_100_000_000, total: 19_252_438_134, waitingFor: "huggingface.co"),
                                         .kinglet: .init(step: 1, text: "Installing Python and its packages…", waitingFor: "pypi.org")]
            }),
            ("onboarding-2-pair-kinglet-failed", .setup, .local, { m in m.fillBrainFound(); m.store.pull = nil; m.settings.quickPicks = true; m.store.kingletFailed = true }),
            // Kinglet alone: VeloDive works, and says it can't see the screen.
            ("onboarding-2-kinglet-alone", .setup, .local, { m in m.fillBrainNothing(); m.store.localModels = [.kinglet]; m.settings.quickPicks = true }),
            ("onboarding-2-kinglet-alone-16gb", .setup, .local, { m in m.fillBrainNothing(); m.store.localModels = [.kinglet]; m.settings.quickPicks = true; m.store.memory = 16 << 30 }),
            ("onboarding-2-pair-small-mac", .setup, .local, { m in m.fillBrainSuggest(pulling: false); m.store.memory = 16 << 30 }),
            ("onboarding-2-pair-glimmer-asleep", .setup, .local, { m in
                m.fillBrainSuggest(pulling: false)
                m.store.llmReport?.models = [FakeModel.guiOwl]; m.store.planner = FakeModel.guiOwl; m.store.vision = FakeModel.guiOwl
                m.store.localModels = [.glimmer, .kinglet]
            }),
            ("onboarding-2-local-ollama-stopped", .setup, .local, { m in m.fillBrainStopped() }),
            ("onboarding-2-local-nothing", .setup, .local, { m in m.fillBrainNothing() }),
            ("onboarding-2-chatgpt", .setup, .chatGPT, { _ in }),
            ("onboarding-2-chatgpt-busy", .setup, .chatGPT, { m in m.store.cloudBusy = .chatGPT }),
            ("onboarding-2-chatgpt-connected", .setup, .chatGPT, { m in
                m.cloud = [.chatGPT: CloudStatus(provider: .chatGPT, connected: true, account: "you@example.com", models: [gpt])]
                m.store.planner = gpt; m.store.vision = gpt
            }),
            ("onboarding-2-apikey", .setup, .apiKey, { _ in }),
            ("onboarding-2-apikey-error", .setup, .apiKey, { m in
                m.store.cloudErrors[.openAI] = "OpenAI didn't accept that key. Check it at platform.openai.com and paste it again."
            }),
            ("onboarding-2-apikey-connected", .setup, .apiKey, { m in
                m.cloud = [.openRouter: CloudStatus(provider: .openRouter, connected: true, account: "…x9Qa", models: [flash])]
                m.store.planner = flash; m.store.vision = flash
            }),
            ("onboarding-3-permissions", .permissions, .local, { _ in }),
            ("onboarding-3-permissions-all-allowed", .permissions, .local, { m in m.fakePermissions.allGranted() }),
            ("onboarding-4-voice-downloading", .voice, .local, { m in m.fillSpeechNothingDownloading() }),
            ("onboarding-4-voice-found", .voice, .local, { m in m.fillSpeechFound() }),
            ("onboarding-5-myvoice-off", .myVoice, .local, { m in m.settings.voiceOnlyMine = false }),
            ("onboarding-5-myvoice-engine-needed", .myVoice, .local, { m in
                m.settings.voiceOnlyMine = false; m.store.voicePack = .init(phase: .needed, total: FakeModel.voicePackBytes)
            }),
            ("onboarding-5-myvoice-engine-downloading", .myVoice, .local, { m in
                m.settings.voiceOnlyMine = true; m.settings.voicePrint = nil
                m.store.voicePack = .init(phase: .downloading, received: 12_300_000, total: FakeModel.voicePackBytes)
            }),
            ("onboarding-5-myvoice-engine-failed", .myVoice, .local, { m in
                m.settings.voiceOnlyMine = true; m.settings.voicePrint = nil
                m.store.voicePack = .init(phase: .failed("VeloDive couldn't reach GitHub. Check your internet connection or VPN."),
                                          total: FakeModel.voicePackBytes)
            }),
            ("onboarding-5-myvoice-start", .myVoice, .local, { m in m.settings.voiceOnlyMine = true; m.settings.voicePrint = nil }),
            ("onboarding-5-myvoice-reading", .myVoice, .local, { m in
                m.settings.voiceOnlyMine = true; m.settings.voicePrint = nil; m.store.voiceTeaching = true
            }),
            ("onboarding-5-myvoice-learning", .myVoice, .local, { m in
                m.settings.voiceOnlyMine = true; m.settings.voicePrint = nil; m.store.voiceTeaching = false; m.store.voiceTrainProgress = 0.6
            }),
            ("onboarding-5-myvoice-learned", .myVoice, .local, { m in
                m.store.voiceTrainProgress = nil; m.settings.voiceOnlyMine = true
                m.settings.voicePrint = [Float](repeating: 0.044, count: 512); m.settings.voicePrintCount = 4
                m.settings.voicePrintDate = Date(timeIntervalSince1970: 1_797_724_800)
            }),
            ("onboarding-6-speaking-download", .speaking, .local, { m in m.store.talkBackAvailable = false; m.store.replyVoice = nil }),
            ("onboarding-6-speaking-installing", .speaking, .local, { m in
                m.store.talkBackAvailable = false; m.store.replyVoice = nil
                m.store.modelInstalls = [.kokoro: .init(step: 2, text: "Downloading…", got: 107_000_000, total: 288_104_898)]
            }),
            ("onboarding-6-speaking-playing", .speaking, .local, { m in
                m.store.talkBackAvailable = true; m.store.replyVoice = ReplyVoice.female
                m.store.sampleVoice = ReplyVoice.female; m.store.talking = true
            }),
            ("onboarding-7-ready-missing", .ready, .local, { m in m.fillBrainFound() }),
            ("onboarding-7-ready", .ready, .local, { m in
                m.fillBrainFound(); m.fillSpeechFound(); m.fakePermissions.allGranted()
                m.store.replyVoice = ReplyVoice.female; m.store.lastHeard = "open Safari"
            }),
        ]
        GlassBackdrop.forceSolid = true
        defer { GlassBackdrop.forceSolid = false }
        for (name, page, choice, setup) in variants {
            let model = FakeModel(suite: suite)
            model.settings.defaults.removeObject(forKey: "ui.onboardingPage")
            model.settings.defaults.removeObject(forKey: "ui.onboardingBrain")
            setup(model)
            let wc = OnboardingWindowController(model: model)
            guard let window = wc.window else { continue }
            window.appearance = appearance
            wc.render(page, choice: choice)
            if snapshot(window: window, to: dir.appendingPathComponent("\(name)-\(suffix).png")) { n += 1 }
            window.close()
        }
        return n
    }

    // MARK: - Settings

    private static func renderSettings(_ dir: URL, suffix: String, appearance: NSAppearance, suite: String) -> Int {
        var n = 0
        let model = FakeModel(suite: suite)
        model.fillSpeechFound()
        model.fillBrainFound()
        model.fakePermissions.states[.screenRecording] = .notDetermined
        model.store.hotKeyProblems = []
        model.store.hotKeyNotes = []
        // Start each appearance from the default talk shortcut (fn + ⌃ held together).
        model.settings.hotKeyCode = Int(KeyCombo.talkDefault.keyCode)
        model.settings.hotKeyModifiers = Int(KeyCombo.talkDefault.carbonModifiers)
        GlassBackdrop.forceSolid = true
        let wc = SettingsWindowController(model: model)
        guard let window = wc.window else { return 0 }
        window.appearance = appearance
        window.setContentSize(SettingsWindowController.size)
        let shot: (String) -> Void = { name in
            window.contentView?.layoutSubtreeIfNeeded()
            if snapshot(window: window, to: dir.appendingPathComponent("\(name)-\(suffix).png")) { n += 1 }
        }
        for pane in SettingsPane.allCases {
            wc.select(pane)
            shot("settings-\(pane.rawValue)")
        }
        // General with a talk-key problem showing.
        model.store.hotKeyProblems = [ProblemText.hotKeyTaken("⌃⌥Space")]
        wc.select(.voice); wc.select(.general)
        shot("settings-general-problem")
        model.store.hotKeyProblems = []
        // Hands-free on with Only listen to my voice: learned, then while teaching.
        model.settings.handsFree = true
        model.settings.voiceOnlyMine = true
        model.settings.voicePrint = [Float](repeating: 0.044, count: 512)
        model.settings.voicePrintCount = 4
        model.settings.voicePrintDate = Date(timeIntervalSince1970: 1_797_724_800)
        wc.select(.general); wc.select(.handsFree)
        shot("settings-handsFree-voice")
        model.store.voiceTeaching = true
        wc.select(.general); wc.select(.handsFree)
        shot("settings-handsFree-teaching")
        model.store.voiceTeaching = false
        // The voice engine still downloading (a copy updated from one that had it inside).
        model.store.voicePack = .init(phase: .downloading, received: 31_000_000, total: FakeModel.voicePackBytes)
        wc.select(.general); wc.select(.handsFree)
        shot("settings-handsFree-engine-downloading")
        model.store.voicePack = .init(phase: .ready, total: FakeModel.voicePackBytes)
        model.settings.voiceOnlyMine = false
        model.settings.voicePrint = nil
        model.settings.handsFree = false
        // Voice with VeloDive's voice installed.
        model.store.talkBackAvailable = true
        model.settings.talkBack = true
        model.store.replyVoice = ReplyVoice.female
        wc.select(.general); wc.select(.voice)
        shot("settings-voice-installed")
        model.store.talkBackAvailable = false
        model.store.replyVoice = nil

        // AI model: a failed download, Ollama stopped, then the online pages.
        let brainShots: [(String, () -> Void)] = [
            ("settings-brain-failed", { model.fillBrainFound(); model.store.pull = FakeModel.failedPull }),
            ("settings-brain-ollama-stopped", { model.fillBrainStopped() }),
            // The whole page in one picture: nothing here yet, and a Mac too small for the pair.
            ("settings-brain-pair-none-tall", {
                model.fillBrainNothing(); model.store.localModels = []
                window.setContentSize(NSSize(width: SettingsWindowController.size.width, height: 1500))
            }),
            ("settings-brain-pair-small-mac-tall", {
                model.fillBrainSuggest(pulling: false); model.store.memory = 16 << 30
            }),
            ("settings-brain-online-connected", {
                window.setContentSize(SettingsWindowController.size)
                model.store.memory = 48 << 30
                model.fillBrainFound()
                model.mode = .online
                let flash = LLMModelInfo(server: .openRouter, baseURL: "https://openrouter.ai/api/v1", name: "deepseek/deepseek-flash", vision: true)
                model.cloud = [.openRouter: CloudStatus(provider: .openRouter, connected: true, account: "key …x9Qa", models: [flash])]
                var report = model.store.llmReport
                report?.models += [flash]
                model.store.llmReport = report
                model.store.planner = flash
                model.store.vision = flash
                model.store.cloudBusy = nil
                model.store.cloudErrors = [:]
            }),
        ]
        for (name, setup) in brainShots {
            setup()
            wc.select(.general); wc.select(.brain)
            shot(name)
        }
        model.cloud = [:]; model.store.cloudBusy = nil; model.store.cloudErrors = [:]; model.mode = .local
        window.close()
        return n
    }

    static func firstScrollView(in view: NSView?) -> NSScrollView? {
        guard let v = view else { return nil }
        if let s = v as? NSScrollView { return s }
        for sub in v.subviews { if let s = firstScrollView(in: sub) { return s } }
        return nil
    }

    // MARK: - HUD

    static let longTyped = "Hi Sam, thank you for the great work this week. The new website looks clean, it loads fast, and the customers I spoke to found everything on their first try. Please add the opening hours to the contact page, and send me the final photos by Friday."
    static let longReply = """
    You can leave early, but it costs you. Here is what the contract says:
    - **Notice:** you must tell them in writing at least 60 days before you go.
    - **Fee:** two months of rent, $3,200.00, unless they find a new tenant before you leave.
    - **Deposit:** it comes back within 21 days, less any repairs. They have to send you a list of what they took off.
    The cheapest way out is to give notice now and help them find someone for March 1. If a new tenant starts by then, you only lose the days in between.
    """

    static func renderHUD(_ dir: URL, suffix: String, appearance: NSAppearance) -> Int {
        let states: [(String, HUDState)] = [
            ("hud-1-listening", .listening(hint: "Let go of fn + ⌃ to send")),
            ("hud-2-transcribing", .transcribing(detail: nil)),
            ("hud-3-acting", .acting(step: "Opening Safari", heard: "open safari and go to youtube.com")),
            ("hud-4-confirming", .confirming(prompt: "Press “Send” in Mail? It sends the message to Dana.", secondsLeft: 12)),
            ("hud-5-done", .done(summary: "Opened youtube.com in Safari", heard: "open safari and go to youtube.com")),
            ("hud-3g-acting-long-request", .acting(step: "Looking at the screen", heard: "Go through the receipts in the Receipts folder on my desktop, put them in a spreadsheet with a total and open it. Then write an email to accountant@example.com with the total. Don't send it.")),
            ("hud-5b-reply", .done(summary: "You owe $2,600.00: the $2,400.00 total plus 10 days late (January 15 to January 25) at $20.00 per day.", heard: "Hey, if I pay this invoice on January 25th, how much do I owe?")),
            ("hud-5c-reply-long", .done(summary: UIRenderer.longReply, heard: "What does this contract say about leaving early? Give me the details.")),
            ("hud-5d-reply-very-long", .done(summary: (1...6).map { _ in UIRenderer.longReply }.joined(separator: "\n"), heard: "Explain all of it")),
            ("hud-5e-reply-odd", .done(summary: "Saved it as Supercalifragilisticexpialidocious_Quarterly_Report_Final_v12_really_final.numbers", heard: "save")),
            // The whole text, never "…" (23 Dec 2026): what they said, the steps and the result.
            ("hud-5h-typed", .done(summary: "Typed “You did a great job, and I'm proud of you. Write this as well.”", heard: "You did a great job, and I'm proud of you. Write this as well.")),
            ("hud-5i-typed-long", .done(summary: "Typed “\(UIRenderer.longTyped)”", heard: "Open Notes and write: \(UIRenderer.longTyped)",
                                        steps: PlanProgress(steps: ["Opening Notes", "Typing “\(UIRenderer.longTyped)”"], current: 2, trail: true))),
            ("hud-5f-done-steps", .done(summary: "Your Desktop is tidy: 14 files are in 4 folders.", heard: "clean up my desktop, it's a mess",
                                        steps: PlanProgress(steps: ["Look at what is on the Desktop", "Make a folder for each kind", "Move the files", "Check the Desktop"], current: 4))),
            ("hud-5g-reply-long-steps", .done(summary: UIRenderer.longReply, heard: "Open the contract in my Downloads and tell me what it says about leaving early",
                                              steps: PlanProgress(steps: ["Open the contract", "Read it", "Tell you what it says"], current: 3))),
            ("hud-8-question", .question("Who should I send it to: Dana Lee or Dana Ortiz?", heard: "send the invoice to Dana")),
            ("hud-8b-question-steps", .question("There are two invoices from March, one for $1,200 and one for $860. Which one do you mean?", heard: "open the invoice from march and email it to Dana",
                                                steps: PlanProgress(steps: ["Find the March invoice", "Write the email to Dana", "Attach the invoice"], current: 0))),
            ("hud-6-problem", .problem(ProblemText.needsAccessibility())),
            ("hud-6-problem-no-model", .problem(ProblemText.noVoiceModel())),
            ("hud-7-notice", .notice("Didn’t catch that", detail: "Hold fn + ⌃ while you speak.")),
        ]
        var n = 0
        for (name, state) in states {
            let hud = HUDView()
            hud.solidBackground = true
            hud.show(state)
            if case .listening = state { hud.showSampleLevel() }
            if snapshot(floating: hud, appearance: appearance, to: dir.appendingPathComponent("\(name)-\(suffix).png")) { n += 1 }
        }
        // Acting on a long request: which model is at work, and the plan as a checklist (✓ done,
        // ● now, ○ next, five at most, the rest folded); then the planner asked again after a
        // pop-up, with the revised plan; then the first planning call.
        do {
            let hud = HUDView()
            hud.solidBackground = true
            hud.show(.acting(step: "Clicking “humanity_v1.mp4”", heard: "open my trash can and delete only video files"))
            hud.setRole(ModelRoleNote(role: .clicker, model: "Muse Glimmer", reason: nil))
            hud.setPlan(PlanProgress(steps: ["Open the Trash from the Dock", "Sort the files by kind", "Select humanity_v1.mp4",
                                             "Add the other videos to the selection", "Choose Delete Immediately",
                                             "Confirm the delete", "Check that only videos are gone"], current: 2))
            if let picture = fakeAIView() { hud.setAIView(picture) }
            if snapshot(floating: hud, appearance: appearance, to: dir.appendingPathComponent("hud-3d-acting-plan-\(suffix).png")) { n += 1 }

            // No steps from the brain: what was done so far, ticked.
            let trail = HUDView()
            trail.solidBackground = true
            trail.show(.acting(step: "Typing “Hello Dana”", heard: "open mail and write hello Dana"))
            trail.setPlan(PlanProgress(steps: ["Opening Mail", "Pressing ⌘N"], current: 2, trail: true))
            if snapshot(floating: trail, appearance: appearance, to: dir.appendingPathComponent("hud-3h-acting-trail-\(suffix).png")) { n += 1 }

            let hud2 = HUDView()
            hud2.solidBackground = true
            hud2.show(.acting(step: "Deciding what to do", heard: "open my trash can and delete only video files"))
            hud2.setRole(ModelRoleNote(role: .planner, model: "Muse Glimmer", reason: ModelRoleNote.plainReason("popup")))
            hud2.setPlan(PlanProgress(steps: ["Open the Trash from the Dock", "Click Cancel on the pop-up",
                                              "Select the video files", "Delete them immediately"], current: 1))
            if snapshot(floating: hud2, appearance: appearance, to: dir.appendingPathComponent("hud-3e-acting-interrupted-\(suffix).png")) { n += 1 }

            let hud3 = HUDView()
            hud3.solidBackground = true
            hud3.show(.acting(step: "Planning the steps", heard: "open my trash can and delete only video files"))
            hud3.setRole(ModelRoleNote(role: .planner, model: "Muse Glimmer", reason: nil))
            if snapshot(floating: hud3, appearance: appearance, to: dir.appendingPathComponent("hud-3f-acting-planning-\(suffix).png")) { n += 1 }
        }
        // Acting while the AI looks at a window: the picture row, with the AI cursor on it,
        // then a wide window (letterboxed) whose app is unknown.
        if let picture = fakeAIView() {
            let hud = HUDView()
            hud.solidBackground = true
            hud.show(.acting(step: "Pressing “trial video”", heard: "open my Instagram, see my latest trial video, what are its views"))
            hud.setAIView(picture)
            if snapshot(floating: hud, appearance: appearance, to: dir.appendingPathComponent("hud-3b-acting-viewing-\(suffix).png")) { n += 1 }
            var wide = picture
            wide.frame = CGRect(x: 0, y: 25, width: 1800, height: 700)
            wide.appName = nil
            wide.target = nil
            if let image = fakeWindowImage(width: 1800, height: 700) { wide.image = image }
            hud.setAIView(wide)
            if snapshot(floating: hud, appearance: appearance, to: dir.appendingPathComponent("hud-3c-acting-viewing-wide-\(suffix).png")) { n += 1 }
        }
        return n
    }

    // MARK: - Files under an answer or a question (FileRows.swift)

    /// Made-up files; nothing on the disk is looked at.
    static func sampleFile(_ path: String, days: Double, bytes: Int64 = -1, folder: Bool = false, inside: String? = nil) -> FoundFile {
        FoundFile(path: NSHomeDirectory() + "/" + path, isFolder: folder, changed: Date().timeIntervalSince1970 - days * 86_400, bytes: bytes, inside: inside)
    }

    static func fileStates() -> [(String, HUDState)] {
        let leases = [
            sampleFile("Documents/Lease 2026.pdf", days: 0, bytes: 482_113),
            sampleFile("Documents/Old papers/Lease 2025 signed.pdf", days: 1, bytes: 1_204_992),
            sampleFile("Downloads/lease-draft.docx", days: 39, bytes: 38_400),
        ]
        let many = [
            sampleFile("Desktop/Budget.numbers", days: 2, bytes: 212_000),
            sampleFile("Documents/Travel/Packing list.txt", days: 3, bytes: 1_200),
            sampleFile("Documents/Kitchen plan.key", days: 5, bytes: 18_400_000),
            sampleFile("Documents/Garden", days: 9, folder: true),
            sampleFile("Movies/Kitchen walkthrough.mov", days: 12, bytes: 1_840_000_000),
            sampleFile("Pictures/Tiles.png", days: 20, bytes: 3_100_000),
            sampleFile("Downloads/Offer for the kitchen.pdf", days: 31, bytes: 96_000),
            sampleFile("Documents/Kitchen costs.xlsx", days: 400, bytes: 44_000),
        ]
        let long = [
            sampleFile("Documents/Projects/Harbour bridge/Reports/2026/Final versions for the committee/Harbour_bridge_quarterly_progress_report_with_all_appendices_v12_really_final (3).pdf", days: 700, bytes: 128_000_000),
            sampleFile("Downloads/Supercalifragilisticexpialidocious.pages", days: 0, bytes: 9),
            sampleFile("a.c", days: 4000, bytes: 0),
        ]
        let scripts = [
            sampleFile("Documents/عقد الإيجار ٢٠٢٦.pdf", days: 6, bytes: 512_000),
            sampleFile("Documents/מסמכים/חוזה.docx", days: 8, bytes: 40_000),
            sampleFile("Desktop/🎂 Birthday 🎉 plan 👨‍👩‍👧‍👦.txt", days: 1, bytes: 2_048),
            sampleFile("Documents/請求書/契約書の写し 2026年11月.pdf", days: 39, bytes: 77_000),
        ]
        let read = sampleFile("Documents/Lease 2026.pdf", days: 21, bytes: 482_113,
                              inside: "… between the parties named above. The tenant pays a monthly rent of $1,450, due on the first day of each month, by bank …")
        // Two files of one name, and one that was made in the month that was asked for but changed since.
        let twins = [
            sampleFile("Documents/Clients/Ann/Invoices/Invoice 07.pdf", days: 3, bytes: 48_000),
            sampleFile("Documents/Clients/Old/Invoices/Invoice 07.pdf", days: 40, bytes: 51_000),
        ]
        var made = sampleFile("Documents/Garden plan.pages", days: 0, bytes: 77_000)
        made.made = Date().timeIntervalSince1970 - 41 * 86_400
        made.madeThen = true
        let german = sampleFile("Documents/Verträge/Kraftfahrzeughaftpflichtversicherungsbedingungen Änderungsvereinbarung.pdf", days: 12, bytes: 912_000)
        let notes = sampleFile("Documents/Trip notes.txt", days: 2, bytes: 2_100,
                               inside: "… the dentist moved the appointment to January 6 at 10 …")
        let offer = "Should I put January 6 in the calendar?"
        let scans = (1...24).map { sampleFile("Documents/Scans/Scan \($0).pdf", days: Double($0), bytes: Int64($0) * 31_000) }
        return [
            ("hud-9-files-question", .question("Which one do you mean?", heard: "open my lease", files: FileList(files: leases))),
            ("hud-9b-files-many", .done(summary: "20 files from the last month have “kitchen” in them or near them.", heard: "show me the kitchen files from last month",
                                        files: FileList(files: many, more: 12))),
            ("hud-9c-file-one", .done(summary: "Opened it.", heard: "open my lease", files: FileList(files: [leases[0]]))),
            ("hud-9d-file-one-question", .question("There is no “lease contract”. Did you mean this one?", heard: "open the lease contract", files: FileList(files: [leases[1]]))),
            ("hud-9e-files-long-names", .question("I found three. Which one?", heard: "open the report", files: FileList(files: long))),
            ("hud-9f-files-scripts", .question("Which one do you mean?", heard: "افتح عقد الإيجار", files: FileList(files: scripts))),
            ("hud-9g-file-inside", .done(summary: "Your rent is $1,450 a month, due on the first.", heard: "how much is my rent", files: FileList(files: [read]))),
            ("hud-9h-files-inside", .question("Two files talk about rent. Which one?", heard: "find the file about rent", files: FileList(files: [read, leases[1]], more: 1))),
            ("hud-9i-files-long-answer", .done(summary: UIRenderer.longReply, heard: "what does my lease say about leaving early", files: FileList(files: [read]))),
            ("hud-9j-files-very-long-answer", .done(summary: (1...4).map { _ in UIRenderer.longReply }.joined(separator: "\n"), heard: "compare my leases", files: FileList(files: many, more: 1))),
            ("hud-9l-answer-offer", .question(offer, heard: "when is my dentist appointment", files: FileList(files: [notes]),
                                              answer: "Your dentist appointment is on January 6 at 10 in the morning.")),
            ("hud-9m-long-answer-offer", .question(offer, heard: "what do my trip notes say", files: FileList(files: [notes]), answer: UIRenderer.longReply)),
            ("hud-9n-very-long-answer-offer", .question("Soll ich den Termin am 6. Januar in den Kalender eintragen und danach die Werkstatt anrufen?", heard: "fass die Unterlagen zusammen",
                                                        files: FileList(files: [german]), answer: (1...4).map { _ in UIRenderer.longReply }.joined(separator: "\n"))),
            ("hud-9o-files-24", .question("Which one do you mean?", heard: "open the scan", files: FileList(files: scans))),
            ("hud-9p-files-twins", .question("Which one do you mean?", heard: "open invoice 7", files: FileList(files: twins))),
            ("hud-9q-file-made", .done(summary: "This one was made in the week of November 9.", heard: "find the file from the second week of November", files: FileList(files: [made]))),
            ("hud-9r-file-german", .question("Meinst du diese Datei?", heard: "öffne die Versicherungsbedingungen", files: FileList(files: [german]))),
        ]
    }

    static func renderFiles(_ dir: URL, suffix: String, appearance: NSAppearance) -> Int {
        FileIcons.atOnce = true
        PressableRow.alwaysShowsFocus = true
        defer { FileIcons.atOnce = false; PressableRow.alwaysShowsFocus = false }
        var n = 0
        for (name, state) in fileStates() {
            let hud = HUDView()
            hud.solidBackground = true
            hud.show(state)
            if snapshot(floating: hud, appearance: appearance, to: dir.appendingPathComponent("\(name)-\(suffix).png")) { n += 1 }
        }
        // The rows as the pointer and the keyboard leave them: under the pointer, still meant, with the keyboard.
        let hud = HUDView()
        hud.solidBackground = true
        hud.show(fileStates()[0].1)
        if let rows = hud.fileRows?.rows, rows.count == 3 {
            rows[0].hovering = true
            rows[1].meant = true
            rows[2].focused = true
        }
        if snapshot(floating: hud, appearance: appearance, to: dir.appendingPathComponent("hud-9k-files-states-\(suffix).png")) { n += 1 }
        return n
    }

    /// A made-up browser window, sent through the real JPEG → thumbnail path.
    static func fakeAIView() -> AIViewPicture? {
        guard let full = fakeWindowImage(width: 1280, height: 800) else { return nil }
        let rep = NSBitmapImageRep(cgImage: full)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7]),
              let thumb = AIViewFeed.thumbnail(jpeg) else { return nil }
        let frame = CGRect(x: 120, y: 60, width: 1280, height: 800)
        // The AI cursor on the second post of the grid.
        let target = CGPoint(x: frame.minX + frame.width * 0.5, y: frame.minY + frame.height * 0.64)
        return AIViewPicture(image: thumb, frame: frame, appName: "Microsoft Edge", target: target, receivedAt: nowMillis(),
                             modelName: "Muse Glimmer")
    }

    /// A light browser page: tab strip, toolbar with an address field, a profile header and a
    /// grid of posts. Drawn in CG (y up).
    static func fakeWindowImage(width: Int, height: Int) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        func fill(_ r: CGRect, _ gray: CGFloat, _ color: (CGFloat, CGFloat, CGFloat)? = nil) {
            if let c = color { ctx.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1) }
            else { ctx.setFillColor(gray: gray, alpha: 1) }
            ctx.fill(r)
        }
        fill(CGRect(x: 0, y: 0, width: w, height: h), 1)
        fill(CGRect(x: 0, y: h - 44, width: w, height: 44), 0.86)                    // tab strip
        fill(CGRect(x: 90, y: h - 40, width: 260, height: 36), 0.97)                  // active tab
        fill(CGRect(x: 0, y: h - 92, width: w, height: 48), 0.97)                     // toolbar
        let field = CGRect(x: 150, y: h - 84, width: w - 300, height: 32)
        ctx.setFillColor(gray: 0.9, alpha: 1)
        ctx.addPath(CGPath(roundedRect: field, cornerWidth: 16, cornerHeight: 16, transform: nil)); ctx.fillPath()
        fill(CGRect(x: 0, y: h - 93, width: w, height: 1), 0.8)
        // Profile header: avatar and three lines of text.
        let cx = w * 0.32, top = h - 140
        ctx.setFillColor(red: 0.93, green: 0.55, blue: 0.35, alpha: 1)
        ctx.fillEllipse(in: CGRect(x: cx - 60, y: top - 120, width: 120, height: 120))
        fill(CGRect(x: cx + 100, y: top - 40, width: 240, height: 22), 0.2)
        fill(CGRect(x: cx + 100, y: top - 76, width: 320, height: 14), 0.55)
        fill(CGRect(x: cx + 100, y: top - 100, width: 280, height: 14), 0.55)
        // Grid of posts, 3 across.
        let gridW = min(w * 0.6, 900), gx = (w - gridW) / 2, cell = (gridW - 8) / 3
        let colors: [(CGFloat, CGFloat, CGFloat)] = [(0.35, 0.45, 0.6), (0.75, 0.62, 0.5), (0.45, 0.6, 0.5),
                                                     (0.6, 0.4, 0.45), (0.3, 0.35, 0.4), (0.7, 0.7, 0.55)]
        var y = top - 160 - cell
        var i = 0
        while y > -cell, i < 9 {
            for col in 0..<3 {
                fill(CGRect(x: gx + CGFloat(col) * (cell + 4), y: y, width: cell, height: cell), 0, colors[(i + col) % colors.count])
            }
            y -= cell + 4
            i += 3
        }
        return ctx.makeImage()
    }

    private static func renderCommandPanel(_ dir: URL, suffix: String, appearance: NSAppearance) -> Int {
        let c = CommandPanelController()
        c.buildContent(solid: true)
        guard let content = c.panel.contentView else { return 0 }
        content.translatesAutoresizingMaskIntoConstraints = false
        content.removeFromSuperview()
        let holder = NSView()
        holder.translatesAutoresizingMaskIntoConstraints = false
        UI.pin(content, in: holder)
        NSLayoutConstraint.activate([
            holder.widthAnchor.constraint(equalToConstant: CommandPanelController.width),
            holder.heightAnchor.constraint(equalToConstant: CommandPanelController.height),
        ])
        var n = 0
        if snapshot(floating: holder, appearance: appearance, to: dir.appendingPathComponent("command-panel-\(suffix).png")) { n += 1 }
        c.field.stringValue = "open youtube.com and search for lofi"
        if snapshot(floating: holder, appearance: appearance, to: dir.appendingPathComponent("command-panel-typed-\(suffix).png")) { n += 1 }
        return n
    }

    // MARK: - Capture

    /// Captures a whole window including its title bar and toolbar.
    private static func snapshot(window: NSWindow, to url: URL) -> Bool {
        guard let content = window.contentView else { return false }
        content.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let view = content.superview ?? content   // the frame view: title bar + toolbar + content
        view.layoutSubtreeIfNeeded()
        return write(view: view, to: url)
    }

    /// Captures a floating view (HUD, Command panel) over a plain desktop-like backdrop.
    private static func snapshot(floating view: NSView, appearance: NSAppearance, to url: URL) -> Bool {
        let backdrop = BackdropView()
        backdrop.appearance = appearance
        backdrop.addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 32),
            view.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -32),
            view.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 32),
            view.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -32),
        ])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        // NSWindow releases itself on close() by default; with ARC also releasing it that
        // was an over-release that crashed --render-ui at exit (autorelease pool pop).
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = backdrop
        backdrop.layoutSubtreeIfNeeded()
        let size = backdrop.fittingSize
        window.setContentSize(size)
        backdrop.layoutSubtreeIfNeeded()
        let ok = write(view: backdrop, to: url)
        view.removeFromSuperview()
        window.close()
        return ok
    }

    private static func write(view: NSView, to url: URL) -> Bool {
        guard view.bounds.width > 0, view.bounds.height > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            Log.error("render: empty view for \(url.lastPathComponent)", "render")
            return false
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        do {
            try png.write(to: url)
            return true
        } catch {
            Log.error("render: \(error.localizedDescription)", "render")
            return false
        }
    }
}

/// A neutral "desktop" behind the HUD captures, with a hint of a window to show contrast.
private final class BackdropView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (dark ? NSColor(calibratedRed: 0.13, green: 0.14, blue: 0.17, alpha: 1)
              : NSColor(calibratedRed: 0.84, green: 0.86, blue: 0.9, alpha: 1)).setFill()
        bounds.fill()
    }
}

// MARK: - Fakes

final class FakePermissions: PermissionChecking {
    var states: [Permission: PermissionState] = [
        .microphone: .granted, .accessibility: .denied, .screenRecording: .notDetermined, .speechRecognition: .notDetermined,
    ]
    func allGranted() { for p in Permission.allCases { states[p] = .granted } }
    func state(_ p: Permission) -> PermissionState { states[p] ?? .notDetermined }
    func request(_ p: Permission, completion: @escaping (PermissionState) -> Void) { completion(state(p)) }
    func openSettings(for p: Permission) {}
}

final class FakeModel: AppModel {
    let store = ModelStore()
    let settings: Settings
    let fakePermissions = FakePermissions()
    var permissions: PermissionChecking { fakePermissions }

    init(suite: String) {
        settings = Settings(defaults: UserDefaults(suiteName: suite))
        store.memory = 48 << 30
        store.catalog = FakeModel.catalog
        store.speechScan = .done
        store.llmScan = .done
        store.talkKeyName = "fn + ⌃"
        store.talkHint = "Hold fn + ⌃ to talk"
        store.handsFreeAvailable = true
        store.voicePack = .init(phase: .ready, total: FakeModel.voicePackBytes)
    }

    /// What the voice engine's download is in the renders (the real size comes from VoicePackPin).
    static let voicePackBytes: Int64 = 45_200_000

    static let catalog: [SpeechDownloadOption] = [
        SpeechDownloadOption(id: "parakeet-110m-q4", name: "Parakeet Small", family: "parakeet",
                             url: URL(string: "https://huggingface.co/handy-computer/parakeet-tdt_ctc-110m-gguf/resolve/main/parakeet-tdt_ctc-110m-Q4_K_M.gguf")!,
                             fileName: "parakeet-tdt_ctc-110m-Q4_K_M.gguf", sizeBytes: 90_000_000, sha256: nil,
                             blurb: "English. Fast and accurate", recommended: true),
        SpeechDownloadOption(id: "whisper-small-q4", name: "Whisper Small", family: "whisper",
                             url: URL(string: "https://huggingface.co/handy-computer/whisper-small-gguf/resolve/main/whisper-small-Q4_K_M.gguf")!,
                             fileName: "whisper-small-Q4_K_M.gguf", sizeBytes: 171_600_000, sha256: nil,
                             blurb: "99 languages", recommended: false),
        SpeechDownloadOption(id: "moonshine-tiny-q8", name: "Moonshine Tiny", family: "moonshine",
                             url: URL(string: "https://huggingface.co/handy-computer/moonshine-tiny-gguf/resolve/main/moonshine-tiny-Q8_0.gguf")!,
                             fileName: "moonshine-tiny-Q8_0.gguf", sizeBytes: 35_500_000, sha256: nil,
                             blurb: "English. The smallest", recommended: false),
        SpeechDownloadOption(id: "parakeet-0.6b-v2-q4", name: "Parakeet Best", family: "parakeet",
                             url: URL(string: "https://huggingface.co/handy-computer/parakeet-tdt-0.6b-v2-gguf/resolve/main/parakeet-tdt-0.6b-v2-Q4_K_M.gguf")!,
                             fileName: "parakeet-tdt-0.6b-v2-Q4_K_M.gguf", sizeBytes: 475_500_000, sha256: nil,
                             blurb: "English. The most accurate", recommended: false),
    ]

    func fillSpeechFound() {
        let parakeet = SpeechModelInfo(id: "/Users/me/Library/Application Support/hex/models/parakeet-unified-en-0.6b-Q8_0.gguf",
                                       name: "Parakeet 0.6B unified (English)", family: "parakeet",
                                       path: "/Users/me/Library/Application Support/hex/models/parakeet-unified-en-0.6b-Q8_0.gguf",
                                       sizeBytes: 690_000_000, format: .gguf, source: "Hex app", runnable: true, englishOnly: true)
        let whisper = SpeechModelInfo(id: "/Users/me/.cache/whisper/ggml-base.en.bin", name: "Whisper base (English)",
                                      family: "whisper", path: "/Users/me/.cache/whisper/ggml-base.en.bin",
                                      sizeBytes: 147_900_000, format: .ggmlBin, source: "whisper.cpp cache", runnable: true, englishOnly: true)
        let onnx = SpeechModelInfo(id: "/Users/me/Library/Application Support/com.pais.handy/models/parakeet-v3",
                                   name: "Parakeet V3 (ONNX)", family: "parakeet",
                                   path: "/Users/me/Library/Application Support/com.pais.handy/models/parakeet-v3",
                                   sizeBytes: 670_000_000, format: .onnx, source: "Handy app", runnable: false,
                                   note: "An ONNX model. VeloDive can't run this format; download Parakeet Small instead.")
        let apple = SpeechModelInfo(id: "apple:en-US", name: "Apple Speech (built in)", family: "apple", path: "",
                                    sizeBytes: 0, format: .appleBuiltIn, source: "macOS", runnable: true)
        store.speechModels = [parakeet, whisper, onnx]
        store.appleModel = apple
        store.activeSpeech = parakeet
        store.engineState = .ready
    }

    func fillSpeechNothingDownloading() {
        store.speechModels = []
        store.appleModel = nil
        store.activeSpeech = nil
        store.engineState = .none
        store.download = ModelStore.Download(option: FakeModel.catalog[0], fraction: 0.42,
                                             received: 37_800_000, total: 90_000_000)
    }

    private static let ollama = "http://127.0.0.1:11434"

    static let guiOwl = LLMModelInfo(server: .ollama, baseURL: ollama, name: "hf.co/mradermacher/GUI-Owl-1.5-4B-Instruct-GGUF:Q4_K_M",
                                     sizeBytes: 2_950_000_000, vision: true, tools: false, loaded: true, parameterSize: "4.0B")
    static let qwen35 = LLMModelInfo(server: .ollama, baseURL: ollama, name: "qwen3.5:4b", sizeBytes: 3_300_000_000,
                                     vision: true, tools: true, loaded: true, parameterSize: "4.7B")
    /// The default brain (the name kept so the renders' code reads the same): Muse Glimmer 1.5 on llama-server.
    static let qwen4 = LLMModelInfo(server: .llamaCpp, baseURL: "http://127.0.0.1:9931", name: "muse-glimmer-1.5-30b",
                                    sizeBytes: 17_350_567_200, vision: true, tools: true, loaded: true, parameterSize: "30B")
    static let llama = LLMModelInfo(server: .ollama, baseURL: ollama, name: "llama3.2:3b", sizeBytes: 2_000_000_000,
                                    vision: false, tools: true, loaded: false, parameterSize: "3.2B")
    static let runningOllama = LLMServerStatus(kind: .ollama, baseURL: ollama, running: true, installedAppPath: "/Applications/Ollama.app")

    /// The download in the middle: Qwen3.5-4B at 45 %.
    static let qwenPull = ModelStore.Pull(tag: "qwen3.5:4b", name: "Qwen3.5-4B", status: "Downloading 1.5 GB of 3.3 GB",
                                          fraction: 0.45, finished: false, error: nil)
    /// A download that stopped, with Ollama's long reason.
    static let failedPull = ModelStore.Pull(tag: "hf.co/mradermacher/UI-TARS-1.5-7B-GGUF:Q4_K_M", name: "UI-TARS-1.5-7B",
                                            status: "Downloading", fraction: 0.2, finished: false,
                                            error: "Ollama couldn't find a model called hf.co/mradermacher/UI-TARS-1.5-7B-GGUF:Q4_K_M.")

    private func fillStats() {
        store.modelStats = [
            FakeModel.guiOwl.name: ModelRunStats(runs: 12, worked: 10, failed: 2, steps: 30, stepMillis: 42_000),
            FakeModel.qwen4.name: ModelRunStats(runs: 5, worked: 4, failed: 1, steps: 12, stepMillis: 30_600),
        ]
        store.roleStats = [
            ModelRunStats.roleKey(.clicker, FakeModel.guiOwl.name): ModelRunStats(runs: 12, worked: 10, failed: 2, steps: 30, stepMillis: 42_000),
            ModelRunStats.roleKey(.planner, FakeModel.qwen4.name): ModelRunStats(runs: 5, worked: 4, failed: 1, steps: 6, stepMillis: 12_600),
            ModelRunStats.roleKey(.clicker, FakeModel.qwen4.name): ModelRunStats(runs: 1, worked: 0, failed: 1, steps: 3, stepMillis: 9_900),
        ]
    }

    /// qwen4 plans, GUI-Owl (the default) clicks, Qwen3.5-4B downloading, a text model also here.
    func fillBrainFound() {
        store.llmReport = LLMScanReport(
            servers: [FakeModel.runningOllama],
            models: [FakeModel.guiOwl, FakeModel.qwen4, FakeModel.llama],
            bestPlanner: FakeModel.qwen4, bestVision: FakeModel.qwen4, suggestions: [])
        store.planner = FakeModel.qwen4      // the big model plans
        store.vision = FakeModel.guiOwl      // the small, fast one clicks
        store.pull = FakeModel.qwenPull
        store.localModels = [.glimmer, .kinglet]
        store.switchNote = nil
        fillStats()
    }

    /// Right after Qwen3.5-4B finished downloading: it clicks now (qwen4 still plans) and VeloDive says so.
    func fillBrainSwitched() {
        store.llmReport = LLMScanReport(
            servers: [FakeModel.runningOllama],
            models: [FakeModel.guiOwl, FakeModel.qwen35, FakeModel.qwen4],
            bestPlanner: FakeModel.qwen4, bestVision: FakeModel.qwen4, suggestions: [])
        store.planner = FakeModel.qwen4
        store.vision = FakeModel.qwen35
        store.pull = nil
        store.switchNote = "Now clicking with Qwen3.5-4B"
        fillStats()
    }

    private static let suggestion = VisionSuggestion(name: "Qwen3.5 4B", ollamaTag: "qwen3.5:4b", sizeBytes: 3_300_000_000,
                                                     why: "Fast on Apple silicon with 16 GB or more")

    /// Nothing that can see yet; `pulling`: GUI-Owl (the default) is on its way.
    func fillBrainSuggest(pulling: Bool) {
        store.llmReport = LLMScanReport(
            servers: [FakeModel.runningOllama],
            models: [FakeModel.llama], bestPlanner: FakeModel.llama, bestVision: nil, suggestions: [FakeModel.suggestion])
        store.planner = FakeModel.llama
        store.vision = nil
        store.switchNote = nil
        store.modelStats = [:]
        store.pull = pulling
            ? ModelStore.Pull(tag: ModelChoice.builtIn[0].ollamaTag, name: "GUI-Owl-1.5-4B",
                              status: "Downloading 1.1 GB of 3.0 GB", fraction: 0.37, finished: false, error: nil)
            : nil
    }

    func fillBrainStopped() {
        store.llmReport = LLMScanReport(
            servers: [LLMServerStatus(kind: .ollama, baseURL: FakeModel.ollama, running: false, installedAppPath: "/Applications/Ollama.app")],
            models: [], bestPlanner: nil, bestVision: nil, suggestions: [FakeModel.suggestion])
        store.planner = nil
        store.vision = nil
        store.pull = nil
        store.switchNote = nil
    }

    func fillBrainNothing() {
        store.llmReport = LLMScanReport(
            servers: [LLMServerStatus(kind: .ollama, baseURL: FakeModel.ollama, running: false, installedAppPath: nil)],
            models: [], bestPlanner: nil, bestVision: nil, suggestions: [FakeModel.suggestion])
        store.planner = nil
        store.vision = nil
        store.pull = nil
    }

    // Actions do nothing in a render.
    func useSpeechModel(_ model: SpeechModelInfo) {}
    func startDownload(_ option: SpeechDownloadOption) {}
    func cancelDownload() {}
    func rescanSpeechModels() {}
    func useLLMs(planner: LLMModelInfo?, vision: LLMModelInfo?) {}
    func useModel(_ model: LLMModelInfo) {}
    func useModel(_ model: LLMModelInfo, for role: ModelRole) {}
    func rescanLLMs() {}
    func downloadAndUse(_ choice: ModelChoice, for role: ModelRole) {}
    func useForEverything(_ model: LLMModelInfo) {}
    func downloadAndUseForEverything(_ choice: ModelChoice) {}
    func downloadOnly(_ choice: ModelChoice) {}
    func installLocalModel(_ model: LocalModel) {}
    func cancelLocalModelInstall(_ model: LocalModel) {}
    func useGlimmer() {}
    func setQuickPicks(_ on: Bool) { settings.quickPicks = on }
    func useReplyVoice(_ voice: String) {}
    func playVoiceSample(_ voice: String) {}
    var voiceLevel: Float { 0.7 }
    var teachLevel: Float { 0.6 }
    var teachHeard: String { "Open YouTube and play some calm music while I work on my project. Search for the weather" }
    func chooseSpeechModelFile() {}
    func downloadSpeechModel(from link: String) {}
    func stopSpeaking() {}
    func cancelPull() {}
    func startOllama() {}
    func requestPermission(_ p: Permission) {}
    func openPermissionSettings(_ p: Permission) {}
    func talkKeysChanged() {}
    func setTalkKeysPaused(_ paused: Bool) {}
    func finishOnboarding() {}
    func showCommandPanel() {}
    var memoryStatus: String { "Remembers 12 recent requests, a summary of 30 older ones and 2 facts you asked it to keep." }
    func showMemory() {}
    func forgetMemory() {}
    func startTeachingVoice() { store.voiceTeaching = true }
    func finishTeachingVoice() { store.voiceTeaching = false }
    func forgetVoice() {}
    func downloadVoicePack() {}
    func cancelVoicePackDownload() {}
    var cloud: [CloudProvider: CloudStatus] = [:]
    func cloudStatus(_ provider: CloudProvider) -> CloudStatus? {
        return cloud[provider] ?? CloudStatus(provider: provider, connected: false, account: nil, models: [])
    }
    func cloudName(_ model: LLMModelInfo) -> String { model.name }
    func connectChatGPT(differentAccount: Bool) {}
    func askForCloudKey(_ provider: CloudProvider) {}
    func addCloudKey(_ key: String, for provider: CloudProvider) {}
    func cancelCloudConnect() {}
    func disconnectCloud(_ provider: CloudProvider) {}
    func useCloud(_ provider: CloudProvider) {}
    var mode: BrainMode = .local
    var brainMode: BrainMode { mode }
    func setBrainMode(_ mode: BrainMode) { self.mode = mode }
    func chooseCloudModel(_ provider: CloudProvider) {}
}
