// Live screen stream (macOS 12.3+): ONE ScreenCaptureKit stream keeps a continuous video of the
// app VeloDive works in, the way ChatGPT shares a screen with its model. The screen-recording
// indicator stays on while it runs, the newest frame is always in memory (never written to
// disk) with the time it was on screen, and every frame gets the 128-column luma grid the
// visual settle compares (LumaGrid). Pictures (windowScreenshot) and the settle read frames
// from it instead of taking screenshots.
//
// What it shows: the target app = the app of the request in progress (ControlRun.streamTarget:
// the latest picture, settle, snapshot or action of the run), else the frontmost app.
// SCContentFilter(display:including: [that app]) draws every window of the app in place, even
// under other apps' windows, popups and sheets included the moment they open. sourceRect = the
// whole-app picture region (WindowCapture's plan: main window + popups over it), output = the
// plan's size at Settings.visionImageSize (the GPU scales), BGRA, 15 fps during a request and
// 5 fps between requests, queue depth 4, no cursor, no shadows (14+).
// Following it: a new app or display = updateContentFilter; a moved/resized window or a popup
// past the edge = updateConfiguration. Checked every 0.5 s with the window list (accessibility
// only when that changed), when the frontmost app changes, and on every picture request.
// Frames count only once a change is in place and only when they show the region asked for
// (SCStreamFrameInfo.screenRect, 13.1+).
// Whole screen (Settings.screenScope == .wholeScreen, the default): the stream shows the WHOLE
// display that holds the target app's main window instead, with
// SCContentFilter(display:excludingApplications: [VeloDive]): every app, the menu bar and the Dock,
// never VeloDive's HUD, cursor or panels; its frames serve every app on that display.
// Off: macOS < 12.3, Settings.screenSharing != .always, Screen Recording not granted, Mac
// asleep, screens asleep, another user's session in front, displays rearranged (restarts a
// second later). A stream that stops on an error restarts with backoff (1 s ... 60 s); one the
// user stopped from the menu bar stays off until the setting changes or startLiveStream() runs
// again. Whenever there is no usable frame, pictures and the settle use the one-shot capture.

import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import VeloDiveShared

// MARK: - Facade (any macOS)

enum LiveStream {
    /// What the stream is set to show: one app's whole-app picture region on one display.
    struct Key: Equatable {
        let pid: pid_t          // the app shown; 0 for a whole display (its frames serve every app on it)
        let display: CGDirectDisplayID
        let rect: CGRect        // global points (integral), the plan's region
        let width: Int          // output pixels at the stream's long edge
        let height: Int
        let nominal: Bool       // output no bigger than the region in points
        let wholeDisplay: Bool  // the whole display minus VeloDive (Settings.screenScope == .wholeScreen)

        /// nil when the region is not on one display (a window across two screens).
        init?(_ plan: ScreenCapture.WindowPlan, edge: Int) {
            let bounds = CGDisplayBounds(plan.display)
            guard bounds.contains(plan.rect), plan.rect.width >= 1, plan.rect.height >= 1 else { return nil }
            let size = ScreenCapture.outputSize(plan.rect, scale: Displays.scale(of: plan.display), maxLongEdge: edge)
            pid = plan.wholeDisplay ? 0 : plan.target.pid
            wholeDisplay = plan.wholeDisplay
            display = plan.display
            rect = plan.rect
            width = size.width
            height = size.height
            nominal = CGFloat(size.width) <= plan.rect.width + 0.5
        }

        /// A frame for this key can be the picture of `plan` (same app, same region; scaled down if smaller).
        func serves(_ plan: ScreenCapture.WindowPlan) -> Bool {
            return wholeDisplay == plan.wholeDisplay && (wholeDisplay || pid == plan.target.pid)
                && display == plan.display && rect == plan.rect && width >= plan.width && height >= plan.height
        }

        /// A frame for this key shows `pid` (a whole display shows every app on it).
        func shows(_ pid: pid_t) -> Bool { return wholeDisplay || self.pid == pid }

        /// For logs: "Safari 1200x800 pt" or "whole display 1 1512x982 pt".
        var what: String {
            return (wholeDisplay ? "whole display \(display)" : RunningApps.name(of: pid)) + " \(Int(rect.width))x\(Int(rect.height)) pt"
        }

        /// SCStreamFrameInfo.screenRect says the frame shows this region (global or display-local points).
        func showsRegion(_ r: CGRect) -> Bool {
            func near(_ a: CGRect, _ b: CGRect) -> Bool {
                return abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 && abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
            }
            let b = CGDisplayBounds(display)
            return near(r, rect) || near(r, rect.offsetBy(dx: -b.minX, dy: -b.minY))
        }
    }

