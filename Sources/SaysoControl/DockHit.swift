// The Dock, for whole-screen clicks (WholeScreen.swift). Its window is display-sized and
// click-through, so the window list skips it (WindowList.isOverlay), and the system-wide
// accessibility hit test answers nothing for the strip between the icons and the screen edge:
// measured on macOS 27 (1736x1133 pt display, Dock at the bottom), AXDockItem "TV" ends at
// y 1128 and 685,1131 answers "no value", so that point tested as "the desktop", yet a real click
// there opened TV (the Dock's tiles reach the screen edge). So the Dock is read from its own
// accessibility tree: the Dock process has one AXList (the shelf) whose children are the
// AXDockItems. A point on the Dock maps to the icon there (or the nearest one within `slop`
// points along the shelf); a point on the Dock that is not on an icon (a divider, the shelf's
// end caps) is refused in plain words. Reads only, a few ms (AX calls capped at 0.25 s each).

import AppKit
import ApplicationServices

enum Dock {
    enum Edge: String { case bottom, left, right }

    /// Where the Dock is now.
    struct Layout {
        let list: CGRect        // the shelf (AXList), global points
        let display: CGRect     // the display it is on
        let edge: Edge

        /// The Dock's strip along its screen edge, the whole display long: from the shelf's inner
        /// side to the screen edge ("the bottom of the screen where the Dock is").
        var band: CGRect {
            switch edge {
            case .bottom: return CGRect(x: display.minX, y: list.minY, width: display.width, height: display.maxY - list.minY)
            case .left: return CGRect(x: display.minX, y: display.minY, width: list.maxX - display.minX, height: display.height)
            case .right: return CGRect(x: list.minX, y: display.minY, width: display.maxX - list.minX, height: display.height)
            }
        }

        /// The shelf plus the strip between it and the screen edge: a real click there goes to the Dock.
        var area: CGRect {
            switch edge {
            case .bottom: return CGRect(x: list.minX, y: list.minY, width: list.width, height: display.maxY - list.minY)
            case .left: return CGRect(x: display.minX, y: list.minY, width: list.maxX - display.minX, height: list.height)
            case .right: return CGRect(x: list.minX, y: list.minY, width: display.maxX - list.minX, height: list.height)
            }
        }

        /// "bottom" / "left" / "right" edge of the screen.
        var edgeName: String { return edge.rawValue }
    }

    /// What the Dock means at a point.
    enum Hit {
        /// A Dock icon: `exact` = the point is inside its frame; else it was mapped from the
        /// shelf's edge or the strip below it (`distance` points along the shelf).
        case item(element: AXUIElement, title: String, subrole: String, frame: CGRect, exact: Bool, distance: CGFloat)
        /// On the Dock but not on an icon (a divider, the shelf's end caps): what is there, in plain words.
        case gap(String)
        case none
    }

    /// How far (points) beside an icon, or outside the shelf, a point still counts as aimed at it.
    static let slop: CGFloat = 6

    private static let lock = NSLock()
    private static var cachedPID: pid_t = 0

    /// The Dock process (it restarts after `killall Dock`: looked up again then).
    static var pid: pid_t? {
        lock.lock()
        let p = cachedPID
        lock.unlock()
        if p > 0, let a = RunningApps.app(p), !a.isTerminated, a.bundleIdentifier == "com.apple.dock" { return p }
        guard let d = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        lock.lock(); cachedPID = d.processIdentifier; lock.unlock()
        return d.processIdentifier
    }

    /// The shelf's frame, display and edge; nil when there is no Dock or it is hidden (auto-hide).
    static func layout() -> Layout? {
        guard AXIsProcessTrusted(), let pid = pid else { return nil }
        let app = AX.app(pid)
        guard let list = AX.elements(app, kAXChildrenAttribute).first(where: { AX.role($0) == "AXList" }),
              let f = AX.frame(list), f.width >= 8, f.height >= 8 else { return nil }
        let d = Displays.bounds(containing: CGPoint(x: f.midX, y: f.midY))
        let on = d.intersection(f)
        // Hidden (auto-hide): the shelf sits off the screen edge.
        guard !on.isNull, on.width * on.height >= 0.5 * f.width * f.height else { return nil }
        let edge: Edge = f.width >= f.height ? .bottom : (f.midX < d.midX ? .left : .right)
        return Layout(list: f, display: d, edge: edge)
    }

