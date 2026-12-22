// VeloDiveControl: VeloDive's eyes and hands.
//   makeScreenReader()  accessibility snapshot (AXReader) + screenshots (ScreenCapture);
//                       also ScreenSettling (visual settle, run hooks): settler(for:)
//   startLiveStream()   macOS 12.3+: a continuous ScreenCaptureKit stream of the target app (whole
//                       screen: its whole display), so pictures and the settle use its newest frames
//   Settings.screenScope .wholeScreen (default): pictures are the whole display, clicks go anywhere
//                       on it (the Dock through its own icons, DockHit.swift), plain keys go to an
//                       open menu or system panel (OpenPanel.swift), opened apps come to the front
//                       (WholeScreen.swift); .appWindow: the app
//   screenChangedSinceLastAction()  did the screen change anywhere after the last action (ScreenChange.swift)
//   makeExecutor()      runs Actions, background (no pointer, no focus change) or foreground
//   makeInputGuard()    Esc-twice kill switch and real-input detection
//   makePermissions()   microphone, accessibility, screen recording, speech recognition

import AppKit
import VeloDiveShared

public enum ControlModule {
    public static func makeScreenReader() -> ScreenReading {
        let reader = ScreenReader()
        // The 5-second watch keeps its pictures through this reader.
        FrameRecorder.shared.reader = reader
        ScreenWatch.shared = FrameRecorder.shared
        return reader
    }

    /// Call it on the main thread if you can: it builds the keyboard-layout table there.
    public static func makeExecutor() -> ActionExecuting {
        return Executor()
    }

    public static func makeInputGuard() -> InputGuarding {
        return InputGuard()
    }

    public static func makePermissions() -> PermissionChecking {
        return Permissions()
    }

    // MARK: Visual settle and run hooks

    /// The visual settle of a screen reader made by makeScreenReader() (nil for any other
    /// ScreenReading). VeloDiveBrain can't import this module, so main.swift bridges it, e.g.
    /// `final class ControlSettler: VisualSettling { let s: ScreenSettling; func settledScreenshot(...)
    /// { s.settledScreenshot(...) } }` passed to BrainModule.makeAgent(…, settler:).
    public static func settler(for screen: ScreenReading) -> ScreenSettling? {
        return screen as? ScreenSettling
    }

    /// The points a drag or draw would move the mouse through (global points, ≤3 pt apart), with
    /// grid points mapped onto `frame`; nil when the action is not a stroke or is out of range.
    /// For previews and tests: nothing is posted.
    public static func strokePath(_ action: Action, frame: CGRect) -> [CGPoint]? {
        if case .success(let p) = Executor.strokePath(action, frame: frame) { return p }
        return nil
    }

    /// A request starts: the window picture may pick the app's main window afresh.
    public static func runBegan() { ControlRun.begin() }

    /// A request ended: restores AXEnhancedUserInterface on the browsers where VeloDive turned it
    /// on and forgets the remembered main windows. Without this call it happens after 20 s
    /// without any screen read, and when VeloDive quits.
    public static func runEnded() { ControlRun.end() }

    // MARK: Live screen stream (macOS 12.3+)

    /// Starts VeloDive's live view of the screen: ONE ScreenCaptureKit stream of the app VeloDive works
    /// in (between requests: the frontmost app), 15 frames a second during a request and 5 between.
    /// With Settings.screenScope == .wholeScreen (the default) it shows the WHOLE display that app is
    /// on (menu bar, Dock, every app; never VeloDive's own windows) instead of the app's window.
    /// The newest frame stays in memory only (never written to disk), so a picture for the AI is
    /// the newest frame instead of a new screenshot and the visual settle reads frames instead of
    /// capturing. Runs only while Settings.screenSharing == .always and Screen Recording is granted;
    /// it follows both by itself (Settings.changed), pauses while the Mac or its screens sleep,
    /// restarts after errors, and stays off after the user stops it from the menu bar until the
    /// setting changes. The screen-recording indicator is on while it runs. Does nothing before
    /// macOS 12.3 (pictures are one-shot captures there, as without the stream).
    /// Call once at launch, e.g. at the end of applicationDidFinishLaunching in main.swift.
    public static func startLiveStream() { LiveStream.start() }

    /// Stops the live stream; pictures and the settle go back to one-shot captures.
    public static func stopLiveStream() { LiveStream.stop() }

    /// True while the live stream is delivering frames.
    public static var liveStreamRunning: Bool { return LiveStream.isRunning }

    /// One line about the stream (what it shows, frames, drops), for logs and diagnostics.
    public static var liveStreamStatus: String { return LiveStream.stats() }

    // MARK: Whole screen (Settings.screenScope)

    /// What is at a point on the screen system-wide (global points), in one line: the top-most
    /// window there (owner, level), the accessibility element there and which way a background
    /// click would go (AXPress, posted to the app's window, or a real click). For logs, the CLI
    /// and diagnostics; reads only, never clicks. Call it off the main thread (AX calls).
    public static func describePoint(x: Double, y: Double) -> String {
        return ScreenHit.at(CGPoint(x: x, y: y)).summary
    }

    /// Did anything on the screen change visibly since the start of the executor's last action that
    /// could change it (click, press, key, type, scroll, open, ...)? Whole screen (the default):
    /// ANYWHERE on the display (menu bar, Dock, other apps' windows, not only the app worked in);
    /// .appWindow: inside the app's picture. Cheap, no capture: the live stream's luma grids before
    /// and after the action, compared with the visual settle's tolerance (a ticking clock or a caret
    /// does not count). Ask it after the settle, e.g. before writing "No visible change after X".
    /// true = a frame after the action differed from the frame before it (seen at least once, even
    /// if it changed back); false = frames covered at least 150 ms after the action ended and none
    /// differed; nil = unknown (live stream off or not running yet, it showed another region, or too early).
    /// Any thread. VeloDiveBrain can't import this module: main.swift passes it in as a closure.
    public static func screenChangedSinceLastAction() -> Bool? {
        return ScreenChange.changedSinceLastAction()
    }

    /// Nothing at all moved on the screen for `millis` after the last action (ScreenChange.nothingMoved).
    public static func nothingMovedSinceLastAction(for millis: Double) -> Bool { return ScreenChange.nothingMoved(for: millis) }

    /// One line about that check (changed or not, when, how many grid cells), for logs and diagnostics.
    public static var screenChangeStatus: String { return ScreenChange.status() }

    /// The open menu or system panel that gets plain keys in whole-screen mode right now (a menu
    /// bar menu, a context menu, a menu extra's panel such as Control Center or Wi-Fi), in one
    /// line; nil when none is open. For logs, the CLI and diagnostics; reads only.
    public static func describeOpenMenu() -> String? {
        return OpenPanel.find().map { $0.summary }
    }

    // MARK: Extras for the app's permission screen

    /// Input Monitoring lets the stop switch see Esc presses through an event tap
    /// (without it the input guard falls back to NSEvent monitors). Not part of the
    /// shared Permission enum.
    public static var inputMonitoringGranted: Bool {
        return Permissions.inputMonitoringGranted
    }

    /// Opens System Settings › Privacy & Security › Input Monitoring.
    public static func openInputMonitoringSettings() {
        guard let url = Permissions.inputMonitoringSettingsURL else { return }
        DispatchQueue.main.async { _ = NSWorkspace.shared.open(url) }
    }
}
