// open / switch / quit: direct NSWorkspace calls, no input events.

import AppKit
import VeloDiveShared

extension Executor {
    func open(_ name: String, _ s: Step) -> ActionResult {
        guard let target = AppLauncher.resolve(name) else {
            return ActionResult(ok: false, message: "I couldn't find an app, website or file called \(Executor.quoted(name)).")
        }
        // Whole screen: what it opens comes to the front, so it is in the picture (any ActMode).
        let activate = !s.background || WholeScreen.on
        // A web address goes to the browser being worked in ("open Safari and search …"),
        // not to the default browser.
        var browser: NSRunningApplication?
        if case .url(let u) = target, ["http", "https"].contains(u.scheme?.lowercased() ?? "") {
            browser = Browsers.app(s.context.targetPID)
        }
        if s.dryRun {
            let how = activate ? "" : " without bringing it to the front"
            switch target {
            case .app(let u): return ActionResult(ok: true, message: "Would open \(target.summary) (\(u.path))\(how).")
            case .url(let u):
                let inApp = browser.map { "in \($0.localizedName ?? "the browser")" } ?? "in the default browser"
                return ActionResult(ok: true, message: "Would open \(u.absoluteString) \(inApp)\(how).")
            case .file(let u): return ActionResult(ok: true, message: "Would open \(u.path)\(how).")
            }
        }
        let out = AppLauncher.open(target, activate: activate, wait: 2.0, browser: browser?.bundleURL, cancelled: { s.cancelled })
        var result = ActionResult(ok: out.ok, message: out.message, verified: out.ok ? (out.pid != nil) : nil,
                                  newTargetPID: out.pid)
        // Apps only: a web address or a file returns at once, as before (no wait added).
        if out.ok, case .app = target, let pid = out.pid { awaitApp(pid, &result, s, activated: activate) }
        // A folder or file: bring the app that shows it (Finder for folders) to the front. Live,
        // "open my trash" opened the Trash window but Edge stayed in front, so the next ⌘2 and
        // menu clicks went to Edge. NSWorkspace's own activation is often ignored for a
        // background app on macOS 14+, so activate explicitly and wait for it.
        if out.ok, activate, case .file(let u) = target {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
            var handler: NSRunningApplication?
            if isDir.boolValue && !u.path.hasSuffix(".app") {
                handler = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
            } else if let appURL = NSWorkspace.shared.urlForApplication(toOpen: u) {
                handler = NSWorkspace.shared.runningApplications.first { $0.bundleURL == appURL }
            }
            if let h = handler {
                usleep(150_000)   // let the window appear first
                _ = RunningApps.activate(h.processIdentifier, wait: 1.0, launchServices: true, cancelled: { s.cancelled })
                result.newTargetPID = h.processIdentifier
                result.message += RunningApps.isActive(h.processIdentifier) ? " \(h.localizedName ?? "It") is in front." : ""
            }
        }
        return result
    }

    /// After open/switch brought an app up: looks every 25 ms (at most 1.5 s) until it is
    /// ready for the next step (AppReadiness), and says so: "Opened TextEdit in the
    /// background; window ready." (verified) means the planner can read the screen at once.
    /// A document app that came up with only its Open panel gets a new document first, as
    /// before (TextEdit, Pages, …), so the next "type" lands in a page: "Opened TextEdit with
    /// a new document (“Untitled”) in the background; window ready." Pages, Numbers and
    /// Keynote may then wait in their template chooser: "Opened Pages; choose a template."
    /// (not verified, no "window ready"). See DocumentApps.
    func awaitApp(_ pid: pid_t, _ result: inout ActionResult, _ s: Step, activated: Bool, reopen: URL? = nil) {
        let start = nowMillis()
        var reopened = false
        let cap = AppReadiness.capMillis
        var r = AppReadiness.wait(pid: pid, capMillis: reopen == nil ? cap : 100, activated: activated, cancelled: { s.cancelled })
        if reopen != nil, !AppReadiness.isFinal(r.state) {
            // switch to an app with no window at all: like a click on its Dock icon, ask it
            // to reopen one (TextEdit then shows its Open panel or a new document).
            if let url = reopen, r.state == .noWindow, !s.cancelled {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
                reopened = true
            }
            r = AppReadiness.wait(pid: pid, capMillis: max(0, cap - (nowMillis() - start)), activated: activated,
                                  cancelled: { s.cancelled })
        }
        if r.state == .panel {
            // Only an Open panel or a template chooser: New Document (DocumentApps).
            if let doc = DocumentApps.ensureDocument(pid: pid, background: s.background, cancelled: { s.cancelled }) {
                switch doc {
                case .made(let m):
                    result.message = m
                    result.verified = true
                    // The new document's window, normally there at once.
                    r = AppReadiness.wait(pid: pid, capMillis: 600, activated: activated, cancelled: { s.cancelled })
                case .choose(let m):
                    result.message = m
                    result.verified = false
                    Log.info("\(RunningApps.name(of: pid)): waits in its chooser, \(Int(nowMillis() - start)) ms after it opened", "control")
                    return
                case .note(let m):
                    result.message += " " + m
                    result.verified = false
                    Log.info("\(RunningApps.name(of: pid)): Open panel left up, \(Int(nowMillis() - start)) ms after it opened", "control")
                    return
                }
            } else {
                // Not a document app (or the panel just went): what is up now is the window.
                r = AppReadiness.wait(pid: pid, capMillis: 200, activated: activated, cancelled: { s.cancelled })
            }
        }
        AppReadiness.apply(r, to: &result, pid: pid)
        if r.state != .cancelled {
            Log.info("\(RunningApps.name(of: pid)): \(AppReadiness.describe(r))\(reopened ? " (asked it to reopen a window)" : ""), "
                     + "\(Int(nowMillis() - start)) ms after it opened", "control")
        }
    }

