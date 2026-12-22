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
// Strokes (drag, draw, mouse phases) are judged by what they leave, not by what shows while they
// run (a select tool's rectangle comes and goes): only frames after the stroke ended count. The
// strokes of one reply run back to back and share the "before" frame of the first one, so a small
// last stroke (a leaf after an apple) is judged with the whole picture. A thin line changes few of
// the ~10,000 cells, under the caret allowance: along the stroke's own path a few changed cells
// are enough (live: an apple drawn in a whiteboard was reported as "nothing changed").

import Foundation
import CoreGraphics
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
        var stroke = false           // a drag, draw or mouse phase: judged by frames after it ended
        var path: [CGPoint] = []     // the strokes' points (global), for the cells along them
        var focus: Set<Int>?         // those cells in the grid (worked out from the first frame after)
    }

    /// A stroke that starts this soon after the last one ended belongs to the same reply.
    private static let sameReplyMillis: Double = 1500

    private static let lock = NSLock()
    private static var mark: Mark?
    private static var subscription: Int?

    /// The executor starts an action that may change the screen. `stroke`: a drag, draw or mouse
    /// phase; right after another stroke it keeps that one's "before" frame (one reply's strokes).
    static func markAction(stroke: Bool = false) {
        let now = nowMillis()
        let f = LiveStream.newestFrame()
        lock.lock()
        if stroke, var m = mark, m.stroke, m.ended > 0, now - m.ended < sameReplyMillis {
            m.ended = 0
            mark = m
            lock.unlock()
            return
        }
        var m = Mark(started: now)
        m.stroke = stroke
        if let f = f, f.time <= now, let g = f.grid { m.key = f.key; m.before = g; m.beforeAt = f.time }
        mark = m
        let subscribe = subscription == nil
        lock.unlock()
        // Listen to the stream from the first action on (markAction runs on the executor's serial queue only).
        if subscribe, let id = LiveStream.subscribe({ f, t in ScreenChange.sample(f, at: t) }) {
            lock.lock(); subscription = id; lock.unlock()
        }
    }

    /// The points a stroke goes through (global), right before it is posted.
    static func notePath(_ points: [CGPoint]) {
        lock.lock(); defer { lock.unlock() }
        guard mark?.stroke == true else { return }
        mark!.path.append(contentsOf: points)
        mark!.focus = nil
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
            if !m.stroke {
                if !g.matches(before) { m.changed = true; m.changedAt = f.time }
            } else if m.ended > 0, f.time >= m.ended, !g.matches(before) || leftMark(g, before, key.rect, &m) {
                m.changed = true; m.changedAt = f.time
            }
        }
        mark = m
    }

    /// Enough cells along the strokes' path changed: a line was drawn there.
    private static func leftMark(_ g: LumaGrid, _ before: LumaGrid, _ rect: CGRect, _ m: inout Mark) -> Bool {
        guard !m.path.isEmpty, rect.width > 0, rect.height > 0, g.cols == before.cols, g.rows == before.rows else { return false }
        if m.focus == nil {
            var cells = Set<Int>()
            for p in m.path {
                let c = Int((p.x - rect.minX) / rect.width * Double(g.cols))
                let r = Int((p.y - rect.minY) / rect.height * Double(g.rows))
                if c >= 0, c < g.cols, r >= 0, r < g.rows { cells.insert(r * g.cols + c) }
            }
            m.focus = cells
        }
        guard let cells = m.focus, !cells.isEmpty else { return false }
        // A quarter of the path's cells, at least 2 and at most 8 (an in-page brush mark is 1 or 2).
        let need = max(2, min(8, cells.count / 4))
        var n = 0
        for i in cells where abs(Int(g.px[i]) - Int(before.px[i])) > 10 {
            n += 1
            if n >= need { return true }
        }
        return false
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

    /// Not one cell of the picture moved for `millis` after the action: a button that took a press
    /// flashes at least. Stricter than "no change" (which lets a clock or a caret pass); false when
    /// anything moved or it can't be told.
    static func nothingMoved(for millis: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let m = mark, m.before != nil, m.ended > 0, !m.otherRegion, !m.changed else { return false }
        return m.cells == 0 && m.seenUntil >= m.ended + millis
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
            + (m.stroke ? ", stroke judged after it ended (\(m.focus?.count ?? 0) cells along its path)" : "")
    }
}
