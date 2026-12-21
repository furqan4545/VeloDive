// The 5-second watch (21 Dec 2026, the user: "feed it 2 frames a second for 5 seconds"). After an
// action, or when the model writes `watch 5`, a picture of the app is kept every half second; the
// Brain asks for them as ONE picture (a numbered grid, 5 across) when one picture after an action
// can't show what happened: a drawing, a video, a page that keeps moving, an action that seems to
// do nothing. Pictures come from the live stream's newest frame when it runs, else a quick window
// capture; they are kept small (720 px) and only in memory, for 20 seconds at most.

import AppKit
import CoreGraphics
import CoreText
import ImageIO
import VeloDiveShared

final class FrameRecorder: ScreenWatching {
    static let shared = FrameRecorder()

    /// Set by ControlModule.makeScreenReader().
    weak var reader: ScreenReading?

    private struct Frame { let at: Double; let image: CGImage; let luma: LumaGrid?; let changed: Bool }

    private let queue = DispatchQueue(label: "velodive.control.watch", qos: .utility)
    private var frames: [Frame] = []        // on `queue`
    private var pid: pid_t?                 // on `queue`
    private var timer: DispatchSourceTimer? // on `queue`
    private var inFlight = false            // on `queue`
    private let lock = NSLock()
    private var ends: Double = 0            // under `lock`

    static let interval = 500.0             // ms: two pictures a second
    static let keepMillis = 20_000.0
    static let edge = 720

    var watchEnds: Double {
        lock.lock(); defer { lock.unlock() }
        return ends > nowMillis() ? ends : 0
    }

