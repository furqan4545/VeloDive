// Builds and posts CGEvents: to the HID stream (foreground: real pointer, front app)
// or to one process (background: CGEvent.postToPid, the pointer never moves).
//
// Every event comes from one private CGEventSource (the user's real modifier keys do
// not leak in), carries veloDiveSyntheticEventTag in .eventSourceUserData (so the input
// guard can tell our events from the user's) and is never suppressed after real input
// (localEventsSuppressionInterval 0). Mouse AND scroll events posted to a pid carry the
// target window number (fields 91/92): events posted to a process skip the window
// server's hit test, and without a window AppKit has nowhere to route them (Freefall
// forgot this for scroll, so its background scrolling did nothing).
//
// Keys and buttons that are down are tracked, so cancel can release them from any thread.

import AppKit
import CoreGraphics
import VeloDiveShared

enum PostTarget: Equatable {
    case hid
    case pid(pid_t)
}

final class EventPoster {
    static let shared = EventPoster()

    let source: CGEventSource?

    private let lock = NSLock()
    /// Foreground steps: pointer moves glide along an eased path instead of jumping (set by the
    /// executor around each step, on its queue).
    var glidesPointer = false
    private var heldKeys: [(code: CGKeyCode, target: PostTarget)] = []
    private var heldButtons: [(button: MouseButton, point: CGPoint, target: PostTarget, window: CGWindowID?)] = []

    private init() {
        source = CGEventSource(stateID: .privateState)
        source?.userData = veloDiveSyntheticEventTag
        source?.localEventsSuppressionInterval = 0
    }

    // MARK: Delivery

