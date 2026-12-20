// Hold Right Option alone to talk, through NSEvent flagsChanged monitors (keyCode 61).
// If any other key, modifier or click happens while it is held, the user was doing a
// normal ⌥ shortcut (⌥-click, ⌥E for é …): cancel quietly.
//
// Global key monitors only deliver events once VeloDive is trusted for Accessibility, so the
// owner re-installs the monitors when that permission changes. The local monitor covers
// VeloDive's own windows (global monitors never see our own events).

import AppKit
import VeloDiveShared

final class RightOptionMonitor {
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?
    var onCancel: (() -> Void)?

    private var global: Any?
    private var local: Any?
    private(set) var isHeld = false
    private var cancelled = false

    private static let rightOptionKeyCode: UInt16 = 61
    private static let deviceRightAlt: UInt = 0x40     // NX_DEVICERALTKEYMASK
    private static let deviceLeftAlt: UInt = 0x20      // NX_DEVICELALTKEYMASK

    var isRunning: Bool { global != nil || local != nil }

    func start() {
        stop()
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] e in self?.handle(e) }
        local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] e in self?.handle(e); return e }
    }

    func stop() {
        if let g = global { NSEvent.removeMonitor(g) }
        if let l = local { NSEvent.removeMonitor(l) }
        global = nil; local = nil
        isHeld = false; cancelled = false
    }

    private func handle(_ e: NSEvent) {
        // Never react to events VeloDive itself posted.
        if let cg = e.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == veloDiveSyntheticEventTag { return }

        switch e.type {
        case .flagsChanged:
            let raw = e.modifierFlags.rawValue
            if e.keyCode == RightOptionMonitor.rightOptionKeyCode {
                let down = raw & RightOptionMonitor.deviceRightAlt != 0
                if down && !isHeld {
                    // Only Right Option alone: no ⌘ ⌃ ⇧ fn and not Left Option.
                    let others: NSEvent.ModifierFlags = [.command, .control, .shift, .function]
                    let clean = e.modifierFlags.intersection(others).isEmpty
                        && raw & RightOptionMonitor.deviceLeftAlt == 0
                    guard clean else { return }
                    isHeld = true
                    cancelled = false
                    onDown?()
                } else if !down && isHeld {
                    isHeld = false
                    if cancelled { cancelled = false } else { onUp?() }
                }
            } else if isHeld && !cancelled {
                cancel()   // another modifier joined: a ⌥ shortcut, not talk
            }
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if isHeld && !cancelled { cancel() }
        default:
            break
        }
    }

    private func cancel() {
        cancelled = true
        onCancel?()
    }
}
