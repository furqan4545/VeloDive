// Whole-screen pictures (Settings.screenScope == .wholeScreen, the default): the AI's picture is
// the entire display the work is on (menu bar, Dock, desktop, every app; Control leaves VeloDive's own
// HUD and panels out), so it can click anything it sees (Control's Executor.wholeScreenClick sends
// the click to whatever is at the point), and apps it opens come to the front, where the picture
// shows them. The run follows the app in front (AgentRun.followsFront). .appWindow keeps the old
// picture: the target app's window (+ its pop-ups), taken even behind other windows.

import Foundation
import AppKit
import CoreGraphics
import VeloDiveShared

enum WholeScreen {
    /// Long edge in pixels of whole-screen pictures: Settings.visionImageSize, but never less
    /// than this. Measured with GUI-Owl-1.5-4B (Q4_K_M) on a real capture of this Mac's whole
    /// screen (see the Brain report): at 1024 px the menu bar's status icons and the clock are
    /// ~12 px tall and the small targets miss more often; 1280 px hits more of them for ~0.2 s
    /// more per turn.
    static let minLongEdge = 1280

    /// The picture size a run asks for under the given settings.
    static func imageSize(_ settings: Settings) -> Int {
        guard settings.screenScope == .wholeScreen else { return settings.visionImageSize }
        return max(settings.visionImageSize, minLongEdge)
    }

    /// Active displays, in global points (top-left origin).
    static func displays() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [CGDisplayBounds(CGMainDisplayID())] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success, count > 0 else { return [CGDisplayBounds(CGMainDisplayID())] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    /// The picture covers one whole display (not a window).
    static func isWholeDisplay(_ frame: CGRect) -> Bool {
        guard frame.width > 0, frame.height > 0 else { return false }
        return displays().contains { d in
            abs(d.minX - frame.minX) <= 2 && abs(d.minY - frame.minY) <= 2
                && abs(d.width - frame.width) <= 2 && abs(d.height - frame.height) <= 2
        }
    }

    /// The display the work is on: the one holding most of the app's biggest window on screen,
    /// else the one with the pointer, else the main display.
    static func display(for pid: pid_t?) -> CGRect {
        let all = displays()
        if let pid = pid, pid > 0, let w = biggestWindow(pid) {
            if let best = all.max(by: { area($0.intersection(w)) < area($1.intersection(w)) }), area(best.intersection(w)) > 0 {
                return best
            }
        }
        let p = CGEvent(source: nil)?.location ?? .zero
        return all.first { $0.contains(p) } ?? CGDisplayBounds(CGMainDisplayID())
    }

    /// The app's biggest normal window on screen (in front of or behind others).
    static func biggestWindow(_ pid: pid_t) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        var best: CGRect?
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b), r.width > 60, r.height > 60 else { continue }
            if best.map({ area(r) > area($0) }) ?? true { best = r }
        }
        return best
    }

    private static func area(_ r: CGRect) -> CGFloat {
        return r.isNull || r.isEmpty ? 0 : r.width * r.height
    }
}