    static let fpsDuringRun = 15
    static let fpsBetweenRuns = 5
    /// The newest sample (a new frame or "unchanged") must be at most this old for its frame to be
    /// the picture: one sample interval (67 ms during a request, 200 ms between) plus slack; more
    /// means the stream stalled.
    static let maxFrameAge: Double = 250
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let white = CGColor(gray: 1, alpha: 1)
    static let bgra = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)

    static func start() {
        if #available(macOS 12.3, *) { LiveStreamCore.shared.start() }
    }

    static func stop() {
        if #available(macOS 12.3, *) { LiveStreamCore.shared.stop() }
    }

    /// The stream is on and delivering frames for some app.
    static var isRunning: Bool {
        if #available(macOS 12.3, *) { return LiveStreamCore.shared.isRunning }
        return false
    }

    /// The newest frame, when the stream shows `pid`.
    static func latest(pid: pid_t) -> LiveFrame? {
        if #available(macOS 12.3, *) { return LiveStreamCore.shared.latest(pid: pid) }
        return nil
    }

    /// The newest frame, whatever app or display the stream shows (nil while it is off or changing).
    static func newestFrame() -> LiveFrame? {
        if #available(macOS 12.3, *) { return LiveStreamCore.shared.newestFrame() }
        return nil
    }

    /// The region the stream's frames show now (nil while it changes or is off).
    static var currentKey: Key? {
        if #available(macOS 12.3, *) { return LiveStreamCore.shared.currentKey }
        return nil
    }

    /// Point the stream at this picture (a request for it just came in). Cheap when it already is.
    static func follow(_ plan: ScreenCapture.WindowPlan) {
        if #available(macOS 12.3, *) { LiveStreamCore.shared.follow(plan) }
    }

    /// The run's app changed (ControlRun.noteTarget), or a run began or ended.
    static func targetChanged() {
        if #available(macOS 12.3, *) { LiveStreamCore.shared.poke("target") }
    }

    /// Calls `fn` on the stream's frame queue for every sample: a new frame, or the newest frame
    /// again when the stream reports "nothing changed" (an idle sample), with the sample's time.
    /// nil when the stream is not available.
    static func subscribe(_ fn: @escaping (LiveFrame, Double) -> Void) -> Int? {
        if #available(macOS 12.3, *) { return LiveStreamCore.shared.subscribe(fn) }
        return nil
    }

    static func unsubscribe(_ id: Int) {
        if #available(macOS 12.3, *) { LiveStreamCore.shared.unsubscribe(id) }
    }

    /// For logs and the test harness.
    static func stats() -> String {
        if #available(macOS 12.3, *) { return LiveStreamCore.shared.stats() }
        return "live stream: not available before macOS 12.3"
    }

    /// The window list of one app as the picture plan sees it (z-order, ids, levels, bounds) plus
    /// the remembered main window and the size: equal = the plan would come out the same.
    static func signature(pid: pid_t, list: [WindowInfo], edge: Int) -> [Double] {
        if WholeScreen.on {
            // Whole screen: only the display the picture is on matters (no accessibility reads here).
            let (id, _) = ScreenCapture.pictureDisplay(pid: pid, list: list, useAX: false)
            let b = CGDisplayBounds(id)
            return [Double(edge), -1, Double(id), Double(b.minX), Double(b.minY), Double(b.width), Double(b.height)]
        }
        var s: [Double] = [Double(edge), Double(ControlRun.mainWindow(pid) ?? 0)]
        for w in list where w.pid == pid && w.alpha > 0 && w.layer >= 0 && w.layer != 24 && w.layer != 25
            && w.bounds.width >= 4 && w.bounds.height >= 4 {
            s += [Double(w.id), Double(w.layer), Double(w.bounds.minX), Double(w.bounds.minY),
                  Double(w.bounds.width), Double(w.bounds.height)]
        }
        return s
    }

    // Mach absolute time (SCStreamFrameInfo.displayTime) on nowMillis()'s clock.
    private static let timebase: (numer: Double, denom: Double) = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return (Double(tb.numer), Double(max(1, tb.denom)))
    }()

    static func millis(machTime: UInt64) -> Double {
        return Double(machTime) * timebase.numer / timebase.denom / 1_000_000
    }
}

// MARK: - One frame

/// One frame of the live stream. The pixels stay in ScreenCaptureKit's IOSurface (only the newest
/// frame is kept, so the stream's buffer pool is never starved); the JPEG is made on request.
final class LiveFrame {
    let pixels: CVPixelBuffer
    let key: LiveStream.Key
    let time: Double            // when it was on screen (nowMillis clock)
    let arrived: Double
    let grid: LumaGrid?
    private let lock = NSLock()
    private var confirmed: Double = 0
    private var cached: (width: Int, height: Int, shot: Screenshot)?

    init(pixels: CVPixelBuffer, key: LiveStream.Key, time: Double, arrived: Double, grid: LumaGrid?) {
        self.pixels = pixels; self.key = key; self.time = time; self.arrived = arrived; self.grid = grid
    }

    /// The content is known to be on screen as of this time (a later "idle" status = unchanged).
    var currentAsOf: Double {
        lock.lock(); defer { lock.unlock() }
        return max(time, confirmed)
    }

    func confirm(_ t: Double) {
        lock.lock(); confirmed = max(confirmed, t); lock.unlock()
    }

    func serves(_ plan: ScreenCapture.WindowPlan) -> Bool { return key.serves(plan) }

    /// The JPEG picture of this frame at width x height (scaled down when smaller), made once.
    func screenshot(width: Int, height: Int, frame: CGRect, quality: CGFloat) -> Screenshot? {
        lock.lock()
        if let c = cached, c.width == width, c.height == height { lock.unlock(); return c.shot }
        lock.unlock()
        guard let image = copyImage(),
              let shot = ScreenCapture.finish(image, width: width, height: height, frame: frame, quality: quality) else { return nil }
        lock.lock(); cached = (width, height, shot); lock.unlock()
        return shot
    }

