// ScreenReading.windowScreenshot: a picture of one app the way the user sees it, even when
// other apps' windows cover it (background mode).
//
// The whole-app picture: the app's MAIN content window plus every window of that app layered
// above it, in or near its rect (popovers, flyouts, menus, sheets, dialogs), composited in
// z-order. The region is the main window's rect united with those windows.
// Main window: the one remembered for this pid in this run (ControlRun) while it is on screen;
// otherwise the accessibility main window, else the focused one, else the front-most of the
// largest normal windows. A window in front of a much bigger window of the app and mostly
// inside it (Edge's profile flyout, a palette, a dialog) is never the main window: it is drawn
// over the main one. The picture follows another window only when the main one closes, or
// when accessibility moves "main" to another full-size window in front (⌘N, a new document).
// No normal window at all: a dialog or panel of the app, as before.
//
// First CGWindowListCreateImageFromArray (dlsym) with only those windows and
//   .boundsIgnoreFraming: ~10 ms here, works under other windows.
// macOS 14+ when that call is missing or fails: ScreenCaptureKit's SCScreenshotManager, the
//   GPU scales to the output size. One window: SCContentFilter(desktopIndependentWindow:)
//   (works under other windows, no shadow). With sheets or menus over it:
//   SCContentFilter(display:including:) with only that app's windows.
// Screenshot.globalFrame = the captured region in global points, so 0-1000 grid answers map
// back exactly. No window on screen: the screen with the pointer.
// macOS 12.3+ with the live stream on (LiveStream.swift): when the stream shows this picture and
// its newest frame was on screen after the last action, that frame is the picture (only the
// JPEG is made); otherwise the capture above, and the stream turns to this picture.
// Settings.screenScope == .wholeScreen (the default): the plan is the WHOLE display that holds the
// app's main window instead (WholeScreen.swift): every app, menu bar and Dock, minus VeloDive's windows.

import AppKit
import CoreGraphics
import ScreenCaptureKit
import VeloDiveShared

/// When the executor last started or finished an action (nowMillis), so a window picture
/// taken before it is never served as "fresh".
enum ActionClock {
    private static let lock = NSLock()
    private static var last: Double = 0

    static func touch() {
        lock.lock(); last = nowMillis(); lock.unlock()
    }

    static var lastAction: Double {
        lock.lock(); defer { lock.unlock() }
        return last
    }
}

extension ScreenCapture {
    /// A picture served again within this long (and only when no action ran since).
    static let freshFrameMillis: Double = 150

    struct WindowPlan {
        let target: WindowInfo        // the main window
        let windows: [WindowInfo]     // front to back, target last (popups over it first)
        let rect: CGRect              // global points: the main window's bounds ∪ the popups over it
        let width: Int                // output pixels
        let height: Int
        let display: CGDirectDisplayID
        let nominal: Bool             // output no bigger than the region in points
        /// Whole screen: the region is the entire display (every window on it except VeloDive's);
        /// `target` is the app's main window there, or a stand-in with id 0 (WholeScreen.swift).
        var wholeDisplay = false
    }

