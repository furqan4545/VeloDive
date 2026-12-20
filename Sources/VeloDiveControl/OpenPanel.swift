// Whole screen: an open menu or system panel takes plain keys. After the AI clicks a menu extra
// (Wi-Fi, Control Center, the clock), an app's menu in the menu bar, or right-clicks something,
// the menu or panel that opened is what Esc, Return and the arrows are for, whichever app owns it:
// sending them to the app being worked in (or bringing that app forward for them) missed it.
//
// Found in the window list, front to back (no accessibility reads): a window at the pop-up menu
// level or just above it (kCGPopUpMenuWindowLevel 101 ... 199: menus, context menus, menu-extra
// panels), or a panel of the system's own menu-bar agents above the Dock's level (Control
// Center, MenuBarAgent, Notification Center, Spotlight, ...) that is not part of the menu bar
// strip itself. Never VeloDive's own windows, never the window server's (the bar, the
// screen-recording indicator), never tooltips (level 200), click-through overlays or windows
// too small to be a menu.
// The key is posted to the HID stream: the window server delivers it to whatever holds the
// keyboard, which is the open menu (its tracking loop) or panel, and posting it activates no app,
// so the app in front stays in front. Esc and Return are checked: the menu or panel should close.

import AppKit
import CoreGraphics
import VeloDiveShared

struct OpenPanel {
    let window: WindowInfo
    /// A menu (pop-up menu level) rather than a system panel.
    let isMenu: Bool

    var pid: pid_t { return window.pid }

    /// "the open menu of Safari", "MenuBarAgent's open panel".
    var what: String {
        let owner = RunningApps.name(of: window.pid)
        return isMenu ? "the open menu of \(owner)" : "\(owner)'s open panel"
    }

    var summary: String {
        let b = window.bounds
        return "\(what): window #\(window.id) level \(window.layer) at \(Int(b.minX)),\(Int(b.minY)) \(Int(b.width))x\(Int(b.height))"
            + " (pid \(window.pid))"
    }

    /// The system's own menu-bar agents whose panels sit at the status level (25), not the menu level.
    static let systemPanelOwners: Set<String> = [
        "com.apple.controlcenter", "com.apple.MenuBarAgent", "com.apple.notificationcenterui", "com.apple.Spotlight",
        "com.apple.systemuiserver", "com.apple.TextInputMenuAgent", "com.apple.TextInputSwitcher", "com.apple.siri",
        "com.apple.Siri", "com.apple.wifi.WiFiAgent", "com.apple.BluetoothUIServer",
    ]

    /// The front-most open menu or system panel, nil when none is open.
    static func find(list: [WindowInfo]? = nil) -> OpenPanel? {
        for w in list ?? WindowList.read() {
            guard w.pid != RunningApps.ownPID, w.alpha > 0, w.layer > WholeScreen.dockLevel, w.layer < 200,
                  w.bounds.width >= 16, w.bounds.height >= 16, !WindowList.isOverlay(w),
                  let app = RunningApps.app(w.pid) else { continue }     // no app: the window server's own windows
            if w.layer >= 101 { return OpenPanel(window: w, isMenu: true) }
            if let b = app.bundleIdentifier, systemPanelOwners.contains(b), !inMenuBarStrip(w),
               b != "com.apple.notificationcenterui" || w.bounds.height >= 300 {     // banners never take keys; the open panel is tall
                return OpenPanel(window: w, isMenu: false)
            }
        }
        return nil
    }

    /// A window that is part of the menu bar itself (a status item's own window on older macOS).
    static func inMenuBarStrip(_ w: WindowInfo) -> Bool {
        let d = Displays.bounds(containing: CGPoint(x: w.bounds.midX, y: w.bounds.midY))
        return w.bounds.minY <= d.minY + 2 && w.bounds.height <= 50
    }

    /// Waits up to `seconds` for the window to leave the screen (a menu or panel closing).
    static func waitClosed(_ id: CGWindowID, seconds: Double, cancelled: () -> Bool) -> Bool {
        let end = nowMillis() + seconds * 1000
        repeat {
            usleep(25_000)
            if !WindowList.read().contains(where: { $0.id == id && $0.alpha > 0 }) { return true }
        } while nowMillis() < end && !cancelled()
        return false
    }
}

extension Executor {
    /// Whole screen, an open menu or system panel and a plain key (no ⌘, ⌃ or ⌥): the key goes
    /// to that menu or panel through the HID stream, without activating any app.
    func keyToOpenPanel(_ c: KeyCombo, _ panel: OpenPanel, _ s: Step) -> ActionResult {
        if let why = PowerGuard.refusal(pid: panel.pid) { return ActionResult(ok: false, message: why) }
        if s.dryRun {
            return ActionResult(ok: true, message: "Would press \(c.display) in \(panel.what) (it is open, so it gets the key; "
                                + "the app in front stays in front).")
        }
        indicate(CGPoint(x: panel.window.bounds.midX, y: panel.window.bounds.midY), "type", s)
        guard poster.keyCombo(c, to: .hid, cancelled: { s.cancelled }) else { return ActionResult(ok: false, message: "Stopped.") }
        // Esc closes a menu or panel; Return picks the highlighted item (which closes it too).
        guard c.isEscape || c.isReturn else {
            return ActionResult(ok: true, message: "Pressed \(c.display) in \(panel.what) (the app in front stayed in front).")
        }
        if OpenPanel.waitClosed(panel.window.id, seconds: 0.35, cancelled: { s.cancelled }) {
            return ActionResult(ok: true, message: "Pressed \(c.display) in \(panel.what); it closed.", verified: true)
        }
        return ActionResult(ok: true, message: "Pressed \(c.display) in \(panel.what), but it is still open.", verified: false)
    }
}
