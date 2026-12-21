// Visual settle: wait until an app's window stops changing (a page finished drawing, a sheet
// finished sliding in) before the AI looks at it, instead of a fixed pause.
//
// Every ~80 ms the whole-app picture (WindowCapture's plan: main window + popups over it) is
// captured at 1x with CGWindowListCreateImageFromArray (~10-15 ms) and shrunk to a 128-column
// luma grid. Done when two frames in a row match (a blinking caret or a spinner, a few cells,
// is ignored) and the window has been watched at least `quiet` ms, or when maxWait runs out.
// Page loads (expectContent; by default for web browsers): a blank content area keeps waiting,
// and a title like "Untitled" / "New Tab" / a bare URL needs a longer unchanged run. Returns
// the last frame at full size (Settings.visionImageSize) and the milliseconds waited; that
// picture also becomes the reader's fresh frame, so a windowScreenshot right after is free.
//
// macOS 12.3+ with the live stream on (LiveStream.swift): the same rules run on the stream's
// frames instead (no captures, a frame every ~67 ms), see settleLive; polling is the fallback.
// Whole screen (Settings.screenScope, WholeScreen.swift): the frames are the whole display; the
// same tolerance ignores a menu-bar clock or a caret elsewhere (a few of ~10,000 cells), and the
// blank-page rule looks at the app's own window inside the display.
//
// Also here: ControlRun, the memory of one request (the main window per app, the browsers
// whose page accessibility VeloDive switched on, the app the live stream shows), and the public
// ScreenSettling protocol.

import AppKit
import CoreGraphics
import VeloDiveShared

/// The screen reader's visual settle and run hooks. Get it with `ControlModule.settler(for:)`.
/// (VeloDiveBrain can't import this module: main.swift bridges it to the Brain's VisualSettling,
/// whose `settledScreenshot` has the same shape.)
public protocol ScreenSettling: AnyObject {
    /// Waits until `pid`'s window stops changing, at most `maxWait` seconds; a web browser that
    /// still shows a blank or loading page keeps waiting (up to maxWait). completion(final
    /// picture at Settings.visionImageSize, milliseconds waited), on the main queue.
    func waitForStableWindow(pid: pid_t, maxWait: Double, completion: @escaping (Screenshot?, Double) -> Void)
    /// The same with the picture size and the page rule chosen by the caller: `expectContent`
    /// = a page is loading (a blank content area or a loading title keeps waiting).
    /// Completion on the main queue (nil when Screen Recording is off or the app has no window).
    func settledScreenshot(pid: pid_t, maxWait: Double, maxLongEdge: Int, expectContent: Bool,
                           completion: @escaping (Screenshot?) -> Void)
    /// A new request starts: the picture may choose the main window afresh.
    func runBegan()
    /// The request ended: puts AXEnhancedUserInterface back where VeloDive turned it on and forgets
    /// the remembered main windows. (Also happens by itself after 20 s without any screen read.)
    func runEnded()
}

// MARK: - One request's memory

enum ControlRun {
    private static let lock = NSLock()
    private static var mainWindows: [pid_t: CGWindowID] = [:]
    private static var lastUse: Double = 0
    private static var timer: DispatchSourceTimer?
    /// Between runBegan and runEnded (or the idle end): the live stream runs at its request rate.
    private static var open = false
    /// The app the request works in: the latest picture, settle, snapshot or action (the live stream shows it).
    private static var target: (pid: pid_t, at: Double)?
    /// No screen read for this long = the run is over (when nobody called runEnded).
    static let idleMillis: Double = 20_000
    /// Outside a run, a picture request's app stays the stream's target this long.
    static let targetHoldMillis: Double = 5000

    /// Every snapshot and picture calls this: a long pause starts a new run.
    static func touch() {
        let now = nowMillis()
        lock.lock()
        let stale = lastUse > 0 && now - lastUse > idleMillis
        lastUse = now
        if stale { mainWindows = [:] }
        let needsTimer = timer == nil
        lock.unlock()
        if stale { RunningApps.endRunAccessibility(reason: "idle") }
        if needsTimer { startTimer() }
    }

    static func begin() {
        lock.lock(); mainWindows = [:]; lastUse = nowMillis(); open = true; target = nil; lock.unlock()
        RunningApps.clearAccessibilityFailures()
        LiveStream.targetChanged()
    }

