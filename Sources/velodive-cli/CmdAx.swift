// velodive-cli ax [--pid N | --app NAME] [--limit N] [--repeat N] [--screenshot out.jpg]
// Shows what VeloDive "sees" in an app: the accessibility element list the planner gets, in the
// exact `#N role "title" @x,y` lines, with the read time (budget: < 150 ms, 400 ms cap).
// Without --pid/--app it reads the frontmost app (from a terminal, that's the terminal).
// --repeat N reads N times to show warm timings. --screenshot saves the app's window as JPEG
// (needs Screen Recording for the terminal app).
// Accessibility permission belongs to the app that runs velodive-cli (Terminal, iTerm, ...).

import Foundation
import AppKit
import VeloDiveShared
import VeloDiveControl

enum AxCommand {
    static func run(_ raw: [String]) {
        let args = Args(raw, values: ["--pid", "--app", "--limit", "--repeat", "--screenshot"])
        if !args.positional.isEmpty { CLI.usageError("ax takes no words; use --app NAME or --pid N") }
        let limit = args.int("--limit", in: 1...10_000)
        let repeats = args.int("--repeat", in: 1...100) ?? 1
        let shotPath = args.value("--screenshot").map(TranscribeCommand.absolute)

        var pid: pid_t?
        if let p = args.int("--pid", in: 1...Int(Int32.max)) {
            guard NSRunningApplication(processIdentifier: pid_t(p)) != nil else {
                CLI.fail("No running app has pid \(p).", code: 2)
            }
            pid = pid_t(p)
        } else if let name = args.value("--app") {
            guard let app = Env.runningApp(named: name) else {
                CLI.fail("\(name) isn't running. Open it first, or pick another app with --app.", code: 2)
            }
            pid = app.processIdentifier
        }

        let reader = ControlModule.makeScreenReader()
        CLI.keep.append(reader)
        var times: [Double] = []
        func read() {
            let t0 = nowMillis()
            reader.snapshot(targetPID: pid) { snap in
                times.append(nowMillis() - t0)
                if times.count < repeats { read(); return }
                if let path = shotPath {
                    let region = snap.windowFrame
                    let s0 = nowMillis()
                    reader.screenshot(region: region, maxLongEdge: 1280) { shot in
                        report(snap, times: times, limit: limit, shot: shot, shotPath: path, shotMillis: nowMillis() - s0)
                    }
                } else {
                    report(snap, times: times, limit: limit, shot: nil, shotPath: nil, shotMillis: 0)
                }
            }
        }
        read()
        CLI.after(Double(repeats) * 2 + 10) { CLI.fail("The accessibility read didn't finish in time.") }
    }

    private static func report(_ s: ScreenSnapshot, times: [Double], limit: Int?, shot: Screenshot?,
                               shotPath: String?, shotMillis: Double) {
        var shotInfo: [String: Any]?
        var shotError: String?
        if let path = shotPath {
            if let shot = shot {
                do {
                    try shot.jpeg.write(to: URL(fileURLWithPath: path), options: .atomic)
                    shotInfo = ["path": path, "pixelWidth": shot.pixelWidth, "pixelHeight": shot.pixelHeight,
                                "bytes": shot.jpeg.count, "globalFrame": Fmt.rect(shot.globalFrame),
                                "millis": Fmt.ms(shotMillis)]
                } catch {
                    shotError = "Couldn't save the screenshot to \(path): \(error.localizedDescription)"
                }
            } else {
                shotError = "No screenshot: Screen Recording isn't allowed for the app running velodive-cli "
                    + "(System Settings › Privacy & Security › Screen Recording)."
            }
        }

        if CLI.json {
            var out = Fmt.snapshot(s, limit: limit)
            out["ok"] = s.axAvailable
            out["readMillisAll"] = times.map(Fmt.ms)
            if let i = shotInfo { out["screenshot"] = i }
            if let e = shotError { out["screenshotError"] = e }
            CLI.emit(out)
            CLI.finish(s.axAvailable ? 0 : 1)
        }

        CLI.out("App:      \(s.appName)" + (s.bundleID.map { " (\($0))" } ?? "") + "  pid \(s.pid)")
        CLI.out("Window:   " + (s.windowTitle.map { Fmt.quote($0) } ?? "(no title)")
                + (s.windowFrame.map { "  @ " + Fmt.rectText($0) } ?? ""))
        var timing = "Read:     \(Fmt.msText(s.readMillis)) inside the reader"
        if times.count > 1 {
            timing += "; round trips " + times.map { Fmt.msText($0) }.joined(separator: ", ")
        } else if let t = times.first {
            timing += ", \(Fmt.msText(t)) round trip"
        }
        CLI.out(timing)
        guard s.axAvailable else {
            CLI.out("Accessibility is off for the app running velodive-cli. Turn it on in System Settings ›")
            CLI.out("Privacy & Security › Accessibility (for Terminal, iTerm, or whichever app you use).")
            CLI.finish(1)
        }
        CLI.out("Elements: \(s.elements.count)" + (s.truncated ? " (more existed; the list is capped)" : ""))
        let shown = limit.map { Array(s.elements.prefix($0)) } ?? s.elements
        for e in shown { CLI.out("  " + e.promptLine) }
        if shown.count < s.elements.count { CLI.out("  … \(s.elements.count - shown.count) more (raise --limit)") }
        if !s.otherApps.isEmpty { CLI.out("Other apps: " + s.otherApps.joined(separator: ", ")) }
        if let i = shotInfo, let w = i["pixelWidth"], let h = i["pixelHeight"] {
            CLI.out("Screenshot: \(shotPath ?? "") (\(w)×\(h) px, \(Fmt.msText(shotMillis)))")
        }
        if let e = shotError { CLI.out(e) }
        CLI.finish(0)
    }
}