    /// The Dock at `p` (see Hit). `.none` when `p` is not within `slop` of the Dock's area.
    static func hit(at p: CGPoint, layout given: Layout? = nil) -> Hit {
        guard let L = given ?? layout(), let pid = pid else { return .none }
        guard L.area.insetBy(dx: -slop, dy: -slop).contains(p) else { return .none }
        let bottom = L.edge == .bottom
        let along = bottom ? p.x : p.y
        func distance(_ r: CGRect) -> CGFloat {
            let lo = bottom ? r.minX : r.minY, hi = bottom ? r.maxX : r.maxY
            return along < lo ? lo - along : (along > hi ? along - hi : 0)
        }
        // 1. Ask the Dock what is on the shelf's middle line across from the point (one call).
        let q = bottom ? CGPoint(x: min(max(p.x, L.list.minX + 1), L.list.maxX - 1), y: L.list.midY)
                       : CGPoint(x: L.list.midX, y: min(max(p.y, L.list.minY + 1), L.list.maxY - 1))
        var best: (AXUIElement, String, String, CGRect, CGFloat)?
        if let e = AX.element(atGlobal: q, inApp: AX.app(pid)), let info = item(e), info.distanceTo(distance) <= slop {
            best = (e, info.title, info.subrole, info.frame, distance(info.frame))
        } else {
            // 2. The shelf's padding or a gap: the nearest icon along the shelf, from the list itself.
            let app = AX.app(pid)
            if let list = AX.elements(app, kAXChildrenAttribute).first(where: { AX.role($0) == "AXList" }) {
                for e in AX.elements(list, kAXChildrenAttribute) {
                    guard let info = item(e) else { continue }
                    let d = distance(info.frame)
                    if d <= slop, best.map({ d < $0.4 }) ?? true { best = (e, info.title, info.subrole, info.frame, d) }
                }
            }
        }
        guard let (e, title, subrole, frame, d) = best else {
            return .gap("on the Dock but not on an icon")
        }
        if subrole == "AXSeparatorDockItem" { return .gap("on the divider line in the Dock, not on an icon") }
        return .item(element: e, title: title, subrole: subrole, frame: frame, exact: frame.insetBy(dx: -1, dy: -1).contains(p), distance: d)
    }

    /// The icon nearest to `p` along the shelf, when within `reach` points (separators never count):
    /// for a point just past either end of the shelf. Measured: qwen3.5:4b aiming at the Trash wrote
    /// "click 985 962" on its 0-1000 grid, 1709,1089 on a 1736 pt wide display, just past the Trash.
    static func nearest(to p: CGPoint, layout L: Layout, reach: CGFloat) -> Hit {
        guard let pid = pid,
              let list = AX.elements(AX.app(pid), kAXChildrenAttribute).first(where: { AX.role($0) == "AXList" })
        else { return .none }
        let bottom = L.edge == .bottom
        let along = bottom ? p.x : p.y
        var best: (AXUIElement, ItemInfo, CGFloat)?
        for e in AX.elements(list, kAXChildrenAttribute) {
            guard let info = item(e), info.subrole != "AXSeparatorDockItem" else { continue }
            let lo = bottom ? info.frame.minX : info.frame.minY, hi = bottom ? info.frame.maxX : info.frame.maxY
            let d = along < lo ? lo - along : (along > hi ? along - hi : 0)
            if d <= reach, best.map({ d < $0.2 }) ?? true { best = (e, info, d) }
        }
        guard let b = best else { return .none }
        return .item(element: b.0, title: b.1.title, subrole: b.1.subrole, frame: b.1.frame, exact: false, distance: b.2)
    }

    private struct ItemInfo {
        let title: String
        let subrole: String
        let frame: CGRect
        func distanceTo(_ f: (CGRect) -> CGFloat) -> CGFloat { return f(frame) }
    }

    /// An AXDockItem's title, subrole and frame (one batched call); nil for anything else.
    private static func item(_ e: AXUIElement) -> ItemInfo? {
        guard let v = AX.batch(e, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute]).values,
              AX.stringValue(v[0]) == "AXDockItem", let f = AX.frame(position: v[3], size: v[4]) else { return nil }
        return ItemInfo(title: AX.stringValue(v[2]) ?? "", subrole: AX.stringValue(v[1]) ?? "", frame: f)
    }
}
