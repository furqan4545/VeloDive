#!/usr/bin/env swift
// Draws VeloDive's app icon and packs it into an .icns with iconutil.
//
//   swift scripts/make_icon.swift [output.icns] [--preview preview.png] [--sheet sheet.png]
//
// Default output: Resources/AppIcon.icns (run from the project root).
//
// Design ("Sky gradient", chosen 21 Dec 2026 from 30 versions): a V made of two sharp blades,
// the left one longer, filled with the winter sky (#72B5EC into dusk #BDB6D3), on a snow-white
// body (#FBF9FB to #F7F6F3). Palette: sky #72B5EC, ice #94C2DE, snow #FBF9FB, frost #F7F6F3,
// dusk #BDB6D3. Geometry follows the macOS app icon grid: a 1024 px canvas, an 824 px body
// centred with a 100 px margin, continuous ("squircle") corners with a 185.4 px radius, a soft
// shadow below. 16 and 32 px get wider blades and no shadow so the tips stay visible.
// Only CoreGraphics + ImageIO: no AppKit, no text, no fonts.

import Foundation
import CoreGraphics
import ImageIO

var outPath = "Resources/AppIcon.icns"
var previewPath: String?
var sheetPath: String?
do {
    var args = Array(CommandLine.arguments.dropFirst())
    while !args.isEmpty {
        let a = args.removeFirst()
        if a == "--preview", !args.isEmpty { previewPath = args.removeFirst() }
        else if a == "--sheet", !args.isEmpty { sheetPath = args.removeFirst() }
        else if a == "-h" || a == "--help" {
            print("usage: swift scripts/make_icon.swift [output.icns] [--preview preview.png] [--sheet sheet.png]")
            exit(0)
        } else { outPath = a }
    }
}

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: sRGB, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255,
                                           CGFloat(hex & 0xFF) / 255, a])!
}
let sky: UInt32 = 0x72B5EC, ice: UInt32 = 0x94C2DE, snow: UInt32 = 0xFBF9FB, frost: UInt32 = 0xF7F6F3, dusk: UInt32 = 0xBDB6D3

func squircle(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    let k: CGFloat = 1.52866483
    let r = min(radius, min(rect.width, rect.height) / 2 / k)
    typealias P = (CGFloat, CGFloat)
    let start: P = (k, 0)
    let seg: [(to: P, c1: P?, c2: P?)] = [
        ((0.66993427, 0.06549600), (1.08849323, 0), (0.86840689, 0)), ((0.63149399, 0.07491100), nil, nil),
        ((0.07491100, 0.63149399), (0.37282392, 0.16905899), (0.16905899, 0.37282392)), ((0.06549600, 0.66993427), nil, nil),
        ((0, k), (0, 0.86840689), (0, 1.08849323)),
    ]
    let corners: [(P) -> CGPoint] = [
        { p in CGPoint(x: rect.maxX - p.0 * r, y: rect.minY + p.1 * r) }, { p in CGPoint(x: rect.maxX - p.1 * r, y: rect.maxY - p.0 * r) },
        { p in CGPoint(x: rect.minX + p.0 * r, y: rect.maxY - p.1 * r) }, { p in CGPoint(x: rect.minX + p.1 * r, y: rect.minY + p.0 * r) },
    ]
    let path = CGMutablePath()
    for (i, map) in corners.enumerated() {
        if i == 0 { path.move(to: map(start)) } else { path.addLine(to: map(start)) }
        for s in seg { if let a = s.c1, let b = s.c2 { path.addCurve(to: map(s.to), control1: map(a), control2: map(b)) } else { path.addLine(to: map(s.to)) } }
    }
    path.closeSubpath()
    return path
}

let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = squircle(body, 185.4)

/// A V centre-line: tips at (512±dx, top), point at (512, bottom).
func vLine(dx: CGFloat, top: CGFloat, bottom: CGFloat, cx: CGFloat = 512) -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: cx - dx, y: top)); p.addLine(to: CGPoint(x: cx, y: bottom)); p.addLine(to: CGPoint(x: cx + dx, y: top))
    return p
}
func stroked(_ p: CGPath, _ w: CGFloat, round: Bool = true) -> CGPath {
    p.copy(strokingWithWidth: w, lineCap: round ? .round : .butt, lineJoin: round ? .round : .miter, miterLimit: 20)
}
/// A flat geometric V with level-cut tops and a sharp point (filled polygon).
func flatV(dx: CGFloat, top: CGFloat, bottom: CGFloat, arm: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let notchY = bottom - arm * 1.9
    p.move(to: CGPoint(x: 512 - dx - arm / 2, y: top))
    p.addLine(to: CGPoint(x: 512 - dx + arm / 2, y: top))
    p.addLine(to: CGPoint(x: 512, y: notchY))
    p.addLine(to: CGPoint(x: 512 + dx - arm / 2, y: top))
    p.addLine(to: CGPoint(x: 512 + dx + arm / 2, y: top))
    p.addLine(to: CGPoint(x: 512, y: bottom))
    p.closeSubpath()
    return p
}