    /// A CGImage that owns a copy of the pixels (the IOSurface goes back to the stream later).
    func copyImage() -> CGImage? {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pixels), w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
        guard let data = CFDataCreate(nil, base.assumingMemoryBound(to: UInt8.self), bpr * h),
              let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr, space: LiveStream.sRGB,
                       bitmapInfo: LiveStream.bgra, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

extension LumaGrid {
    /// The grid of a BGRA frame, read in place while the buffer is locked (no copy): the same
    /// 128 columns and rows as LumaGrid(image), each cell the average luma (Rec. 709 weights) of
    /// every other pixel in both directions. ~10x cheaper than drawing the frame through
    /// CoreGraphics; live grids are only ever compared with live grids.
    init?(pixelBuffer pb: CVPixelBuffer, columns: Int = 128) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA,
              let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pb), w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0 else { return nil }
        let c = max(8, min(columns, w))
        let r = max(4, min(Int((Double(h) / Double(w) * Double(c)).rounded()), 256))
        var sums = [UInt32](repeating: 0, count: c * r)
        var counts = [UInt32](repeating: 0, count: c * r)
        var colOf = [Int](repeating: 0, count: w)
        for x in 0..<w { colOf[x] = min(c - 1, x * c / w) }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        sums.withUnsafeMutableBufferPointer { sum in
            counts.withUnsafeMutableBufferPointer { count in
                colOf.withUnsafeBufferPointer { col in
                    var y = 0
                    while y < h {
                        let rowBase = min(r - 1, y * r / h) * c
                        let line = bytes + y * bpr
                        var x = 0
                        while x < w {
                            let p = line + x * 4                     // B, G, R, A
                            let i = rowBase + col[x]
                            sum[i] &+= (UInt32(p[2]) &* 54 &+ UInt32(p[1]) &* 183 &+ UInt32(p[0]) &* 19) >> 8
                            count[i] &+= 1
                            x += 2
                        }
                        y += 2
                    }
                }
            }
        }
        var out = [UInt8](repeating: 0, count: c * r)
        for i in 0..<out.count where counts[i] > 0 { out[i] = UInt8(min(255, sums[i] / counts[i])) }
        cols = c
        rows = r
        px = out
    }
}

// MARK: - The stream (macOS 12.3+)

@available(macOS 12.3, *)
final class LiveStreamCore: NSObject, SCStreamOutput, SCStreamDelegate {
    static let shared = LiveStreamCore()
    /// Starts, changes and stops (never blocks the frame queue).
    let queue = DispatchQueue(label: "velodive.live", qos: .userInitiated)
    /// Frames arrive here (ScreenCaptureKit's sample handler queue).
    let frameQueue = DispatchQueue(label: "velodive.live.frames", qos: .userInitiated)

    // Shared with the frame queue and the readers: under `lock`.
    private let lock = NSLock()
    private var acceptKey: LiveStream.Key?      // frames count for this region...
    private var acceptAfter: Double = 0          // ...when on screen after this time
    private var liveStreamID: ObjectIdentifier?
    private var newest: LiveFrame?
    private var lastSample: Double = 0
    private var subscribers: [Int: (LiveFrame, Double) -> Void] = [:]
    private var nextSubscriber = 0
    private var frameCount = 0
    private var idleCount = 0
    private var dropCount = 0
    private var gridMillis: Double = 0
    /// Whole display: the filter in place leaves VeloDive out (a copy of `selfExcluded` for the frame queue).
    private var selfExcludedShared = true

    // On `queue` only.
    private var wanted = false
    private var stream: SCStream?
    private var streamKey: LiveStream.Key?      // the filter and configuration in place
    private var streamFPS = 0
    private var generation = 0                   // bumped when a stream is torn down
    private var busy = false                     // a start or change in flight
    private var queued = false                   // asked again while busy
    private var queuedPlan: ScreenCapture.WindowPlan?
    private var planSignature: [Double] = []
    private var startedAt: Double = 0
    private var failures = 0
    private var retryAt: Double = 0
    private var userStopped = false
    private var paused: Set<String> = []
    private var timer: DispatchSourceTimer?
    private var ticks = 0
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var changes = 0
    private var restarts = 0
    private var displayLayout: [Double] = []
    /// Whole display: the filter in place leaves VeloDive out (false when VeloDive had no window when it
    /// was made: then a frame is never used while a window of VeloDive's is up, and the filter is made again).
    private var selfExcluded = true
    private var pendingSelfExcluded = true          // the filter being put in place

