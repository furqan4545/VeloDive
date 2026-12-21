// Registers the talk key and the Command panel key from Settings, and reports problems in
// plain words (a combo taken by another app, ⌃⌥Space used for input sources, modifier keys
// without Accessibility) to the shared store. One talk key (21 Dec 2026: Right Option is gone).
//
//   - Talk combo (Settings hotKeyCode/Modifiers, default fn + ⌃ held together): always on. A combo
//     with a key is a Carbon hot key (no permission); modifiers alone go through
//     ModifierChordMonitor (needs Accessibility for other apps).
//   - ⌃⌥K: opens the Command panel.
//   - ⌃⌥H: turns hands-free listening on and off.

import AppKit
import Carbon
import VeloDiveShared

final class TalkKeys {
    /// combo: a Carbon hot key with a key; modifiers: modifier keys held alone (fn + ⌃).
    enum Source { case modifiers, combo }

    var onTalkDown: ((Source) -> Void)?
    var onTalkUp: ((Source) -> Void)?
    /// The held modifier keys turned out to be part of a normal shortcut.
    var onTalkCancel: (() -> Void)?
    var onCommandPanel: (() -> Void)?
    var onHandsFree: (() -> Void)?

    private let settings: Settings
    private let store: ModelStore
    private let permissions: PermissionChecking
    private let chord = ModifierChordMonitor()
    private var talkID: UInt32?
    private var panelID: UInt32?
    private var handsFreeID: UInt32?
    private var axGranted = false
    private var axTimer: Timer?

    init(settings: Settings, store: ModelStore, permissions: PermissionChecking) {
        self.settings = settings
        self.store = store
        self.permissions = permissions
        chord.onDown = { [weak self] in self?.onTalkDown?(.modifiers) }
        chord.onUp = { [weak self] in self?.onTalkUp?(.modifiers) }
        chord.onCancel = { [weak self] in self?.onTalkCancel?() }
    }

    var talkCombo: KeyCombo {
        let code = settings.hotKeyCode, mods = settings.hotKeyModifiers
        guard code > 0 || mods > 0 else { return .talkDefault }
        return KeyCombo(keyCode: UInt32(code), carbonModifiers: UInt32(mods))
    }

    private static let movedKey = "ui.talkComboChecked"
    private static let noteKey = "ui.talkComboNote"        // [code, modifiers, note]

    /// macOS uses ⌃⌥Space to switch keyboard input sources when two or more are enabled, and
    /// then our hot key never fires. If the combo is still the untouched default, move it once
    /// to a free one and say why (Freefall did the same for ⌃Space — study app-shell.json).
    private func moveDefaultComboIfMacOSOwnsIt() {
        let d = settings.defaults
        // Once, for people who talked with Right Option: it's gone, so say which keys talk now
        // (shown under Settings › General › Hold to Talk while that combo is in use).
        if d.string(forKey: Settings.Key.talkTrigger) == "rightOption" {
            d.removeObject(forKey: Settings.Key.talkTrigger)
            let c = talkCombo
            d.set([Int(c.keyCode), Int(c.carbonModifiers), "Right Option no longer talks: hold \(c.display) instead, or click the key box to pick other keys."],
                  forKey: TalkKeys.noteKey)
            Log.info("talk: Right Option was the talk key; now \(c.display)", "keys")
        }
        // Keep explaining the move for as long as the moved-to combo is in use.
        if let saved = d.array(forKey: TalkKeys.noteKey), saved.count == 3,
           let code = saved[0] as? Int, let mods = saved[1] as? Int, let note = saved[2] as? String {
            store.hotKeyNotes = talkCombo == KeyCombo(keyCode: UInt32(code), carbonModifiers: UInt32(mods)) ? [note] : []
        }
        guard !d.bool(forKey: TalkKeys.movedKey) else { return }
        d.set(true, forKey: TalkKeys.movedKey)
        guard talkCombo == .talkDefault, KeyCombo.talkDefault.isUsedForInputSources else { return }
        let space = UInt32(kVK_Space)
        let candidates = [
            KeyCombo(keyCode: space, carbonModifiers: UInt32(controlKey | shiftKey)),
            KeyCombo(keyCode: space, carbonModifiers: UInt32(controlKey | optionKey | cmdKey)),
            KeyCombo(keyCode: UInt32(kVK_ANSI_Grave), carbonModifiers: UInt32(controlKey | optionKey)),
        ]
        guard let free = candidates.first(where: { !$0.isUsedForInputSources && !$0.isReserved }) else { return }
        settings.hotKeyCode = Int(free.keyCode)
        settings.hotKeyModifiers = Int(free.carbonModifiers)
        let note = "macOS uses ⌃⌥Space to switch keyboard input sources on this Mac, so VeloDive uses \(free.display) instead."
        d.set([Int(free.keyCode), Int(free.carbonModifiers), note], forKey: TalkKeys.noteKey)
        store.hotKeyNotes = [note]
        Log.info("talk combo moved from ⌃⌥Space (input sources) to \(free.display)", "keys")
    }

