// press #N / type #N: act on an element from the snapshot's table, after checking it
// is still the same element: role, frame within 2 pt, and the same label (a table that
// reloads keeps its row objects in place, so row 7 can show another message).

import AppKit
import VeloDiveShared

extension Executor {
    /// The element #n, re-read and checked. Returns the element or a failure.
    func checkedElement(_ n: Int, _ s: Step) -> (UIElement?, ActionResult?) {
        guard let snap = s.context.snapshot else {
            return (nil, ActionResult(ok: false, message: "I have no element list yet. Read the screen first."))
        }
        guard let el = snap.element(n) else {
            return (nil, ActionResult(ok: false, message: "There is no #\(n) in the element list. Read the screen again."))
        }
        guard let ax = el.ax else { return (el, nil) }
        // One batched read: role, labels, frame, enabled, children.
        let (read, err) = AXNodeRead.read(ax, timeout: AX.actionTimeout)
        guard let node = read else {
            let why = err == .invalidUIElement ? "is gone (the screen changed)" : "did not answer"
            return (nil, ActionResult(ok: false, message: "\(Executor.describe(el)) \(why). Read the screen again."))
        }
        let role = AXRoles.short(role: node.role, subrole: node.subrole)
        if role != el.role {
            return (nil, ActionResult(ok: false, message: "#\(n) changed (it is now a \(role)). Read the screen again."))
        }
        if let f = node.frame, !Executor.sameFrame(listed: el.frame, now: f) {
            return (nil, ActionResult(ok: false, message: "\(Executor.describe(el)) moved since the screen was read. Read the screen again."))
        }
        if !el.title.isEmpty, let now = LabelCheck.changed(listed: el.title, node: node) {
            let shows = now.isEmpty ? "no label" : Executor.quoted(now)
            return (nil, ActionResult(ok: false, message: "#\(n) now shows \(shows), not \(Executor.quoted(el.title)). Read the screen again."))
        }
        if !node.enabled {
            return (nil, ActionResult(ok: false, message: "\(Executor.describe(el)) is disabled right now."))
        }
        return (el, nil)
    }

    /// Same element position: frames within 2 pt. The snapshot lists only the visible part
    /// of a partly scrolled element, so a listed frame that is a clipped piece of the
    /// current frame (current one larger, containing it) also counts.
    static func sameFrame(listed: CGRect, now: CGRect) -> Bool {
        let close = abs(now.minX - listed.minX) <= 2 && abs(now.minY - listed.minY) <= 2
            && abs(now.width - listed.width) <= 2 && abs(now.height - listed.height) <= 2
        if close { return true }
        let clipped = now.width >= listed.width + 2 || now.height >= listed.height + 2
        return clipped && now.insetBy(dx: -2, dy: -2).contains(listed)
    }

    /// The centre of the element's visible part (a big, partly scrolled text area's centre
    /// may be off screen).
    func visibleCenter(_ el: UIElement, _ s: Step) -> CGPoint {
        var r = el.frame
        if let snap = s.context.snapshot, snap.pid == el.pid, let w = snap.windowFrame {
            let i = r.intersection(w)
            if !i.isNull, i.width >= 1, i.height >= 1 { r = i }
        }
        let d = r.intersection(Displays.desktopBounds())
        if !d.isNull, d.width >= 1, d.height >= 1 { r = d }
        return CGPoint(x: r.midX, y: r.midY)
    }

    // MARK: press #N

