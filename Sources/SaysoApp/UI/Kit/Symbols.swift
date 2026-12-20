// SF Symbols on macOS 11+, small drawn template images on 10.15 (SF Symbols don't exist there).
// One stroke weight and style for every fallback so the set reads as one family.

import AppKit

enum Glyph {
    case waveform, mic, micSlash, brain, hand, gear, check, warning, eye, stop, keyboard, download, info, question

    /// SF Symbol names, newest first; the first that exists on this macOS wins.
    var symbolNames: [String] {
        switch self {
        case .waveform: return ["waveform"]
        case .mic: return ["mic.fill"]
        case .micSlash: return ["mic.slash"]
        case .brain: return ["brain", "brain.head.profile"]
        case .hand: return ["hand.raised"]
        case .gear: return ["gearshape"]
        case .check: return ["checkmark.circle.fill"]
        case .warning: return ["exclamationmark.triangle.fill"]
        case .eye: return ["eye"]
        case .stop: return ["stop.fill"]
        case .keyboard: return ["keyboard"]
        case .download: return ["arrow.down.circle"]
        case .info: return ["info.circle"]
        case .question: return ["questionmark.circle.fill"]
        }
    }
}

enum Symbols {
    private static var cache: [String: NSImage] = [:]

    /// A template image for `glyph` at `pointSize`. Tint it with NSImageView.contentTintColor.
    static func image(_ glyph: Glyph, pointSize: CGFloat, weight: NSFont.Weight = .regular) -> NSImage {
        let key = "\(glyph)-\(pointSize)-\(weight.rawValue)"
        if let c = cache[key] { return c }
        var result: NSImage?
        if #available(macOS 11.0, *) {
            for name in glyph.symbolNames {
                if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
                    let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
                    result = img.withSymbolConfiguration(cfg) ?? img
                    break
                }
            }
        }
        let img = result ?? drawn(glyph, size: pointSize)
        img.isTemplate = true
        cache[key] = img
        return img
    }

    /// The menu-bar icon, one family of three: `waveform` (idle), `waveform.circle` (hands-free:
    /// the mic is open, a ring around the bars), `waveform.circle.fill` (working). 10.15 draws
    /// the bars, a ring around them, or the stop square.
    static func statusIcon(active: Bool, handsFree: Bool = false) -> NSImage {
        let key = "status-\(active)-\(handsFree)"
        if let c = cache[key] { return c }
        var out: NSImage?
        if #available(macOS 11.0, *) {
            let name = active ? "waveform.circle.fill" : (handsFree ? "waveform.circle" : "waveform")
            if let img = NSImage(systemSymbolName: name, accessibilityDescription: "Sayso") {
                let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
                out = img.withSymbolConfiguration(cfg) ?? img
            }
        }
        if out == nil {
            if active {
                out = drawn(.stop, size: 16)
            } else if handsFree {
                let bars = drawn(.waveform, size: 11)
                out = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
                    NSColor.black.set()
                    let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.75, dy: 0.75))
                    ring.lineWidth = 1.3
                    ring.stroke()
                    bars.draw(in: rect.insetBy(dx: 2.5, dy: 2.5))
                    return true
                }
            } else {
                out = drawn(.waveform, size: 16)
            }
        }
        let img = out ?? drawn(.waveform, size: 16)
        img.isTemplate = true
        cache[key] = img
        return img
    }

    // MARK: - 10.15 fallbacks (template drawings, black on clear)

    private static func drawn(_ glyph: Glyph, size: CGFloat) -> NSImage {
        let s = max(10, size)
        let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { rect in
            NSColor.black.set()
            let lw = max(1.2, s / 11)
            switch glyph {
            case .waveform:
                let heights: [CGFloat] = [0.35, 0.7, 1.0, 0.6, 0.3]
                let bw = s / 9
                for (i, h) in heights.enumerated() {
                    let x = rect.minX + bw * 0.5 + CGFloat(i) * bw * 1.75
                    let height = s * 0.8 * h
                    NSBezierPath(roundedRect: NSRect(x: x, y: rect.midY - height / 2, width: bw, height: height),
                                 xRadius: bw / 2, yRadius: bw / 2).fill()
                }
            case .mic, .micSlash:
                let w = s * 0.34, h = s * 0.52
                NSBezierPath(roundedRect: NSRect(x: rect.midX - w / 2, y: rect.minY + s * 0.38, width: w, height: h),
                             xRadius: w / 2, yRadius: w / 2).fill()
                let arc = NSBezierPath()
                arc.appendArc(withCenter: NSPoint(x: rect.midX, y: rect.minY + s * 0.55), radius: s * 0.3,
                              startAngle: 200, endAngle: 340, clockwise: false)
                arc.lineWidth = lw; arc.stroke()
                let stem = NSBezierPath()
                stem.move(to: NSPoint(x: rect.midX, y: rect.minY + s * 0.25))
                stem.line(to: NSPoint(x: rect.midX, y: rect.minY + s * 0.08))
                stem.lineWidth = lw; stem.stroke()
                if glyph == .micSlash {
                    let slash = NSBezierPath()
                    slash.move(to: NSPoint(x: rect.minX + s * 0.15, y: rect.maxY - s * 0.1))
                    slash.line(to: NSPoint(x: rect.maxX - s * 0.15, y: rect.minY + s * 0.1))
                    slash.lineWidth = lw; slash.stroke()
                }
            case .check:
                NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                let p = NSBezierPath()
                p.move(to: NSPoint(x: rect.minX + s * 0.28, y: rect.midY))
                p.line(to: NSPoint(x: rect.minX + s * 0.44, y: rect.minY + s * 0.32))
                p.line(to: NSPoint(x: rect.maxX - s * 0.26, y: rect.maxY - s * 0.32))
                p.lineWidth = lw * 1.4; p.lineCapStyle = .round; p.lineJoinStyle = .round; p.stroke()
            case .warning:
                let t = NSBezierPath()
                t.move(to: NSPoint(x: rect.midX, y: rect.maxY - s * 0.06))
                t.line(to: NSPoint(x: rect.maxX - s * 0.04, y: rect.minY + s * 0.08))
                t.line(to: NSPoint(x: rect.minX + s * 0.04, y: rect.minY + s * 0.08))
                t.close(); t.fill()
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                NSRect(x: rect.midX - lw / 2, y: rect.minY + s * 0.36, width: lw, height: s * 0.32).fill()
                NSRect(x: rect.midX - lw / 2, y: rect.minY + s * 0.2, width: lw, height: lw).fill()
            case .eye:
                let e = NSBezierPath()
                e.move(to: NSPoint(x: rect.minX + s * 0.05, y: rect.midY))
                e.curve(to: NSPoint(x: rect.maxX - s * 0.05, y: rect.midY),
                        controlPoint1: NSPoint(x: rect.minX + s * 0.3, y: rect.maxY - s * 0.1),
                        controlPoint2: NSPoint(x: rect.maxX - s * 0.3, y: rect.maxY - s * 0.1))
                e.curve(to: NSPoint(x: rect.minX + s * 0.05, y: rect.midY),
                        controlPoint1: NSPoint(x: rect.maxX - s * 0.3, y: rect.minY + s * 0.1),
                        controlPoint2: NSPoint(x: rect.minX + s * 0.3, y: rect.minY + s * 0.1))
                e.lineWidth = lw; e.stroke()
                NSBezierPath(ovalIn: NSRect(x: rect.midX - s * 0.14, y: rect.midY - s * 0.14,
                                            width: s * 0.28, height: s * 0.28)).fill()
            case .stop:
                NSBezierPath(roundedRect: rect.insetBy(dx: s * 0.2, dy: s * 0.2), xRadius: s * 0.08, yRadius: s * 0.08).fill()
            case .keyboard:
                let k = NSBezierPath(roundedRect: rect.insetBy(dx: s * 0.06, dy: s * 0.2), xRadius: s * 0.1, yRadius: s * 0.1)
                k.lineWidth = lw; k.stroke()
                NSRect(x: rect.minX + s * 0.3, y: rect.minY + s * 0.32, width: s * 0.4, height: lw).fill()
            case .brain:
                let c = NSBezierPath(roundedRect: rect.insetBy(dx: s * 0.22, dy: s * 0.22), xRadius: s * 0.08, yRadius: s * 0.08)
                c.lineWidth = lw; c.stroke()
                for i in 0..<3 {
                    let o = rect.minX + s * (0.34 + CGFloat(i) * 0.16)
                    NSRect(x: o - lw / 2, y: rect.minY + s * 0.06, width: lw, height: s * 0.14).fill()
                    NSRect(x: o - lw / 2, y: rect.maxY - s * 0.2, width: lw, height: s * 0.14).fill()
                }
            case .hand:
                let sh = NSBezierPath()
                sh.move(to: NSPoint(x: rect.midX, y: rect.maxY - s * 0.06))
                sh.line(to: NSPoint(x: rect.maxX - s * 0.14, y: rect.maxY - s * 0.2))
                sh.curve(to: NSPoint(x: rect.midX, y: rect.minY + s * 0.04),
                         controlPoint1: NSPoint(x: rect.maxX - s * 0.14, y: rect.midY - s * 0.1),
                         controlPoint2: NSPoint(x: rect.midX + s * 0.2, y: rect.minY + s * 0.1))
                sh.curve(to: NSPoint(x: rect.minX + s * 0.14, y: rect.maxY - s * 0.2),
                         controlPoint1: NSPoint(x: rect.midX - s * 0.2, y: rect.minY + s * 0.1),
                         controlPoint2: NSPoint(x: rect.minX + s * 0.14, y: rect.midY - s * 0.1))
                sh.close(); sh.lineWidth = lw; sh.stroke()
            case .gear, .info:
                let o = NSBezierPath(ovalIn: rect.insetBy(dx: s * 0.12, dy: s * 0.12))
                o.lineWidth = lw; o.stroke()
                NSBezierPath(ovalIn: rect.insetBy(dx: s * 0.36, dy: s * 0.36)).fill()
            case .download:
                let o = NSBezierPath(ovalIn: rect.insetBy(dx: s * 0.08, dy: s * 0.08))
                o.lineWidth = lw; o.stroke()
                let a = NSBezierPath()
                a.move(to: NSPoint(x: rect.midX, y: rect.maxY - s * 0.28))
                a.line(to: NSPoint(x: rect.midX, y: rect.minY + s * 0.28))
                a.move(to: NSPoint(x: rect.midX - s * 0.16, y: rect.minY + s * 0.42))
                a.line(to: NSPoint(x: rect.midX, y: rect.minY + s * 0.28))
                a.line(to: NSPoint(x: rect.midX + s * 0.16, y: rect.minY + s * 0.42))
                a.lineWidth = lw; a.lineCapStyle = .round; a.stroke()
            case .question:
                // A filled disc with the question mark cut out: the hook, then the dot.
                NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                let q = NSBezierPath()
                q.move(to: NSPoint(x: rect.midX - s * 0.15, y: rect.minY + s * 0.62))
                q.curve(to: NSPoint(x: rect.midX + s * 0.15, y: rect.minY + s * 0.62),
                        controlPoint1: NSPoint(x: rect.midX - s * 0.15, y: rect.minY + s * 0.82),
                        controlPoint2: NSPoint(x: rect.midX + s * 0.15, y: rect.minY + s * 0.82))
                q.curve(to: NSPoint(x: rect.midX, y: rect.minY + s * 0.40),
                        controlPoint1: NSPoint(x: rect.midX + s * 0.15, y: rect.minY + s * 0.50),
                        controlPoint2: NSPoint(x: rect.midX, y: rect.minY + s * 0.52))
                q.lineWidth = lw * 1.3; q.lineCapStyle = .round; q.lineJoinStyle = .round; q.stroke()
                let d = s * 0.11
                NSBezierPath(ovalIn: NSRect(x: rect.midX - d / 2, y: rect.minY + s * 0.2, width: d, height: d)).fill()
            }
            return true
        }
        return img
    }
}