    /// Active displays: ids, bounds and pixel sizes. Equal = nothing the stream depends on changed.
    private static func displayLayoutNow() -> [Double] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return [] }
        var out: [Double] = []
        for id in ids.prefix(Int(count)) {
            let b = CGDisplayBounds(id)
            out += [Double(id), Double(b.minX), Double(b.minY), Double(b.width), Double(b.height), Double(Displays.scale(of: id))]
        }
        return out
    }

    // MARK: Control

    func start() {
        queue.async {
            self.userStopped = false
            if !self.wanted {
                self.wanted = true
                self.installObservers()
                self.startTimer()
                Log.info("live stream: wanted (\(LiveStream.fpsDuringRun) fps during a request, \(LiveStream.fpsBetweenRuns) between)", "control")
            }
            self.retryAt = 0
            self.refresh("start")
        }
    }

    func stop() {
        queue.async {
            guard self.wanted else { return }
            self.wanted = false
            self.timer?.cancel()
            self.timer = nil
            for (center, token) in self.observers { center.removeObserver(token) }
            self.observers = []
            self.stopStream("stopped by VeloDive")
        }
    }

    func poke(_ why: String) {
        queue.async { self.refresh(why) }
    }

    func follow(_ plan: ScreenCapture.WindowPlan) {
        queue.async { self.refresh("picture request", plan: plan) }
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return liveStreamID != nil && acceptKey != nil
    }

    var currentKey: LiveStream.Key? {
        lock.lock(); defer { lock.unlock() }
        return acceptKey
    }

    func latest(pid: pid_t) -> LiveFrame? {
        lock.lock(); defer { lock.unlock() }
        guard let f = newest, f.key.shows(pid), f.key == acceptKey else { return nil }
        return f
    }

    func newestFrame() -> LiveFrame? {
        lock.lock(); defer { lock.unlock() }
        guard let f = newest, f.key == acceptKey else { return nil }
        return f
    }

    func subscribe(_ fn: @escaping (LiveFrame, Double) -> Void) -> Int {
        lock.lock(); defer { lock.unlock() }
        nextSubscriber += 1
        subscribers[nextSubscriber] = fn
        return nextSubscriber
    }

    func unsubscribe(_ id: Int) {
        lock.lock(); subscribers[id] = nil; lock.unlock()
    }

    func stats() -> String {
        lock.lock()
        let f = frameCount, i = idleCount, d = dropCount, g = gridMillis, k = acceptKey, last = lastSample
        lock.unlock()
        let key = k.map { "\($0.what) -> \($0.width)x\($0.height)" } ?? "none"
        return "live stream: \(isRunning ? "running" : "off"), showing \(key), \(f) frames + \(i) unchanged, \(d) dropped, grid "
            + String(format: "%.2f", f > 0 ? g / Double(f) : 0) + " ms/frame, last sample \(last > 0 ? Int(nowMillis() - last) : -1) ms ago"
    }

    // MARK: Following the target

    private func shouldRun() -> Bool {
        return wanted && !userStopped && paused.isEmpty && Settings.shared.screenSharing == .always
    }

    /// The app to show: the run's app, else the frontmost app (never VeloDive).
    private func desiredPID() -> pid_t? {
        if let t = ControlRun.streamTarget(), t != RunningApps.ownPID, RunningApps.app(t)?.isTerminated == false { return t }
        return RunningApps.frontmostPID()
    }

    /// Starts the stream, or points it at the current picture. `given`: a plan a request just made.
    private func refresh(_ why: String, plan given: ScreenCapture.WindowPlan? = nil) {
        guard shouldRun() else {
            if stream != nil { stopStream(why == "setting" ? "Screen sharing is not set to always" : "off (\(why))") }
            return
        }
        if busy {
            queued = true
            if let g = given { queuedPlan = g }
            return
        }
        if stream == nil {
            guard nowMillis() >= retryAt else { return }
            guard CGPreflightScreenCaptureAccess() else {
                retryAt = nowMillis() + 10_000      // checked again every 10 s
                return
            }
        }
        let edge = WholeScreen.pictureEdge   // the size the Brain asks for (at least 1280 on the whole screen)
        guard let pid = given?.target.pid ?? desiredPID(), pid != RunningApps.ownPID else { return }
        let list = WindowList.read()
        // Request rate during a run, and for a few seconds after any picture, settle or action outside one.
        let fps = ControlRun.isOpen || ControlRun.streamTarget() != nil ? LiveStream.fpsDuringRun : LiveStream.fpsBetweenRuns
        // Whole display: a window of VeloDive's is on screen but the filter could not leave VeloDive out.
        let ownShown = !selfExcluded && streamKey?.wholeDisplay == true
            && list.contains { $0.pid == RunningApps.ownPID && $0.alpha > 0 }
        // Nothing moved since the last plan: no accessibility reads.
        if given == nil, stream != nil, !ownShown, streamKey?.shows(pid) == true, fps == streamFPS,
           LiveStream.signature(pid: pid, list: list, edge: edge) == planSignature { return }
        guard let plan = given ?? ScreenCapture.windowPlan(pid: pid, maxLongEdge: edge) else { return }   // no window: keep the last picture
        planSignature = LiveStream.signature(pid: pid, list: list, edge: edge)
        guard let key = LiveStream.Key(plan, edge: edge) else {
            // Across two displays: one stream can't show it (pictures use the one-shot capture).
            if acceptKeyNow?.pid == pid { setAccept(nil) }
            return
        }
        if stream != nil, key == streamKey, fps == streamFPS, !ownShown {
            if acceptKeyNow == nil { setAccept(key, after: nowMillis()) }
            return
        }
        apply(key, fps: fps, why: ownShown ? "leave VeloDive's window out" : why, newFilter: ownShown)
    }

    private var acceptKeyNow: LiveStream.Key? {
        lock.lock(); defer { lock.unlock() }
        return acceptKey
    }

    private func setAccept(_ key: LiveStream.Key?, after: Double? = nil) {
        lock.lock()
        acceptKey = key
        if let a = after { acceptAfter = a }
        if key == nil || newest?.key != key { newest = nil }
        lock.unlock()
    }

    private func config(_ key: LiveStream.Key, fps: Int) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        let b = CGDisplayBounds(key.display)
        c.sourceRect = key.rect.offsetBy(dx: -b.minX, dy: -b.minY)    // display points
        c.width = key.width                                           // the GPU scales to this
        c.height = key.height
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        c.queueDepth = 4
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.showsCursor = false
        c.colorSpaceName = CGColorSpace.sRGB
        // Outside the app's windows (rounded corners, around a popup): white, as in the one-shot pictures.
        c.backgroundColor = LiveStream.white      // unowned(unsafe) property: a color that lives forever
        if #available(macOS 14.0, *) {
            c.ignoreShadowsDisplay = !key.wholeDisplay     // the whole display keeps shadows, as the user sees it
            if key.nominal { c.captureResolution = .nominal }
        }
        return c
    }

    private func apply(_ key: LiveStream.Key, fps: Int, why: String, newFilter: Bool = false) {
        busy = true
        changes += 1
        let gen = generation
        let cfg = config(key, fps: fps)
        let sameApp = !newFilter && stream != nil && streamKey?.pid == key.pid && streamKey?.display == key.display
            && streamKey?.wholeDisplay == key.wholeDisplay
        let sameRegion = sameApp && streamKey == key
        if !sameRegion { setAccept(nil) }       // no frames until the change is in place
        let t0 = nowMillis()
        let done: (Error?) -> Void = { error in
            self.queue.async {
                self.applied(key, fps: fps, gen: gen, sameRegion: sameRegion, newFilter: !sameApp, error: error, why: why, t0: t0)
            }
        }
        if sameApp, let s = stream {
            s.updateConfiguration(cfg, completionHandler: done)
            return
        }
        filter(for: key) { filter in
            guard gen == self.generation else { return }
            guard let filter = filter else {
                self.busy = false
                self.retryAt = nowMillis() + 1000
                self.drainQueued()
                return
            }
            if let s = self.stream {
                s.updateContentFilter(filter) { error in
                    if let e = error { done(e); return }
                    s.updateConfiguration(cfg, completionHandler: done)
                }
                return
            }
            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            do {
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.frameQueue)
            } catch {
                done(error)
                return
            }
            self.stream = s
            self.startedAt = nowMillis()
            self.displayLayout = LiveStreamCore.displayLayoutNow()
            self.lock.lock(); self.liveStreamID = ObjectIdentifier(s); self.lock.unlock()
            s.startCapture(completionHandler: done)
        }
    }

    private func applied(_ key: LiveStream.Key, fps: Int, gen: Int, sameRegion: Bool, newFilter: Bool, error: Error?,
                         why: String, t0: Double) {
        guard gen == generation else { return }
        busy = false
        if let e = error {
            failed(e, during: streamKey == nil ? "starting" : "changing the picture")
            return
        }
        let before = streamKey
        streamKey = key
        streamFPS = fps
        if newFilter {
            selfExcluded = pendingSelfExcluded
            lock.lock(); selfExcludedShared = selfExcluded; lock.unlock()
        }
        // A new filter: only frames from after it count (an older one may show what it left out).
        setAccept(key, after: sameRegion && !newFilter ? nil : nowMillis())
        let what = "\(key.what) at \(Int(key.rect.minX)),\(Int(key.rect.minY)) -> \(key.width)x\(key.height), \(fps) fps"
        if before == nil {
            Log.info("live stream on: \(what) (\(Int(nowMillis() - t0)) ms, \(why))", "control")
        } else if before?.pid != key.pid || before?.wholeDisplay != key.wholeDisplay {
            Log.info("live stream now shows \(what) (\(Int(nowMillis() - t0)) ms, \(why))", "control")
        } else {
            Log.debug("live stream: \(what) (\(Int(nowMillis() - t0)) ms, \(why))", "control")
        }
        drainQueued()
    }

    private func drainQueued() {
        guard queued else { return }
        queued = false
        let p = queuedPlan
        queuedPlan = nil
        refresh("queued", plan: p)
    }

    /// The filter for one app on one display (SCShareableContent: ~20-40 ms, only when the app or display changes).
    /// Whole display: the display without VeloDive (all of VeloDive's windows, also ones that open later).
    private func filter(for key: LiveStream.Key, _ done: @escaping (SCContentFilter?) -> Void) {
        let once = Once<SCContentFilter?>(done)
        queue.asyncAfter(deadline: .now() + 3) { once.call(nil) }
        if key.wholeDisplay {
            // Every window (not only on-screen ones), so VeloDive is listed even while its HUD is hidden.
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
                self.queue.async {
                    guard let c = content, let display = c.displays.first(where: { $0.displayID == key.display }) else {
                        Log.debug("live stream: display \(key.display) can't be shown now" + (error.map { " (\($0.localizedDescription))" } ?? ""), "control")
                        once.call(nil)
                        return
                    }
                    let ours = c.applications.filter { $0.processID == RunningApps.ownPID }
                    self.pendingSelfExcluded = !ours.isEmpty
                    once.call(SCContentFilter(display: display, excludingApplications: ours, exceptingWindows: []))
                }
            }
            return
        }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            self.queue.async {
                guard let c = content, let display = c.displays.first(where: { $0.displayID == key.display }),
                      let app = c.applications.first(where: { $0.processID == key.pid }) else {
                    Log.debug("live stream: \(RunningApps.name(of: key.pid)) can't be shown now"
                              + (error.map { " (\($0.localizedDescription))" } ?? ""), "control")
                    once.call(nil)
                    return
                }
                self.pendingSelfExcluded = true          // only that app's windows: never VeloDive's
                once.call(SCContentFilter(display: display, including: [app], exceptingWindows: []))
            }
        }
    }

    // MARK: Stopping, errors, restarts

    private func teardown() {
        generation += 1
        busy = false
        queued = false
        queuedPlan = nil
        stream = nil
        streamKey = nil
        streamFPS = 0
        planSignature = []
        lock.lock()
        liveStreamID = nil
        acceptKey = nil
        newest = nil
        selfExcludedShared = true
        lock.unlock()
        selfExcluded = true
    }

    private func stopStream(_ why: String) {
        guard let s = stream else { return }
        teardown()
        s.stopCapture { _ in }
        Log.info("live stream off: \(why)", "control")
    }

    private func failed(_ error: Error, during: String) {
        let s = stream
        teardown()
        s?.stopCapture { _ in }
        let code = (error as NSError).code
        if code == -3817 {          // SCStreamError.userStopped: Stop in the menu bar's screen-sharing item
            userStopped = true
            Log.info("live stream stopped from the menu bar: off until Screen sharing is changed or VeloDive restarts", "control")
            return
        }
        failures += 1
        restarts += 1
        let wait = min(60, pow(2, Double(min(failures, 7) - 1)))
        retryAt = nowMillis() + wait * 1000
        Log.info("live stream stopped (\(during)): \(error.localizedDescription) [\(code)]; trying again in \(Int(wait)) s", "control")
    }

    // MARK: Frames (frameQueue)

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let arrived = nowMillis()
        guard let infos = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = infos.first, let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
        lock.lock()
        guard liveStreamID == ObjectIdentifier(stream) else { lock.unlock(); return }
        lastSample = arrived
        let key = acceptKey, after = acceptAfter, previous = newest, selfOut = selfExcludedShared
        lock.unlock()
        // Whole display with a filter made before VeloDive had a window: while a window of VeloDive's is
        // up, no frame counts (it may show it) and the filter is made again at once.
        if let k = key, k.wholeDisplay, !selfOut,
           WindowList.read().contains(where: { $0.pid == RunningApps.ownPID && $0.alpha > 0 }) {
            lock.lock(); newest = nil; dropCount += 1; lock.unlock()
            poke("leave VeloDive's window out")
            return
        }
        let shown = (info[.displayTime] as? UInt64).map { LiveStream.millis(machTime: $0) } ?? arrived
        if status == .idle {
            // Nothing changed since the newest frame: it is still what is on screen.
            guard let p = previous, let k = key, p.key == k, shown > after else { return }
            p.confirm(shown)
            lock.lock()
            idleCount += 1
            let subs = Array(subscribers.values)
            lock.unlock()
            for fn in subs { fn(p, shown) }
            return
        }
        guard status == .complete, let k = key, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var ok = shown > after && CVPixelBufferGetWidth(pixels) == k.width && CVPixelBufferGetHeight(pixels) == k.height
        if ok, #available(macOS 13.1, *), let d = info[.screenRect] as? NSDictionary, let r = CGRect(dictionaryRepresentation: d) {
            ok = k.showsRegion(r)
        }
        guard ok else {
            lock.lock(); dropCount += 1; lock.unlock()
            return
        }
        let t0 = nowMillis()
        let grid = LumaGrid(pixelBuffer: pixels)
        let frame = LiveFrame(pixels: pixels, key: k, time: shown, arrived: arrived, grid: grid)
        lock.lock()
        guard acceptKey == k else { lock.unlock(); return }     // changed while this frame was read
        newest = frame
        frameCount += 1
        gridMillis += nowMillis() - t0
        let subs = Array(subscribers.values)
        lock.unlock()
        for fn in subs { fn(frame, shown) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            guard self.stream === stream else { return }
            self.failed(error, during: "running")
        }
    }

    // MARK: Timer and system events

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    /// Every 0.5 s: restart when due, watch for a stalled stream, follow the window (every 1 s between runs).
    private func tick() {
        ticks += 1
        guard shouldRun() else {
            if stream != nil { stopStream("Screen sharing is not set to always") }
            return
        }
        let now = nowMillis()
        if stream != nil, !busy {
            lock.lock(); let last = lastSample; lock.unlock()
            if now - startedAt > 15_000, now - max(last, startedAt) > 15_000 {
                failed(VeloDiveError("no frames for 15 s"), during: "running")
                return
            }
            if failures > 0, now - startedAt > 60_000 { failures = 0 }
        }
        if stream == nil || ControlRun.isOpen || ticks % 2 == 0 { refresh("timer") }
    }

    private func installObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        let nc = NotificationCenter.default
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ f: @escaping (Notification) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] n in
                self?.queue.async { f(n) }
            }
            observers.append((center, token))
        }
        on(ws, NSWorkspace.willSleepNotification) { [weak self] _ in self?.pause("the Mac sleeps") }
        on(ws, NSWorkspace.didWakeNotification) { [weak self] _ in self?.resume("the Mac sleeps") }
        on(ws, NSWorkspace.screensDidSleepNotification) { [weak self] _ in self?.pause("the screens sleep") }
        on(ws, NSWorkspace.screensDidWakeNotification) { [weak self] _ in self?.resume("the screens sleep") }
        on(ws, NSWorkspace.sessionDidResignActiveNotification) { [weak self] _ in self?.pause("another user is in front") }
        on(ws, NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] _ in self?.resume("another user is in front") }
        on(ws, NSWorkspace.didActivateApplicationNotification) { [weak self] _ in
            if !ControlRun.isOpen { self?.refresh("front app changed") }
        }
        on(nc, Settings.changed) { [weak self] n in
            guard let self = self else { return }
            let key = n.userInfo?["key"] as? String
            if key == Settings.Key.screenSharing {
                self.userStopped = false
                self.retryAt = 0
                self.refresh("setting")
            } else if key == Settings.Key.visionImageSize {
                self.refresh("picture size changed")
            } else if key == Settings.Key.screenScope {
                self.refresh("screen scope changed")
            }
        }
        on(nc, NSApplication.didChangeScreenParametersNotification) { [weak self] _ in
            // Display ids, arrangement or scale changed: start over on the new layout. (The
            // notification also comes for Dock and menu bar changes: those are ignored.)
            guard let self = self, self.stream != nil, LiveStreamCore.displayLayoutNow() != self.displayLayout else { return }
            self.stopStream("displays changed")
            self.retryAt = nowMillis() + 1000
        }
        on(nc, NSApplication.willTerminateNotification) { [weak self] _ in self?.stopStream("VeloDive quits") }
    }

    private func pause(_ why: String) {
        paused.insert(why)
        stopStream(why)
    }

    private func resume(_ why: String) {
        guard paused.remove(why) != nil else { return }
        retryAt = nowMillis() + 1500        // give the system a moment after waking
    }
}