    func press(_ n: Int, _ s: Step) -> ActionResult {
        if !s.dryRun, let denied = needsAccessibility() { return denied }
        let (found, failure) = checkedElement(n, s)
        guard let el = found else { return failure! }
        if let why = PowerGuard.refusal(pid: el.pid) ?? el.ax.flatMap({ PowerGuard.refusal(for: $0) }) {
            return ActionResult(ok: false, message: why)
        }
        let name = Executor.describe(el)
        // The last resort after a press that changed nothing: found again just now, and only while its
        // app is still in front (the person may have moved on).
        if s.context.realPointer {
            guard s.dryRun || RunningApps.isActive(el.pid) else { return ActionResult(ok: false, message: "\(RunningApps.name(of: el.pid)) isn't in front any more.") }
            return realPointerClick(visibleCenter(el, s), button: .left, count: 1, s)
        }
        let isText = el.role.hasSuffix("field") || el.role == "textarea" || el.role == "combobox"
        // An element from agent-desktop's list: press it by its ref (exact, the pointer stays put).
        if !s.dryRun, el.ax == nil, let ref = AgentDesktopBridge.shared.ref(index: n, pid: el.pid) {
            indicate(el.center, "press", s)
            let r = AgentDesktopBridge.shared.queue.sync { AgentDesktopBridge.shared.act("desktop_click", ["ref_id": ref, "timeout_ms": 3000]) }
            if r.ok { return ActionResult(ok: true, message: "Pressed \(name) (agent-desktop; the pointer stayed put).") }
            Log.info("agent-desktop click on #\(n) failed (\(r.message)); falling back", "control")
        }

        if s.dryRun {
            guard let ax = el.ax else { return ActionResult(ok: true, message: "Would click the centre of \(name).") }
            if isText { return ActionResult(ok: true, message: "Would focus \(name).") }
            let acts = AX.actions(ax)
            if let a = [kAXPressAction, kAXConfirmAction, kAXPickAction].first(where: acts.contains) {
                return ActionResult(ok: true, message: "Would press \(name) (\(a)).")
            }
            return ActionResult(ok: true, message: "Would click the centre of \(name) (it has no press action).")
        }
        indicate(visibleCenter(el, s), "press", s)
        if !s.background, !RunningApps.isActive(el.pid) {
            RunningApps.activate(el.pid, cancelled: { s.cancelled })
        }
        if let ax = el.ax {
            if isText {
                if AX.set(ax, kAXFocusedAttribute, kCFBooleanTrue) == .success {
                    let focused = AX.bool(ax, kAXFocusedAttribute)
                    return ActionResult(ok: true, message: "Focused \(name).", verified: focused)
                }
            } else {
                let acts = AX.actions(ax)
                let page = RunningApps.isChromiumFamily(el.pid) || Executor.inWebPage(ax)     // asked before: it may be gone after
                for a in [kAXPressAction, kAXConfirmAction, kAXPickAction] where acts.contains(a) {
                    let err = AX.perform(ax, a)
                    if err == .success {
                        var r = ActionResult(ok: true, message: "Pressed \(name).")
                        r.late = page
                        return r
                    }
                    if err == .cannotComplete {
                        // The app blocked while handling the press (it opened a modal
                        // dialog, for example). It most likely happened: never press again.
                        var r = ActionResult(ok: true, message: "Pressed \(name); the app is busy (it may be showing a dialog).")
                        r.late = true
                        return r
                    }
                }
                if let row = AXActions.selectableAncestor(ax), AX.set(row, kAXSelectedAttribute, kCFBooleanTrue) == .success {
                    return ActionResult(ok: true, message: "Selected \(name).", verified: AX.bool(row, kAXSelectedAttribute))
                }
                // Never AXShowMenu here: press is a left click, and web text or headings
                // that only offer AXShowMenu would open a context menu instead.
            }
        }
        // No press action: click its centre, the same ladder as `click` (the AX hit test
        // there can still press a link or button around it without moving the pointer).
        var r = clickAt(visibleCenter(el, s), button: .left, count: 1, pid: el.pid, tryAX: true, s)
        if r.ok { r.message = "\(name) has no press action, so I clicked its centre: \(r.message)" }
        return r
    }

    // MARK: type #N text

