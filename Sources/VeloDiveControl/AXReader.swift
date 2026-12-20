// ScreenReading.snapshot: the accessibility elements of the target app, numbered for
// the planner. Runs on its own serial queue; per-call AX timeout 0.15 s, total budget
// 350 ms. Works for apps in the background (reads the app element, not the system-wide
// focus): AXFocusedWindow, else AXMainWindow, else the first window.

import AppKit
import ApplicationServices
import VeloDiveShared

final class AXReader {
    static let budgetMillis: Double = 350
    static let maxNodes = 4000

    private let queue = DispatchQueue(label: "velodive.ax-reader", qos: .userInitiated)

    func snapshot(targetPID: pid_t?, completion: @escaping (ScreenSnapshot) -> Void) {
        ControlRun.touch()
        queue.async {
            let snap = self.read(targetPID: targetPID)
            DispatchQueue.main.async { completion(snap) }
        }
    }

    /// Synchronous read. Never call it on the main thread.
    func read(targetPID: pid_t?) -> ScreenSnapshot {
        let start = nowMillis()
        var pid: pid_t? = nil
        if let t = targetPID, t != RunningApps.ownPID, RunningApps.app(t)?.isTerminated == false { pid = t }
        if pid == nil { pid = RunningApps.frontmostPID() }
        guard let target = pid else {
            return ScreenSnapshot(timestamp: start, appName: "", bundleID: nil, pid: 0, windowTitle: nil,
                                  windowFrame: nil, elements: [], truncated: false, axAvailable: AXIsProcessTrusted(),
                                  screenFrame: Displays.bounds(containing: Displays.pointerLocation()),
                                  readMillis: nowMillis() - start, otherApps: RunningApps.otherAppNames(except: nil))
        }
        ControlRun.noteTarget(target)
        let running = RunningApps.app(target)
        let appName = running?.localizedName ?? "pid \(target)"
        let others = RunningApps.otherAppNames(except: target)
        // The window list costs a few ms: read it only when AX can't give the frame.
        func fallbackFrame() -> CGRect? { WindowList.mainWindowFrame(pid: target, in: WindowList.read()) }

        func finish(title: String?, frame: CGRect?, elements: [UIElement], truncated: Bool, ax: Bool) -> ScreenSnapshot {
            let anchor = frame.map { CGPoint(x: $0.midX, y: $0.midY) } ?? Displays.pointerLocation()
            return ScreenSnapshot(timestamp: start, appName: appName, bundleID: running?.bundleIdentifier, pid: target,
                                  windowTitle: title, windowFrame: frame, elements: elements, truncated: truncated,
                                  axAvailable: ax, screenFrame: Displays.bounds(containing: anchor),
                                  readMillis: nowMillis() - start, otherApps: others)
        }

        guard AXIsProcessTrusted() else {
            return finish(title: nil, frame: fallbackFrame(), elements: [], truncated: false, ax: false)
        }

        // Electron/Chromium build their tree only when asked; give it a moment the first time.
        if RunningApps.enableWebAccessibility(target) { usleep(80_000) }

        let app = AX.app(target, timeout: AX.readTimeout)
        let appRead = AX.batch(app, [kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXWindowsAttribute,
                                     kAXMenuBarAttribute, kAXFocusedUIElementAttribute, kAXChildrenAttribute],
                               timeout: AX.readTimeout)
        guard let av = appRead.values else {
            Log.info("AX: \(appName) did not answer (\(appRead.error.rawValue))", "control")
            return finish(title: nil, frame: fallbackFrame(), elements: [], truncated: appRead.error == .cannotComplete, ax: true)
        }
        let allWindows = AX.asElements(av[2])
        let focusedWindow = AX.asElement(av[0]) ?? AX.asElement(av[1]) ?? allWindows.first
        let mainWindow = AX.asElement(av[1])
        let menuBar = AX.asElement(av[3])
        let focusedElement = AX.asElement(av[4])
        let appChildren = AX.asElements(av[5])

        let walk = AXWalk(deadline: start + AXReader.budgetMillis, maxNodes: AXReader.maxNodes,
                          desktop: Displays.desktopBounds())

        // The window being worked in.
        var winTitle: String?
        var winFrame: CGRect?
        var focusedIsDialog = false
        if let w = focusedWindow, let v = AX.batch(w, [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXSubroleAttribute],
                                                     timeout: AX.readTimeout).values {
            winTitle = AX.stringValue(v[0]).flatMap { $0.isEmpty ? nil : $0 }
            winFrame = AX.frame(position: v[1], size: v[2])
            focusedIsDialog = AXRoles.layer(role: "AXWindow", subrole: AX.stringValue(v[3]) ?? "") != nil
        }
        if winFrame == nil && focusedWindow != nil { winFrame = fallbackFrame() }
        // A flyout, popover or panel window has the focus over the main window (Edge's profile
        // flyout, an inspector): it is listed first as a layer, and the main window is still
        // walked and stays "the window" (title, frame), as in the window picture.
        var focusedIsPanel = false
        if !focusedIsDialog, let f = focusedWindow, let m = mainWindow, !CFEqual(f, m),
           let v = AX.batch(m, [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute], timeout: AX.readTimeout).values,
           let mf = AX.frame(position: v[1], size: v[2]), mf.width >= 200, mf.height >= 120 {
            focusedIsPanel = true
            winTitle = AX.stringValue(v[0]).flatMap { $0.isEmpty ? nil : $0 }
            winFrame = mf
        }

        // 1. Open layers, found cheaply (a few reads, no tree walk).
        var layers: [(AXUIElement, String)] = []
        func addLayer(_ e: AXUIElement, _ name: String) {
            if !layers.contains(where: { CFEqual($0.0, e) }) { layers.append((e, name)) }
        }
        // The Apple menu (the first menu bar item) holds only the Mac's own commands
        // (sleep, restart, shut down, lock, log out): never listed, never walked.
        let barItems = menuBar.map { AX.elements($0, kAXChildrenAttribute, timeout: AX.readTimeout) } ?? []
        let appleMenuItem = barItems.first
        func inAppleMenu(_ menuParent: CFTypeRef?) -> Bool {
            guard let a = appleMenuItem, let parent = AX.asElement(menuParent) else { return false }
            return CFEqual(parent, a)
        }
        let known = allWindows + [menuBar].compactMap { $0 }
        for c in appChildren.prefix(12) where !known.contains(where: { CFEqual($0, c) }) {
            // Context and pop-up menus hang off the application element.
            if let v = AX.batch(c, [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXParentAttribute],
                                timeout: AX.readTimeout).values,
               AX.stringValue(v[0]) == "AXMenu", let f = AX.frame(position: v[1], size: v[2]), f.width > 1, !inAppleMenu(v[3]) {
                addLayer(c, "menu")
            }
        }
        var menuBarItems: [AXCandidate] = []
        for item in barItems.dropFirst().prefix(16) {
            if walk.outOfTime { break }
            guard let v = AX.batch(item, [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute,
                                          kAXSelectedAttribute, kAXChildrenAttribute], timeout: AX.readTimeout).values else { continue }
            let title = AXWalk.clean(AX.stringValue(v[0]) ?? "", max: 40)
            if (v[4] as? Bool) == true {    // an open menu bar menu hangs off its selected item
                for m in AX.asElements(v[5]) { addLayer(m, "menu") }
            }
            guard !title.isEmpty, let f = AX.frame(position: v[1], size: v[2]), f.width >= 2 else { continue }
            menuBarItems.append(AXCandidate(element: item, role: "menubaritem", rawRole: "AXMenuBarItem", title: title,
                                            fallbackTitle: "", value: nil, frame: f, enabled: (v[3] as? Bool) ?? true, focused: false,
                                            isSecure: false, context: "menubar", kind: .menuBar, transient: false,
                                            rootOrder: 99, seq: menuBarItems.count))
        }
        for w in allWindows.prefix(8) where !(focusedWindow.map { CFEqual($0, w) } ?? false) {
            if let sub = AX.string(w, kAXSubroleAttribute, timeout: AX.readTimeout),
               let l = AXRoles.layer(role: "AXWindow", subrole: sub) { addLayer(w, l) }
        }
        if focusedIsDialog, let w = focusedWindow { addLayer(w, "dialog") }
        if focusedIsPanel, let w = focusedWindow { addLayer(w, "popover") }
        // Focus sits in what just opened (a popover's field, a sheet's button).
        var p = focusedElement
        for _ in 0..<8 {
            guard let e = p, !walk.outOfTime,
                  let v = AX.batch(e, [kAXRoleAttribute, kAXSubroleAttribute, kAXParentAttribute], timeout: AX.readTimeout).values
            else { break }
            let role = AX.stringValue(v[0]) ?? ""
            if let l = AXRoles.layer(role: role, subrole: AX.stringValue(v[1]) ?? "") {
                if !(role == "AXMenu" && inAppleMenu(v[2])) { addLayer(e, l) }
                break
            }
            if role == "AXWindow" || role == "AXApplication" { break }
            p = AX.asElement(v[2])
        }

        // 2. Walk the layers first, then the window (its sheets and popovers are found
        //    in the first levels of the breadth-first walk anyway).
        for (i, l) in layers.enumerated() {
            walk.walk(root: l.0, layer: l.1, clip: nil, rootOrder: i)
        }
        var workWindow = focusedWindow
        if focusedIsDialog || focusedIsPanel, let m = mainWindow, !(focusedWindow.map { CFEqual($0, m) } ?? false) { workWindow = m }
        if let w = workWindow, !walk.wasVisited(w) {
            walk.walk(root: w, layer: nil, clip: nil, rootOrder: layers.count)
        }

        // 3. Number them.
        let (kept, dropped) = AXWalk.order(walk.candidates, menuBar: menuBarItems)
        var elements: [UIElement] = []
        elements.reserveCapacity(kept.count)
        for (i, c) in kept.enumerated() {
            elements.append(UIElement(index: i + 1, role: c.role, title: c.title, value: c.isSecure ? nil : c.value,
                                      frame: c.frame, enabled: c.enabled, focused: c.focused, isSecure: c.isSecure,
                                      context: c.context, pid: target, ax: c.element))
        }
        let snap = finish(title: winTitle, frame: winFrame, elements: elements, truncated: dropped || walk.cutShort, ax: true)
        if !walk.appHung { MenuShortcuts.prewarm(target) }
        Log.debug("AX \(appName): \(elements.count) elements from \(walk.nodesRead) nodes in \(Int(snap.readMillis)) ms"
                  + (walk.cutShort ? " (cut short)" : ""), "control")
        return snap
    }
}