// MARK: - The visual settle on live frames

extension ScreenCapture {
    /// One settle that reads live frames (state touched on `queue` only).
    final class LiveSettle {
        let pid: pid_t
        var plan: WindowPlan
        let start: Double
        let budget: Double
        let quiet: Double
        let maxLongEdge: Int
        let expectContent: Bool
        let completion: (Screenshot?, Double) -> Void
        let state = SettleState()
        var done = false
        var subscription: Int?
        var lastFrameAt: Double
        var lastTime: Double = 0
        var newest: LiveFrame?
        var signature: [Double]
        var signatureAt: Double = 0
        var loadingTitle = false
        var blank = false

        init(pid: pid_t, plan: WindowPlan, start: Double, budget: Double, quiet: Double, maxLongEdge: Int,
             expectContent: Bool, signature: [Double], completion: @escaping (Screenshot?, Double) -> Void) {
            self.pid = pid; self.plan = plan; self.start = start; self.budget = budget; self.quiet = quiet
            self.maxLongEdge = maxLongEdge; self.expectContent = expectContent; self.signature = signature
            self.completion = completion; self.lastFrameAt = start; self.signatureAt = start
        }
    }

    /// The visual settle on the live stream's frames (same rules as settleStep): the stream already
    /// delivers this picture 15 times a second (a new frame, or an "unchanged" sample that repeats
    /// the newest one), so nothing is captured here. Each sample on screen after the last action
    /// is compared with the one before; two in a row that match (and the quiet time, blank-page
    /// and loading-title rules) = settled. false = the stream can't show this
    /// picture now (off, another app, a region it isn't set to): the caller polls instead. When
    /// frames stop for 300 ms or the window changes, the rest of the wait polls with one-shot captures.
    /// Runs on `queue`.
    func settleLive(pid: pid_t, start: Double, budget: Double, quiet: Double, maxLongEdge: Int, expectContent: Bool,
                    completion: @escaping (Screenshot?, Double) -> Void) -> Bool {
        guard LiveStream.isRunning else { return false }
        let list = WindowList.read()
        guard let plan = ScreenCapture.windowPlan(pid: pid, maxLongEdge: maxLongEdge) else { return false }
        guard let key = LiveStream.currentKey, key.serves(plan) else {
            LiveStream.follow(plan)        // ready for the next picture
            return false
        }
        let r = LiveSettle(pid: pid, plan: plan, start: start, budget: budget, quiet: quiet, maxLongEdge: maxLongEdge,
                           expectContent: expectContent, signature: LiveStream.signature(pid: pid, list: list, edge: maxLongEdge),
                           completion: completion)
        // The newest frame counts when it was on screen after the last action.
        if let f = LiveStream.latest(pid: pid) { liveSample(f, at: f.currentAsOf, r) }
        if r.done { return true }
        r.subscription = LiveStream.subscribe { [weak self] f, t in
            self?.queue.async { self?.liveSample(f, at: t, r) }
        }
        queue.asyncAfter(deadline: .now() + ScreenCapture.settlePollMillis / 1000) { self.liveCheck(r) }
        return true
    }

