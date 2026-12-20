// key <combo>: layout-aware key presses with the never-send chords refused.
// Whole screen: a plain key (no ⌘ ⌃ ⌥) goes to an open menu or system panel when one is up
// (a menu bar menu, a context menu, Control Center, a menu extra's panel), whoever owns it,
// through the HID stream without activating any app (OpenPanel.swift). Otherwise:
// Background ladder: the menu item that owns the shortcut (AXPress) -> AXConfirm /
// AXCancel or the dialog's default/cancel button for Return/Esc -> events to the pid
// when the app takes them -> one step in front (real keys; directly when the app is
// already in front). The volume, mute and Caps Lock "keys" are system controls.

import AppKit
import VeloDiveShared

extension Executor {
    func key(_ text: String, _ s: Step) -> ActionResult {
        if let special = KeyboardMap.systemKey(text) {
            switch special {
            case .volumeUp: return SystemControls.changeVolume(up: true, dryRun: s.dryRun)
            case .volumeDown: return SystemControls.changeVolume(up: false, dryRun: s.dryRun)
            case .mute: return SystemControls.toggleMute(dryRun: s.dryRun)
            case .capsLock: return SystemControls.toggleCapsLock(dryRun: s.dryRun)
            case .withModifiers(let name):
                return ActionResult(ok: false, message: "VeloDive presses \(name) on its own, without other keys.")
            }
        }
        let (parsed, error) = KeyboardMap.shared.parse(text)
        guard let combo = parsed else { return ActionResult(ok: false, message: error ?? "I don't know that key.") }
        if let why = KeyboardMap.refusal(combo) { return ActionResult(ok: false, message: why) }
        if !s.dryRun, let denied = needsAccessibility() { return denied }
        // Whole screen: an open menu or system panel (a menu bar menu, a context menu, Control
        // Center, a menu extra's panel) gets plain keys, whichever app owns it (OpenPanel.swift).
        if WholeScreen.on, combo.stroke != nil, !combo.has(.command), !combo.has(.control), !combo.has(.option),
           let panel = OpenPanel.find() {
            return keyToOpenPanel(combo, panel, s)
        }
        guard let pid = targetPID(s) else { return ActionResult(ok: false, message: "There is no app to send \(combo.display) to.") }
        if let why = PowerGuard.refusal(pid: pid) { return ActionResult(ok: false, message: why) }
        if s.dryRun {
            var how = ""
            if s.background, let item = MenuShortcuts.find(combo, pid: pid) {
                how = " (as the menu command \(item.path)\(item.enabled ? "" : ", which is greyed out now"))"
            }
            return ActionResult(ok: true, message: "Would press \(combo.display) in \(RunningApps.name(of: pid))\(how).")
        }
        // Keys go to the focused element: show VeloDive's cursor there.
        let focus = AX.element(AX.app(pid), kAXFocusedUIElementAttribute).flatMap { AX.frame($0) }
        indicate(visibleMiddle(focus, pid: pid, s), "type", s)
        return pressCombo(combo, pid: pid, s)
    }

    /// Return for "type …\n" lines: the same ladder as `key enter`.
    func pressReturn(pid: pid_t, _ s: Step) -> ActionResult {
        guard let c = KeyboardMap.shared.parse("return").combo else { return ActionResult(ok: false, message: "No Return key.") }
        return pressCombo(c, pid: pid, s)
    }

