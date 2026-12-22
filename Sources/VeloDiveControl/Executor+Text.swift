// type <text>: into whatever has keyboard focus in the target app.
// AX insert at the caret with read-back first; key events second; a one-step
// foreground fallback when a background app ignores posted keys.

import AppKit
import VeloDiveShared

extension Executor {
    /// Do keys posted to this app's pid work while it is not active? Measured on macOS 27
    /// with TextEdit: unicode text and arrow keys reach the focused text view, but ⌘
    /// shortcuts do nothing (menu commands need a key window, which an inactive app does
    /// not have). Chromium/Electron web content drops synthetic input that did not come
    /// through the HID stream. Those cases get one step in front instead.
    static func keysReachInactive(_ pid: pid_t, _ combo: KeyCombo? = nil) -> Bool {
        if let c = combo, c.has(.command) { return false }
        return !RunningApps.isChromiumFamily(pid)
    }

    /// Keys posted to the pid get there: never for Chromium/Electron (they drop synthetic
    /// input outside the HID stream, active or not), else when the app is in front or
    /// takes them while inactive.
    static func takesPidKeys(_ pid: pid_t, _ combo: KeyCombo? = nil) -> Bool {
        if RunningApps.isChromiumFamily(pid) { return false }
        return RunningApps.isActive(pid) || keysReachInactive(pid, combo)
    }

    /// Foreground: bring `pid` to the front before real (HID) keys or text, which go to
    /// whatever app is in front. nil only once NSWorkspace reports it frontmost (activation
    /// plus up to 0.4 s for a late one); else why nothing was sent.
    func bringForward(_ pid: pid_t, _ s: Step) -> ActionResult? {
        if RunningApps.bringToFront(pid, cancelled: { s.cancelled }) { return nil }
        if s.cancelled { return ActionResult(ok: false, message: "Stopped.") }
        let now = RunningApps.frontmostPID().flatMap { $0 == pid ? nil : " (\(RunningApps.name(of: $0)) is still in front)" } ?? ""
        return ActionResult(ok: false, message: "\(RunningApps.name(of: pid)) did not come to the front\(now), so nothing was sent.")
    }

    func typeText(_ text: String, _ s: Step) -> ActionResult {
        if !s.dryRun, let denied = needsAccessibility() { return denied }
        guard let pid = targetPID(s) else { return ActionResult(ok: false, message: "There is no app to type into.") }
        if let why = PowerGuard.refusal(pid: pid) { return ActionResult(ok: false, message: why) }
        let appName = RunningApps.name(of: pid)
        var body = text
        let submit = body.hasSuffix("\n") || body.hasSuffix("\r")
        if submit { body = String(body.dropLast()) }
        if body.hasSuffix("\r") { body = String(body.dropLast()) }
        if s.dryRun {
            return ActionResult(ok: true, message: "Would type \(body.count) characters into the focused element of \(appName)"
                                + (submit ? ", then press Return." : "."))
        }
        if !s.background, let notFront = bringForward(pid, s) { return notFront }

        var result: ActionResult
        if body.isEmpty {
            // "type \n": only Return, wherever the focus is.
            result = ActionResult(ok: true, message: "Nothing to type.")
        } else {
            // Never type blindly: the text goes only into a text box that has the cursor.
            let found = focusedInput(pid)
            guard let field = found.input else {
                if let r = typeWithoutAccessibility(body, pid: pid, focusSeen: found.sawFocus, s) {
                    result = r
                } else {
                    let hasWindow = WindowList.read().contains { $0.pid == pid && $0.layer == 0 && $0.alpha > 0 }
                    return ActionResult(ok: false, message: hasWindow
                                            ? "No text box has the cursor in \(appName) — press a text box first."
                                            : "\(appName) has no window open to type into.")
                }
                guard result.ok, submit else { return result }
                return withReturn(result, pid: pid, s)
            }
            indicate(visibleMiddle(field.frame, pid: pid, s), "type", s)
            switch TextEntry.enter(body, into: field.element, replace: false, secure: field.secure) {
            case .done(let verified):
                result = ActionResult(ok: true, message: "Typed into \(appName).", verified: field.secure ? nil : verified)
            case .ambiguous:
                return ActionResult(ok: true, message: "Entered the text in \(appName), but could not read it back to check.",
                                    verified: false)
            case .notPossible, .ignored:
                result = typeWithKeys(body, pid: pid, field: field.element, secure: field.secure, s)
            }
        }
        guard result.ok, submit else { return result }
        return withReturn(result, pid: pid, s)
    }

