// Real (HID) clicks and wheel events go to whatever window is top-most at the point, not to
// the app VeloDive means. Before one, the app's own window must be that window: checked front
// to back in the on-screen window list at that point. When another window covers it, the
// app's window there is raised through accessibility for that one step (AXRaise, plus AXMain
// so it is also the key window: Chromium and Electron use a click on a window that is not
// key only to focus it). When it is still covered after that (a floating window of another
// app), nothing may be sent.

import AppKit
import ApplicationServices
import VeloDiveShared

enum WindowRaise {
    /// Who a real event at a point would reach.
    enum AtPoint: Equatable {
        case app                    // a window of the app (its sheets, menus and popovers count)
        case other(WindowInfo)      // another app's window covers the point
        case nothing                // no window there at all (the desktop)

        static func == (a: AtPoint, b: AtPoint) -> Bool {
            switch (a, b) {
            case (.app, .app), (.nothing, .nothing): return true
            case (.other(let x), .other(let y)): return x.id == y.id
            default: return false
            }
        }
    }

    /// Front to back at `p`: the first window that takes clicks. VeloDive's own windows are
    /// skipped (its cursor never takes clicks, its HUD lets them through while acting), and
    /// so are click-through overlays (WindowList.topWindow).
    static func atPoint(pid: pid_t, _ p: CGPoint, in list: [WindowInfo]) -> AtPoint {
        guard let top = WindowList.topWindow(at: p, in: list) else { return .nothing }
        return top.pid == pid ? .app : .other(top)
    }

    /// The app's normal window a real event at `p` is meant for: the one the last picture
    /// showed on top there (`picture`: its region, global points: the main window plus the
    /// app's windows over it, WindowCapture), else the app's front-most normal window there.
    /// nil when the app has no normal window at `p`.
    static func targetWindow(pid: pid_t, at p: CGPoint, in list: [WindowInfo], picture: CGRect?) -> WindowInfo? {
        let normal = list.filter { $0.pid == pid && $0.layer == 0 && $0.alpha > 0 && $0.bounds.contains(p) }
        if let pic = picture {
            let region = pic.insetBy(dx: -2, dy: -2)
            if let w = normal.first(where: { region.contains($0.bounds) }) { return w }
        }
        return normal.first
    }

    /// The app has some visible window at `p` (a menu, popover or panel counts).
    static func appHasWindow(pid: pid_t, at p: CGPoint, in list: [WindowInfo]) -> Bool {
        return list.contains {
            $0.pid == pid && $0.alpha > 0 && $0.layer >= 0 && $0.bounds.width > 1 && $0.bounds.contains(p) && !WindowList.isOverlay($0)
        }
    }

    // MARK: Accessibility window for a window-list entry

    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    /// _AXUIElementGetWindow: private, but present and unchanged from 10.15 to 27 (window
    /// managers rely on it). Looked up at run time; frame matching when it is missing.
    private static let getWindowNumber: GetWindowFn? = {
        dlsym(ScreenCapture.rtldDefault, "_AXUIElementGetWindow").map { unsafeBitCast($0, to: GetWindowFn.self) }
    }()

    /// The window number of an accessibility window element, when the system tells it.
    static func windowNumber(_ w: AXUIElement) -> CGWindowID? {
        guard let f = getWindowNumber else { return nil }
        var id: CGWindowID = 0
        AX.arm(w)
        return f(w, &id) == .success && id != 0 ? id : nil
    }

    /// The app's accessibility window for `w`: by window number, else by frame, but only when
    /// exactly one window has that frame (the tabs of a window share one; raising the wrong
    /// one would switch tabs).
    static func axWindow(pid: pid_t, for w: WindowInfo) -> AXUIElement? {
        var sameFrame: [AXUIElement] = []
        for e in AX.elements(AX.app(pid), kAXWindowsAttribute).prefix(40) {
            if let n = windowNumber(e) {
                if n == w.id { return e }
                continue
            }
            if let f = AX.frame(e), ScreenCapture.sameBounds(f, w.bounds) { sameFrame.append(e) }
        }
        return sameFrame.count == 1 ? sameFrame[0] : nil
    }

    /// Raises the window and makes it the app's main (key) window. True when the app took
    /// either request.
    @discardableResult
    static func raise(_ w: AXUIElement) -> Bool {
        let raised = AX.perform(w, kAXRaiseAction)
        let main = AX.set(w, kAXMainAttribute, kCFBooleanTrue)
        return raised == .success || raised == .cannotComplete || main == .success
    }

    /// Reads the window list until the app is on top at `p`, for up to `seconds`.
    static func waitOnTop(pid: pid_t, at p: CGPoint, seconds: Double, cancelled: () -> Bool) -> AtPoint {
        let end = nowMillis() + seconds * 1000
        while true {
            let now = atPoint(pid: pid, p, in: WindowList.read())
            if now == .app || nowMillis() >= end || cancelled() { return now }
            usleep(25_000)
        }
    }
}
