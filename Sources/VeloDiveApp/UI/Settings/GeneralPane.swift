// Settings › General: the talk key, hands-free listening, what the AI sees (the whole screen or
// one app) and how often it looks, how VeloDive acts,
// and two switches. Few settings, each described by what it does when on (settings.md ›
// "Minimize the number of settings"; writing.md › "Keep settings labels clear and simple").
// Checkboxes and radio buttons, like the rest of the pane (toggles.md › "In general, don't
// replace a checkbox with a switch"; "Consider using radio buttons if you need to present a
// set of … mutually exclusive options").

import AppKit
import VeloDiveShared

final class GeneralPane: SectionView, NSTextFieldDelegate {
    private var recorder: ShortcutRecorderButton?
    private var refusal: String?
    private weak var wakeField: NSTextField?
    // The memory row changes after every request: updated in place, never by a rebuild (a
    // rebuild would take the wake-word field away mid-typing).
    private weak var memoryLine: NSTextField?
    private weak var showMemoryButton: NSButton?
    private weak var forgetButton: NSButton?

    override init(model: AppModel, width: CGFloat) {
        super.init(model: model, width: width)
        // The Screen Recording status next to "AI looks" follows System Settings live.
        pollsPermissions = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func signature() -> String {
        updateMemoryRow()
        let st = model.settings
        // The wake word is left out on purpose: a rebuild while typing would take the field away.
        let hf = "\(st.handsFree)#\(model.store.handsFreeAvailable)#\(model.store.handsFreeListening)"
            + "#\(st.voiceOnlyMine)#\(st.voiceStrictness.rawValue)#\(st.voicePrintCount)#\(st.voicePrint != nil)"
            + "#\(model.store.voiceTeaching)#\(model.store.voiceNote ?? "")"
            + "#\(st.talkBack)#\(st.talkBackVoice)#\(model.store.talkBackAvailable)"
        let screen = "\(st.screenScope.rawValue)#\(st.screenSharing.rawValue)#\(model.permissions.state(.screenRecording).rawValue)"
        return "\(st.talkTrigger.rawValue)#\(st.hotKeyCode)#\(st.hotKeyModifiers)#\(st.actMode.rawValue)#\(st.confirmRisky)#\(st.thinkFirst)#\(st.showHUD)#\(model.store.hotKeyProblems.joined())#\(model.store.hotKeyNotes.joined())#\(refusal ?? "")#\(hf)#\(screen)"
    }

    override func build() -> [NSView] {
        let st = model.settings
        let combo = KeyCombo(keyCode: UInt32(st.hotKeyCode), carbonModifiers: UInt32(st.hotKeyModifiers))
        let detailWidth = width - 190

        // Talk
        let rightOption = NSButton(radioButtonWithTitle: "Hold Right Option (⌥) alone", target: self, action: #selector(talkTrigger(_:)))
        rightOption.tag = 0
        rightOption.state = st.talkTrigger == .rightOption ? .on : .off
        // The real combo in the title, so the choice reads "Hold ⌘F only", not a riddle.
        let comboOnly = NSButton(radioButtonWithTitle: "Hold \(combo.display) only", target: self, action: #selector(talkTrigger(_:)))
        comboOnly.tag = 1
        comboOnly.state = st.talkTrigger == .hotKey ? .on : .off
        let talkNote = UI.wrapping("Hold to talk, let go to send. The shortcut below always works too.", .secondary, width: detailWidth)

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
        recorder = rec
        let reset = ClosureButton(title: "Use Default") { [weak self] in
            guard let self = self else { return }
            self.model.settings.hotKeyCode = Int(KeyCombo.talkDefault.keyCode)
            self.model.settings.hotKeyModifiers = Int(KeyCombo.talkDefault.carbonModifiers)
            self.model.talkKeysChanged()
            self.refresh(force: true)
        }
        reset.isEnabled = combo != KeyCombo.talkDefault
        var shortcutLines: [NSView] = [UI.hstack([rec, reset], spacing: Space.s)]
        if let r = refusal { shortcutLines.append(Rows.status(r, glyph: .warning, tint: Palette.warning)) }
        for p in model.store.hotKeyProblems {
            // Already in Settings › General: drop the "go to Settings" half of the sentence.
            let text = p.replacingOccurrences(of: " in Settings › General", with: "")
            let l = UI.wrapping(text, .secondary, width: detailWidth)
            shortcutLines.append(UI.hstack([UI.symbol(.warning, size: 12, tint: Palette.warning), l], spacing: Space.xs, alignment: .top))
        }

        for n in model.store.hotKeyNotes {
            let l = UI.wrapping(n, .secondary, width: detailWidth)
            shortcutLines.append(UI.hstack([UI.symbol(.info, size: 12, tint: .secondaryLabelColor), l], spacing: Space.xs, alignment: .top))
        }

        let otherKeys = UI.vstack([
            keyLine(KeyCombo.commandPanel.display, "Type a command"),
            keyLine(KeyCombo.handsFree.display, "Hands-free listening on or off"),
            keyLine("Esc Esc", "Stop whatever VeloDive is doing"),
        ], spacing: Space.xs)

        // Hands-free
        let available = model.store.handsFreeAvailable
        let handsFree = NSButton(checkboxWithTitle: "Listen all the time", target: self, action: #selector(toggleHandsFree(_:)))
        handsFree.state = st.handsFree ? .on : .off
        handsFree.isEnabled = available
        var hfText = "The mic stays on: say what you want and VeloDive acts when you pause — no key to hold. Say “stop listening” or press \(KeyCombo.handsFree.display) to turn it off."
        if !available {
            hfText = "Hands-free listening isn't available in this version of VeloDive."
        } else if st.handsFree && !model.store.handsFreeListening {
            hfText = model.permissions.state(.microphone) == .granted
                ? "Starting the mic…"
                : "Waiting for the microphone. Allow VeloDive in \(UI.systemSettingsName) › Privacy & Security › Microphone."
        }
        let hfNote = UI.wrapping(hfText, .secondary, width: detailWidth - 20)
        let wakeLabel = UI.label("Only act when I start with:", .body)
        let wake = NSTextField(string: st.wakeWord)
        wake.placeholderString = "VeloDive"
        wake.delegate = self
        wake.isEnabled = available
        wake.lineBreakMode = .byTruncatingTail
        wake.usesSingleLineMode = true
        wake.setAccessibilityLabel("Wake word")
        wake.setAccessibilityHelp("Hands-free acts only on phrases that start with this word. Leave it empty to act on everything you say.")
        UI.fixedSize(wake, width: 140)
        wakeField = wake
        let wakeLine = UI.hstack([wakeLabel, wake], spacing: Space.s, alignment: .firstBaseline)
        let wakeNote = UI.wrapping("Leave it empty to act on everything you say.", .secondary, width: detailWidth - 20)
        let handsFreeColumn = UI.vstack([handsFree, indent(hfNote), indent(wakeLine), indent(wakeNote)]
                                        + voiceRows(available: available, width: detailWidth - 40).map { indent($0) },
                                        spacing: Space.xs)

        // What the AI sees: the whole screen or one app
        let wholeScreen = NSButton(radioButtonWithTitle: "Whole screen (recommended)", target: self, action: #selector(screenScope(_:)))
        wholeScreen.tag = 0
        wholeScreen.state = st.screenScope == .wholeScreen ? .on : .off
        let wholeNote = UI.wrapping("The AI sees the menu bar, the Dock and every app, and can click anything it sees. Apps it opens come to the front.",
                                    .secondary, width: detailWidth - 20)
        let appOnly = NSButton(radioButtonWithTitle: "Only the app it's working in", target: self, action: #selector(screenScope(_:)))
        appOnly.tag = 1
        appOnly.state = st.screenScope == .appWindow ? .on : .off
        let appNote = UI.wrapping("The AI sees just that app's window, even behind other windows.",
                                  .secondary, width: detailWidth - 20)

        // How often it looks
        let everyStep = NSButton(radioButtonWithTitle: "Every step (recommended)", target: self, action: #selector(screenSharing(_:)))
        everyStep.tag = 0
        everyStep.state = st.screenSharing == .always ? .on : .off
        let everyNote = UI.wrapping("A fresh picture goes to the AI before each step, so it sees pop-ups and checks its own work.",
                                    .secondary, width: detailWidth - 20)
        let whenNeeded = NSButton(radioButtonWithTitle: "Only when needed", target: self, action: #selector(screenSharing(_:)))
        whenNeeded.tag = 1
        whenNeeded.state = st.screenSharing == .whenNeeded ? .on : .off
        let neededNote = UI.wrapping("Faster: a picture after clicks, keys and page changes, or when the AI asks; after typing and scrolling it reads the app's fields and VeloDive's checks instead.",
                                     .secondary, width: detailWidth - 20)
        var screenLines: [NSView] = [everyStep, indent(everyNote), whenNeeded, indent(neededNote)]
        if model.permissions.state(.screenRecording) == .granted {
            screenLines.append(Rows.status("Screen Recording is allowed"))
        } else {
            let status = Rows.status("Screen Recording is off — the AI can't see your screen", glyph: .warning, tint: Palette.warning)
            let allow = ClosureButton(title: "Allow Screen Recording…") { [weak self] in
                self?.model.requestPermission(.screenRecording)
            }
            allow.controlSize = .small
            allow.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            screenLines.append(UI.vstack([status, allow], spacing: Space.xs))
        }

        // Acting
        let background = NSButton(radioButtonWithTitle: "In the background", target: self, action: #selector(actMode(_:)))
        background.tag = 0
        background.state = st.actMode == .background ? .on : .off
        let bgNote = UI.wrapping("Your pointer never moves and you can keep working.", .secondary, width: detailWidth)
        let foreground = NSButton(radioButtonWithTitle: "In the foreground", target: self, action: #selector(actMode(_:)))
        foreground.tag = 1
        foreground.state = st.actMode == .foreground ? .on : .off
        let fgNote = UI.wrapping("Uses the real mouse and keyboard — most reliable in games and drawing apps. Touching the mouse or keyboard stops it.",
                                 .secondary, width: detailWidth)

        let think = NSButton(checkboxWithTitle: "Think before acting", target: self, action: #selector(toggleThinkFirst(_:)))
        think.state = st.thinkFirst ? .on : .off
        let thinkNote = UI.wrapping("Before anything opens, the AI works out what you meant: it fixes misheard names, drops repeated words and knows what “it” means from your last requests. Then it plans. Adds a few seconds.",
                                    .secondary, width: detailWidth)

        // Memory: what is kept, where, and the two things people do with it.
        let memoryStatus = model.memoryStatus
        let memoryLine = UI.wrapping(memoryStatus, .body, width: detailWidth)
        let memoryNote = UI.wrapping("Kept on this Mac only. When it gets long, older requests are summarized so everything still fits.",
                                     .secondary, width: detailWidth)
        let showMemory = ClosureButton(title: "Show Memory") { [weak self] in self?.model.showMemory() }
        let forget = ClosureButton(title: "Forget Everything…") { [weak self] in self?.confirmForget() }
        for b in [showMemory, forget] {
            b.controlSize = .small
            b.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        }
        let nothingYet = memoryStatus.hasPrefix("Nothing")
        showMemory.isEnabled = !nothingYet
        forget.isEnabled = !nothingYet
        let memoryButtons = UI.hstack([showMemory, forget], spacing: Space.s, alignment: .firstBaseline)
        self.memoryLine = memoryLine
        showMemoryButton = showMemory
        forgetButton = forget

        let confirm = NSButton(checkboxWithTitle: "Ask before risky actions", target: self, action: #selector(toggleConfirm(_:)))
        confirm.state = st.confirmRisky ? .on : .off
        let confirmNote = UI.wrapping("Sending, deleting, buying, posting, and pressing Return in Terminal. Answer with Confirm, Return or “yes”.",
                                      .secondary, width: detailWidth)
        let hud = NSButton(checkboxWithTitle: "Show what VeloDive is doing at the top of the screen", target: self, action: #selector(toggleHUD(_:)))
        hud.state = st.showHUD ? .on : .off
        let hudNote = UI.wrapping("Questions and problems always show.", .secondary, width: detailWidth)

        // Replies out loud (TalkBack.swift): the Caramel-2 voice, made on this Mac.
        let speakAvailable = model.store.talkBackAvailable
        let speak = NSButton(checkboxWithTitle: "Speak replies out loud", target: self, action: #selector(toggleTalkBack(_:)))
        speak.state = st.talkBack && speakAvailable ? .on : .off
        speak.isEnabled = speakAvailable
        let speakNote = UI.wrapping(speakAvailable
            ? "VeloDive says its questions, answers and short results in a natural voice (Caramel-2), made on this Mac. Talking or pressing the talk key stops it."
            : "Needs the Caramel-2 voice in ~/models/caramel-2. The README's Talking back section shows how to add it.",
                                    .secondary, width: detailWidth)
        var replyRows: [NSView] = [speak, indent(speakNote)]
        if speakAvailable && st.talkBack {
            let voices = NSPopUpButton(frame: .zero, pullsDown: false)
            voices.translatesAutoresizingMaskIntoConstraints = false
            voices.addItems(withTitles: ["Female", "Male"])
            voices.selectItem(at: st.talkBackVoice == "caramel-2-male" ? 1 : 0)
            voices.target = self
            voices.action = #selector(talkBackVoice(_:))
            voices.setAccessibilityLabel("Voice")
            replyRows.append(indent(UI.hstack([UI.label("Voice:", .body), voices], spacing: Space.s, alignment: .firstBaseline)))
        }

        let grid = NSGridView(views: [
            [label("Talk:"), UI.vstack([rightOption, comboOnly, indent(talkNote)], spacing: Space.s)],
            [label("Shortcut:"), UI.vstack(shortcutLines, spacing: Space.s)],
            [label("Also:"), otherKeys],
            [label("Hands-free:"), handsFreeColumn],
            [label("Replies:"), UI.vstack(replyRows, spacing: Space.xs)],
            [label("The AI sees:"), UI.vstack([wholeScreen, indent(wholeNote), appOnly, indent(appNote)], spacing: Space.xs)],
            [label("AI looks:"), UI.vstack(screenLines, spacing: Space.xs)],
            [label("VeloDive acts:"), UI.vstack([background, indent(bgNote), foreground, indent(fgNote)], spacing: Space.xs)],
            [label("Understanding:"), UI.vstack([think, indent(thinkNote)], spacing: Space.xs)],
            [label("Memory:"), UI.vstack([memoryLine, memoryNote, memoryButtons], spacing: Space.xs)],
            [label("Safety:"), UI.vstack([confirm, indent(confirmNote)], spacing: Space.xs)],
            [label("Status:"), UI.vstack([hud, indent(hudNote)], spacing: Space.xs)],
        ])
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = Space.l + 4
        grid.columnSpacing = Space.s
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 0).width = 150
        grid.rowAlignment = .firstBaseline
        // Talking, seeing and acting are separate decisions: more air before each group.
        grid.row(at: 3).topPadding = Space.s
        grid.row(at: 5).topPadding = Space.s
        grid.row(at: 7).topPadding = Space.s
        return [grid]
    }

    private func label(_ s: String) -> NSTextField {
        let l = UI.label(s, .body)
        l.alignment = .right
        return l
    }

    /// Notes under radio buttons and checkboxes line up with the control's title.
    /// Only listen to my voice (VoiceOnly.swift), under Listen all the time: the checkbox, then,
    /// when it's on, how close a match must be, Teach / Forget, and what VeloDive knows so far.
    private func voiceRows(available: Bool, width: CGFloat) -> [NSView] {
        let st = model.settings
        let on = NSButton(checkboxWithTitle: "Only listen to my voice", target: self, action: #selector(toggleVoiceOnly(_:)))
        on.state = st.voiceOnlyMine ? .on : .off
        on.isEnabled = available
        on.setAccessibilityHelp("Hands-free acts only on phrases spoken in your voice.")
        let note = UI.wrapping("Hands-free ignores other voices: YouTube, the TV, people nearby. Your voiceprint stays on this Mac.",
                               .secondary, width: width)
        guard st.voiceOnlyMine else { return [on, indent(note)] }

        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.translatesAutoresizingMaskIntoConstraints = false
        for level in Settings.VoiceStrictness.allCases {
            popup.addItem(withTitle: level.title)
            popup.lastItem?.representedObject = level.rawValue
        }
        popup.selectItem(withTitle: st.voiceStrictness.title)
        popup.target = self
        popup.action = #selector(voiceStrictness(_:))
        popup.setAccessibilityLabel("How close a match")
        let matchLine = UI.hstack([UI.label("How close a match:", .body), popup], spacing: Space.s, alignment: .firstBaseline)
        let matchNote = UI.wrapping("Loose lets your short or noisy phrases through more often. Strict keeps similar voices out.",
                                    .secondary, width: width - 20)

        let teaching = model.store.voiceTeaching
        let teach = ClosureButton(title: teaching ? "Stop and Save" : "Teach VeloDive My Voice") { [weak self] in
            guard let self = self else { return }
            if self.model.store.voiceTeaching { self.model.finishTeachingVoice() } else { self.model.startTeachingVoice() }
        }
        teach.keyEquivalent = teaching ? "\r" : ""
        var buttons: [NSView] = [teach]
        if st.voicePrint != nil && !teaching {
            buttons.append(ClosureButton(title: "Forget My Voice") { [weak self] in self?.model.forgetVoice() })
        }
        let buttonLine = UI.hstack(buttons, spacing: Space.s)

        let status: String
        if teaching {
            status = "Recording. Read these three sentences out loud, then click Stop and Save."
        } else if let n = model.store.voiceNote {
            status = n
        } else if st.voicePrint != nil {
            let n = st.voicePrintCount
            let when = st.voicePrintDate.map { " on " + DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .none) } ?? ""
            status = "VeloDive knows your voice: learned from \(n) \(n == 1 ? "phrase" : "phrases")\(when)."
        } else {
            status = "Not learned yet, so hands-free still acts on every voice. Click Teach VeloDive My Voice, or use the talk key a few times."
        }
        var rows: [NSView] = [on, indent(note), indent(matchLine), indent(matchNote), indent(buttonLine),
                              indent(UI.wrapping(status, .secondary, width: width - 20))]
        if teaching {
            let read = UI.wrapping("“Open YouTube and play some calm music while I work on my project.”\n"
                                   + "“Search for the weather in Dubai tomorrow and tell me if it will rain.”\n"
                                   + "“Scroll down a little, then open the second link and read it to me.”",
                                   .body, width: width - 20)
            rows.append(indent(read))
        }
        return rows
    }

    @objc private func toggleTalkBack(_ sender: NSButton) {
        model.settings.talkBack = sender.state == .on
        refresh(force: true)
    }

    @objc private func talkBackVoice(_ sender: NSPopUpButton) {
        model.settings.talkBackVoice = sender.indexOfSelectedItem == 1 ? "caramel-2-male" : "caramel-2-female"
    }

    @objc private func toggleVoiceOnly(_ sender: NSButton) {
        model.settings.voiceOnlyMine = sender.state == .on
        if sender.state == .off, model.store.voiceTeaching { model.finishTeachingVoice() }
        refresh(force: true)
    }

    @objc private func voiceStrictness(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let level = Settings.VoiceStrictness(rawValue: raw) else { return }
        model.settings.voiceStrictness = level
    }

    private func indent(_ v: NSView) -> NSView {
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(v)
        v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 20),
            v.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
            v.topAnchor.constraint(equalTo: wrap.topAnchor),
            v.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
        ])
        return wrap
    }

    private func keyLine(_ keys: String, _ what: String) -> NSView {
        let k = UI.label(keys, .body)
        k.font = .systemFont(ofSize: 13, weight: .semibold)
        UI.fixedSize(k, width: 56)
        let w = UI.label(what, .body)
        w.textColor = .secondaryLabelColor
        return UI.hstack([k, w], spacing: Space.s, alignment: .firstBaseline)
    }

    @objc private func talkTrigger(_ sender: NSButton) {
        model.settings.talkTrigger = sender.tag == 0 ? .rightOption : .hotKey
        model.talkKeysChanged()
        refresh(force: true)
    }

    @objc private func actMode(_ sender: NSButton) {
        model.settings.actMode = sender.tag == 0 ? .background : .foreground
        refresh(force: true)
    }

    /// Forgetting can't be undone: ask first, with Cancel as the default button (alerts.md ›
    /// destructive actions; the destructive button is never the one Return presses).
    private func confirmForget() {
        let alert = NSAlert()
        alert.messageText = "Forget everything VeloDive remembers?"
        alert.informativeText = "Your past requests, their summary and the facts you asked VeloDive to keep are deleted from this Mac. This can't be undone."
        let forget = alert.addButton(withTitle: "Forget Everything")
        _ = alert.addButton(withTitle: "Cancel")     // keeps NSAlert's Escape
        forget.keyEquivalent = ""                     // Return never forgets
        if #available(macOS 11.0, *) { forget.hasDestructiveAction = true }
        let apply: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn, let self = self else { return }
            self.model.forgetMemory()
            self.refresh(force: true)
        }
        if let w = window { alert.beginSheetModal(for: w, completionHandler: apply) } else { apply(alert.runModal()) }
    }

    private func updateMemoryRow() {
        guard let line = memoryLine else { return }
        let status = model.memoryStatus
        if line.stringValue != status { line.stringValue = status }
        let any = !status.hasPrefix("Nothing")
        showMemoryButton?.isEnabled = any
        forgetButton?.isEnabled = any
    }

    @objc private func toggleThinkFirst(_ sender: NSButton) {
        model.settings.thinkFirst = sender.state == .on
    }

    @objc private func toggleConfirm(_ sender: NSButton) {
        model.settings.confirmRisky = sender.state == .on
    }

    @objc private func toggleHUD(_ sender: NSButton) {
        model.settings.showHUD = sender.state == .on
    }

    @objc private func toggleHandsFree(_ sender: NSButton) {
        commitWakeWord()
        // The controller starts or stops the mic when the setting changes.
        model.settings.handsFree = sender.state == .on
    }

    @objc private func screenScope(_ sender: NSButton) {
        model.settings.screenScope = sender.tag == 0 ? .wholeScreen : .appWindow
        refresh(force: true)
    }

    @objc private func screenSharing(_ sender: NSButton) {
        model.settings.screenSharing = sender.tag == 0 ? .always : .whenNeeded
        refresh(force: true)
    }

    // MARK: Wake word

    func controlTextDidChange(_ obj: Notification) { commitWakeWord() }
    func controlTextDidEndEditing(_ obj: Notification) { commitWakeWord() }

    /// One or two words; stored as typed (matching ignores case and punctuation).
    private func commitWakeWord() {
        guard let f = wakeField else { return }
        let word = String(f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        if word != model.settings.wakeWord { model.settings.wakeWord = word }
    }
}