    /// (Re)registers everything from the current settings.
    func apply() {
        moveDefaultComboIfMacOSOwnsIt()
        var problems: [String] = []
        if let id = talkID { HotKeyCenter.shared.unregister(id); talkID = nil }
        if let id = panelID { HotKeyCenter.shared.unregister(id); panelID = nil }
        if let id = handsFreeID { HotKeyCenter.shared.unregister(id); handsFreeID = nil }

        let combo = talkCombo
        axGranted = permissions.state(.accessibility) == .granted
        if combo.isModifierOnly {
            chord.start(combo)
            if !axGranted { problems.append(ProblemText.chordNeedsAccessibility(combo.display)) }
        } else {
            chord.stop()
            switch HotKeyCenter.shared.register(combo, down: { [weak self] in self?.onTalkDown?(.combo) },
                                                up: { [weak self] in self?.onTalkUp?(.combo) }) {
            case .success(let id): talkID = id
            case .failure(let e):
                Log.error("talk combo \(combo.display) not registered (OSStatus \(e.status))", "keys")
                problems.append(ProblemText.hotKeyTaken(combo.display))
            }
        }
        if combo.isUsedForInputSources {
            problems.append(ProblemText.hotKeyTakenBySystem(combo.display))
        }

        switch HotKeyCenter.shared.register(.commandPanel, down: { [weak self] in self?.onCommandPanel?() }) {
        case .success(let id): panelID = id
        case .failure:
            problems.append("\(KeyCombo.commandPanel.display) is used by another app. Open the Command panel from the VeloDive menu instead.")
        }
        if combo != .handsFree {
            switch HotKeyCenter.shared.register(.handsFree, down: { [weak self] in self?.onHandsFree?() }) {
            case .success(let id): handsFreeID = id
            case .failure:
                problems.append("\(KeyCombo.handsFree.display) is used by another app. Turn hands-free listening on and off from the VeloDive menu instead.")
            }
        }

        store.talkKeyName = combo.display
        store.talkHint = "Hold \(combo.display) to talk"
        store.hotKeyProblems = problems
        startAccessibilityWatch()
    }

    func stop() {
        axTimer?.invalidate(); axTimer = nil
        chord.stop()
        if let id = talkID { HotKeyCenter.shared.unregister(id); talkID = nil }
        if let id = panelID { HotKeyCenter.shared.unregister(id); panelID = nil }
        if let id = handsFreeID { HotKeyCenter.shared.unregister(id); handsFreeID = nil }
    }

    /// Global key monitors only start delivering once Accessibility is granted, so the
    /// monitors are re-installed when that changes (checked every 2 s; AXIsProcessTrusted is cheap).
    private func startAccessibilityWatch() {
        guard axTimer == nil else { return }
        axTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let now = self.permissions.state(.accessibility) == .granted
            if now != self.axGranted {
                Log.info("accessibility changed to \(now); re-registering talk keys", "keys")
                if !self.chord.isHeld { self.apply() }
            }
        }
    }
}

/// Esc = Cancel, registered only while a confirmation is showing and no VeloDive text field
/// has the keyboard. There is deliberately no keyboard Confirm: a Carbon hot key is
/// system-wide and takes the key before any app sees it, so a global Return would turn a
/// Return typed in Messages, Terminal or VeloDive's own Command panel (after typing "no") into
/// a YES. Esc fails safe (cancel). Confirm is the HUD button, "yes" by voice, or a typed "yes".
/// Guards: answers in the first 0.6 s are ignored (keys typed before the question appeared,
/// study safety-protocol-bugs.json), and only a physically pressed key counts — VeloDive's own
/// synthetic events never answer a confirmation.
final class ConfirmKeys {
    private var ids: [UInt32] = []
    private var shownAt: Double = 0
    private static let grace: Double = 600   // ms

    var isEnabled: Bool { !ids.isEmpty }

    func enable(onCancel: @escaping () -> Void) {
        disable()
        shownAt = nowMillis()
        let code = kVK_Escape
        let combo = KeyCombo(keyCode: UInt32(code), carbonModifiers: 0)
        let result = HotKeyCenter.shared.register(combo, down: { [weak self] in
            guard let self = self else { return }
            guard nowMillis() - self.shownAt >= ConfirmKeys.grace else { return }
            // Physical key state only: synthetic events don't change the HID system state.
            guard CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code)) else {
                Log.info("ignored a non-physical confirmation key", "confirm")
                return
            }
            onCancel()
        })
        if case .success(let id) = result { ids.append(id) }
    }

    func disable() {
        ids.forEach { HotKeyCenter.shared.unregister($0) }
        ids.removeAll()
    }
}