    func pressCombo(_ c: KeyCombo, pid: pid_t, _ s: Step) -> ActionResult {
        let appName = RunningApps.name(of: pid)
        if !s.background {
            // Real keys go to whichever app is in front: never send them if it is not this one.
            if let notFront = bringForward(pid, s) { return notFront }
            guard poster.keyCombo(c, to: .hid, cancelled: { s.cancelled }) else { return ActionResult(ok: false, message: "Stopped.") }
            return ActionResult(ok: true, message: "Pressed \(c.display).")
        }

        // 1. The menu command that owns this shortcut.
        if !c.modifiers.isEmpty, c.stroke != nil, let item = MenuShortcuts.find(c, pid: pid), item.enabled {
            let err = AX.perform(item.element, kAXPressAction)
            if err == .success {
                return ActionResult(ok: true, message: "Chose \(item.path) (\(c.display)) in \(appName).")
            }
            if err == .cannotComplete {
                // The app did not answer in time: the press may still run when it catches
                // up, so never send the keys as well (that could do it twice).
                return ActionResult(ok: true, message: "Chose \(item.path) (\(c.display)), but \(appName) is busy; "
                                    + "it may happen when the app catches up. Read the screen again.", verified: false)
            }
        }
        // 2. Return / Esc through accessibility. Chromium/Electron (Chrome, Edge, Brave, …)
        //    accept AXConfirm on the address bar and web fields and then do nothing (seen
        //    live in Edge), so Return there skips it and goes straight to step 4.
        let chromium = RunningApps.isChromiumFamily(pid)
        if c.isReturn || c.isEscape,
           let r = axReturnOrEscape(c, pid: pid, appName: appName, confirm: !(chromium && c.isReturn)) { return r }
        // 3. Events to the app itself (Chromium/Electron drop them, in front or not).
        if Executor.takesPidKeys(pid, c) {
            guard poster.keyCombo(c, to: .pid(pid), cancelled: { s.cancelled }) else { return ActionResult(ok: false, message: "Stopped.") }
            return ActionResult(ok: true, message: "Pressed \(c.display) in \(appName) (not verified).")
        }
        // 4. Real keys: directly when the app is already in front, else one step in front
        //    (an inactive app drops a ⌘ shortcut with no enabled menu command).
        let step = oneStepInFront(pid, s) { self.poster.keyCombo(c, to: .hid, cancelled: { s.cancelled }) }
        guard step.ok else {
            if s.cancelled { return ActionResult(ok: false, message: "Stopped.") }
            return ActionResult(ok: false, message: "\(appName) could not be brought forward to press \(c.display).")
        }
        let why = chromium && step.fallback != nil ? " (\(appName) ignores keys sent in the background, so it came forward for this one key)" : ""
        return ActionResult(ok: true, message: "Pressed \(c.display) in \(appName)\(why).", fallback: step.fallback)
    }

    /// Return: AXConfirm on the focused element, else the default button of the sheet or
    /// window (not from inside a multi-line text area, where Return is a new line).
    /// Esc: AXCancel, else the cancel button.
    private func axReturnOrEscape(_ c: KeyCombo, pid: pid_t, appName: String, confirm: Bool = true) -> ActionResult? {
        let app = AX.app(pid)
        let focused = AX.element(app, kAXFocusedUIElementAttribute)
        var focusedRole = ""
        if let f = focused {
            focusedRole = AX.role(f)
            let action = c.isReturn ? kAXConfirmAction : kAXCancelAction
            if confirm, AX.actions(f).contains(action) {
                let err = AX.perform(f, action)
                if err == .success || err == .cannotComplete {
                    return ActionResult(ok: true, message: "Pressed \(c.display) in \(appName).")
                }
            }
        }
        if c.isReturn && (focusedRole == "AXTextArea" || focusedRole == "AXWebArea") { return nil }
        let container = focused.flatMap { AX.element($0, kAXTopLevelUIElementAttribute) }
            ?? AX.element(app, kAXFocusedWindowAttribute)
        guard let top = container,
              let button = AX.element(top, c.isReturn ? kAXDefaultButtonAttribute : kAXCancelButtonAttribute),
              AX.bool(button, kAXEnabledAttribute) != false else { return nil }
        let title = AX.string(button, kAXTitleAttribute) ?? ""
        let err = AX.perform(button, kAXPressAction)
        guard err == .success || err == .cannotComplete else { return nil }
        let what = title.isEmpty ? "the \(c.isReturn ? "default" : "cancel") button" : Executor.quoted(title)
        return ActionResult(ok: true, message: "Pressed \(c.display): \(what) in \(appName).")
    }
}
