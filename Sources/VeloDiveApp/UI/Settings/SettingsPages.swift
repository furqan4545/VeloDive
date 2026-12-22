// Settings' own pages, one topic each, built from SettingsKit's groups and rows. Listening,
// Voice, AI Model and Permissions reuse the setup window's pages, so both windows look and act
// the same. Each page rebuilds from the shared store when something changes (SectionView).

import AppKit
import VeloDiveShared

// MARK: - General

final class GeneralSettingsPage: OnboardingPage {
    private var refusal: String?
    private var updateObserver: NSObjectProtocol?

    override init(model: AppModel, width: CGFloat) {
        super.init(model: model, width: width)
        // The Updates rows follow the updater (checking, an update found, the last check's time).
        updateObserver = NotificationCenter.default.addObserver(forName: Updater.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        }
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    deinit {
        if let o = updateObserver { NotificationCenter.default.removeObserver(o) }
    }

    override func signature() -> String {
        let st = model.settings
        return "\(st.hotKeyCode)#\(st.hotKeyModifiers)#\(st.showHUD)#\(st.defaults.array(forKey: HUDController.positionKey) != nil)#\(model.store.hotKeyProblems.joined())#\(model.store.hotKeyNotes.joined())#\(refusal ?? "")"
            + "#\(st.checkForUpdatesAutomatically)#\(Updater.shared.signature)"
    }

    override func build() -> [NSView] {
        let st = model.settings
        let combo = KeyCombo(keyCode: UInt32(st.hotKeyCode), carbonModifiers: UInt32(st.hotKeyModifiers))
        let textWidth = width - Space.l * 2 - 34 - Space.m - 150 - Space.m

        // Talk: one key, held while you speak.
        let rec = ShortcutRecorderButton(combo: combo)
        rec.onChange = { [weak self] c in
            guard let self = self else { return }
            self.refusal = nil
            self.model.settings.hotKeyCode = Int(c.keyCode)
            self.model.settings.hotKeyModifiers = Int(c.carbonModifiers)
            self.model.talkKeysChanged()
            self.refresh(force: true)
        }
        rec.onRecordingChanged = { [weak self] recording in self?.model.setTalkKeysPaused(recording) }
        rec.onRefused = { [weak self] why in self?.refusal = why; self?.refresh(force: true) }
        let reset = SettingsUI.button("Default", enabled: combo != KeyCombo.talkDefault) { [weak self] in
            guard let self = self else { return }
            self.model.settings.hotKeyCode = Int(KeyCombo.talkDefault.keyCode)
            self.model.settings.hotKeyModifiers = Int(KeyCombo.talkDefault.carbonModifiers)
            self.model.talkKeysChanged()
            self.refresh(force: true)
        }
        reset.setAccessibilityLabel("Use the default shortcut")
        var shortcutLines: [NSView] = []
        if let r = refusal { shortcutLines.append(Glass.note(r, warning: true, width: textWidth)) }
        for p in model.store.hotKeyProblems {
            shortcutLines.append(Glass.note(p.replacingOccurrences(of: " in Settings › General", with: ""), warning: true, width: textWidth))
        }
        for n in model.store.hotKeyNotes { shortcutLines.append(Glass.note(n, width: textWidth)) }
        let shortcut = Glass.row(symbol: "mic.fill", title: "Hold to Talk",
                                 subtitle: "Hold it, speak, let go to send. Click it to pick other keys, for example if your keyboard has no fn key.",
                                 lines: shortcutLines, accessory: UI.hstack([rec, reset], spacing: Space.s), width: width)

        // Keys
        let keys: [(String, String, String)] = [
            ("keyboard", "Type a command", KeyCombo.commandPanel.display),
            ("ear", "Hands-free listening on or off", KeyCombo.handsFree.display),
            ("stop.circle", "Stop whatever VeloDive is doing", "Esc Esc"),
        ]
        let keyRows = keys.map { k in
            Glass.row(symbol: k.0, title: k.1, subtitle: nil, accessory: KeycapView(k.2), width: width)
        }

        let hud = SettingsUI.switchRow(symbol: "capsule.inset.filled", title: "Show the Listening Window",
                                       subtitle: "A small glass window with what VeloDive hears and does. Questions that need your answer always show.",
                                       isOn: st.showHUD, width: width) { [weak self] on in self?.model.settings.showHUD = on }
        let moved = st.defaults.array(forKey: HUDController.positionKey) != nil
        let place = Glass.row(symbol: "arrow.up.and.down.and.arrow.left.and.right", title: "Where It Sits",
                              subtitle: moved ? "Where you dragged it. Drag it again anytime." : "Bottom right of the screen. Drag it anywhere to move it.",
                              accessory: SettingsUI.button("Move Back", enabled: moved) { [weak self] in
                                  self?.model.settings.defaults.removeObject(forKey: HUDController.positionKey)
                                  self?.refresh(force: true)
                              }, width: width)

        // Updates: the automatic checks, and a check now (the same as Check for Updates… in the menus).
        let updater = Updater.shared
        let auto = SettingsUI.switchRow(symbol: "arrow.triangle.2.circlepath", title: "Check for Updates Automatically",
                                        subtitle: updater.isAvailable
                                            ? "VeloDive looks for a new version every hour and asks before installing it."
                                            : updater.environment.unavailableReason,
                                        isOn: st.checkForUpdatesAutomatically, enabled: updater.isAvailable,
                                        width: width) { [weak self] on in self?.model.settings.checkForUpdatesAutomatically = on }
        let checkNow = SettingsUI.button("Check Now", enabled: updater.isAvailable && updater.phase == .idle) {
            UpdateMenuTarget.shared.updater.check(manual: true)
        }
        checkNow.setAccessibilityLabel("Check for updates now")
        let installed = updater.environment.version
        let version = Glass.row(symbol: "arrow.down.circle", title: installed == "?" ? "VeloDive" : "VeloDive \(installed)",
                                subtitle: updater.isAvailable ? updater.statusLine() : nil,
                                accessory: checkNow, width: width)

        return SettingsUI.group("Talk", [shortcut], width: width)
            + SettingsUI.group("Keyboard Shortcuts", keyRows, width: width)
            + SettingsUI.group("Listening Window", [hud, place], width: width)
            + SettingsUI.group("Updates", [auto, version], width: width)
    }
}

// MARK: - Hands-free

final class HandsFreeSettingsPage: OnboardingPage, NSTextFieldDelegate {
    /// Kept across rebuilds so typing survives store changes.
    private let wake = GlassKeyField(placeholder: "Velo", width: 150, secure: false)
    /// Says plainly whether the wake word is on; updated as you type.
    private let wakeStatus = UI.hstack([], spacing: Space.xs, alignment: .centerY)
    /// Typing a wake word. Enter (or clicking away) locks it: the box becomes a sky chip with a
    /// check and a Change button, and no caret blinks.
    private var editingWake = false
    /// Only listen to my voice: the setup window's step (read-along teaching and all).
    private lazy var myVoice: OnboardingMyVoicePage = {
        let p = OnboardingMyVoicePage(model: model, width: width)
        p.showsPrimaryInline = true
        return p
    }()