    static func end() {
        lock.lock(); mainWindows = [:]; open = false; target = nil; lock.unlock()
        // A mouse button or key a run left down (a mousedown whose mouseup never came) is let go.
        if EventPoster.shared.holdsAnything { EventPoster.shared.releaseAll() }
        LabelSnap.waitLock.lock(); LabelSnap.waitGeneration += 1; LabelSnap.waitLock.unlock()
        RunningApps.endRunAccessibility(reason: "run ended")
        LiveStream.targetChanged()
    }

    /// A request is in progress (runBegan without runEnded, not idle).
    static var isOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return open
    }

    /// The request works in this app now (a picture, settle, snapshot or action of it).
    static func noteTarget(_ pid: pid_t) {
        guard pid > 0, pid != RunningApps.ownPID else { return }
        let now = nowMillis()
        lock.lock()
        // Another app, or the same one again after the hold ran out: the stream turns to it (and to its request rate).
        let changed = target.map { $0.pid != pid || (!open && now - $0.at >= targetHoldMillis) } ?? true
        target = (pid, now)
        lock.unlock()
        if changed { LiveStream.targetChanged() }
    }

    /// The app the live stream should show: the run's app; outside a run, a picture request's
    /// app for a few seconds; nil = the frontmost app.
    static func streamTarget() -> pid_t? {
        lock.lock(); defer { lock.unlock() }
        guard let t = target else { return nil }
        return open || nowMillis() - t.at < targetHoldMillis ? t.pid : nil
    }

    static func mainWindow(_ pid: pid_t) -> CGWindowID? {
        lock.lock(); defer { lock.unlock() }
        return mainWindows[pid]
    }

    static func setMainWindow(_ pid: pid_t, _ id: CGWindowID) {
        lock.lock()
        if mainWindows[pid] != id {
            if mainWindows.count > 16 { mainWindows = [:] }
            mainWindows[pid] = id
        }
        lock.unlock()
    }

    /// Restores the browsers' accessibility switch once the run has been idle, and when VeloDive quits.
    private static func startTimer() {
        lock.lock()
        guard timer == nil else { lock.unlock(); return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer = t
        lock.unlock()
        t.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
        t.setEventHandler {
            lock.lock()
            let idle = nowMillis() - lastUse > idleMillis
            if idle { mainWindows = [:] }
            let closed = idle && open
            if closed { open = false; target = nil }
            lock.unlock()
            if idle && RunningApps.enhancedUIActive { RunningApps.endRunAccessibility(reason: "idle") }
            if closed { LiveStream.targetChanged() }
        }
        t.resume()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            RunningApps.endRunAccessibility(reason: "VeloDive quits", sync: true)
        }
    }
}

// MARK: - Luma grid

/// A window frame shrunk to a small grayscale grid, for "did anything change" and "is it blank".
struct LumaGrid {
    let cols: Int
    let rows: Int
    let px: [UInt8]

    init?(_ image: CGImage, columns: Int = 128) {
        guard image.width > 0, image.height > 0 else { return nil }
        let c = max(8, min(columns, image.width))
        let r = max(4, min(Int((Double(image.height) / Double(image.width) * Double(c)).rounded()), 256))
        var buf = [UInt8](repeating: 0, count: c * r)
        let ok: Bool = buf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: c, height: r, bitsPerComponent: 8, bytesPerRow: c,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            ctx.interpolationQuality = .medium      // an average per cell, not a sample
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: c, height: r))
            return true
        }
        guard ok else { return nil }
        cols = c; rows = r; px = buf
    }

    /// Cells whose luma moved by more than `threshold`; nil when the grids differ in size.
    func changedCells(_ o: LumaGrid, threshold: Int = 12) -> Int? {
        guard cols == o.cols, rows == o.rows else { return nil }
        var n = 0
        for i in 0..<px.count where abs(Int(px[i]) - Int(o.px[i])) > threshold { n += 1 }
        return n
    }

    /// The same picture, give or take a caret, a spinner or a progress bar (a few cells).
    func matches(_ o: LumaGrid) -> Bool {
        guard let n = changedCells(o) else { return false }
        return n <= max(4, px.count / 400)
    }

    /// The content area is one flat colour with at most a small mark (a loading page, a splash
    /// logo, about:blank). Content area: below the top 12% (a browser's tabs and toolbar) and
    /// inside 5% / 3% side margins (vertical tabs, a sidebar edge, the scroll bar). Edge's
    /// vertical tab strip alone is ~2.5% of the window: with it counted, Instagram's splash
    /// (logo + "from Meta" on black) passed as a finished page and the AI described the splash.
    var looksBlank: Bool {
        let top = Int(Double(rows) * 0.12)
        let left = Int(Double(cols) * 0.05)
        let right = cols - Int(Double(cols) * 0.03)
        guard rows - top >= 2, right - left >= 4 else { return false }
        var hist = [Int](repeating: 0, count: 256)
        var total = 0
        for y in top..<rows {
            for x in left..<right { hist[Int(px[y * cols + x])] += 1 }
            total += right - left
        }
        let mode = hist.indices.max { hist[$0] < hist[$1] } ?? 0
        let flat = hist[max(0, mode - 6)...min(255, mode + 6)].reduce(0, +)
        return Double(flat) >= Double(total) * 0.975
    }
}

