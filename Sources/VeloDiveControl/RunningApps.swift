// Running-app helpers: who is in front, which app owns a window, and the
// Electron/Chromium accessibility switch.
//
// NSWorkspace.runningApplications / frontmostApplication and NSRunningApplication
// properties are documented thread safe, so these are called from our own queues.

import AppKit
import ApplicationServices
import VeloDiveShared

enum RunningApps {
    static let ownPID = getpid()

    /// The frontmost app, skipping VeloDive itself (our panels never take focus, but be safe):
    /// then the owner of the top-most normal window that is not ours.
    static func frontmostPID() -> pid_t? {
        if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != ownPID {
            return f.processIdentifier
        }
        return WindowList.read().first { $0.layer == 0 && $0.pid != ownPID }?.pid
    }

    static func app(_ pid: pid_t) -> NSRunningApplication? {
        return NSRunningApplication(processIdentifier: pid)
    }

    static func name(of pid: pid_t) -> String {
        return app(pid)?.localizedName ?? "pid \(pid)"
    }

    static func isActive(_ pid: pid_t) -> Bool {
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    /// Names of the other running regular apps (Dock apps), without VeloDive and `except`.
    static func otherAppNames(except pid: pid_t?) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular {
            guard a.processIdentifier != ownPID, a.processIdentifier != pid, let n = a.localizedName,
                  !n.isEmpty, seen.insert(n.lowercased()).inserted else { continue }
            out.append(n)
            if out.count >= 40 { break }
        }
        return out
    }

    // MARK: Activation

    private static var activationEpoch = 0     // bumped by every intentional activation