    override init(model: AppModel, width: CGFloat) {
        super.init(model: model, width: width)
        wake.field.stringValue = model.settings.wakeWord
        wake.field.delegate = self
        wake.field.target = self
        wake.field.action = #selector(wakeEntered)
        wake.field.setAccessibilityLabel("Wake word")
        wake.field.setAccessibilityHelp("Hands-free acts only on phrases that start with this word. Leave it empty to act on everything you say.")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func signature() -> String {
        let st = model.settings, s = model.store
        return "\(st.handsFree)#\(s.handsFreeAvailable)#\(s.handsFreeListening)#\(st.voiceOnlyMine)#\(st.voiceStrictness.rawValue)#\(editingWake ? "editing" : st.wakeWord)"
            + "#\(st.voicePrintCount)#\(st.voicePrint != nil)#\(s.voiceTeaching)#\(s.voiceNote ?? "")#\(model.permissions.state(.microphone).rawValue)"
            + "#\(s.voicePack.key)"
    }

    override func build() -> [NSView] {
        let st = model.settings, s = model.store
        let available = s.handsFreeAvailable
        var status = "Say what you want and VeloDive acts when you pause. Say “stop listening” or press \(KeyCombo.handsFree.display) to turn it off."
        if !available {
            status = "Hands-free listening isn't available in this version of VeloDive."
        } else if st.handsFree && !s.handsFreeListening {
            status = model.permissions.state(.microphone) == .granted
                ? "Starting the mic…"
                : "Waiting for the microphone. Turn it on in Permissions."
        }
        let listen = SettingsUI.switchRow(symbol: "ear.fill", title: "Listen All the Time", subtitle: status,
                                          isOn: st.handsFree, enabled: available, width: width) { [weak self] on in
            self?.commitWakeWord()
            self?.model.settings.handsFree = on   // the controller starts or stops the mic
        }

        wake.removeFromSuperview()
        wake.field.isEnabled = available
        wake.alphaValue = available ? 1 : 0.5
        // The box always shows what's saved, except while you type in it.
        if !editingWake, wake.field.stringValue != st.wakeWord { wake.field.stringValue = st.wakeWord }
        wakeStatus.removeFromSuperview()
        updateWakeStatus()
        let saved = st.wakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let wakeAccessory: NSView
        if !editingWake && !saved.isEmpty {
            // Locked: the word as a sky chip with a check, and Change.
            let chip = GlassButton(saved, style: .chosen, small: true) { [weak self] in self?.editWake() }
            chip.showsCheck = true
            chip.setAccessibilityLabel("Wake word \(saved), saved")
            chip.setAccessibilityHelp("Click to change it.")
            let change = SettingsUI.button("Change", enabled: available) { [weak self] in self?.editWake() }
            wakeAccessory = UI.hstack([chip, change], spacing: Space.s)
        } else {
            wakeAccessory = wake
        }
        let wakeRow = Glass.row(symbol: "text.bubble", title: "Only Act When I Start With",
                                subtitle: "One or two words, like “Velo”, then press Return. Spelling doesn't matter: words that sound like it count. Leave it empty to act on everything you say.",
                                lines: [gap(2), wakeStatus], accessory: wakeAccessory, width: width)

        myVoice.removeFromSuperview()
        var out = SettingsUI.group("Listening", [listen, wakeRow], width: width)
            + [SettingsUI.heading("Only My Voice"), myVoice, gap(Space.m)]
        if st.voiceOnlyMine && st.voicePrint != nil && !s.voiceTeaching && s.voicePack.isReady {
            let detail: String
            switch st.voiceStrictness {
            case .loose: detail = "Lets your short or noisy phrases through more often; a similar voice may get through too."
            case .strict: detail = "Keeps similar voices out; now and then it may miss a short phrase of yours."
            default: detail = "A balance: your phrases get through, other voices stay out."
            }
            let match = SettingsUI.choiceRow(
                symbol: "slider.horizontal.3", title: "How Close a Match",
                options: Settings.VoiceStrictness.allCases.map { (id: $0.rawValue, title: $0.title) },
                selected: st.voiceStrictness.rawValue, detail: detail, width: width) { [weak self] id in
                    guard let self = self, let level = Settings.VoiceStrictness(rawValue: id) else { return }
                    self.model.settings.voiceStrictness = level
                    self.refresh(force: true)
                }
            out += SettingsUI.group(nil, [match], width: width)
        }
        return out
    }

    func controlTextDidBeginEditing(_ obj: Notification) { editingWake = true }
    func controlTextDidChange(_ obj: Notification) { editingWake = true; commitWakeWord() }
    func controlTextDidEndEditing(_ obj: Notification) { lockWake() }

    /// Return in the box: save and lock.
    @objc private func wakeEntered() {
        lockWake()
        window?.makeFirstResponder(nil)
    }

    private func lockWake() {
        commitWakeWord()
        guard editingWake else { return }
        editingWake = false
        let word = model.settings.wakeWord
        if !word.isEmpty { A11y.announce("Wake word \(word) saved") }
        DispatchQueue.main.async { [weak self] in self?.refresh(force: true) }
    }

    /// Change: back to the box, with the word selected.
    private func editWake() {
        editingWake = true
        refresh(force: true)
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let w = self.window else { return }
            w.makeFirstResponder(self.wake.field)
            self.wake.field.currentEditor()?.selectAll(nil)
        }
    }