    func watch(pid: pid_t?, seconds: Double) {
        let s = max(1, min(8, seconds.isFinite ? seconds : 5))
        let until = nowMillis() + s * 1000
        lock.lock(); ends = until; lock.unlock()
        queue.async {
            self.pid = pid
            guard self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(Int(FrameRecorder.interval)), leeway: .milliseconds(20))
            t.setEventHandler { [weak self] in self?.tick() }
            self.timer = t
            t.resume()
        }
    }

    /// One picture, on `queue`. Never through windowScreenshot: a 720 px request there would move
    /// the live stream to that size, and the next turn's picture would move it back.
    private func tick() {
        lock.lock(); let until = ends; lock.unlock()
        if nowMillis() > until + 60 {
            timer?.cancel(); timer = nil
            return
        }
        guard !inFlight, ScreenCapture.screenRecordingAllowed() else { return }
        let at = nowMillis()
        // 1. The live stream's newest frame (the whole display, or the app), when it is current.
        if let f = LiveStream.newestFrame(), at - f.currentAsOf < 700, let img = f.copyImage() {
            add(FrameRecorder.scaled(img), at: at)
            return
        }
        // 2. A quick window capture of the app (CGWindowList, ~10 ms), without touching the stream.
        if let p = pid ?? RunningApps.frontmostPID(), p > 0,
           let plan = ScreenCapture.windowPlan(pid: p, maxLongEdge: FrameRecorder.edge),
           let img = ScreenCapture.captureWindowsLegacy(plan) {
            add(FrameRecorder.scaled(img), at: at)
            return
        }
        // 3. A plain screen capture.
        guard let reader = reader else { return }
        inFlight = true
        reader.screenshot(region: nil, maxLongEdge: FrameRecorder.edge) { [weak self] shot in
            self?.queue.async {
                self?.inFlight = false
                guard let s = shot, let src = CGImageSourceCreateWithData(s.jpeg as CFData, nil),
                      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
                self?.add(img, at: at)
            }
        }
    }

    /// The picture at most `edge` px on its long side.
    private static func scaled(_ img: CGImage) -> CGImage {
        let long = max(img.width, img.height)
        guard long > edge else { return img }
        let k = Double(edge) / Double(long)
        let w = max(1, Int(Double(img.width) * k)), h = max(1, Int(Double(img.height) * k))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return img }
        ctx.interpolationQuality = .medium
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? img
    }

    private func add(_ img: CGImage, at: Double) {
        let luma = LumaGrid(img, columns: 96)
        var changed = false
        if let prev = frames.last {
            if let a = prev.luma, let b = luma { changed = !a.matches(b) } else { changed = true }
        }
        frames.append(Frame(at: at, image: img, luma: luma, changed: changed))
        let oldest = nowMillis() - FrameRecorder.keepMillis
        frames.removeAll { $0.at < oldest }
        if frames.count > 40 { frames.removeFirst(frames.count - 40) }
    }

    func motion(since: Double) -> (frames: Int, changes: Int, lastChanged: Bool) {
        return queue.sync {
            let f = frames.filter { $0.at >= since - 100 }
            // The first picture's "changed" compares with one from before `since`: not counted.
            let changes = f.dropFirst().filter { $0.changed }.count
            return (f.count, changes, f.count >= 2 ? (f.last?.changed ?? false) : false)
        }
    }

    func grid(since: Double) -> WatchGrid? {
        let picked: [Frame] = queue.sync { frames.filter { $0.at >= since - 100 } }
        guard picked.count >= 2 else { return nil }
        let chosen = FrameRecorder.evenly(picked, max: 10)
        let changes = chosen.dropFirst().filter { $0.changed }.count
        guard let jpeg = FrameRecorder.compose(chosen.map { ($0.image, ($0.at - chosen[0].at) / 1000) }) else { return nil }
        let secs = ((chosen.last?.at ?? 0) - chosen[0].at) / 1000
        return WatchGrid(jpeg: jpeg, frames: chosen.count, seconds: secs, changes: changes)
    }

    /// At most `max` items, first and last kept, the rest spread evenly.
    private static func evenly<T>(_ a: [T], max m: Int) -> [T] {
        guard a.count > m else { return a }
        return (0..<m).map { i in a[Int((Double(i) * Double(a.count - 1) / Double(m - 1)).rounded())] }
    }

    /// 5 across (fewer when there are fewer pictures), each picture with its number and time in a
    /// badge at the top left, on a dark ground, 8 px apart.
    static func compose(_ items: [(CGImage, Double)]) -> Data? {
        guard let first = items.first?.0 else { return nil }
        let cols = min(5, items.count), rows = Int(ceil(Double(items.count) / Double(cols)))
        let tileW = 380
        let tileH = max(120, min(380, Int(Double(tileW) * Double(first.height) / Double(max(1, first.width)))))
        let gap = 8
        let w = cols * tileW + (cols + 1) * gap, h = rows * tileH + (rows + 1) * gap
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        let font = CTFontCreateWithName("SFProText-Semibold" as CFString, 17, nil)
        for (i, item) in items.enumerated() {
            let col = i % cols, row = i / cols
            // CoreGraphics counts y from the bottom: row 0 is the top row.
            let x = gap + col * (tileW + gap)
            let y = h - gap - (row + 1) * tileH - row * gap
            let rect = CGRect(x: x, y: y, width: tileW, height: tileH)
            // Fit the picture inside the tile, keeping its shape.
            let iw = Double(item.0.width), ih = Double(item.0.height)
            let scale = min(Double(tileW) / iw, Double(tileH) / ih)
            let dw = iw * scale, dh = ih * scale
            let draw = CGRect(x: Double(x) + (Double(tileW) - dw) / 2, y: Double(y) + (Double(tileH) - dh) / 2, width: dw, height: dh)
            ctx.saveGState()
            ctx.clip(to: rect)
            ctx.draw(item.0, in: draw)
            ctx.restoreGState()
            // Badge: "3 · 1.0 s"
            let text = "\(i + 1) · \(String(format: "%.1f", item.1)) s"
            let attr = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
            ])
            let line = CTLineCreateWithAttributedString(attr)
            let tw = CTLineGetTypographicBounds(line, nil, nil, nil)
            let badge = CGRect(x: Double(x) + 6, y: Double(y + tileH) - 6 - 26, width: tw + 16, height: 26)
            ctx.setFillColor(CGColor(red: 0.05, green: 0.15, blue: 0.27, alpha: 0.88))
            ctx.addPath(CGPath(roundedRect: badge, cornerWidth: 7, cornerHeight: 7, transform: nil))
            ctx.fillPath()
            ctx.textPosition = CGPoint(x: badge.minX + 8, y: badge.minY + 8)
            CTLineDraw(line, ctx)
        }
        guard let out = ctx.makeImage() else { return nil }
        return ScreenCapture.encodeJPEG(out, quality: 0.78)
    }
}