    func windowScreenshot(pid: pid_t, maxLongEdge: Int, completion: @escaping (Screenshot?) -> Void) {
        ControlRun.touch()
        ControlRun.noteTarget(pid)
        queue.async {
            let start = nowMillis()
            if let c = self.lastWindowShot[pid], c.maxLongEdge == maxLongEdge, start - c.at < ScreenCapture.freshFrameMillis,
               c.at > ActionClock.lastAction {
                let shot = c.shot
                DispatchQueue.main.async { completion(shot) }
                return
            }
            guard ScreenCapture.screenRecordingAllowed() else { DispatchQueue.main.async { completion(nil) }; return }
            let tAllowed = nowMillis()
            guard let plan = ScreenCapture.windowPlan(pid: pid, maxLongEdge: maxLongEdge) else {
                Log.debug("window shot: \(RunningApps.name(of: pid)) has no window on screen; capturing the screen instead", "control")
                self.screenshot(region: nil, maxLongEdge: maxLongEdge, completion: completion)
                return
            }
            let tPlan = nowMillis()
            // The live stream's newest frame (macOS 12.3+), when it shows this picture and was on
            // screen after the last action: no capture at all, only the JPEG.
            if let live = self.liveShot(plan) {
                let s = live.shot
                self.lastWindowShot[pid] = (s, nowMillis(), maxLongEdge)
                Log.debug("window shot \(RunningApps.name(of: pid)) #\(plan.target.id) \(ScreenCapture.describe(plan)) (live frame, "
                          + "\(Int(live.age)) ms old) \(s.pixelWidth)x\(s.pixelHeight) \(s.jpeg.count / 1024) KB in \(Int(nowMillis() - start)) ms "
                          + "(permission \(Int(tAllowed - start)), window \(Int(tPlan - tAllowed)), jpeg \(Int(nowMillis() - tPlan)))", "control")
                DispatchQueue.main.async { completion(s) }
                return
            }
            LiveStream.follow(plan)     // the stream shows this picture from the next request on
            var tCapture = tPlan
            let deliver: (CGImage?, String) -> Void = { image, how in
                tCapture = nowMillis()
                let shot = image.flatMap {
                    ScreenCapture.finish($0, width: plan.width, height: plan.height, frame: plan.rect,
                                         quality: ScreenCapture.windowJPEGQuality)
                }
                if let s = shot {
                    self.lastWindowShot[pid] = (s, nowMillis(), maxLongEdge)
                    if self.lastWindowShot.count > 8 {
                        self.lastWindowShot = self.lastWindowShot.filter { nowMillis() - $0.value.at < 5000 }
                    }
                    Log.debug("window shot \(RunningApps.name(of: pid)) #\(plan.target.id) \(ScreenCapture.describe(plan)) (\(how)) \(s.pixelWidth)x\(s.pixelHeight) "
                              + "\(s.jpeg.count / 1024) KB in \(Int(nowMillis() - start)) ms (permission \(Int(tAllowed - start)), "
                              + "window \(Int(tPlan - tAllowed)), capture \(Int(tCapture - tPlan)), jpeg \(Int(nowMillis() - tCapture)))", "control")
                } else {
                    Log.info("window shot of \(RunningApps.name(of: pid)) failed (\(how)) after \(Int(nowMillis() - start)) ms", "control")
                }
                DispatchQueue.main.async { completion(shot) }
            }
            // CGWindowListCreateImageFromArray (dlsym) first: measured on macOS 27 (M5 Pro), a
            // covered 586x488 pt TextEdit window takes 9-10 ms, against ~50 ms for
            // ScreenCaptureKit (content list 19 ms + capture 31 ms). It draws only the listed
            // windows, so a window under others comes out whole. ScreenCaptureKit when the old
            // call is missing (the macOS 15 SDK marks it unavailable) or returns nothing.
            if let legacy = ScreenCapture.captureWindowsLegacy(plan) {
                deliver(legacy, "CGWindowList")
            } else if #available(macOS 14.0, *) {
                self.captureWindowsWithSCK(plan) { image, how in
                    self.queue.async { deliver(image, how) }
                }
            } else {
                deliver(nil, "CGWindowList")
            }
        }
    }

    // MARK: Permission (cached: CGPreflightScreenCaptureAccess costs 7-12 ms here)

    private static let permissionLock = NSLock()
    private static var permission: (allowed: Bool, at: Double)?

    /// Screen Recording granted, re-checked at most every 2 s while granted (a denial is
    /// re-checked every time, so granting it works at once).
    static func screenRecordingAllowed() -> Bool {
        let now = nowMillis()
        permissionLock.lock()
        if let p = permission, p.allowed, now - p.at < 2000 { permissionLock.unlock(); return true }
        permissionLock.unlock()
        let ok = CGPreflightScreenCaptureAccess()
        permissionLock.lock(); permission = (ok, now); permissionLock.unlock()
        return ok
    }

    // MARK: Choosing the window

    /// One accessibility window of the app, for matching against the window list.
    struct AXWindowInfo {
        let frame: CGRect
        let subrole: String
        let identifier: String
        let modal: Bool
        let focused: Bool
        let main: Bool

        /// A dialog, alert or file panel: what the user has to deal with first.
        var isDialogLike: Bool {
            return modal || subrole == "AXDialog" || subrole == "AXSystemDialog" || identifier.hasSuffix("-panel")
        }
    }

    static func axWindows(_ pid: pid_t) -> [AXWindowInfo] {
        guard AXIsProcessTrusted() else { return [] }
        let app = AX.app(pid, timeout: AX.readTimeout)
        guard let v = AX.batch(app, [kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXWindowsAttribute],
                               timeout: AX.readTimeout).values else { return [] }
        let focused = AX.asElement(v[0]), main = AX.asElement(v[1])
        var out: [AXWindowInfo] = []
        for w in AX.asElements(v[2]).prefix(12) {
            guard let a = AX.batch(w, [kAXPositionAttribute, kAXSizeAttribute, kAXSubroleAttribute, kAXIdentifierAttribute,
                                       kAXModalAttribute], timeout: AX.readTimeout).values,
                  let f = AX.frame(position: a[0], size: a[1]) else { continue }
            out.append(AXWindowInfo(frame: f, subrole: AX.stringValue(a[2]) ?? "", identifier: AX.stringValue(a[3]) ?? "",
                                    modal: (a[4] as? Bool) ?? false,
                                    focused: focused.map { CFEqual($0, w) } ?? false, main: main.map { CFEqual($0, w) } ?? false))
        }
        return out
    }

    static func sameBounds(_ a: CGRect, _ b: CGRect) -> Bool {
        return abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }

    /// How far outside the main window a popup may start and still be part of the picture
    /// (popovers and flyouts hang over a window's edge).
    static let popupMargin: CGFloat = 48

    /// The main window and the app's own windows over it, front to back (main last).
    /// `remembered`: the main window of this pid earlier in the run (ControlRun).
    static func pickWindows(pid: pid_t, list: [WindowInfo], ax: [AXWindowInfo],
                            remembered: CGWindowID? = nil) -> (WindowInfo, [WindowInfo])? {
        // Everything of the app that is drawn: menus (101), popovers, tooltips; never the menu bar
        // (24) or status items (25), nor display-sized overlays.
        let drawn = list.enumerated().filter { _, w in
            w.pid == pid && w.alpha > 0 && w.layer >= 0 && w.layer != 24 && w.layer != 25
                && w.bounds.width >= 4 && w.bounds.height >= 4 && !WindowList.isOverlay(w)
        }
        // Windows that may be the picture: normal, floating and modal panel levels, not tiny.
        let candidates = drawn.filter { $0.element.layer <= 8 && $0.element.bounds.width >= 40 && $0.element.bounds.height >= 30 }
        guard !candidates.isEmpty else { return nil }
        func axInfo(_ w: WindowInfo) -> AXWindowInfo? { ax.first { sameBounds($0.frame, w.bounds) } }
        func area(_ r: CGRect) -> CGFloat { return r.isNull ? 0 : r.width * r.height }
        // Tiny popovers (input-source badge, tooltips) are never the picture; they still show when over the window.
        func big(_ w: WindowInfo) -> Bool { return w.bounds.width >= 200 && w.bounds.height >= 120 }
        // In front of a much bigger window of the app and mostly inside it: a flyout, popover,
        // palette, sheet or dialog over that window, never the main picture.
        func isPopup(_ c: (offset: Int, element: WindowInfo)) -> Bool {
            let a = area(c.element.bounds)
            return candidates.contains { o in
                o.offset > c.offset && area(o.element.bounds) >= a * 1.4
                    && area(o.element.bounds.intersection(c.element.bounds)) >= a * 0.6
            }
        }
        // Full content windows: normal level, big, not over another window, not a dialog.
        let mains = candidates.filter { c in
            c.element.layer == 0 && big(c.element) && !isPopup(c) && !(axInfo(c.element)?.isDialogLike ?? false)
        }
        var pick: (offset: Int, element: WindowInfo)?
        if let r = remembered { pick = mains.first { $0.element.id == r } }
        if let p = pick, let axMain = mains.first(where: { axInfo($0.element)?.main == true }),
           axMain.element.id != p.element.id, axMain.offset < p.offset,
           area(axMain.element.bounds) >= area(p.element.bounds) * 0.5 {
            pick = axMain      // a new full-size window in front became main (⌘N, a new document)
        }
        if pick == nil {
            let largest = mains.map { area($0.element.bounds) }.max() ?? 0
            pick = mains.first { axInfo($0.element)?.main == true }
                ?? mains.first { axInfo($0.element)?.focused == true && area($0.element.bounds) >= largest * 0.35 }
                ?? mains.first { area($0.element.bounds) >= largest * 0.5 }
        }
        if pick == nil {
            // No full content window: a dialog or panel of the app (an Open panel, an alert), as before.
            pick = candidates.first { _, w in
                guard big(w), let a = axInfo(w) else { return false }
                return a.focused || a.main || a.isDialogLike
            } ?? candidates.first { big($0.element) && $0.element.layer == 0 }
                ?? candidates.first { $0.element.layer == 0 } ?? candidates.first
        }
        guard let picked = pick else { return nil }
        let index = picked.offset, target = picked.element
        // The app's windows in front of it, in or near its rect: sheets, menus, popovers, flyouts, alerts.
        let near = target.bounds.insetBy(dx: -popupMargin, dy: -popupMargin)
        let over = drawn.filter { $0.offset < index && $0.element.bounds.intersects(near) }.map { $0.element }
        return (target, over + [target])
    }

    static func windowPlan(pid: pid_t, maxLongEdge: Int) -> WindowPlan? {
        let list = WindowList.read()
        // Whole screen: the entire display that holds the app's main window (never nil).
        if WholeScreen.on { return displayPlan(pid: pid, maxLongEdge: maxLongEdge, list: list) }
        guard list.contains(where: { $0.pid == pid }) else { return nil }
        guard let (target, windows) = pickWindows(pid: pid, list: list, ax: axWindows(pid),
                                                  remembered: ControlRun.mainWindow(pid)) else { return nil }
        ControlRun.setMainWindow(pid, target.id)
        let id = Displays.displayID(containing: CGPoint(x: target.bounds.midX, y: target.bounds.midY))
        let scale = Displays.scale(of: id)
        // The main window ∪ the popups over it, kept on the screens.
        var region = windows.reduce(CGRect.null) { $0.union($1.bounds) }
        let desktop = Displays.desktopBounds()
        if !region.intersection(desktop).isNull { region = region.intersection(desktop) }
        let rect = region.integral
        let (w, h) = outputSize(rect, scale: scale, maxLongEdge: maxLongEdge)
        return WindowPlan(target: target, windows: windows, rect: rect, width: w, height: h, display: id,
                          nominal: CGFloat(w) <= rect.width + 0.5)
    }

    /// Output pixels for a region: native pixels, shrunk so the long edge fits (never below 64).
    static func outputSize(_ rect: CGRect, scale: CGFloat, maxLongEdge: Int) -> (width: Int, height: Int) {
        let pw = rect.width * scale, ph = rect.height * scale
        let k = min(1, CGFloat(max(64, maxLongEdge)) / max(pw, ph))
        return (max(1, Int((pw * k).rounded())), max(1, Int((ph * k).rounded())))
    }

    /// The live stream's newest frame as this plan's picture: same app and region, on screen after
    /// the last action, at most LiveStream.maxFrameAge old. nil = capture as usual.
    func liveShot(_ plan: WindowPlan) -> (shot: Screenshot, age: Double)? {
        guard let f = LiveStream.latest(pid: plan.target.pid), f.serves(plan) else { return nil }
        let now = nowMillis(), asOf = f.currentAsOf
        guard asOf > ActionClock.lastAction, now - asOf < LiveStream.maxFrameAge,
              let shot = f.screenshot(width: plan.width, height: plan.height, frame: plan.rect,
                                      quality: ScreenCapture.windowJPEGQuality) else { return nil }
        return (shot, now - f.time)
    }

    /// For the log: "(1 window)" or "(main + 2 popups over it, region 1736x1025)".
    static func describe(_ plan: WindowPlan) -> String {
        if plan.wholeDisplay {
            return "(whole display \(plan.display) \(Int(plan.rect.width))x\(Int(plan.rect.height)) pt, "
                + (plan.hasTargetWindow ? "main window #\(plan.target.id))" : "no window of the app on it)")
        }
        let n = plan.windows.count - 1
        if n == 0 { return "(1 window)" }
        return "(main + \(n) popup\(n == 1 ? "" : "s") over it: "
            + plan.windows.dropLast().map { "#\($0.id) \(Int($0.bounds.width))x\(Int($0.bounds.height)) L\($0.layer)" }.joined(separator: ", ")
            + "; region \(Int(plan.rect.width))x\(Int(plan.rect.height)))"
    }

    // MARK: ScreenCaptureKit (macOS 14+)

    @available(macOS 14.0, *)
    private func captureWindowsWithSCK(_ plan: WindowPlan, done: @escaping (CGImage?, String) -> Void) {
        let once = Once<(CGImage?, String)> { done($0.0, $0.1) }
        queue.asyncAfter(deadline: .now() + 3) { once.call((nil, "timed out")) }
        if plan.wholeDisplay {
            // The whole display without VeloDive's windows. When one of ours is on screen but the
            // cached content does not know our app yet, read it again.
            let ownOnScreen = WindowList.read().contains { $0.pid == RunningApps.ownPID && $0.alpha > 0 }
            shareableContent(refreshIf: { c in ownOnScreen && !c.applications.contains { $0.processID == RunningApps.ownPID } }) { content in
                guard let content = content, let display = content.displays.first(where: { $0.displayID == plan.display }) else {
                    once.call((nil, "no shareable content")); return
                }
                let ours = content.applications.filter { $0.processID == RunningApps.ownPID }
                let cfg = SCStreamConfiguration()
                cfg.width = plan.width
                cfg.height = plan.height
                cfg.showsCursor = false
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                if plan.nominal { cfg.captureResolution = .nominal }
                SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingApplications: ours, exceptingWindows: []),
                                                 configuration: cfg) { image, error in
                    if let e = error { Log.debug("SCK display capture failed: \(e.localizedDescription)", "control") }
                    once.call((image, "SCK display"))
                }
            }
            return
        }
        let ids = Set(plan.windows.map { $0.id })
        // A window opened a moment ago is not in older content: read it again then.
        shareableContent(maxAge: 30_000, refreshIf: { c in !ids.isSubset(of: Set(c.windows.map { $0.windowID })) }) { content in
            guard let content = content else { once.call((nil, "no shareable content")); return }
            let byID = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
            guard let target = byID[plan.target.id] else { once.call((nil, "window not shareable")); return }
            let cfg = SCStreamConfiguration()
            cfg.width = plan.width
            cfg.height = plan.height
            cfg.showsCursor = false
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            if plan.nominal { cfg.captureResolution = .nominal }
            let filter: SCContentFilter
            let how: String
            let extra = plan.windows.compactMap { byID[$0.id] }
            let displayBounds = CGDisplayBounds(plan.display)
            if extra.count > 1, displayBounds.contains(plan.rect),
               let display = content.displays.first(where: { $0.displayID == plan.display }) {
                // Sheets or menus over the window: only this app's windows, drawn in place.
                filter = SCContentFilter(display: display, including: extra)
                cfg.sourceRect = plan.rect.offsetBy(dx: -displayBounds.minX, dy: -displayBounds.minY)
                how = "SCK display+\(extra.count) windows"
            } else {
                filter = SCContentFilter(desktopIndependentWindow: target)
                cfg.ignoreShadowsSingleWindow = true
                cfg.scalesToFit = true
                if #available(macOS 14.2, *) { cfg.includeChildWindows = true }
                how = "SCK window"
            }
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { image, error in
                if let e = error { Log.debug("SCK window capture failed: \(e.localizedDescription)", "control") }
                once.call((image, how))
            }
        }
    }

    // MARK: Legacy (macOS 10.15-13, and a fallback)

    /// The plan's windows composited in z-order (front to back as listed) over the region.
    /// `nominal`: force a 1x (points-sized) image, as the visual settle's frames are.
    static func captureWindowsLegacy(_ plan: WindowPlan, nominal: Bool = false) -> CGImage? {
        guard let fromArray = createImageFromArray else { return nil }
        // Whole display: every on-screen window on it except VeloDive's (desktop picture included), read now.
        let windowIDs = plan.wholeDisplay ? WholeScreen.pictureWindowIDs(in: plan.rect) : plan.windows.map { $0.id }
        guard !windowIDs.isEmpty else { return nil }
        var ids: [UnsafeRawPointer?] = windowIDs.map { UnsafeRawPointer(bitPattern: UInt($0)) }
        let array: CFArray? = ids.withUnsafeMutableBufferPointer { buf in CFArrayCreate(nil, buf.baseAddress, buf.count, nil) }
        guard let a = array else { return nil }
        // boundsIgnoreFraming (no shadow; the whole display keeps shadows, as the user sees it)
        // + nominal (1x) or best resolution.
        let options: UInt32 = (plan.wholeDisplay ? 0 : 1) | ((plan.nominal || nominal) ? (1 << 4) : (1 << 3))
        return fromArray(plan.rect, a, options)?.takeRetainedValue()
    }
}