    /// One or two words; stored as typed (matching ignores case and punctuation).
    private func commitWakeWord() {
        let word = String(wake.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        if word != model.settings.wakeWord { model.settings.wakeWord = word }
        updateWakeStatus()
    }

    /// "On: only acts on phrases that start with “velo”" / "Off: acts on everything you say".
    private func updateWakeStatus() {
        let st = model.settings
        let word = st.wakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let text: String, on: Bool
        if word.isEmpty {
            text = "Off: VeloDive acts on everything you say."
            on = false
        } else if !st.handsFree {
            text = "Saved: “\(word)”. It works when Listen All the Time is on."
            on = false
        } else {
            text = "On: VeloDive only acts when you start with “\(word)”."
            on = true
        }
        wakeStatus.arrangedSubviews.forEach { wakeStatus.removeArrangedSubview($0); $0.removeFromSuperview() }
        let status = Rows.status(text, glyph: on ? .check : .info, tint: on ? Palette.success : .secondaryLabelColor)
        wakeStatus.addArrangedSubview(status)
        wakeStatus.setAccessibilityLabel(text)
    }
}

// MARK: - Voice (talking back)

final class VoiceSettingsPage: OnboardingPage {
    private lazy var voices: OnboardingSpeakingPage = {
        let p = OnboardingSpeakingPage(model: model, width: width)
        p.showsPrimaryInline = true
        return p
    }()