    /// Return after typed text ("type …\n").
    private func withReturn(_ typed: ActionResult, pid: pid_t, _ s: Step) -> ActionResult {
        var enter = pressReturn(pid: pid, s)
        enter.message = typed.message + " " + enter.message
        enter.fallback = enter.fallback ?? typed.fallback
        enter.verified = typed.verified
        return enter
    }

    /// The element with the keyboard focus in `pid`, when it takes text: a text field or
    /// area, search field, combo box, or editable web content. `sawFocus`: the app named a
    /// focused element at all (false when it has none or does not answer).
    struct FocusedInput {
        let element: AXUIElement
        let secure: Bool
        let frame: CGRect?
    }

    func focusedInput(_ pid: pid_t) -> (input: FocusedInput?, sawFocus: Bool) {
        let app = AX.app(pid)
        func read() -> (FocusedInput?, Bool) {
            guard let f = AX.element(app, kAXFocusedUIElementAttribute) else { return (nil, false) }
            guard let v = AX.batch(f, [kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
                                       "AXEditableAncestor"]).values else { return (nil, true) }
            let role = AX.stringValue(v[0]) ?? "", sub = AX.stringValue(v[1]) ?? ""
            let secure = AXRoles.isSecure(role: role, subrole: sub)
            // AXEditableAncestor: inside contenteditable web content (WebKit, Chromium).
            let editable = secure || AXRoles.isTextInput(role: role, subrole: sub) || v[4] != nil
                || (role != "AXWebArea" && role != "AXWindow" && AX.isSettable(f, kAXSelectedTextAttribute))
            return (editable ? FocusedInput(element: f, secure: secure, frame: AX.frame(position: v[2], size: v[3])) : nil, true)
        }
        var r = read()
        // Electron/Chromium build their tree on demand: switch it on and look once more.
        if r.0 == nil, RunningApps.isChromiumFamily(pid), RunningApps.enableWebAccessibility(pid) {
            usleep(150_000)
            r = read()
        }
        return (r.0, r.1)
    }

    /// Apps that show nothing to accessibility at all (some games, terminals drawn on the
    /// GPU) still get the text as key presses, reported as not verified. nil when the app
    /// does take part in accessibility (then the caller refuses to type blindly).
    private func typeWithoutAccessibility(_ text: String, pid: pid_t, focusSeen: Bool, _ s: Step) -> ActionResult? {
        guard !focusSeen else { return nil }
        let app = AX.app(pid)
        let axWindows = AX.batch(app, [kAXWindowsAttribute, kAXRoleAttribute])
        // The app answers accessibility (it has a role or lists windows): it simply has no
        // focus. A hung app (no answer in time) gets nothing either.
        if axWindows.error == .cannotComplete { return nil }
        if let v = axWindows.values, v[1] != nil || !AX.asElements(v[0]).isEmpty { return nil }
        guard let win = WindowList.mainWindowFrame(pid: pid, in: WindowList.read()) else { return nil }
        indicate(CGPoint(x: win.midX, y: win.midY), "type", s)
        var r = typeWithKeys(text, pid: pid, field: nil, secure: false, s)
        if r.ok {
            r.message = "Typed into \(RunningApps.name(of: pid)) with key presses; it doesn't show its text boxes to accessibility, "
                + "so I can't check where the text went."
            r.verified = nil
        }
        return r
    }

    /// Cells: Return goes down, Shift-Return up.
    static func isSheet(_ pid: pid_t) -> Bool {
        let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        if ["com.microsoft.Excel", "com.apple.iWork.Numbers", "com.apple.Numbers"].contains(id) { return true }
        guard let w = AppFacts.element(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute), let title = AppFacts.string(w, kAXTitleAttribute) else { return false }
        return title.contains("Google Sheets") || title.contains(".xlsx") || title.contains(".ods")
    }