    func typeInto(_ n: Int, _ text: String, _ s: Step) -> ActionResult {
        if !s.dryRun, let denied = needsAccessibility() { return denied }
        let (found, failure) = checkedElement(n, s)
        guard let el = found else { return failure! }
        let name = Executor.describe(el)
        if let why = PowerGuard.refusal(pid: el.pid) { return ActionResult(ok: false, message: why) }
        // An element from agent-desktop's list: type into it by its ref.
        if !s.dryRun, el.ax == nil, !el.isSecure, let ref = AgentDesktopBridge.shared.ref(index: n, pid: el.pid) {
            let plain = text.hasSuffix("\n") ? String(text.dropLast()) : text
            indicate(el.center, "type", s)
            // As a person does it: focus the field, select what it holds, type over it with real key
            // presses. Live: a value set through accessibility put "youtube.com" in Safari's address
            // bar, but Enter reloaded the old page (Safari never saw it typed). Only when a text
            // field really has the cursor (select-all and letters elsewhere would hit the page).
            let focus = AgentDesktopBridge.shared.queue.sync {
                AgentDesktopBridge.shared.act("desktop_focus", ["ref_id": ref, "timeout_ms": 2000])
            }
            var ready = false
            var field: AXUIElement?
            if focus.ok, !plain.isEmpty, let f = AppFacts.focusedTextElement(pid: el.pid) {
                // The focused field must be the one aimed at (its frame overlaps #N's): select-all and
                // keys in another field would wipe or fill the wrong one.
                if let fr = AX.frame(f), !fr.insetBy(dx: -6, dy: -6).intersects(el.frame) {
                    Log.info("type #\(n): the focus went to another field; setting the value instead", "control")
                } else {
                    field = f
                    // Select what the field holds (so the keys replace it), or empty it.
                    ready = AppFacts.selectAllInFocused(pid: el.pid)
                    if !ready {
                        _ = AgentDesktopBridge.shared.queue.sync {
                            AgentDesktopBridge.shared.act("desktop_clear", ["ref_id": ref, "timeout_ms": 2000])
                        }
                        ready = (AppFacts.focusedValue(pid: el.pid) ?? "x").isEmpty
                    }
                    if !ready { Log.info("type #\(n): couldn't select or clear the field's text; setting the value instead", "control") }
                }
            }
            if ready {
                // The field handle lets typeWithKeys see whether the keys landed (and bring the app
                // forward for one step when an inactive app drops them).
                var typed = typeWithKeys(plain, pid: el.pid, field: field, secure: false, s)
                let now = AppFacts.focusedValue(pid: el.pid, waitingFor: plain)
                // Three cases: exactly the text (verified); the text plus a completion the app added
                // (it landed: Safari's address bar completes "youtube.com/…"); nothing of it (the
                // keys were dropped: set the value instead, below).
                let landed = now.map { TextMatch.same($0, plain) ? true : (TextMatch.contains($0, plain) ? nil : false) }
                if typed.ok, landed != .some(false) {
                    typed.verified = landed ?? nil
                    typed.message = "Typed into \(name)" + (landed == true ? "." : " (the field shows “\(String((now ?? "").prefix(50)))”).")
                    if text.hasSuffix("\n") {
                        var enter = pressReturn(pid: el.pid, s)
                        enter.message = typed.message + " " + enter.message
                        enter.verified = typed.verified
                        return enter
                    }
                    return typed
                }
                Log.info("typing with keys into #\(n) didn't land (\(typed.message); field: “\(String((now ?? "").prefix(40)))”); setting the value instead", "control")
            }
            // "type #N text" REPLACES what the field holds. Live: a search box that already had
            // words got the new words typed after them, so the search was wrong. Clear first.
            // agent-desktop's `type` is refused on web search boxes unless they have focus
            // (POLICY_DENIED); clear + set-value works everywhere and replaces cleanly (tested on
            // YouTube's search box). Then focus the field so a following Enter reaches it.
            let r = AgentDesktopBridge.shared.queue.sync { () -> (ok: Bool, message: String) in
                let bridge = AgentDesktopBridge.shared
                _ = bridge.act("desktop_clear", ["ref_id": ref, "timeout_ms": 3000])
                var out = bridge.act("desktop_set_value", ["ref_id": ref, "value": plain, "timeout_ms": 4000])
                if !out.ok { out = bridge.act("desktop_type", ["ref_id": ref, "text": plain, "timeout_ms": 5000]) }
                if out.ok { _ = bridge.act("desktop_focus", ["ref_id": ref, "timeout_ms": 2000]) }
                return out
            }
            if r.ok {
                let now = AppFacts.focusedValue(pid: el.pid, waitingFor: plain)
                let exact = now.map { TextMatch.same($0, plain) }
                // Return only when the text is there (else the old query would be sent again).
                var enterNote = ""
                if text.hasSuffix("\n") {
                    if exact != false || now.map({ TextMatch.contains($0, plain) }) == true {
                        enterNote = " " + pressReturn(pid: el.pid, s).message
                    } else {
                        enterNote = " Return was not pressed: the field doesn't show the text."
                    }
                }
                return ActionResult(ok: true, message: "Typed into \(name) (agent-desktop)"
                                    + (exact == false ? " (the field now holds “\(String((now ?? "").prefix(50)))”)." : ".") + enterNote, verified: exact)
            }
            Log.info("agent-desktop type into #\(n) failed (\(r.message)); falling back", "control")
        }
        var body = text
        let submit = body.hasSuffix("\n") || body.hasSuffix("\r")
        if submit { body = String(body.dropLast()) }
        if body.hasSuffix("\r") { body = String(body.dropLast()) }
        // "type #N" with no text at all empties the field; "type #N \n" only presses Return in it.
        let clearing = text.isEmpty

        if s.dryRun {
            if clearing {
                return ActionResult(ok: el.ax != nil, message: el.ax == nil ? "\(name) can't be cleared through accessibility."
                                                                            : "Would clear \(name) through accessibility.")
            }
            let how = el.ax == nil ? "by clicking it and typing" : "through accessibility"
            return ActionResult(ok: true, message: "Would put \(body.count) characters into \(name) \(how)\(submit ? ", then press Return" : "").")
        }
        indicate(visibleCenter(el, s), "type", s)
        if !s.background, !RunningApps.isActive(el.pid) {
            RunningApps.activate(el.pid, cancelled: { s.cancelled })
        }

        var result: ActionResult
        if let ax = el.ax {
            AX.set(ax, kAXFocusedAttribute, kCFBooleanTrue)
            let rawRole = AX.role(ax)
            let replace = TextEntry.singleLineRoles.contains(rawRole) || el.role == "searchfield"
            if body.isEmpty && !clearing {
                result = ActionResult(ok: true, message: "Focused \(name).")
            } else {
                switch TextEntry.enter(body, into: ax, replace: replace, secure: el.isSecure) {
                case .done(let verified):
                    result = ActionResult(ok: true, message: clearing ? "Cleared \(name)." : "Typed into \(name).",
                                          verified: el.isSecure ? nil : verified)
                case .ambiguous:
                    // Accepted (or queued in a busy app) but not seen yet: report it, never
                    // type it a second time.
                    return ActionResult(ok: true, message: clearing
                                            ? "Asked \(name) to clear, but could not read it back to check."
                                            : "Entered the text into \(name), but could not read it back to check.",
                                        verified: false)
                case .notPossible, .ignored:
                    // .ignored: the app accepted the write but the field reads exactly as
                    // before (Chromium editors drop AXSelectedText): nothing was written.
                    if clearing {
                        return ActionResult(ok: false, message: "\(name) can't be cleared through accessibility. "
                                            + "Use key cmd+a, then key delete, to clear it.")
                    }
                    result = typeWithKeys(body, pid: el.pid, field: ax, secure: el.isSecure, s)
                    if result.ok { result.message = "Typed into \(name)" + (result.verified == nil ? " (not verified)." : ".") }
                }
            }
        } else if clearing {
            return ActionResult(ok: false, message: "\(name) can't be cleared through accessibility.")
        } else {
            // No AX handle: click it first, then type.
            let c = clickAt(visibleCenter(el, s), button: .left, count: 1, pid: el.pid, tryAX: true, s)
            guard c.ok else { return c }
            result = typeWithKeys(body, pid: el.pid, field: nil, secure: el.isSecure, s)
            if c.fallback != nil && result.fallback == nil { result.fallback = c.fallback }
        }
        guard result.ok, submit else { return result }
        var enter = pressReturn(pid: el.pid, s)
        enter.message = result.message + " " + enter.message
        enter.fallback = enter.fallback ?? result.fallback
        enter.verified = result.verified
        return enter
    }
}

