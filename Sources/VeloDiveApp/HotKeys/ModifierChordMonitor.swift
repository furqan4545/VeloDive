// Hold modifier keys alone, together, to talk: "fn + ⌃" (the default since 21 Dec 2026), or any
// two or more modifiers the person records. Carbon hot keys need a non-modifier key, so this
// watches flagsChanged: down when exactly these modifiers are held, up
// when any of them is let go. A key press or click while they're held means a normal shortcut
// (⌃fn← is Home, ⌃-click…): cancel quietly.
//
// Global monitors only deliver events once VeloDive is trusted for Accessibility; the owner
// re-installs them when that changes. The local monitor covers VeloDive's own windows.

import AppKit
import VeloDiveShared

final class ModifierChordMonitor {
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?
    var onCancel: (() -> Void)?

    private var global: Any?
    private var local: Any?
    private(set) var isHeld = false
    private var cancelled = false
    private var target: NSEvent.ModifierFlags = []
    /// Since all modifiers were last up, a key, click or other modifier came in: the keys are
    /// part of a shortcut, so they can't start talk until everything is let go.
    private var tainted = false
    private var lastHeld: NSEvent.ModifierFlags = []

    private static let watched: NSEvent.ModifierFlags = [.function, .control, .option, .shift, .command]

    var isRunning: Bool { global != nil || local != nil }

    /// The modifiers of `combo` (a modifier-only KeyCombo) in NSEvent's layout.
    static func flags(of combo: KeyCombo) -> NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if combo.carbonModifiers & KeyCombo.fnMask != 0 { f.insert(.function) }
        f.formUnion(combo.menuModifiers)
        return f
    }

    func start(_ combo: KeyCombo) {
        stop()
        target = ModifierChordMonitor.flags(of: combo)
        guard target.intersection(ModifierChordMonitor.watched).rawValue.nonzeroBitCount >= 2 else { return }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] e in self?.handle(e) }
        local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] e in self?.handle(e); return e }
    }

    func stop() {
        if let g = global { NSEvent.removeMonitor(g) }
        if let l = local { NSEvent.removeMonitor(l) }
        global = nil; local = nil
        isHeld = false; cancelled = false; tainted = false; lastHeld = []
    }

    private func handle(_ e: NSEvent) {
        if let cg = e.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == veloDiveSyntheticEventTag { return }
        switch e.type {
        case .flagsChanged:
            let held = e.modifierFlags.intersection(ModifierChordMonitor.watched)
            let pressed = !held.isSubset(of: lastHeld)   // a key went down, not up
            lastHeld = held
            if held.isEmpty { tainted = false }
            if !held.subtracting(target).isEmpty { tainted = true }
            if !isHeld {
                // Exactly these modifiers, reached by pressing (not by letting go of an extra
                // one), and no key or click since they went down: start.
                if held == target, pressed, !tainted {
                    isHeld = true
                    cancelled = false
                    onDown?()
                }
            } else if !held.isSuperset(of: target) {
                // One of them was let go: send (or end quietly after a cancel).
                isHeld = false
                if cancelled { cancelled = false } else { onUp?() }
            } else if held != target && !cancelled {
                cancel()   // another modifier joined: a shortcut, not talk
            }
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if !lastHeld.isEmpty { tainted = true }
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
