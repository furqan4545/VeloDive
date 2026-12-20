// What the AI sees, shown small in the HUD while VeloDive acts: the exact picture the model was
// given on its latest turn, the model and the app ("GUI-Owl is viewing Microsoft Edge"), and where the
// AI last acted. Screen sharing is visible instead of silent (generative-ai.md › Transparency:
// "showing them what's shared").
//
// Feed: VeloDiveBrain posts `VeloDiveAIView` (NotificationCenter.default, in process) each turn it
// hands the model a picture. userInfo:
//   "jpeg":  Data                  the JPEG sent to the model
//   "frame": NSValue(rect)/CGRect  the region it covers, in global points (Quartz: origin at
//                                  the top-left of the main display, y down), = Screenshot.globalFrame
//   "app":   String  (optional)    the app shown; else "pid" (optional), else found from the frame
// The cursor point comes from VeloDiveControl's `VeloDiveActionTarget` (same global space, see
// AICursor.swift), drawn on the picture when it falls inside it.
//
// Speed: the JPEG (often 1280–1600 px) is decoded straight to a ≤ 400 px thumbnail with ImageIO
// on a utility queue; the main thread only swaps a small CGImage. A reset (a new run) drops
// pictures still being decoded.

import AppKit
import ImageIO
import VeloDiveShared

/// One picture the AI was given, ready to draw.
struct AIViewPicture {
    var image: CGImage
    /// The region the picture covers, in global points (Quartz, y down).
    var frame: CGRect
    /// The app the picture shows ("Microsoft Edge"); nil when unknown (a whole screen).
    var appName: String?
    /// Where the AI last acted, in global points; drawn when it falls inside `frame`.
    var target: CGPoint?
    /// When it arrived (nowMillis), for the CLI status.
    var receivedAt: Double
    /// Short name of the model that was given the picture ("GUI-Owl"); nil = "AI".
    var modelName: String? = nil

    /// "GUI-Owl is viewing Microsoft Edge" (the model in use, so a comparison is visible).
    var caption: String { "\(modelName ?? "AI") is viewing \(appName ?? "your screen")" }
}

final class AIViewFeed {
    static let pictureNotification = Notification.Name("VeloDiveAIView")
    /// Thumbnail long edge in pixels: the 160 pt tile is 320 px at 2×; a little more keeps it
    /// sharp on scaled displays.
    static let thumbnailPixels = 400

    /// Main queue: the latest picture, or nil after a reset.
    var onChange: ((AIViewPicture?) -> Void)?
    /// Short name of the model the pictures go to this run ("GUI-Owl"). Set at run start.
    var modelName: String?
    private(set) var current: AIViewPicture?
    private(set) var lastDecodeMillis: Double = 0
    private var target: CGPoint?
    private var generation = 0
    private var observers: [NSObjectProtocol] = []
    private let queue = DispatchQueue(label: "com.velodive.mac.ai-view", qos: .utility)

    deinit { stop() }

