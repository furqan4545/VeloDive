// Did a scroll really move the content? Small grayscale pictures of the app's window before and
// after: a scroll shifts the content up or down (found by sliding one picture over the other),
// and a big change counts too (a list that jumped, a page that redrew). The scroll ladder
// (Executor+Pointer.swift) uses it so a way that did nothing is never reported as done, and the
// next way is tried. Live (20 Dec): "Scrolled down in Microsoft Edge (not verified)" ten times
// while the YouTube results never moved, and the AI clicked a video instead.
// About 10-30 ms per picture (the window at 1x, 64 columns). Any thread.

import AppKit
import CoreGraphics
import Foundation
import VeloDiveShared

enum ScrollCheck {
    struct Snap {
        let grid: LumaGrid
        let rect: CGRect
    }

    enum Verdict {
        case moved(String)      // how: "the content moved up 6 rows"
        case unchanged
        case unknown            // no picture to compare (Screen Recording off, no window)
    }

    /// The app's main window now, as a small grid.
    static func snap(pid: pid_t) -> Snap? {
        guard ScreenCapture.screenRecordingAllowed(),
              let plan = ScreenCapture.windowPlan(pid: pid, maxLongEdge: 640),
              let image = ScreenCapture.captureWindowsLegacy(plan, nominal: true),
              let grid = LumaGrid(image, columns: 64) else { return nil }
        return Snap(grid: grid, rect: plan.rect)
    }

    /// Waits up to `within` seconds for the window to move away from `before`.
    static func moved(since before: Snap?, pid: pid_t, within: Double = 0.6) -> Verdict {
        guard let b = before else { return .unknown }
        let end = Date().addingTimeInterval(within)
        var compared = false
        repeat {
            usleep(70_000)
            guard let a = snap(pid: pid), a.grid.cols == b.grid.cols, a.grid.rows == b.grid.rows else { continue }
            compared = true
            if let how = compare(b.grid, a.grid) { return .moved(how) }
        } while Date() < end
        return compared ? .unchanged : .unknown
    }

    /// How the content moved, or nil when it looks the same.
    static func compare(_ b: LumaGrid, _ a: LumaGrid) -> String? {
        let rows = b.rows, cols = b.cols
        let top = Int(Double(rows) * 0.1)         // a toolbar or tab strip stays put
        // Mean difference when the new picture is the old one moved up by k rows (k > 0: the
        // content went up, so the view scrolled down).
        func err(_ k: Int) -> Double {
            var sum = 0, n = 0
            for y in top..<rows {
                let src = y + k
                guard src >= top, src < rows else { continue }
                for x in 0..<cols { sum += abs(Int(a.px[y * cols + x]) - Int(b.px[src * cols + x])) }
                n += cols
            }
            return n >= cols * 4 ? Double(sum) / Double(n) : .infinity
        }
        let e0 = err(0)
        guard e0 > 1.2 else { return nil }        // nothing changed
        var best = (k: 0, e: e0)
        for k in 1...max(1, (rows - top) / 2) {
            for kk in [k, -k] {
                let e = err(kk)
                if e < best.e { best = (kk, e) }
            }
        }
        if best.k != 0, best.e < e0 * 0.6 {
            return "the content moved \(best.k > 0 ? "up" : "down") \(abs(best.k)) of \(rows) rows"
        }
        // No clean shift, but most of the window changed (a list that jumped, a page redrawn).
        if let n = b.changedCells(a), Double(n) > Double(b.px.count) * 0.2 {
            return "\(n * 100 / max(1, b.px.count))% of the window changed"
        }
        return nil
    }
}

/// Per app, the ways of scrolling that did nothing there while a later way worked: skipped next
/// time, so a second scroll in Edge goes straight to the way that works.
enum ScrollMemory {
    enum Way: String { case scrollBar = "the scroll bar", wheel = "a background wheel", pageKey = "Page Down", realWheel = "a real wheel" }
    private static let lock = NSLock()
    private static var useless: [String: Set<Way>] = [:]

    static func key(_ pid: pid_t) -> String {
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid \(pid)"
    }

    static func skip(_ way: Way, _ app: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return useless[app]?.contains(way) == true
    }

    /// `worked` moved the content after `failed` didn't.
    static func learned(worked: Way, failed: [Way], _ app: String) {
        guard !failed.isEmpty else { return }
        lock.lock()
        useless[app, default: []].formUnion(failed)
        useless[app]?.remove(worked)
        lock.unlock()
        Log.info("scroll: in \(app), \(worked.rawValue) works; skipping \(failed.map { $0.rawValue }.joined(separator: ", ")) from now on", "control")
    }
}