func linear(_ ctx: CGContext, _ colors: [UInt32], from: CGPoint, to: CGPoint, alpha: CGFloat = 1) {
    let g = CGGradient(colorsSpace: sRGB, colors: colors.map { rgb($0, alpha) } as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}
func fill(_ ctx: CGContext, _ path: CGPath, _ color: CGColor) { ctx.addPath(path); ctx.setFillColor(color); ctx.fillPath() }
func fillGradient(_ ctx: CGContext, _ path: CGPath, _ colors: [UInt32], from: CGPoint, to: CGPoint) {
    ctx.saveGState(); ctx.addPath(path); ctx.clip(); linear(ctx, colors, from: from, to: to); ctx.restoreGState()
}
/// Soft shadow under a shape (y-down canvas: positive offset = down).
func softShadow(_ ctx: CGContext, _ unit: CGFloat, _ draw: () -> Void, alpha: CGFloat = 0.18) {
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * unit), blur: 24 * unit, color: rgb(0x2A3A55, alpha))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil); draw(); ctx.endTransparencyLayer()
    ctx.restoreGState()
}


struct Blade { var base: CGPoint; var tip: CGPoint; var width: CGFloat; var lean: CGFloat }
/// A blade from base to tip: two curves bulging to each side (sharp at both ends). `lean`
/// (-1...1) moves the widest point toward the base (+) or the tip (-) and bends it like a swoosh.
func bladePath(_ b: Blade, oneSided: Bool = false) -> CGPath {
    let dx = b.tip.x - b.base.x, dy = b.tip.y - b.base.y
    let len = (dx * dx + dy * dy).squareRoot()
    let n = CGPoint(x: -dy / len, y: dx / len)            // normal
    func at(_ t: CGFloat, _ off: CGFloat) -> CGPoint {
        CGPoint(x: b.base.x + dx * t + n.x * off, y: b.base.y + dy * t + n.y * off)
    }
    let t1 = 0.30 + 0.12 * b.lean, t2 = 0.72 + 0.10 * b.lean
    let p = CGMutablePath()
    p.move(to: b.base)
    p.addCurve(to: b.tip, control1: at(t1, b.width * 1.05), control2: at(t2, b.width * 0.95))
    if oneSided {
        p.addLine(to: b.base)
    } else {
        p.addCurve(to: b.base, control1: at(t2 - 0.08, -b.width * 0.55), control2: at(t1 - 0.06, -b.width * 0.60))
    }
    p.closeSubpath()
    return p
}
/// Fills a blade in two facets split along its spine (base -> tip): `a` on the bulging side, `b` on the other.
func facetBlade(_ ctx: CGContext, _ b: Blade, _ a: CGColor, _ c: CGColor, oneSided: Bool = false) {
    let path = bladePath(b, oneSided: oneSided)
    ctx.saveGState(); ctx.addPath(path); ctx.clip()
    ctx.setFillColor(c); ctx.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    let dx = b.tip.x - b.base.x, dy = b.tip.y - b.base.y
    let half = CGMutablePath()   // the half-plane on the bulging side of the spine
    let far: CGFloat = 3000
    let len = (dx * dx + dy * dy).squareRoot(); let n = CGPoint(x: -dy / len * far, y: dx / len * far)
    half.move(to: CGPoint(x: b.base.x - dx * 2, y: b.base.y - dy * 2))
    half.addLine(to: CGPoint(x: b.tip.x + dx * 2, y: b.tip.y + dy * 2))
    half.addLine(to: CGPoint(x: b.tip.x + dx * 2 + n.x, y: b.tip.y + dy * 2 + n.y))
    half.addLine(to: CGPoint(x: b.base.x - dx * 2 + n.x, y: b.base.y - dy * 2 + n.y))
    half.closeSubpath()
    ctx.addPath(half); ctx.setFillColor(a); ctx.fillPath()
    ctx.restoreGState()
}
func gradBlade(_ ctx: CGContext, _ b: Blade, _ colors: [UInt32], oneSided: Bool = false) {
    fillGradient(ctx, bladePath(b, oneSided: oneSided), colors, from: b.tip, to: b.base)
}
// The pair: the left blade sweeps from the bottom up to the top left; the right one, shorter,
// starts a little higher and points to the top right. Their bases nearly meet: the V's point.
let L = Blade(base: CGPoint(x: 506, y: 796), tip: CGPoint(x: 278, y: 214), width: 156, lean: 0.2)
let R = Blade(base: CGPoint(x: 566, y: 742), tip: CGPoint(x: 764, y: 330), width: 124, lean: 0.1)
// The right blade bulges outward too (mirror the normal by swapping ends of the spine).
let Rm = Blade(base: R.tip, tip: R.base, width: R.width, lean: -R.lean)


