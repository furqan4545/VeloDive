// The on-screen window list (front to back), read ONCE per command (each read costs
// a few ms), plus the display helpers that go with it. Window bounds and owner pids
// are available without Screen Recording; only titles need it, and we never use them.

import CoreGraphics
import Foundation

struct WindowInfo {
    let id: CGWindowID
    let pid: pid_t
    let layer: Int
    let bounds: CGRect      // global points
    let alpha: Double
}

enum WindowList {
    /// On-screen windows, front to back.
    static func read() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        var out: [WindowInfo] = []
        out.reserveCapacity(list.count)
        for w in list {
            guard let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b) else { continue }
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            out.append(WindowInfo(id: CGWindowID(id), pid: pid_t(pid), layer: layer, bounds: r, alpha: alpha))
        }
        return out
    }

    /// The target app's normal (layer 0) window that contains `p`. No fallback to
    /// some other window: a click outside the app's windows must not land elsewhere.
    static func windowID(pid: pid_t, at p: CGPoint, in list: [WindowInfo]) -> CGWindowID? {
        return list.first { $0.pid == pid && $0.layer == 0 && $0.alpha > 0 && $0.bounds.contains(p) }?.id
    }

    /// The pointer itself is a window at times (a large one, or while the screen is recorded): resting on
    /// a button it doesn't cover it (live 22 Dec: "a window covers DeafButton", nothing was clicked).
    private static let pointerLevel = Int(CGWindowLevelForKey(.cursorWindow))

    /// The top-most visible window at `p`, skipping our own windows. Menus, panels and
    /// the menu bar count; click-through overlays do not (recent macOS keeps display-sized
    /// transparent windows of the Dock and MenuBarAgent above everything).
    static func topWindow(at p: CGPoint, in list: [WindowInfo], skipping own: pid_t = RunningApps.ownPID) -> WindowInfo? {
        return list.first { $0.pid != own && $0.alpha > 0 && $0.bounds.contains(p) && $0.bounds.width > 1 && !isOverlay($0) && $0.layer < pointerLevel }
    }

    /// The owner of the top-most normal (layer 0) window at `p`, skipping ours.
    static func topAppWindow(at p: CGPoint, in list: [WindowInfo], skipping own: pid_t = RunningApps.ownPID) -> WindowInfo? {
        return list.first { $0.pid != own && $0.layer == 0 && $0.alpha > 0 && $0.bounds.contains(p) }
    }

    /// Below normal windows (desktop widgets) or a display-sized window above them.
    static func isOverlay(_ w: WindowInfo) -> Bool {
        if w.layer == 0 { return false }
        if w.layer < 0 { return true }
        let d = Displays.bounds(containing: CGPoint(x: w.bounds.midX, y: w.bounds.midY))
        return w.bounds.width >= d.width * 0.95 && w.bounds.height >= d.height * 0.9
    }

    /// The app's front-most normal window frame.
    static func mainWindowFrame(pid: pid_t, in list: [WindowInfo]) -> CGRect? {
        return list.first { $0.pid == pid && $0.layer == 0 && $0.bounds.width > 40 && $0.bounds.height > 40 }?.bounds
    }
}

enum Displays {
    /// Bounds (global points) of the display containing `p`, else the main display.
    static func bounds(containing p: CGPoint) -> CGRect {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(p, 1, &id, &count) == .success, count > 0 {
            return CGDisplayBounds(id)
        }
        return CGDisplayBounds(CGMainDisplayID())
    }

    static func displayID(containing p: CGPoint) -> CGDirectDisplayID {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(p, 1, &id, &count) == .success, count > 0 { return id }
        return CGMainDisplayID()
    }

    /// Pixels per point of a display (2 on Retina, 1 on most external screens).
    static func scale(of id: CGDirectDisplayID) -> CGFloat {
        if let m = CGDisplayCopyDisplayMode(id), m.width > 0 {
            return CGFloat(m.pixelWidth) / CGFloat(m.width)
        }
        return 1
    }

    /// True when the point is on any display.
    static func isOnScreen(_ p: CGPoint) -> Bool {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        return CGGetDisplaysWithPoint(p, 1, &id, &count) == .success && count > 0
    }

    /// The union of all active displays (global points).
    static func desktopBounds() -> CGRect {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else {
            return CGDisplayBounds(CGMainDisplayID())
        }
        return ids.prefix(Int(count)).reduce(CGRect.null) { $0.union(CGDisplayBounds($1)) }
    }

    /// Where the user's pointer is (global points). Reading it never moves it.
    static func pointerLocation() -> CGPoint {
        return CGEvent(source: nil)?.location ?? .zero
    }
}