    /// One sample: a new frame, or the same frame again ("nothing changed") at time `t`.
    private func liveSample(_ f: LiveFrame, at t: Double, _ r: LiveSettle) {
        guard !r.done, f.key.shows(r.pid), t > ActionClock.lastAction, t > r.lastTime else { return }
        guard f.serves(r.plan) else {
            liveToPolling(r, "the stream shows another region")
            return
        }
        let now = nowMillis()
        r.lastFrameAt = now
        // The window list every ~150 ms: a window that moved, opened or closed changes the picture.
        if now - r.signatureAt >= 150 {
            r.signatureAt = now
            let list = WindowList.read()
            if LiveStream.signature(pid: r.pid, list: list, edge: r.maxLongEdge) != r.signature {
                let replanned = ScreenCapture.windowPlan(pid: r.pid, maxLongEdge: r.maxLongEdge)
                guard let plan = replanned, f.serves(plan) else {
                    if let p = replanned { LiveStream.follow(p) }
                    liveToPolling(r, "the window changed")
                    return
                }
                r.plan = plan
                r.signature = LiveStream.signature(pid: r.pid, list: list, edge: r.maxLongEdge)
            }
        }
        r.lastTime = t
        r.newest = f
        let st = r.state
        st.frames += 1
        guard let grid = f.grid else { return }
        if let prev = st.last, grid.matches(prev) { st.stableRun += 1 } else { st.stableRun = 0 }
        if let first = st.first, !grid.matches(first) { st.sawChange = true }
        if st.first == nil { st.first = grid }
        st.last = grid
        let elapsed = nowMillis() - r.start
        r.blank = r.expectContent && ScreenCapture.looksBlank(grid, r.plan)
        r.loadingTitle = r.expectContent && r.plan.hasTargetWindow
            ? (WindowList.title(of: r.plan.target.id).map(ScreenCapture.isLoadingTitle) ?? false) : false
        let needed = r.loadingTitle ? 3 : 1
        if st.stableRun >= needed && !r.blank && (st.sawChange || elapsed >= r.quiet) {
            finishLive(r, settled: true)
        }
    }

