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
            if s.background, !Executor.pageGetsKeys(combo, pid: pid), let item = MenuShortcuts.find(combo, pid: pid) {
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

        // 1. The menu command that owns this shortcut, except for a web page (see pageGetsKeys).
        if !c.modifiers.isEmpty, c.stroke != nil, !Executor.pageGetsKeys(c, pid: pid),
           let item = MenuShortcuts.find(c, pid: pid), item.enabled {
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
            // Nothing was sent (another Space, a busy app): the menu command, skipped above for a
            // web page, is the next best and can't do it twice.
            if !c.modifiers.isEmpty, let item = MenuShortcuts.find(c, pid: pid), item.enabled {
                let err = AX.perform(item.element, kAXPressAction)
                if err == .success { return ActionResult(ok: true, message: "Chose \(item.path) (\(c.display)) in \(appName).") }
                if err == .cannotComplete {      // it most likely ran: never twice
                    return ActionResult(ok: true, message: "Chose \(item.path) (\(c.display)), but \(appName) is busy; "
                                        + "it may happen when the app catches up. Read the screen again.", verified: false)
                }
            }
            return ActionResult(ok: false, message: "\(appName) could not be brought forward to press \(c.display).")
        }
        let why = chromium && step.fallback != nil ? " (\(appName) ignores keys sent in the background, so it came forward for this one key)" : ""
        return ActionResult(ok: true, message: "Pressed \(c.display) in \(appName)\(why).", fallback: step.fallback)
    }

    /// A web page in a browser handles its own shortcuts: Excalidraw's ⌘A selects the drawing,
    /// ⌘Z undoes a stroke, Google Docs' ⌘S saves. The browser's menu command for the same keys
    /// never reaches the page (live 22 Dec: ⌘A became Edit › Select All in Edge and the board stayed
    /// as it was), so there the page gets real keys. Not for copy, cut and paste (the menu fires
    /// the page's clipboard events and works in the background) or the browser's own tab, window and
    /// Back / Forward shortcuts (browserOwns).
    static func pageGetsKeys(_ c: KeyCombo, pid: pid_t) -> Bool {
        guard c.has(.command) || c.has(.control), RunningApps.isBrowser(pid) else { return false }
        if browserOwns(c) || isClipboard(c) { return false }
        // Behind the person's own work, real keys mean bringing the browser forward for a moment. Never
        // for a text box: after a real ⌘A there, the person's next letter would replace the whole
        // draft. Find, save and print need the page's answer first, longer than that moment. The
        // menu command does all of these silently.
        if !RunningApps.isActive(pid) {
            if RunningApps.app(pid)?.isHidden == true || focusMayBeText(pid) { return false }
            if ["f", "s", "p"].contains((c.keyName ?? "").lowercased()) { return false }
        }
        return focusInWebPage(pid)
    }

    /// Shortcuts meant for the browser: tabs, windows, address bar, reload, full screen, quit. Also
    /// ⌘[ and ⌘]: a few pages use them, but here they nearly always mean Back and Forward, which the
    /// menu does without bringing the browser to the front.
    static func browserOwns(_ c: KeyCombo) -> Bool {
        let k = (c.keyName ?? "").lowercased()
        if c.has(.control) && !c.has(.command) { return k == "tab" }      // next / previous tab
        guard c.has(.command) else { return false }
        if c.has(.control) { return k == "f" }                               // full screen
        if c.has(.option) { return ["left", "right", "i", "j"].contains(k) }   // tabs, developer tools
        if c.has(.shift) { return ["t", "n", "w", "r"].contains(k) }          // reopen tab, private window, close window, hard reload
        return ["t", "n", "w", "q", "l", "r", "h", "m", "[", "]",
                "1", "2", "3", "4", "5", "6", "7", "8", "9"].contains(k)
    }

    static func isClipboard(_ c: KeyCombo) -> Bool {
        let k = (c.keyName ?? "").lowercased()
        if k == "v" { return c.has(.command) && !c.has(.control) }            // also paste as plain text (⇧⌘V, ⌥⇧⌘V)
        return c.modifiers == [.command] && ["c", "x"].contains(k)
    }

    /// The focus is in something the person can type in (a field, a password field, a rich editor like
    /// Gmail's), or can't be read: then no real keys while the browser is behind other work.
    static func focusMayBeText(_ pid: pid_t) -> Bool {
        guard let f = AX.element(AX.app(pid), kAXFocusedUIElementAttribute),
              let v = AX.batch(f, [kAXRoleAttribute, "AXEditableAncestor"]).values else { return true }
        let role = AX.stringValue(v[0]) ?? ""
        return role.isEmpty || v[1] != nil || ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"].contains(role)
    }

    /// The keyboard focus is in the page (an AXWebArea or inside one), not the address bar or the
    /// browser's own controls. Unknown focus counts as the page: that is where it almost always is.
    static func focusInWebPage(_ pid: pid_t) -> Bool {
        guard let el = AX.element(AX.app(pid), kAXFocusedUIElementAttribute) else { return true }
        return inWebPage(el)
    }

    /// Inside a web page, in a browser or an app that shows one. Can't be read = yes.
    static func inWebPage(_ element: AXUIElement) -> Bool {
        var el = element
        for _ in 0..<40 {
            let role = AX.role(el)
            if role == "AXWebArea" { return true }
            if role == "AXWindow" || role == "AXApplication" || role == "AXToolbar" { return false }
            guard let up = AX.element(el, kAXParentAttribute) else { return true }   // couldn't read on: the page
            el = up
        }
        return true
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
