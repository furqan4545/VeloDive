// ScreenReading.screenshot: a JPEG of part of one display.
//
// macOS 14+: ScreenCaptureKit's SCScreenshotManager (weak-linked), region via
// sourceRect, our own app excluded, scaling done by the GPU via width/height.
// macOS 10.15-13: CGWindowListCreateImage(FromArray), resolved with dlsym because the
// macOS 15+ SDK marks it unavailable; our windows are left out of the window array.
// The returned globalFrame is exactly the area captured (global points).

import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import VeloDiveShared

final class ScreenCapture {
    static let jpegQuality: CGFloat = 0.7
    /// Window pictures for the vision model: smaller files, the model reads them as well.
    static let windowJPEGQuality: CGFloat = 0.6
    let queue = DispatchQueue(label: "velodive.capture", qos: .userInitiated)
    var contentCache: AnyObject?      // SCShareableContent (12.3+), refreshed every few seconds (touched on `queue`)
    var contentAt: Double = 0
    /// The last window picture per pid, for ScreenReading's "fresh frame" rule (touched on `queue`).
    var lastWindowShot: [pid_t: (shot: Screenshot, at: Double, maxLongEdge: Int)] = [:]

    func screenshot(region: CGRect?, maxLongEdge: Int, completion: @escaping (Screenshot?) -> Void) {
        queue.async {
            let start = nowMillis()
            let deliver: (Screenshot?) -> Void = { shot in
                if let s = shot {
                    Log.debug("screenshot \(s.pixelWidth)x\(s.pixelHeight) \(s.jpeg.count / 1024) KB in \(Int(nowMillis() - start)) ms", "control")
                }
                DispatchQueue.main.async { completion(shot) }
            }
            guard ScreenCapture.screenRecordingAllowed() else { deliver(nil); return }
            guard let plan = ScreenCapture.plan(region: region, maxLongEdge: maxLongEdge) else { deliver(nil); return }
            if #available(macOS 14.0, *) {
                self.captureWithSCK(plan) { image in
                    self.queue.async { deliver(image.flatMap { ScreenCapture.finish($0, plan) }) }
                }
            } else {
                deliver(ScreenCapture.captureLegacy(plan).flatMap { ScreenCapture.finish($0, plan) })
            }
        }
    }

    // MARK: Plan

    struct Plan {
        let display: CGDirectDisplayID
        let rect: CGRect          // global points, inside one display
        let localRect: CGRect     // the same, relative to the display's top-left
        let width: Int            // output pixels
        let height: Int
        let scale: CGFloat        // display pixels per point
    }

    /// Clamps the region to the display holding its centre (or the pointer's display)
    /// and works out the output size: native pixels, shrunk so the long edge fits.
    static func plan(region: CGRect?, maxLongEdge: Int) -> Plan? {
        let anchor = region.map { CGPoint(x: $0.midX, y: $0.midY) } ?? Displays.pointerLocation()
        let id = Displays.displayID(containing: anchor)
        let bounds = CGDisplayBounds(id)
        var rect = (region ?? bounds).standardized.intersection(bounds)
        guard !rect.isNull, rect.width >= 1, rect.height >= 1 else { return nil }
        rect = rect.integral.intersection(bounds)
        let scale = Displays.scale(of: id)
        let pw = rect.width * scale, ph = rect.height * scale
        let k = min(1, CGFloat(max(64, maxLongEdge)) / max(pw, ph))
        let w = max(1, Int((pw * k).rounded())), h = max(1, Int((ph * k).rounded()))
        return Plan(display: id, rect: rect, localRect: rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                    width: w, height: h, scale: scale)
    }

    /// Scales to the planned size when needed and encodes the JPEG.
    static func finish(_ image: CGImage, _ plan: Plan) -> Screenshot? {
        return finish(image, width: plan.width, height: plan.height, frame: plan.rect, quality: jpegQuality)
    }

    static func finish(_ image: CGImage, width: Int, height: Int, frame: CGRect, quality: CGFloat) -> Screenshot? {
        var img = image
        if img.width != width || img.height != height {
            guard let scaled = resize(img, width, height) else { return nil }
            img = scaled
        }
        guard let jpeg = encodeJPEG(img, quality: quality) else { return nil }
        return Screenshot(jpeg: jpeg, pixelWidth: img.width, pixelHeight: img.height, globalFrame: frame)
    }

    // MARK: ScreenCaptureKit (macOS 14+)

    @available(macOS 14.0, *)
    private func captureWithSCK(_ plan: Plan, done: @escaping (CGImage?) -> Void) {
        let once = Once(done)
        // Never wait forever on the capture service.
        queue.asyncAfter(deadline: .now() + 3) { once.call(nil) }
        // VeloDive's own windows (the HUD) must never be in the picture: when one of ours is on
        // screen but the cached content does not know our app yet, read it again.
        let ownOnScreen = WindowList.read().contains { $0.pid == RunningApps.ownPID && $0.alpha > 0 }
        shareableContent(refreshIf: { c in ownOnScreen && !c.applications.contains { $0.processID == RunningApps.ownPID } }) { content in
            guard let content = content,
                  let display = content.displays.first(where: { $0.displayID == plan.display }) else { once.call(nil); return }
            let ours = content.applications.filter { $0.processID == RunningApps.ownPID }
            let filter = SCContentFilter(display: display, excludingApplications: ours, exceptingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = plan.localRect          // display points
            cfg.width = plan.width                   // the GPU scales to this
            cfg.height = plan.height
            cfg.showsCursor = false
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { image, error in
                if let e = error { Log.debug("SCK capture failed: \(e.localizedDescription)", "control") }
                once.call(image)
            }
        }
    }

    /// SCShareableContent, cached for 3 s (fetching it costs ~36 ms), or read again at once
    /// when `refreshIf` says the cached one is missing something. Our app is excluded as an
    /// application, so later windows of ours stay excluded too.
    @available(macOS 12.3, *)
    func shareableContent(maxAge: Double = 3000, refreshIf: ((SCShareableContent) -> Bool)? = nil,
                          _ done: @escaping (SCShareableContent?) -> Void) {
        let now = nowMillis()
        if let c = contentCache as? SCShareableContent, now - contentAt < maxAge, !(refreshIf?(c) ?? false) { done(c); return }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            self.queue.async {
                if let c = content { self.contentCache = c; self.contentAt = nowMillis() }
                if let e = error { Log.debug("SCShareableContent failed: \(e.localizedDescription)", "control") }
                done(content)
            }
        }
    }

    // MARK: Legacy capture (macOS 10.15-13)

    typealias CreateImageFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    typealias CreateImageFromArrayFn = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
    static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    static let createImage: CreateImageFn? = {
        dlsym(rtldDefault, "CGWindowListCreateImage").map { unsafeBitCast($0, to: CreateImageFn.self) }
    }()
    static let createImageFromArray: CreateImageFromArrayFn? = {
        dlsym(rtldDefault, "CGWindowListCreateImageFromArray").map { unsafeBitCast($0, to: CreateImageFromArrayFn.self) }
    }()

    static func captureLegacy(_ plan: Plan) -> CGImage? {
        // Points-sized (1x) image when the output is no bigger than that: ~4x less work on Retina.
        let nominal = CGFloat(plan.width) <= plan.rect.width + 0.5
        let imageOption: UInt32 = nominal ? (1 << 4) : (1 << 3)    // nominalResolution : bestResolution
        // Every on-screen window except ours, front to back (desktop picture included).
        if let fromArray = createImageFromArray,
           let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
            var ids: [UnsafeRawPointer?] = []
            for w in info where (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != RunningApps.ownPID {
                if let n = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value, n != 0 {
                    ids.append(UnsafeRawPointer(bitPattern: UInt(n)))
                }
            }
            if !ids.isEmpty {
                let array: CFArray? = ids.withUnsafeMutableBufferPointer { buf in
                    CFArrayCreate(nil, buf.baseAddress, buf.count, nil)
                }
                if let a = array, let img = fromArray(plan.rect, a, imageOption) { return img.takeRetainedValue() }
            }
        }
        guard let create = createImage else { return nil }
        return create(plan.rect, 1 /* onScreenOnly */, 0 /* kCGNullWindowID */, imageOption)?.takeRetainedValue()
    }

    // MARK: Image helpers

    static func resize(_ img: CGImage, _ w: Int, _ h: Int) -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    static func encodeJPEG(_ img: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        // "public.jpeg" is kUTTypeJPEG's value (the constant itself is deprecated in macOS 12).
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}

/// Calls a completion at most once (a result and a timeout may race).
final class Once<T> {
    private let lock = NSLock()
    private var fn: ((T) -> Void)?
    init(_ fn: @escaping (T) -> Void) { self.fn = fn }
    func call(_ v: T) {
        lock.lock()
        let f = fn
        fn = nil
        lock.unlock()
        f?(v)
    }
}