    /// Every 80 ms: out of time, or no frames lately (then poll for the rest of the wait).
    private func liveCheck(_ r: LiveSettle) {
        guard !r.done else { return }
        let now = nowMillis()
        if now - r.start + ScreenCapture.settlePollMillis > r.budget {
            finishLive(r, settled: false)
            return
        }
        if now - r.lastFrameAt > 300 {
            liveToPolling(r, "no frames for 300 ms")
            return
        }
        queue.asyncAfter(deadline: .now() + ScreenCapture.settlePollMillis / 1000) { self.liveCheck(r) }
    }

    private func endLive(_ r: LiveSettle) {
        r.done = true
        if let s = r.subscription { LiveStream.unsubscribe(s) }
        r.subscription = nil
    }

    private func liveToPolling(_ r: LiveSettle, _ why: String) {
        endLive(r)
        Log.debug("settle \(RunningApps.name(of: r.pid)): live frames stopped (\(why)) after \(r.state.frames); polling for the rest", "control")
        settleStep(pid: r.pid, start: r.start, budget: r.budget, quiet: r.quiet, maxLongEdge: r.maxLongEdge,
                   expectContent: r.expectContent, state: SettleState(), completion: r.completion)
    }

    private func finishLive(_ r: LiveSettle, settled: Bool) {
        endLive(r)
        let tFinal = nowMillis()
        let st = r.state
        guard let f = r.newest,
              let shot = f.screenshot(width: r.plan.width, height: r.plan.height, frame: r.plan.rect,
                                      quality: ScreenCapture.windowJPEGQuality) else {
            // No frame after the action at all: one picture the usual way.
            Log.debug("settle \(RunningApps.name(of: r.pid)): no live frame after the action in \(Int(tFinal - r.start)) ms; one picture instead", "control")
            windowScreenshot(pid: r.pid, maxLongEdge: r.maxLongEdge) { shot in r.completion(shot, nowMillis() - r.start) }
            return
        }
        lastWindowShot[r.pid] = (shot, nowMillis(), r.maxLongEdge)
        let waited = nowMillis() - r.start
        Log.debug("settle \(RunningApps.name(of: r.pid)) #\(r.plan.target.id) \(ScreenCapture.describe(r.plan)) live: "
                  + "\(settled ? "stable" : r.blank ? "still blank, gave up" : "still changing, gave up") after \(st.frames) frame"
                  + "\(st.frames == 1 ? "" : "s") in \(Int(waited)) ms (max \(Int(r.budget))"
                  + "\(r.expectContent ? ", page" : "")\(r.quiet > ScreenCapture.quietMillis ? ", quiet \(Int(r.quiet))" : "")"
                  + "\(r.loadingTitle ? ", loading title" : "")\(st.sawChange ? ", changed" : ""); frame \(Int(tFinal - f.time)) ms old, "
                  + "confirmed \(Int(tFinal - f.currentAsOf)) ms ago, "
                  + "jpeg \(Int(nowMillis() - tFinal)) ms)", "control")
        DispatchQueue.main.async { r.completion(shot, waited) }
    }
}