    override func signature() -> String {
        "\(model.settings.talkBack)#\(model.settings.talkBackAcknowledge)#\(model.store.talkBackAvailable)#\(model.store.replyVoice ?? "")"
    }

    override func build() -> [NSView] {
        let s = model.store
        let speak = SettingsUI.switchRow(
            symbol: "speaker.wave.2.fill", title: "Speak Replies Out Loud",
            subtitle: s.talkBackAvailable ? "Talking or pressing the talk key stops it." : "Download VeloDive's voice below first.",
            isOn: model.settings.talkBack && s.talkBackAvailable, enabled: s.talkBackAvailable, width: width) { [weak self] on in
                self?.model.settings.talkBack = on
            }
        let speaking = model.settings.talkBack && s.talkBackAvailable
        let ack = SettingsUI.switchRow(
            symbol: "checkmark.bubble.fill", title: "Say “On It” Right Away",
            subtitle: "A short reply as soon as VeloDive takes a clear request. If it isn't sure what you mean, it asks you instead.",
            isOn: model.settings.talkBackAcknowledge && speaking, enabled: speaking, width: width) { [weak self] on in
                self?.model.settings.talkBackAcknowledge = on
            }
        voices.removeFromSuperview()
        return SettingsUI.group(nil, [speak, ack], width: width)
            + [SettingsUI.heading(s.talkBackAvailable ? "Voice" : "Download"), voices]
    }
}

// MARK: - Screen & actions

final class ScreenSettingsPage: OnboardingPage {
    override init(model: AppModel, width: CGFloat) {
        super.init(model: model, width: width)
        pollsPermissions = true   // the Screen Recording row follows System Settings live
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func signature() -> String {
        let st = model.settings
        return "\(st.screenScope.rawValue)#\(st.screenSharing.rawValue)#\(st.actMode.rawValue)#\(st.useVisionFallback)#\(model.permissions.state(.screenRecording).rawValue)"
    }

    override func build() -> [NSView] {
        let st = model.settings
        let allowed = model.permissions.state(.screenRecording) == .granted
        let recording = Glass.row(symbol: "rectangle.dashed.badge.record", title: "Screen Recording",
                                  subtitle: allowed ? "Allowed: the AI can see your screen." : "Off: the AI can't see your screen.",
                                  accessory: allowed ? Glass.done("Allowed")
                                      : SettingsUI.button("Turn On…", prominent: true) { [weak self] in self?.model.requestPermission(.screenRecording) },
                                  width: width)

        let sees = SettingsUI.choiceRow(
            symbol: "macwindow.on.rectangle", title: "What the AI Sees",
            options: [(id: "screen", title: "Whole Screen"), (id: "app", title: "One App")],
            selected: st.screenScope == .wholeScreen ? "screen" : "app",
            detail: st.screenScope == .wholeScreen
                ? "Recommended. The menu bar, the Dock and every app: it can click anything it sees, and apps it opens come to the front."
                : "Just the window of the app it's working in, even behind other windows.",
            width: width) { [weak self] id in
                self?.model.settings.screenScope = id == "screen" ? .wholeScreen : .appWindow
                self?.refresh(force: true)
            }
        let looks = SettingsUI.choiceRow(
            symbol: "eye", title: "How Often It Looks",
            options: [(id: "always", title: "Every Step"), (id: "needed", title: "When Needed")],
            selected: st.screenSharing == .always ? "always" : "needed",
            detail: st.screenSharing == .always
                ? "Recommended. A fresh picture before each step, so it sees pop-ups and checks its own work."
                : "Faster: a picture after clicks, keys and page changes, or when the AI asks for one.",
            width: width) { [weak self] id in
                self?.model.settings.screenSharing = id == "always" ? .always : .whenNeeded
                self?.refresh(force: true)
            }
        let vision = SettingsUI.switchRow(
            symbol: "viewfinder", title: "Look When Buttons Have No Names",
            subtitle: "In games, canvases and some web apps, the AI finds buttons in the picture instead.",
            isOn: st.useVisionFallback, width: width) { [weak self] on in self?.model.settings.useVisionFallback = on }

        let acts = SettingsUI.choiceRow(
            symbol: "cursorarrow.click.2", title: "How VeloDive Clicks and Types",
            options: [(id: "bg", title: "In the Background"), (id: "fg", title: "In the Foreground")],
            selected: st.actMode == .background ? "bg" : "fg",
            detail: st.actMode == .background
                ? "Your pointer stays where it is and you can keep working. When an app ignores that, it clicks with the real pointer for a moment and puts it back."
                : "Uses the real mouse and keyboard: most reliable in games and drawing apps. When you use the mouse or keyboard, it waits until you pause; it never stops. In hands-free mode it always works in the background.",
            width: width) { [weak self] id in
                self?.model.settings.actMode = id == "bg" ? .background : .foreground
                self?.refresh(force: true)
            }

        return SettingsUI.group("Seeing", [recording, sees, looks, vision], width: width)
            + SettingsUI.group("Acting", [acts], width: width)
    }
}

// MARK: - Memory & safety

final class MemorySettingsPage: OnboardingPage {
    override func signature() -> String {
        "\(model.memoryStatus)#\(model.settings.confirmRisky)"
    }