    /// Brings an app to the front (the user asked for exactly that), opening it if needed.
    func switchTo(_ name: String, _ s: Step) -> ActionResult {
        guard let app = AppLauncher.runningApp(named: name) else {
            // Not running: open it in front.
            guard let target = AppLauncher.resolve(name), case .app = target else {
                return ActionResult(ok: false, message: "\(Executor.quoted(name)) isn't open, and I couldn't find an app by that name.")
            }
            if s.dryRun { return ActionResult(ok: true, message: "Would open \(target.summary) and bring it to the front.") }
            let out = AppLauncher.open(target, activate: true, wait: 2.0, cancelled: { s.cancelled })
            var result = ActionResult(ok: out.ok, message: out.message, verified: out.pid.map { RunningApps.isActive($0) },
                                      newTargetPID: out.pid)
            if out.ok, let pid = out.pid { awaitApp(pid, &result, s, activated: true) }
            return result
        }
        let appName = app.localizedName ?? name
        if s.dryRun { return ActionResult(ok: true, message: "Would bring \(appName) to the front.") }
        let ok = RunningApps.activate(app.processIdentifier, wait: 1.0, launchServices: true, cancelled: { s.cancelled })
        var result = ActionResult(ok: ok, message: ok ? "Switched to \(appName)." : "\(appName) did not come to the front.",
                                  verified: ok, newTargetPID: app.processIdentifier)
        // A regular app with no window gets the Dock-click reopen (menu bar apps don't).
        let reopen = app.activationPolicy == .regular ? app.bundleURL : nil
        if ok { awaitApp(app.processIdentifier, &result, s, activated: true, reopen: reopen) }
        return result
    }

    /// Asks an app to quit (never force-quits). Waits up to 2 s to see it go.
    func quit(_ name: String, _ s: Step) -> ActionResult {
        guard let app = AppLauncher.runningApp(named: name) else {
            return ActionResult(ok: false, message: "\(Executor.quoted(name)) isn't open.")
        }
        let appName = app.localizedName ?? name
        let protected: Set<String> = ["com.apple.finder", "com.apple.dock", "com.apple.loginwindow", "com.apple.systemuiserver",
                                      "com.apple.WindowManager", "com.apple.controlcenter"]
        if app.processIdentifier == RunningApps.ownPID {
            return ActionResult(ok: false, message: "To quit VeloDive, use Quit VeloDive in its menu.")
        }
        if let b = app.bundleIdentifier, protected.contains(b) {
            return ActionResult(ok: false, message: "\(appName) is part of macOS and can't be quit this way.")
        }
        if s.dryRun { return ActionResult(ok: true, message: "Would ask \(appName) to quit.") }
        guard app.terminate() else {
            return ActionResult(ok: false, message: "\(appName) refused to quit.")
        }
        let end = Date().addingTimeInterval(2)
        while !app.isTerminated, Date() < end, !s.cancelled { usleep(30_000) }
        if app.isTerminated { return ActionResult(ok: true, message: "Quit \(appName).", verified: true) }
        return ActionResult(ok: true, message: "Asked \(appName) to quit; it is still open (it may be asking to save changes).",
                            verified: false)
    }
}