enum AXActions {
    /// The element itself or a near ancestor that can be selected (table/outline rows).
    static func selectableAncestor(_ e: AXUIElement) -> AXUIElement? {
        var cur: AXUIElement? = e
        for _ in 0..<4 {
            guard let c = cur else { return nil }
            let role = AX.role(c)
            if role == "AXRow" || role == "AXCell" || role == "AXOutlineRow" {
                if AX.isSettable(c, kAXSelectedAttribute) { return c }
            }
            if role == "AXWindow" || role == "AXApplication" { return nil }
            cur = AX.element(c, kAXParentAttribute)
        }
        return nil
    }
}

/// Is a listed label still what the element shows? The planner chose #N by its label, so
/// a recycled row or cell (same object, same frame, new content) must not be pressed.
enum LabelCheck {
    /// nil when `listed` is still the element's label: its own title, description,
    /// placeholder, value or fallback name, or a text or image inside it (where rows,
    /// cells and web buttons get their label). Otherwise what it shows now ("" when it
    /// shows nothing). When the inside could not be read completely, nil: never refuse on
    /// a guess.
    static func changed(listed: String, node n: AXNodeRead) -> String? {
        var want = listed
        let prefix = want.hasSuffix("…")      // the listing cut a long label
        if prefix { want.removeLast() }
        func matches(_ s: String) -> Bool {
            let c = AXWalk.clean(s, max: 10_000)
            return !c.isEmpty && (prefix ? c.hasPrefix(want) : c == want)
        }
        func labels(_ x: AXNodeRead) -> [String] {
            return [x.title, x.desc, x.placeholder, AX.stringValue(x.valueObject) ?? "", AXWalk.fallbackTitle(x)]
        }
        let own = labels(n)
        if own.contains(where: matches) { return nil }

        // Breadth first through what is inside, like the reader's walk, with a small cap.
        let deadline = nowMillis() + 150
        var queue = Array(n.children.prefix(40))
        var head = 0
        var firstText: String?
        while head < queue.count {
            if head >= 60 || nowMillis() > deadline { return nil }
            let (read, err) = AXNodeRead.read(queue[head], timeout: AX.actionTimeout)
            head += 1
            guard let c = read else {
                if err == .cannotComplete { return nil }
                continue
            }
            let texts = labels(c)
            if texts.contains(where: matches) { return nil }
            if firstText == nil { firstText = texts.map { AXWalk.clean($0, max: 80) }.first { !$0.isEmpty } }
            if c.isSecure || AXRoles.isTextInput(role: c.role, subrole: c.subrole) { continue }
            queue.append(contentsOf: c.children.prefix(40))
        }
        return own.map { AXWalk.clean($0, max: 80) }.first { !$0.isEmpty } ?? firstText ?? ""
    }
}