    func start() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        // queue nil + our own hop: a block queue would make the poster wait for the main thread.
        observers.append(nc.addObserver(forName: AIViewFeed.pictureNotification, object: nil, queue: nil) { [weak self] n in
            self?.receivePicture(n)
        })
        observers.append(nc.addObserver(forName: AICursorController.targetNotification, object: nil, queue: nil) { [weak self] n in
            guard let p = AICursorController.globalPoint(from: n) else { return }
            DispatchQueue.main.async { self?.receiveTarget(p) }
        })
    }

    func stop() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
    }

    /// A new run (or the end of one): forget the picture and the target. Main queue.
    func reset() {
        generation += 1
        target = nil
        guard current != nil else { return }
        current = nil
        onChange?(nil)
    }

    private func receivePicture(_ n: Notification) {
        guard let info = n.userInfo, let jpeg = info["jpeg"] as? Data, !jpeg.isEmpty,
              let frame = AIViewFeed.rect(info["frame"] ?? info["globalFrame"]) else { return }
        let given = (info["app"] as? String) ?? (info["appName"] as? String)
        let pid = AIViewFeed.pid(info["pid"])
        // The generation is read on main (the post may come from any thread).
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let gen = self.generation
            self.queue.async { [weak self] in
                let t0 = nowMillis()
                guard let image = AIViewFeed.thumbnail(jpeg) else {
                    Log.debug("AI view: picture didn't decode (\(jpeg.count / 1024) KB)", "hud")
                    return
                }
                let name = AIViewFeed.appName(given: given, pid: pid, frame: frame)
                let ms = nowMillis() - t0
                DispatchQueue.main.async {
                    guard let self = self, gen == self.generation else { return }
                    let picture = AIViewPicture(image: image, frame: frame, appName: name,
                                                target: self.target, receivedAt: nowMillis(),
                                                modelName: self.modelName)
                    self.current = picture
                    self.lastDecodeMillis = ms
                    self.onChange?(picture)
                }
            }
        }
    }

    private func receiveTarget(_ p: CGPoint) {
        target = p
        guard var picture = current else { return }
        picture.target = p
        current = picture
        onChange?(picture)
    }

    // MARK: - Decoding and naming (any queue)

    /// The JPEG decoded straight to a small image (ImageIO subsamples while decoding).
    static func thumbnail(_ jpeg: Data, maxPixels: Int = AIViewFeed.thumbnailPixels) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// The app's name: given by the Brain, else from its pid, else the owner of the on-screen
    /// window with this exact frame (the Brain captures one window). nil = a whole screen.
    static func appName(given: String?, pid: pid_t?, frame: CGRect) -> String? {
        if let g = given?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty { return g }
        if let p = pid, let name = NSRunningApplication(processIdentifier: p)?.localizedName { return name }
        return windowOwner(of: frame)
    }

    static func windowOwner(of frame: CGRect) -> String? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        for w in list {
            guard (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != me,
                  let bounds = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
            if abs(r.minX - frame.minX) <= 4, abs(r.minY - frame.minY) <= 4,
               abs(r.width - frame.width) <= 8, abs(r.height - frame.height) <= 8 {
                return NSRunningApplication(processIdentifier: pid)?.localizedName
                    ?? (w[kCGWindowOwnerName as String] as? String)
            }
        }
        return nil
    }

    static func rect(_ v: Any?) -> CGRect? {
        var r: CGRect?
        switch v {
        case let c as CGRect: r = c
        case let value as NSValue: r = value.rectValue
        case let d as [String: Any]:
            if let x = (d["x"] as? NSNumber)?.doubleValue, let y = (d["y"] as? NSNumber)?.doubleValue,
               let w = (d["width"] as? NSNumber)?.doubleValue, let h = (d["height"] as? NSNumber)?.doubleValue {
                r = CGRect(x: x, y: y, width: w, height: h)
            }
        case let s as String: r = NSRectFromString(s)
        default: r = nil
        }
        guard let f = r, f.width >= 1, f.height >= 1, f.origin.x.isFinite, f.origin.y.isFinite,
              f.width.isFinite, f.height.isFinite else { return nil }
        return f
    }

    private static func pid(_ v: Any?) -> pid_t? {
        switch v {
        case let p as pid_t: return p > 0 ? p : nil
        case let n as NSNumber: return n.int32Value > 0 ? n.int32Value : nil
        case let i as Int: return i > 0 ? pid_t(truncatingIfNeeded: i) : nil
        default: return nil
        }
    }
}

/// The picture tile: the AI's latest picture aspect-fit in a fixed 160 × 100 pt box (so the HUD
/// keeps its size from turn to turn), 6 pt corners, a one-pixel edge, and the AI cursor's last
/// target as a small accent ring with a centre dot (shape, not colour alone).
/// Motion: a new picture crossfades in 0.12 s (ease-out); with Reduce Motion it swaps at once.
final class AIViewThumbnail: NSView {
    static let size = NSSize(width: 160, height: 100)
    static let radius: CGFloat = 6

    private(set) var picture: AIViewPicture?

