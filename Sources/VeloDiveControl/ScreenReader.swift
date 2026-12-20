// ScreenReading: accessibility snapshot (AXReader) + screenshots (ScreenCapture: a screen
// region, or one app's window even under other windows), plus ScreenSettling: the visual
// settle (wait until the window stops changing) and the run hooks.

import Foundation
import VeloDiveShared

final class ScreenReader: ScreenReading, ScreenSettling {
    let ax = AXReader()
    let capture = ScreenCapture()

    func snapshot(targetPID: pid_t?, completion: @escaping (ScreenSnapshot) -> Void) {
        ax.snapshot(targetPID: targetPID) { snap in
            // agent-desktop's numbered list (exact bounds, refs it can press without moving the
            // pointer) replaces VeloDive's own list when it answers; otherwise VeloDive's list as before.
            guard AgentDesktopBridge.enabled, snap.axAvailable, snap.pid > 0, snap.pid != getpid() else {
                completion(snap); return
            }
            AgentDesktopBridge.shared.queue.async {
                let els = AgentDesktopBridge.shared.elements(pid: snap.pid)
                DispatchQueue.main.async {
                    guard let e = els, !e.isEmpty else { completion(snap); return }
                    var s = snap
                    s.elements = e
                    s.truncated = false
                    completion(s)
                }
            }
        }
    }

    func screenshot(region: CGRect?, maxLongEdge: Int, completion: @escaping (Screenshot?) -> Void) {
        capture.screenshot(region: region, maxLongEdge: maxLongEdge, completion: completion)
    }

    func windowScreenshot(pid: pid_t, maxLongEdge: Int, completion: @escaping (Screenshot?) -> Void) {
        capture.windowScreenshot(pid: pid, maxLongEdge: maxLongEdge, completion: completion)
    }

    // MARK: ScreenSettling

    func waitForStableWindow(pid: pid_t, maxWait: Double, completion: @escaping (Screenshot?, Double) -> Void) {
        capture.settle(pid: pid, maxWait: maxWait, maxLongEdge: WholeScreen.pictureEdge,
                       pageRules: RunningApps.isBrowser(pid), navigation: false, completion: completion)
    }

    func settledScreenshot(pid: pid_t, maxWait: Double, maxLongEdge: Int, expectContent: Bool,
                           completion: @escaping (Screenshot?) -> Void) {
        capture.settle(pid: pid, maxWait: maxWait, maxLongEdge: maxLongEdge, pageRules: expectContent,
                       navigation: expectContent) { shot, _ in
            completion(shot)
        }
    }

    func runBegan() { ControlRun.begin() }

    func runEnded() { ControlRun.end() }
}
