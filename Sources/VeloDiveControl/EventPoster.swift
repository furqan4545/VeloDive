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
    /// Tab key presses, because apps that read key codes ignore a unicode "\n".
    @discardableResult
    func typeText(_ text: String, to target: PostTarget, cancelled: () -> Bool) -> Bool {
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
        for ch in text {
            if ch == "\n" || ch == "\r\n" || ch == "\r" || ch == "\t" {
                guard flush(), !cancelled() else { return false }
                let code: CGKeyCode = ch == "\t" ? 48 : 36
                keyEvent(code, down: true, flags: [], target)
                usleep(4_000)
                keyEvent(code, down: false, flags: [], target)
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

    /// Lets go of every key and button we still hold (any thread). Buttons are released
    /// where they went down.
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