    override func build() -> [NSView] {
        let status = model.memoryStatus
        let any = !status.hasPrefix("Nothing")
        let memory = Glass.row(symbol: "brain", title: "What VeloDive Remembers", subtitle: status,
                               accessory: SettingsUI.button("Show", enabled: any) { [weak self] in self?.model.showMemory() },
                               width: width)
        let forget = Glass.row(symbol: "trash", title: "Forget Everything",
                               subtitle: "Deletes your past requests, their summary and kept facts from this Mac. Can't be undone.",
                               accessory: SettingsUI.button("Forget…", enabled: any) { [weak self] in self?.confirmForget() },
                               width: width)
        let confirm = SettingsUI.switchRow(
            symbol: "exclamationmark.shield.fill", title: "Ask Before Risky Actions",
            subtitle: "On: VeloDive asks before sending, deleting, buying, posting or running a Terminal command. Off: it does them without asking.",
            isOn: model.settings.confirmRisky, width: width) { [weak self] on in self?.model.settings.confirmRisky = on }

        return SettingsUI.group("Memory", [memory, forget],
                                note: "Kept on this Mac only. When it gets long, older requests are summarized so everything still fits.",
                                width: width)
            + SettingsUI.group("Safety", [confirm], width: width)
    }

    /// Forgetting can't be undone: ask first, with Cancel as the default button (alerts.md ›
    /// destructive actions; the destructive button is never the one Return presses).
    private func confirmForget() {
        let alert = NSAlert()
        alert.messageText = "Forget everything VeloDive remembers?"
        alert.informativeText = "Your past requests, their summary and the facts you asked VeloDive to keep are deleted from this Mac. This can't be undone."
        let forget = alert.addButton(withTitle: "Forget Everything")
        _ = alert.addButton(withTitle: "Cancel")
        forget.keyEquivalent = ""
        if #available(macOS 11.0, *) { forget.hasDestructiveAction = true }
        let apply: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn, let self = self else { return }
            self.model.forgetMemory()
            self.refresh(force: true)
        }
        if let w = window { alert.beginSheetModal(for: w, completionHandler: apply) } else { apply(alert.runModal()) }
    }
}

// MARK: - AI model

/// Where the AI runs (chips), then that place's own setup page from the setup window, and how
/// the AI works.
final class BrainSettingsPage: OnboardingPage {
    private var choice: BrainChoice
    private var pages: [BrainChoice: OnboardingPage] = [:]

