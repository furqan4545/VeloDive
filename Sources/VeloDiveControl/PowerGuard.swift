// Keeps VeloDive away from the Mac's own power commands: the Apple menu (Sleep, Restart…,
// Shut Down…, Lock Screen, Log Out…, Force Quit…) and loginwindow's confirmation
// dialogs. The key chords for these are refused in KeyboardMap.refusal; this covers the
// same commands reached by pressing or clicking. The reader never lists the Apple menu,
// and the executor refuses to press or click anything inside it, whatever the planner
// writes.

import AppKit
import ApplicationServices

enum PowerGuard {
    static let refusedMessage = "VeloDive never uses the Apple menu or the Mac's sleep, restart, shut down, lock or log out commands."

    /// Processes whose windows are the Mac's own power and session prompts.
    private static let protectedBundles: Set<String> = ["com.apple.loginwindow"]

    /// Why nothing may be sent to this app, or nil.
    static func refusal(pid: pid_t?) -> String? {
        guard let p = pid, let b = RunningApps.app(p)?.bundleIdentifier, protectedBundles.contains(b) else { return nil }
        return refusedMessage
    }

    /// Why `e` must not be pressed, or nil: it is (inside) the Apple menu, a power command,
    /// or part of loginwindow. Walks at most 8 parents, a few ms.
    static func refusal(for e: AXUIElement) -> String? {
        if let why = refusal(pid: AX.pid(e)) { return why }
        var node: AXUIElement? = e
        for _ in 0..<8 {
            guard let n = node, let v = AX.batch(n, [kAXRoleAttribute, kAXTitleAttribute, kAXParentAttribute]).values else {
                return nil
            }
            let role = AX.stringValue(v[0]) ?? ""
            switch role {
            case "AXMenuItem":
                if isPowerCommand(AX.stringValue(v[1]) ?? "") { return refusedMessage }
            case "AXMenuBarItem":
                if let bar = AX.asElement(v[2]), isAppleMenu(n, in: bar) { return refusedMessage }
                return nil
            case "AXMenuBar", "AXWindow", "AXApplication", "AXWebArea", "AXScrollArea":
                return nil
            default:
                break
            }
            node = AX.asElement(v[2])
        }
        return nil
    }

    /// What a real click at `p` would hit (the top-most element of any app), checked.
    static func refusal(at p: CGPoint, pid: pid_t?) -> String? {
        if let why = refusal(pid: pid) { return why }
        if let owner = WindowList.topWindow(at: p, in: WindowList.read())?.pid, let why = refusal(pid: owner) { return why }
        guard let hit = AX.element(atGlobal: p) else { return nil }
        return refusal(for: hit)
    }

    /// True when `item` is the first item of its app's own menu bar (the Apple menu), not
    /// the first status item of a menu extras bar.
    static func isAppleMenu(_ item: AXUIElement, in bar: AXUIElement) -> Bool {
        guard let first = AX.elements(bar, kAXChildrenAttribute).first, CFEqual(first, item),
              let appBar = AX.element(AX.app(AX.pid(item)), kAXMenuBarAttribute) else { return false }
        return CFEqual(appBar, bar)
    }

    /// The Apple menu's own titles: "Sleep", "Restart…", "Shut Down…", "Lock Screen",
    /// "Force Quit…", "Log Out <Name>…". The ellipsis is required for the ones an app's
    /// own menu could plausibly also use ("Restart", "Log Out").
    static func isPowerCommand(_ title: String) -> Bool {
        var t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t == "sleep" || t == "lock screen" { return true }
        let ellipsis: Bool
        if t.hasSuffix("…") { t.removeLast(); ellipsis = true }
        else if t.hasSuffix("...") { t.removeLast(3); ellipsis = true }
        else { ellipsis = false }
        guard ellipsis else { return false }
        t = t.trimmingCharacters(in: .whitespaces)
        return t == "restart" || t == "shut down" || t == "force quit" || t == "log out" || t.hasPrefix("log out ")
    }
}