// MARK: - Settle

extension ScreenCapture {
    static let settlePollMillis: Double = 80
    /// An unchanged window is accepted only after it has been watched this long (an action's
    /// change may take a frame or two to start).
    static let quietMillis: Double = 150
    /// When the caller expects a page to load (a link pressed, a URL opened), the old page may
    /// stay up a moment before the new one starts: an unchanged window counts only after this
    /// (at most 30% of maxWait).
    static let quietPageMillis: Double = 450

    final class SettleState {
        var last: LumaGrid?
        var first: LumaGrid?
        var stableRun = 0
        var frames = 0
        var sawChange = false
        var captureMillis: Double = 0
    }

    /// See ScreenSettling. Runs on the capture queue between frames (never blocks it while waiting).
    /// `pageRules`: a blank content area keeps waiting and a loading title needs a longer
    /// unchanged run. `navigation`: a page load was just started, so an unchanged window counts
    /// only after quietPageMillis.
    func settle(pid: pid_t, maxWait: Double, maxLongEdge: Int, pageRules: Bool, navigation: Bool,
                completion: @escaping (Screenshot?, Double) -> Void) {
        ControlRun.touch()
        ControlRun.noteTarget(pid)
        // Seconds; a value over 30 was meant as milliseconds.
        let seconds = maxWait > 30 ? maxWait / 1000 : maxWait
        let budget = max(0, min(10, seconds)) * 1000
        let quiet = navigation ? min(ScreenCapture.quietPageMillis, max(ScreenCapture.quietMillis, budget * 0.3))
                               : ScreenCapture.quietMillis
        queue.async {
            let start = nowMillis()
            guard ScreenCapture.screenRecordingAllowed() else {
                DispatchQueue.main.async { completion(nil, nowMillis() - start) }
                return
            }
            // The live stream's frames when it shows this window (macOS 12.3+); else poll with captures.
            if self.settleLive(pid: pid, start: start, budget: budget, quiet: min(budget, quiet), maxLongEdge: maxLongEdge,
                               expectContent: pageRules, completion: completion) { return }
            self.settleStep(pid: pid, start: start, budget: budget, quiet: min(budget, quiet), maxLongEdge: maxLongEdge,
                            expectContent: pageRules, state: SettleState(), completion: completion)
        }
    }