    override init(model: AppModel, width: CGFloat) {
        choice = OnboardingWindowController.choiceFromState(model)
        super.init(model: model, width: width)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func page(for c: BrainChoice) -> OnboardingPage {
        if let p = pages[c] { return p }
        let p: OnboardingPage
        switch c {
        case .local: p = LocalModelsPage(model: model, width: width)
        case .chatGPT: p = ChatGPTPage(model: model, width: width)
        case .apiKey: p = APIKeyPage(model: model, width: width)
        }
        p.showsPrimaryInline = true
        pages[c] = p
        return p
    }

    override func signature() -> String {
        "\(choice.rawValue)#\(model.settings.thinkFirst)"
    }

    override func build() -> [NSView] {
        let chips = choiceChips([(id: BrainChoice.local.rawValue, title: "On This Mac"),
                                 (id: BrainChoice.chatGPT.rawValue, title: "My ChatGPT Plan"),
                                 (id: BrainChoice.apiKey.rawValue, title: "My Own API Key")],
                                selected: choice.rawValue, label: "Where the AI runs") { [weak self] id in
            guard let self = self, let c = BrainChoice(rawValue: id) else { return }
            self.choice = c
            self.refresh(force: true)
        }
        let where_: String
        switch choice {
        case .local: where_ = "Free and private: models run on this Mac and nothing leaves it."
        case .chatGPT: where_ = "Uses the ChatGPT plan you already pay for. " + OnlineWords.sent(to: "OpenAI")
        case .apiKey: where_ = "Uses a key from OpenAI, Claude, OpenRouter or DeepSeek; they bill you for what you use. " + OnlineWords.sent(to: "that company")
        }
        let whereNote = UI.wrapping(where_, .secondary, width: width - Space.s)
        whereNote.font = .systemFont(ofSize: 12)
        let current = page(for: choice)
        current.removeFromSuperview()
        let think = SettingsUI.switchRow(
            symbol: "lightbulb.fill", title: "Think Before Acting",
            subtitle: "Works out what you meant first: fixes misheard names and knows what “it” means. Adds a few seconds.",
            isOn: model.settings.thinkFirst, width: width) { [weak self] on in self?.model.settings.thinkFirst = on }
        return [SettingsUI.heading("Where the AI Runs"), chips, whereNote, gap(Space.m), current, gap(Space.l)]
            + SettingsUI.group("Understanding", [think], width: width)
    }
}