    private func deliver(_ ev: CGEvent, _ target: PostTarget, window: CGWindowID? = nil) {
        ev.setIntegerValueField(.eventSourceUserData, value: veloDiveSyntheticEventTag)
        switch target {
        case .hid:
            ev.post(tap: .cghidEventTap)
        case .pid(let pid):
            if let w = window {
                ev.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(w))
                ev.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(w))
            }
            ev.postToPid(pid)
        }
    }

    // MARK: Keys

    /// Presses a combo: modifiers down in order (flags growing), the key down and up with
    /// all flags, modifiers up in reverse. Returns false if cancelled before the key went down.
    @discardableResult
    func keyCombo(_ combo: KeyCombo, to target: PostTarget, cancelled: () -> Bool) -> Bool {
        var flags = CGEventFlags()
        var down: [KeyCombo.Modifier] = []
        defer {
            // Always let go of the modifiers we pressed, even when cancelled midway.
            for m in down.reversed() {
                flags.remove(m.flag)
                keyEvent(m.code, down: false, flags: flags, target)
            }
        }
        for m in combo.modifiers {
            if cancelled() { return false }
            flags.insert(m.flag)
            keyEvent(m.code, down: true, flags: flags, target)
            down.append(m)
        }
        guard let s = combo.stroke else { return true }   // a lone modifier: done
        if cancelled() { return false }
        let all = flags.union(s.flags)
        keyEvent(s.code, down: true, flags: all, target)
        usleep(8_000)
        keyEvent(s.code, down: false, flags: all, target)
        return true
    }

    /// One key event; tracks key-downs so releaseAll can undo them.
    private func keyEvent(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, _ target: PostTarget) {
        guard let ev = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        ev.flags = flags
        lock.lock()
        if down { heldKeys.append((code, target)) }
        else if let i = heldKeys.lastIndex(where: { $0.code == code && $0.target == target }) { heldKeys.remove(at: i) }
        deliver(ev, target)
        lock.unlock()
    }

    /// Types text as unicode key events (at most 20 UTF-16 units each, never splitting a
    /// character), so any character works on any layout. Newlines become Return and tabs
    /// Tab key presses, because apps that read key codes ignore a unicode "\n". Text after the line break
    /// means it is a new line in the text: Shift-Return, which chat apps don't take for Send (softBreaks). In a
    /// spreadsheet that goes up a cell, so a list there is typed with plain Returns.
    @discardableResult
    func typeText(_ text: String, to target: PostTarget, softBreaks: Bool = true, cancelled: () -> Bool) -> Bool {
        var chunk = ""
        var units = 0
        func flush() -> Bool {
            guard !chunk.isEmpty else { return true }
            if cancelled() { return false }
            unicodeEvent(chunk, target)
            chunk = ""
            units = 0
            usleep(3_000)     // some apps drop very fast synthetic keys
            return true
        }
        for (i, ch) in zip(text.indices, text) {
            if ch == "\n" || ch == "\r\n" || ch == "\r" || ch == "\t" {
                guard flush(), !cancelled() else { return false }
                let code: CGKeyCode = ch == "\t" ? 48 : 36
                let flags: CGEventFlags = softBreaks && ch != "\t" && text.index(after: i) < text.endIndex ? .maskShift : []
                keyEvent(code, down: true, flags: flags, target)
                usleep(4_000)
                keyEvent(code, down: false, flags: flags, target)
                usleep(4_000)
                continue
            }
            let n = String(ch).utf16.count
            if units + n > 20 { guard flush() else { return false } }
            chunk.append(ch)
            units += n
        }
        return flush()
    }

    private func unicodeEvent(_ s: String, _ target: PostTarget) {
        let utf16 = Array(s.utf16)
        for down in [true, false] {
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
            ev.flags = []
            utf16.withUnsafeBufferPointer { ev.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
            deliver(ev, target)
        }
    }

    // MARK: Mouse

    /// Moves the real pointer (foreground only).
    func movePointer(to p: CGPoint) {
        if glidesPointer, let start = CGEvent(source: nil)?.location {
            let dx = p.x - start.x, dy = p.y - start.y
            let distance = hypot(dx, dy)
            if distance > 6 {
                // 0.16-0.45 s by distance, ease-in-out, with a slight arc like a hand's path.
                let duration = min(0.45, 0.16 + Double(distance) / 2600)
                let steps = max(8, Int(duration * 120))
                let bend = min(40, distance * 0.08)
                let nx = -dy / distance, ny = dx / distance
                for i in 1...steps {
                    let t = Double(i) / Double(steps)
                    let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
                    let arc = CGFloat(sin(Double.pi * e)) * bend
                    let q = CGPoint(x: start.x + dx * CGFloat(e) + nx * arc, y: start.y + dy * CGFloat(e) + ny * arc)
                    if let ev = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: i == steps ? p : q, mouseButton: .left) {
                        deliver(ev, .hid)
                    }
                    usleep(useconds_t(duration / Double(steps) * 1_000_000))
                }
                return
            }
        }
        guard let ev = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
        else { return }
        deliver(ev, .hid)
    }

    /// Clicks `count` times at `p` (global points). HID: moves the pointer there first and
    /// pauses briefly so hover-sensitive targets see it. pid: no pointer movement; `window`
    /// is the target window under the point.
    @discardableResult
    func click(at p: CGPoint, button: MouseButton, count: Int, to target: PostTarget, window: CGWindowID?,
               cancelled: () -> Bool) -> Bool {
        let (downType, upType, cgButton): (CGEventType, CGEventType, CGMouseButton) =
            button == .right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        if target == .hid {
            movePointer(to: p)
            usleep(15_000)
        }
        for i in 1...max(1, min(3, count)) {
            if cancelled() { return false }
            guard let d = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: p, mouseButton: cgButton),
                  let u = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: p, mouseButton: cgButton)
            else { return false }
            d.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            u.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            lock.lock()
            heldButtons.append((button, p, target, window))
            deliver(d, target, window: window)
            lock.unlock()
            usleep(12_000)
            lock.lock()
            if let k = heldButtons.lastIndex(where: { $0.button == button && $0.target == target }) { heldButtons.remove(at: k) }
            deliver(u, target, window: window)
            lock.unlock()
            if i < count { usleep(30_000) }
        }
        return true
    }

    // MARK: Strokes (drawing, dragging): real (HID) events
    //
    // Every press, drag and release goes out while `lock` is held, after a last `cancelled()`
    // check, and the held button's point is kept current. Executor.cancelAll() moves to a new
    // generation BEFORE releaseAll() takes the lock, so a press either lands before releaseAll
    // (which then lets it go) or never goes out; nothing moves or presses after a Stop. A button
    // is let go where the pointer really is, not where the stroke began.

    /// The longest a stroke's moves take: longer paths get less time between points.
    static let strokeBudgetMillis = 3000.0

    /// Presses at the path's first point, moves through every point with the button down, lets go
    /// at the last. The pointer gets to the start the usual way (it glides in foreground). The
    /// moves take at most strokeBudgetMillis whatever the length. false when stopped.
    @discardableResult
    func drag(path: [CGPoint], button: MouseButton, cancelled: () -> Bool) -> Bool {
        guard let first = path.first, path.count >= 2 else { return false }
        let (downType, dragType, upType, cgButton): (CGEventType, CGEventType, CGEventType, CGMouseButton) =
            button == .right ? (.rightMouseDown, .rightMouseDragged, .rightMouseUp, .right)
                             : (.leftMouseDown, .leftMouseDragged, .leftMouseUp, .left)
        if cancelled() { return false }
        movePointer(to: first)
        usleep(30_000)
        guard let d = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: first, mouseButton: cgButton) else { return false }
        lock.lock()
        if cancelled() { lock.unlock(); return false }
        heldButtons.append((button, first, .hid, nil))
        deliver(d, .hid)
        lock.unlock()
        usleep(25_000)
        let gap = UInt32(max(500, min(4000, EventPoster.strokeBudgetMillis * 1000 / Double(path.count))))
        var ok = true
        for p in path.dropFirst() {
            lock.lock()
            // Stopped, or the button was already let go (releaseAll): no more moves.
            guard !cancelled(), let k = heldButtons.lastIndex(where: { $0.button == button && $0.target == .hid }) else {
                lock.unlock(); ok = false; break
            }
            if let m = CGEvent(mouseEventSource: source, mouseType: dragType, mouseCursorPosition: p, mouseButton: cgButton) {
                deliver(m, .hid)
                heldButtons[k].point = p
            }
            lock.unlock()
            usleep(gap)
        }
        usleep(20_000)
        releaseHeld(button, upType: upType, cgButton: cgButton)
        return ok
    }

    /// Lets go of `button` where it is now, if it is still held (releaseAll may have done it).
    private func releaseHeld(_ button: MouseButton, upType: CGEventType, cgButton: CGMouseButton) {
        lock.lock()
        if let k = heldButtons.lastIndex(where: { $0.button == button && $0.target == .hid }) {
            let at = heldButtons[k].point
            heldButtons.remove(at: k)
            if let u = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: at, mouseButton: cgButton) {
                deliver(u, .hid)
            }
        }
        lock.unlock()
    }

    /// The point a held left button is at now (nil when none is held).
    var heldLeftPoint: CGPoint? {
        lock.lock(); defer { lock.unlock() }
        return heldButtons.last(where: { $0.button == .left && $0.target == .hid })?.point
    }

    /// mousedown: the left button down at `p` (it stays down until mouseUp, Stop or the end of
    /// the turn). false when stopped before it went down, or a button is already held.
    @discardableResult
    func mouseDown(at p: CGPoint, cancelled: () -> Bool) -> Bool {
        if heldLeftPoint != nil || cancelled() { return false }
        movePointer(to: p)
        usleep(20_000)
        guard let d = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left) else { return false }
        lock.lock()
        if cancelled() { lock.unlock(); return false }
        heldButtons.append((.left, p, .hid, nil))
        deliver(d, .hid)
        lock.unlock()
        return true
    }

    /// mousemove: with the button down, a drag from where it is held to `p` (3 pt steps, at most
    /// ~1.5 s); without, the pointer moves there. false when stopped.
    @discardableResult
    func mouseDrag(to p: CGPoint, cancelled: () -> Bool) -> Bool {
        guard let start = heldLeftPoint else {
            if cancelled() { return false }
            movePointer(to: p)
            return true
        }
        let steps = max(1, Int(ceil(hypot(p.x - start.x, p.y - start.y) / 3)))
        let gap = UInt32(max(500, min(4000, 1_500_000 / Double(steps))))
        for k in 1...steps {
            let t = CGFloat(k) / CGFloat(steps)
            let q = CGPoint(x: start.x + (p.x - start.x) * t, y: start.y + (p.y - start.y) * t)
            lock.lock()
            guard !cancelled(), let i = heldButtons.lastIndex(where: { $0.button == .left && $0.target == .hid }) else {
                lock.unlock(); return false
            }
            if let m = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: q, mouseButton: .left) {
                deliver(m, .hid)
                heldButtons[i].point = q
            }
            lock.unlock()
            usleep(gap)
        }
        return true
    }

    /// mouseup: drags to `p` if the button is held there elsewhere, then lets go. Always lets go,
    /// even when stopped (a held button must never stay down).
    func mouseUp(at p: CGPoint, cancelled: () -> Bool) {
        if heldLeftPoint != nil { _ = mouseDrag(to: p, cancelled: cancelled) }
        releaseHeld(.left, upType: .leftMouseUp, cgButton: .left)
    }

    /// Scrolls in line units at `p`. Positive `dy` scrolls up, positive `dx` left
    /// (CGEvent wheel convention). Sent in steps of at most 5 lines.
    @discardableResult
    func scroll(at p: CGPoint, dy: Int, dx: Int, to target: PostTarget, window: CGWindowID?, cancelled: () -> Bool) -> Bool {
        if target == .hid { movePointer(to: p); usleep(10_000) }
        var restY = dy, restX = dx
        while restY != 0 || restX != 0 {
            if cancelled() { return false }
            let sy = max(-5, min(5, restY)), sx = max(-5, min(5, restX))
            restY -= sy
            restX -= sx
            guard let ev = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                                   wheel1: Int32(sy), wheel2: Int32(sx), wheel3: 0) else { return false }
            ev.location = p
            deliver(ev, target, window: window)
            usleep(12_000)
        }
        return true
    }

    // MARK: Release

    /// Lets go of every key and button we still hold (any thread). Buttons are released where
    /// they are now (a stroke keeps its held point current; a click's is where it went down).
    func releaseAll() {
        lock.lock()
        let keys = heldKeys
        let buttons = heldButtons
        heldKeys.removeAll()
        heldButtons.removeAll()
        lock.unlock()
        for k in keys.reversed() {
            if let ev = CGEvent(keyboardEventSource: source, virtualKey: k.code, keyDown: false) {
                ev.flags = []
                deliver(ev, k.target)
            }
        }
        for b in buttons.reversed() {
            let (t, cb): (CGEventType, CGMouseButton) = b.button == .right ? (.rightMouseUp, .right) : (.leftMouseUp, .left)
            if let ev = CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: b.point, mouseButton: cb) {
                deliver(ev, b.target, window: b.window)
            }
        }
        if !keys.isEmpty || !buttons.isEmpty {
            Log.info("released \(keys.count) keys and \(buttons.count) buttons", "control")
        }
    }

    var holdsAnything: Bool {
        lock.lock(); defer { lock.unlock() }
        return !heldKeys.isEmpty || !heldButtons.isEmpty
    }
}