/// The two blades for a size: wider at 16/32 px so the sharp tips don't disappear.
func pair(small: Bool) -> (Blade, Blade) {
    let k: CGFloat = small ? 1.3 : 1
    let l = Blade(base: L.base, tip: L.tip, width: L.width * k, lean: L.lean)
    let r = Blade(base: Rm.base, tip: Rm.tip, width: Rm.width * k, lean: Rm.lean)
    return (l, r)
}

func drawIcon(px: Int) -> CGImage {
    let s = CGFloat(px)
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.translateBy(x: 0, y: s); ctx.scaleBy(x: s / 1024, y: -s / 1024)
    let unit = s / 1024
    let small = px <= 32
    // Body with its shadow, then the snow-white fill.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * unit), blur: 22 * unit, color: rgb(0x000000, 0.22))
    fill(ctx, shape, rgb(frost)); ctx.restoreGState()
    ctx.saveGState(); ctx.addPath(shape); ctx.clip()
    fillGradient(ctx, shape, [snow, frost], from: CGPoint(x: 512, y: 100), to: CGPoint(x: 512, y: 924))
    let (l, r) = pair(small: small)
    if small {
        gradBlade(ctx, l, [sky, dusk]); gradBlade(ctx, r, [dusk, ice])
    } else {
        softShadow(ctx, unit, { gradBlade(ctx, l, [sky, dusk]); gradBlade(ctx, r, [dusk, ice]) }, alpha: 0.12)
    }
    ctx.restoreGState()
    // A hairline edge so the white body holds its shape on a light desktop.
    if !small { ctx.addPath(shape); ctx.setStrokeColor(rgb(0x2A3A55, 0.10)); ctx.setLineWidth(max(6, 2 * 1024 / s)); ctx.strokePath() }
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw NSError(domain: "make_icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "can't write \(url.path)"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "make_icon", code: 2, userInfo: [NSLocalizedDescriptionKey: "can't finish \(url.path)"])
    }
}

/// 512, 128, 64, 32, 16 px, then 32 and 16 at 4x nearest-neighbour, on light and dark.
func drawSheet() -> CGImage {
    let pad = 48, gap = 40
    let items: [(px: Int, scale: Int)] = [(512, 1), (128, 1), (64, 1), (32, 1), (16, 1), (32, 4), (16, 4)]
    let width = pad * 2 + items.map { $0.px * $0.scale }.reduce(0, +) + gap * (items.count - 1)
    let rowH = 512 + pad * 2, height = rowH * 2
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let images = Dictionary(uniqueKeysWithValues: [512, 128, 64, 32, 16].map { ($0, drawIcon(px: $0)) })
    for (row, bg) in [(0, UInt32(0xECECEC)), (1, UInt32(0x1E1E1E))] {
        let y0 = height - (row + 1) * rowH
        ctx.setFillColor(rgb(bg)); ctx.fill(CGRect(x: 0, y: y0, width: width, height: rowH))
        var x = pad
        for item in items {
            let size = item.px * item.scale
            ctx.interpolationQuality = item.scale == 1 ? .high : .none
            ctx.draw(images[item.px]!, in: CGRect(x: x, y: y0 + pad, width: size, height: size))
            x += size + gap
        }
    }
    return ctx.makeImage()!
}

let fm = FileManager.default
let iconset = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("VeloDiveIcon-\(ProcessInfo.processInfo.processIdentifier).iconset", isDirectory: true)
try? fm.removeItem(at: iconset)
do {
    try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
    for pt in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let name = "icon_\(pt)x\(pt)" + (scale == 2 ? "@2x" : "") + ".png"
            try writePNG(drawIcon(px: pt * scale), to: iconset.appendingPathComponent(name))
        }
    }
    let out = URL(fileURLWithPath: outPath)
    try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", iconset.path, "-o", out.path]
    try iconutil.run(); iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else { fputs("make_icon: iconutil failed\n", stderr); exit(1) }
    if let p = previewPath { try writePNG(drawIcon(px: 1024), to: URL(fileURLWithPath: p)) }
    if let p = sheetPath { try writePNG(drawSheet(), to: URL(fileURLWithPath: p)) }
    try? fm.removeItem(at: iconset)
    print("make_icon: wrote \(out.path)")
} catch {
    try? fm.removeItem(at: iconset)
    fputs("make_icon: \(error.localizedDescription)\n", stderr)
    exit(1)
}