    /// Behind the picture where its shape doesn't fill the tile (a tall or very wide window).
    private static let letterbox = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark ? NSColor.white.withAlphaComponent(0.07) : NSColor.black.withAlphaComponent(0.05)
    }

    init() {
        super.init(frame: NSRect(origin: .zero, size: AIViewThumbnail.size))
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: AIViewThumbnail.size.width),
            heightAnchor.constraint(equalToConstant: AIViewThumbnail.size.height),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Clicks fall through to the HUD (it decides what a click does).
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ p: AIViewPicture) {
        let newImage = p.image !== picture?.image
        if newImage, picture != nil, window != nil, !A11y.reduceMotion, let layer = layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.12
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(fade, forKey: "picture")
        }
        picture = p
        setAccessibilityLabel(p.caption)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = bounds
        let r = AIViewThumbnail.radius
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: box, xRadius: r, yRadius: r).addClip()
        AIViewThumbnail.letterbox.setFill()
        box.fill()
        if let p = picture, let ctx = NSGraphicsContext.current?.cgContext {
            let drawn = AIViewThumbnail.fit(CGSize(width: p.image.width, height: p.image.height), in: box)
            ctx.interpolationQuality = .high
            ctx.draw(p.image, in: drawn)
            if let t = p.target, let at = AIViewThumbnail.point(t, frame: p.frame, drawnIn: drawn) {
                drawCursor(at: at)
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        // One device pixel edge for definition on any picture; stronger with Increase Contrast.
        let scale = max(1, window?.backingScaleFactor ?? 2)
        let w = 1 / scale
        let edge = NSBezierPath(roundedRect: box.insetBy(dx: w / 2, dy: w / 2), xRadius: r - w / 2, yRadius: r - w / 2)
        edge.lineWidth = w
        NSColor.labelColor.withAlphaComponent(A11y.increaseContrast ? 0.5 : 0.16).setStroke()
        edge.stroke()
    }

    /// The AI cursor in miniature (same look as the on-screen ring): accent ring and dot, a
    /// white hairline outside it and a soft shadow so it reads on any picture.
    private func drawCursor(at c: NSPoint) {
        let accent = NSColor.controlAccentColor
        let strong = A11y.increaseContrast
        let radius: CGFloat = 4.5
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.shadowBlurRadius = 1.5
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.4)
        shadow.set()
        let ring = NSBezierPath(ovalIn: NSRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2))
        accent.withAlphaComponent(0.25).setFill()
        ring.fill()
        ring.lineWidth = strong ? 2 : 1.5
        accent.setStroke()
        ring.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let outer = radius + (strong ? 1.5 : 1.25)
        let edge = NSBezierPath(ovalIn: NSRect(x: c.x - outer, y: c.y - outer, width: outer * 2, height: outer * 2))
        edge.lineWidth = 0.75
        NSColor.white.withAlphaComponent(strong ? 0.95 : 0.8).setStroke()
        edge.stroke()
        let dot: CGFloat = 1.25
        accent.setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - dot, y: c.y - dot, width: dot * 2, height: dot * 2)).fill()
    }

    /// Aspect-fit, centred, on whole points.
    static func fit(_ image: CGSize, in box: CGRect) -> CGRect {
        guard image.width > 0, image.height > 0 else { return box }
        let s = min(box.width / image.width, box.height / image.height)
        let w = (image.width * s).rounded(), h = (image.height * s).rounded()
        return CGRect(x: (box.midX - w / 2).rounded(), y: (box.midY - h / 2).rounded(), width: w, height: h)
    }

    /// A global point (Quartz, y down) on the drawn picture (view space, y up); nil when outside.
    static func point(_ global: CGPoint, frame: CGRect, drawnIn r: CGRect) -> NSPoint? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        let u = (global.x - frame.minX) / frame.width
        let v = (global.y - frame.minY) / frame.height
        guard u >= 0, u <= 1, v >= 0, v <= 1 else { return nil }
        return NSPoint(x: r.minX + u * r.width, y: r.maxY - v * r.height)
    }
}
