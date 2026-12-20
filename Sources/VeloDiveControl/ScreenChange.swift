// Did the screen change after an action, ANYWHERE on the display? The Brain's own check compares
// the target app's element list, so a click on the menu bar, the Dock or another app's window
// (whole screen) looked like "no visible change" although a menu opened or an app launched.
//
// Cheap: no capture at all. The executor marks the start of every screen-changing action
// (markAction, not dry runs); the live stream (LiveStream.swift) already computes a 128-column
// luma grid for every frame, and this file listens to its samples: the "before" grid is the newest
// frame on screen at or before the mark (a frame still in flight at the mark replaces it), and
// every frame on screen after the mark is compared with it using the visual settle's tolerance
// (LumaGrid.matches: a ticking clock or a caret is a few of ~10,000 cells and does not count). One
// comparison per new frame (~10 us), only until the first change is seen.
// Whole screen (the default): the frames are the whole display minus VeloDive's own windows, so this
// sees the menu bar, the Dock and every app. .appWindow: the frames show the target app's picture
// only, so it sees changes there only.
// Unknown (nil) when the live stream is off (before macOS 12.3, Screen sharing not "always", no
// Screen Recording), when it showed another region before and after, or when it is too early to
// say (frames have not covered quietMillis after the action ended).

import Foundation
import VeloDiveShared

enum ScreenChange {
    private struct Mark {
        let started: Double          // the action started (nowMillis)
        var ended: Double = 0        // the action finished (0 while it runs)
        var key: LiveStream.Key?     // the region the "before" frame shows
        var before: LumaGrid?        // the newest frame on screen at or before `started`
        var beforeAt: Double = 0
        var changed = false          // a frame after the action differed from `before`
        var changedAt: Double = 0
        var cells = 0                // the most cells that changed in one frame (logs)
        var seenUntil: Double = 0    // the newest sample (frame or "unchanged") on screen after `started`
        var otherRegion = false      // a frame after the action showed another region
    }

    private static let lock = NSLock()
    private static var mark: Mark?
    private static var subscription: Int?

    /// The executor starts an action that may change the screen.
    static func markAction() {
        let now = nowMillis()
        let f = LiveStream.newestFrame()
        lock.lock()
        var m = Mark(started: now)
        if let f = f, f.time <= now, let g = f.grid { m.key = f.key; m.before = g; m.beforeAt = f.time }
        mark = m
        let subscribe = subscription == nil
        lock.unlock()
        // Listen to the stream from the first action on (markAction runs on the executor's serial queue only).
        if subscribe, let id = LiveStream.subscribe({ f, t in ScreenChange.sample(f, at: t) }) {
            lock.lock(); subscription = id; lock.unlock()
        }
    }

    /// The executor finished that action.
    static func actionEnded() {
        let now = nowMillis()
        lock.lock()
        if mark != nil, mark!.ended == 0 { mark!.ended = now }
        lock.unlock()
    }

    /// Every sample of the live stream (its frame queue): a new frame, or the newest frame again
    /// ("unchanged") at time `t`.
    private static func sample(_ f: LiveFrame, at t: Double) {
        lock.lock(); defer { lock.unlock() }
        guard var m = mark else { return }
        if t <= m.started {
            // Still before the action: a later "before" (a frame that was in flight at the mark).
            if f.time <= m.started, f.time >= m.beforeAt, let g = f.grid { m.key = f.key; m.before = g; m.beforeAt = f.time }
            mark = m
            return
        }
        guard let key = m.key, let before = m.before else { return }
        guard f.key == key else { m.otherRegion = true; mark = m; return }
        m.seenUntil = max(m.seenUntil, t)
        if !m.changed, f.time > m.started, let g = f.grid, let n = g.changedCells(before) {
            m.cells = max(m.cells, n)
            if !g.matches(before) { m.changed = true; m.changedAt = f.time }
        }
        mark = m
    }

    /// See ControlModule.screenChangedSinceLastAction.
    static func changedSinceLastAction() -> Bool? {
        lock.lock(); defer { lock.unlock() }
        guard let m = mark, m.before != nil else { return nil }
        if m.changed { return true }
        if m.otherRegion { return nil }
        // "No change" only once frames covered the settle's quiet time after the action ended.
        let end = m.ended > 0 ? m.ended : nowMillis()
        return m.seenUntil >= end + ScreenCapture.quietMillis ? false : nil
    }

    /// One line for logs and the test harness.
    static func status() -> String {
        lock.lock(); defer { lock.unlock() }
        guard let m = mark else { return "screen change: no action marked yet" }
        guard m.before != nil else { return "screen change: unknown (no live frame before the action)" }
        let since = m.ended > 0 ? m.ended : m.started
        return "screen change: \(m.changed ? "CHANGED \(Int(m.changedAt - m.started)) ms after the action started" : "no change seen")"
            + " (most cells changed \(m.cells)), frames seen until \(Int(m.seenUntil - since)) ms after the action "
            + "\(m.ended > 0 ? "ended" : "started"), before-frame \(Int(m.started - m.beforeAt)) ms old"
            + (m.otherRegion ? ", the stream showed another region after it" : "")
    }
}