    /// Brings an app to the front. Returns true once it is frontmost, within about `wait`
    /// seconds. `launchServices`: as a last try, ask LaunchServices (like `open -a`); that
    /// also sends the "reopen" event (a window appears if it had none), so only for an
    /// explicit "switch to".
    @discardableResult
    static func activate(_ pid: pid_t, wait: TimeInterval = 0.6, launchServices: Bool = false,
                         cancelled: () -> Bool = { false }) -> Bool {
        lock.lock(); activationEpoch += 1; lock.unlock()
        guard let a = app(pid) else { return false }
        if a.isHidden { a.unhide() }
        if isActive(pid) { return true }
        // macOS 14+ refuses activation requests from a process that is not active (VeloDive
        // never is: its panels don't take focus). Accessibility's AXFrontmost is allowed
        // for a trusted process and works on 10.15-27 (measured: 32-38 ms on macOS 27).
        if AX.set(AX.app(pid), kAXFrontmostAttribute, kCFBooleanTrue) == .success,
           waitFrontmost(pid, wait * 0.6, cancelled) { return true }
        if #available(macOS 14.0, *) {
            a.activate(options: [])       // cooperative activation on 14+
        } else {
            a.activate(options: [.activateIgnoringOtherApps])
        }
        if waitFrontmost(pid, wait * 0.4, cancelled) { return true }
        guard launchServices, let url = a.bundleURL else { return false }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
        return waitFrontmost(pid, wait, cancelled)
    }

    /// For real (HID) keys, text and clicks, which go to whichever app is frontmost: true
    /// only once NSWorkspace reports `pid` as the frontmost app. Activates it when it is not,
    /// then gives an activation that lands late (another Space, a busy app) up to `confirm`
    /// seconds more. False means nothing may be sent.
    static func bringToFront(_ pid: pid_t, confirm: TimeInterval = 0.4, cancelled: () -> Bool = { false }) -> Bool {
        if isActive(pid) { return true }
        if activate(pid, cancelled: cancelled) { return true }
        // Gone (quit or crashed): nothing will come forward.
        guard let a = app(pid), !a.isTerminated, !cancelled() else { return false }
        return waitFrontmost(pid, confirm, cancelled)
    }

    /// An activation we gave up on can still land a moment later and take the user's
    /// focus. Watch for that for a few seconds and hand the front back to `user`, unless
    /// something activated an app on purpose in the meantime.
    static func undoLateActivation(of target: pid_t, backTo user: pid_t) {
        lock.lock(); let epoch = activationEpoch; lock.unlock()
        for delay in [0.3, 0.8, 1.5, 2.5] {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) {
                lock.lock(); let same = activationEpoch == epoch; lock.unlock()
                guard same, frontmostPID() == target, app(user)?.isTerminated == false else { return }
                Log.info("\(name(of: target)) came to the front late; giving it back to \(name(of: user))", "control")
                activate(user, wait: 0.3)
            }
        }
    }

    static func waitFrontmost(_ pid: pid_t, _ seconds: TimeInterval, _ cancelled: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while true {
            if isActive(pid) { return true }
            if Date() >= end || cancelled() { return false }
            usleep(15_000)
        }
    }

    // MARK: Electron / Chromium accessibility

    private static let chromiumBundles: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary",
        "com.brave.Browser", "company.thebrowser.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
        "org.chromium.Chromium", "ai.perplexity.comet", "com.openai.atlas",
    ]
    /// Other web browsers (page loads: the visual settle waits for a page, not a blank).
    private static let otherBrowserBundles: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly", "com.kagi.kagimacOS", "app.zen-browser.zen", "com.duckduckgo.macos.browser", "org.torproject.torbrowser",
    ]
    private static let lock = NSLock()
    private static var webKind: [pid_t: Bool] = [:]      // pid -> is Electron/Chromium
    private static var manualAXDone: Set<pid_t> = []
    private static var manualAXTries: [pid_t: (count: Int, at: Double)] = [:]
    private static let manualAXMaxTries = 10
    private static let manualAXRetryMillis: Double = 1000
    /// Browsers where VeloDive turned AXEnhancedUserInterface on this run: the value before, the
    /// window frames then (to notice a window that jumped), and when.
    private static var enhanced: [pid_t: (previous: Bool, frames: [CGRect], at: Double)] = [:]
    /// Browsers where neither switch worked this run: not tried again until the next run.
    private static var webAXFailed: Set<pid_t> = []
    /// Switches to put back (value before), done off the main thread on restoreQueue. A run
    /// that starts before that happens takes the switch over instead (it is still on).
    private static var pendingRestore: [pid_t: Bool] = [:]
    private static let restoreQueue = DispatchQueue(label: "velodive.ax-restore", qos: .utility)
    /// A window that moved within this long after the switch counts as the switch's doing.
    private static let enhancedWatchMillis: Double = 4000

    /// True for Electron apps and Chromium browsers (cached per pid).
    static func isChromiumFamily(_ pid: pid_t) -> Bool {
        lock.lock()
        if let k = webKind[pid] { lock.unlock(); return k }
        lock.unlock()
        var result = false
        if let a = app(pid) {
            if let b = a.bundleIdentifier, chromiumBundles.contains(b) {
                result = true
            } else if let url = a.bundleURL {
                let fw = url.appendingPathComponent("Contents/Frameworks")
                let names = (try? FileManager.default.contentsOfDirectory(atPath: fw.path)) ?? []
                result = names.contains { $0 == "Electron Framework.framework" || $0.hasSuffix("Chromium Framework.framework")
                    || $0 == "Google Chrome Framework.framework" || $0.hasSuffix("Browser Framework.framework") }
            }
        }
        lock.lock(); webKind[pid] = result; lock.unlock()
        return result
    }

    /// A Chromium web browser (Chrome, Edge, Brave, Arc, …), not an Electron app.
    static func isChromiumBrowser(_ pid: pid_t) -> Bool {
        guard let b = app(pid)?.bundleIdentifier else { return false }
        return chromiumBundles.contains(b)
    }

    /// Any web browser (Chromium, Safari, Firefox, …).
    static func isBrowser(_ pid: pid_t) -> Bool {
        guard let b = app(pid)?.bundleIdentifier else { return false }
        return chromiumBundles.contains(b) || otherBrowserBundles.contains(b)
    }

    /// Turns on the accessibility tree of Electron/Chromium apps (they build it lazily).
    /// Electron: AXManualAccessibility. A pid counts as done only once the switch took (or
    /// reads true); a try that fails, e.g. while the app is still starting, is repeated on
    /// later snapshots, at most once a second and 10 times.
    /// Chromium browsers don't take AXManualAccessibility (Edge refused it on every try): their
    /// page has no accessibility tree until AXEnhancedUserInterface, VoiceOver's switch, is on.
    /// VeloDive sets that ONLY on a Chromium browser's app element, remembers the value before and
    /// puts it back when the run ends (endRunAccessibility). If it errors, or a window of the
    /// browser moves right after it, it is put back and not tried again this run.
    /// Returns true when a switch was turned on just now (the tree fills in over the next moments).
    // Adapted from Freefall (MIT): app/Sources/FreefallClient/SecureFieldMask.swift:850-906
    @discardableResult
    static func enableWebAccessibility(_ pid: pid_t) -> Bool {
        guard isChromiumFamily(pid) else { return false }
        let now = nowMillis()
        lock.lock()
        if let e = enhanced[pid] {
            lock.unlock()
            if now - e.at < enhancedWatchMillis { watchEnhancedWindows(pid, e.frames) }
            return false
        }
        if manualAXDone.contains(pid) || webAXFailed.contains(pid) { lock.unlock(); return false }
        if let t = manualAXTries[pid], t.count >= manualAXMaxTries || now - t.at < manualAXRetryMillis {
            lock.unlock()
            return false
        }
        let attempt = (manualAXTries[pid]?.count ?? 0) + 1
        manualAXTries[pid] = (attempt, now)
        if manualAXTries.count > 64 {      // forget apps that have quit
            manualAXTries = manualAXTries.filter { app($0.key)?.isTerminated == false }
            manualAXDone = manualAXDone.filter { app($0)?.isTerminated == false }
        }
        lock.unlock()
        let el = AX.app(pid)
        let key = "AXManualAccessibility"
        var err = AXError.success
        var already = false
        if (AX.attr(el, key) as? Bool) == true {
            already = true
        } else {
            err = AX.set(el, key, kCFBooleanTrue)
        }
        let ok = err == .success
        if ok || already {
            lock.lock(); manualAXDone.insert(pid); manualAXTries[pid] = nil; lock.unlock()
            Log.debug("AXManualAccessibility for \(name(of: pid)) (try \(attempt)): \(already ? "already on" : "on")", "control")
            return ok
        }
        if isChromiumBrowser(pid) { return enableEnhancedUI(pid, el, manualError: err) }
        Log.debug("AXManualAccessibility for \(name(of: pid)) (try \(attempt)): failed (\(err.rawValue)), will retry", "control")
        return false
    }

    /// VoiceOver's switch on a Chromium browser. See enableWebAccessibility.
    private static func enableEnhancedUI(_ pid: pid_t, _ el: AXUIElement, manualError: AXError) -> Bool {
        let key = "AXEnhancedUserInterface"
        let t = nowMillis()
        let frames = WindowList.read().filter { $0.pid == pid && $0.layer == 0 }.map { $0.bounds }
        lock.lock()
        let pending = pendingRestore.removeValue(forKey: pid)
        if let before = pending {
            // Still on from the last run (its restore hasn't run yet): keep it for this run.
            enhanced[pid] = (before, frames, nowMillis())
            manualAXTries[pid] = nil
            lock.unlock()
            Log.debug("\(name(of: pid)): AXEnhancedUserInterface kept on for this run", "control")
            return false
        }
        lock.unlock()
        let previous = AX.attr(el, key) as? Bool
        if previous == true {
            // VoiceOver (or another tool) has it on: the page tree is there already; leave it alone.
            lock.lock(); manualAXDone.insert(pid); manualAXTries[pid] = nil; lock.unlock()
            Log.debug("\(name(of: pid)): AXManualAccessibility refused (\(manualError.rawValue)); AXEnhancedUserInterface already on", "control")
            return false
        }
        let err = AX.set(el, key, kCFBooleanTrue)
        lock.lock()
        manualAXTries[pid] = nil
        if err == .success {
            enhanced[pid] = (previous ?? false, frames, nowMillis())
        } else {
            webAXFailed.insert(pid)
        }
        lock.unlock()
        Log.info("\(name(of: pid)): AXManualAccessibility refused (\(manualError.rawValue)); AXEnhancedUserInterface "
                 + (err == .success ? "on for this run in \(Int(nowMillis() - t)) ms (was \(previous.map { "\($0)" } ?? "unset"))"
                                    : "failed too (\(err.rawValue)); not tried again this run"), "control")
        return err == .success
    }

    /// Right after the switch: a browser window that moved or resized means the switch upset
    /// the window (or a window manager): put it back and don't try again this run.
    private static func watchEnhancedWindows(_ pid: pid_t, _ before: [CGRect]) {
        guard !before.isEmpty else { return }
        let now = WindowList.read().filter { $0.pid == pid && $0.layer == 0 }.map { $0.bounds }
        let moved = before.contains { b in !now.contains { ScreenCapture.sameBounds($0, b) } }
            && now.contains { n in !before.contains { ScreenCapture.sameBounds($0, n) } }
        guard moved else { return }
        lock.lock()
        let e = enhanced.removeValue(forKey: pid)
        webAXFailed.insert(pid)
        lock.unlock()
        if let e = e { restoreEnhanced(pid, e.previous, why: "a window moved after the switch; not tried again this run") }
    }

    private static func restoreEnhanced(_ pid: pid_t, _ previous: Bool, why: String) {
        guard let a = app(pid), !a.isTerminated else { return }
        let err = AX.set(AX.app(pid), "AXEnhancedUserInterface", previous ? kCFBooleanTrue : kCFBooleanFalse)
        Log.info("AXEnhancedUserInterface for \(name(of: pid)) back to \(previous) (\(why))\(err == .success ? "" : ", failed: \(err.rawValue)")", "control")
    }

    /// VeloDive turned AXEnhancedUserInterface on somewhere and hasn't put it back yet.
    static var enhancedUIActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return !enhanced.isEmpty || !pendingRestore.isEmpty
    }

    /// The run is over: put AXEnhancedUserInterface back where VeloDive turned it on (an IPC per
    /// browser: off the caller's thread unless `sync`, e.g. when VeloDive quits), and let the next
    /// run try the browsers again.
    static func endRunAccessibility(reason: String, sync: Bool = false) {
        lock.lock()
        let set = enhanced
        enhanced = [:]
        webAXFailed = []
        for (pid, e) in set {
            manualAXDone.remove(pid)
            pendingRestore[pid] = e.previous
        }
        let any = !pendingRestore.isEmpty
        lock.unlock()
        guard any else { return }
        let flush = {
            lock.lock(); let todo = pendingRestore; pendingRestore = [:]; lock.unlock()
            for (pid, previous) in todo { restoreEnhanced(pid, previous, why: reason) }
        }
        if sync { restoreQueue.sync(execute: flush) } else { restoreQueue.async(execute: flush) }
    }

    /// A new run: browsers that refused both switches may be tried again (nothing is restored).
    static func clearAccessibilityFailures() {
        lock.lock(); webAXFailed = []; lock.unlock()
    }
}