    /// Types with unicode key events: HID in foreground; to the pid in background when the
    /// app takes them, else real keys (directly when it is in front, else one step in
    /// front). Verifies by reading the field when it can. Never says "typed" when the
    /// read-back shows the text is not there.
    func typeWithKeys(_ text: String, pid: pid_t, field: AXUIElement?, secure: Bool, _ s: Step) -> ActionResult {
        guard !text.isEmpty else { return ActionResult(ok: true, message: "Nothing to type.") }
        let appName = RunningApps.name(of: pid)
        let soft = !(text.contains(where: { $0.isNewline }) && Executor.isSheet(pid))
        // Where the keys go: the caret and the field's length, so the read-back looks at the
        // typed part only (also at the end of a long field). No caret known, or a selection
        // the keys replace: the whole value too.
        let mark = secure ? nil : field.flatMap { TextEntry.mark($0) }
        let before = (mark == nil || (mark?.selected ?? 0) > 0) ? TextEntry.readValue(field, secure: secure) : nil
        // No readable value (big documents, some editors): the character count grows instead.
        let beforeCount = before == nil && mark == nil && !secure ? TextEntry.charCount(field) : nil
        func seen(_ wait: TimeInterval) -> Bool? {
            guard let f = field else { return nil }
            if mark != nil || before != nil {
                return TextEntry.confirmInsert(text, into: f, mark: mark, before: before, settle: wait)
            }
            guard let c0 = beforeCount else { return nil }
            let end = Date().addingTimeInterval(wait)
            repeat {
                if let c = TextEntry.charCount(f), c > c0 { return true }
                usleep(10_000)
            } while Date() < end
            return false
        }
        /// The result for keys that were sent. Not seen in the field is a failure, but
        /// worded so the planner reads the screen instead of typing it again.
        func sent(_ v: Bool?, fallback: String? = nil) -> ActionResult {
            switch v {
            case true?: return ActionResult(ok: true, message: "Typed into \(appName).", verified: true, fallback: fallback)
            case nil: return ActionResult(ok: true, message: "Typed into \(appName) (not verified).", fallback: fallback)
            case false?:
                return ActionResult(ok: false, message: "Sent the text to \(appName) as key presses, but it has not shown up in "
                                    + "the field. Read the screen before typing it again.", verified: false, fallback: fallback)
            }
        }
        if !s.background {
            if let notFront = bringForward(pid, s) { return notFront }
            guard poster.typeText(text, to: .hid, softBreaks: soft, cancelled: { s.cancelled }) else { return ActionResult(ok: false, message: "Stopped.") }
            return sent(seen(0.3))
        }
        if Executor.takesPidKeys(pid) {
            guard poster.typeText(text, to: .pid(pid), softBreaks: soft, cancelled: { s.cancelled }) else { return ActionResult(ok: false, message: "Stopped.") }
            let v = seen(0.4)
            if v != false { return sent(v) }
            if seen(0.3) == true { return sent(true) }          // late, not lost: never type it again
            // The app was in front, so it had the keys: real keys would go to the same
            // place (and could double the text). Report it instead.
            if RunningApps.isActive(pid) { return sent(false) }
            // Dropped by the inactive app: one step in front.
        }
        let step = oneStepInFront(pid, s) { self.poster.typeText(text, to: .hid, softBreaks: soft, cancelled: { s.cancelled }) }
        guard step.ok else {
            if s.cancelled { return ActionResult(ok: false, message: "Stopped.") }
            return ActionResult(ok: false, message: "\(appName) did not take the typing, and it could not be brought forward.")
        }
        return sent(seen(0.3), fallback: step.fallback)
    }

    /// Brings `pid` forward, runs `body` (real HID events), then gives the front back to
    /// the app the user was in. For the few steps background mode cannot do.
    func oneStepInFront(_ pid: pid_t, _ s: Step, _ body: () -> Bool) -> (ok: Bool, fallback: String?) {
        let prev = RunningApps.frontmostPID()
        let name = RunningApps.name(of: pid)
        // Already the active app: real keys go straight to it. (Not `prev == pid`: that
        // can be the top window's owner while another app, even VeloDive, is active.)
        if RunningApps.isActive(pid) { return (body(), nil) }
        guard RunningApps.activate(pid, wait: 0.6, cancelled: { s.cancelled }) else {
            if let p = prev { RunningApps.undoLateActivation(of: pid, backTo: p) }
            return (false, nil)
        }
        usleep(60_000)          // let the key window settle before the events arrive
        let ok = body()
        usleep(80_000)          // let the window server route the last events
        if let p = prev, p != pid, !s.cancelled, !RunningApps.activate(p, wait: 0.5) {
            RunningApps.undoLateActivation(of: pid, backTo: p)      // keep trying for a moment
        }
        return (ok, "brought \(name) to the front for one step")
    }
}