    func settleStep(pid: pid_t, start: Double, budget: Double, quiet: Double, maxLongEdge: Int, expectContent: Bool,
                            state st: SettleState, completion: @escaping (Screenshot?, Double) -> Void) {
        let t0 = nowMillis()
        let name = RunningApps.name(of: pid)
        func again() {
            let rest = max(0, ScreenCapture.settlePollMillis - (nowMillis() - t0))
            queue.asyncAfter(deadline: .now() + rest / 1000) {
                self.settleStep(pid: pid, start: start, budget: budget, quiet: quiet, maxLongEdge: maxLongEdge,
                                expectContent: expectContent, state: st, completion: completion)
            }
        }
        guard let plan = ScreenCapture.windowPlan(pid: pid, maxLongEdge: maxLongEdge) else {
            // No window yet (an app still opening): keep looking, then whatever the picture is.
            if t0 - start + ScreenCapture.settlePollMillis < budget, RunningApps.app(pid)?.isTerminated == false { again(); return }
            Log.debug("settle \(name): no window after \(Int(t0 - start)) ms", "control")
            windowScreenshot(pid: pid, maxLongEdge: maxLongEdge) { shot in completion(shot, nowMillis() - start) }
            return
        }
        guard let frame = ScreenCapture.captureWindowsLegacy(plan, nominal: true), let grid = LumaGrid(frame) else {
            // No CGWindowList capture on this system: one normal picture (ScreenCaptureKit), no settle.
            Log.debug("settle \(name): no quick frames here; one picture instead", "control")
            windowScreenshot(pid: pid, maxLongEdge: maxLongEdge) { shot in completion(shot, nowMillis() - start) }
            return
        }
        st.captureMillis += nowMillis() - t0
        st.frames += 1
        if let prev = st.last, grid.matches(prev) { st.stableRun += 1 } else { st.stableRun = 0 }
        if let f = st.first, !grid.matches(f) { st.sawChange = true }
        if st.first == nil { st.first = grid }
        st.last = grid
        let elapsed = nowMillis() - start
        // Page rules: blank keeps waiting; a loading title needs a longer unchanged run.
        let blank = expectContent && ScreenCapture.looksBlank(grid, plan)
        let title = expectContent && plan.hasTargetWindow ? WindowList.title(of: plan.target.id) : nil
        let loadingTitle = title.map(ScreenCapture.isLoadingTitle) ?? false
        let needed = loadingTitle ? 3 : 1
        let settled = st.stableRun >= needed && !blank && (st.sawChange || elapsed >= quiet)
        let outOfTime = elapsed + ScreenCapture.settlePollMillis > budget
        guard settled || outOfTime else { again(); return }

        // The last frame at full size (a sharper capture only when 1x is smaller than asked).
        let tFinal = nowMillis()
        let image = plan.nominal ? frame : (ScreenCapture.captureWindowsLegacy(plan) ?? frame)
        let shot = ScreenCapture.finish(image, width: plan.width, height: plan.height, frame: plan.rect,
                                        quality: ScreenCapture.windowJPEGQuality)
        if let s = shot { lastWindowShot[pid] = (s, nowMillis(), maxLongEdge) }
        let waited = nowMillis() - start
        Log.debug("settle \(name) #\(plan.target.id) \(ScreenCapture.describe(plan)): "
                  + "\(settled ? "stable" : blank ? "still blank, gave up" : "still changing, gave up") after \(st.frames) frame"
                  + "\(st.frames == 1 ? "" : "s") in \(Int(waited)) ms (max \(Int(budget)); capture \(Int(st.captureMillis / Double(st.frames))) ms/frame"
                  + "\(expectContent ? ", page" : "")\(quiet > ScreenCapture.quietMillis ? ", quiet \(Int(quiet))" : "")\(loadingTitle ? ", loading title" : "")\(st.sawChange ? ", changed" : ""); "
                  + "final \(Int(nowMillis() - tFinal)) ms)", "control")
        DispatchQueue.main.async { completion(shot, waited) }
    }

    /// A browser title that means the page hasn't arrived: empty, "Untitled", "New Tab", a bare URL.
    static func isLoadingTitle(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.isEmpty { return true }
        if ["untitled", "new tab", "new private tab", "new incognito tab", "new inprivate tab", "about:blank",
            "loading", "loading…", "loading...", "start page"].contains(t) { return true }
        if t.contains("://") || t.hasPrefix("www.") { return true }
        // "instagram.com/accounts/login": a host with no spaces, shown until the page names itself.
        if !t.contains(" "), let dot = t.firstIndex(of: "."), dot != t.startIndex,
           t[t.index(after: dot)...].contains(where: { $0.isLetter }) { return true }
        return false
    }
}

extension WindowList {
    /// A window's title from the window server (needs Screen Recording); nil when unknown.
    static func title(of id: CGWindowID) -> String? {
        guard let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let w = info.first else { return nil }
        return w[kCGWindowName as String] as? String
    }
}
