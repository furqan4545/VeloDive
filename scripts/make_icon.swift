#!/usr/bin/env swift
// Draws Sayso's app icon and packs it into an .icns with iconutil.
//
//   swift scripts/make_icon.swift [output.icns] [--preview preview.png]
//
// Default output: Resources/AppIcon.icns (run from the project root).
//
// Design: five rounded sound-wave bars, white, on a calm teal squircle. Voice in, action out;
// the same shape as the menu-bar icon (SF Symbol "waveform"), so the two read as one app.
// Geometry follows the macOS app icon grid: a 1024 px canvas, an 824 px body centred with a
// 100 px margin, continuous ("squircle") corners with a 185.4 px radius, a soft shadow below.
// Small sizes (16 and 32 px) get three thicker bars so they stay crisp.
// Only CoreGraphics + ImageIO: no AppKit, no text, no fonts.

import Foundation
import CoreGraphics
import ImageIO

// MARK: - Arguments

var outPath = "Resources/AppIcon.icns"
var previewPath: String?
do {
    var args = Array(CommandLine.arguments.dropFirst())
    while !args.isEmpty {
        let a = args.removeFirst()
        if a == "--preview", !args.isEmpty { previewPath = args.removeFirst() }
        else if a == "-h" || a == "--help" {
            print("usage: swift scripts/make_icon.swift [output.icns] [--preview preview.png]")
            exit(0)
        } else { outPath = a }
    }
}

// MARK: - Colours (sRGB)

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    return CGColor(colorSpace: sRGB, components: [
        CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255,
        CGFloat(hex & 0xFF) / 255, alpha,
    ])!
}

let backgroundTop = rgb(0x2BB3A0)     // calm teal
let backgroundBottom = rgb(0x0F6C70)  // deeper teal-ink
let barColor: UInt32 = 0xFFFFFF

// MARK: - Shapes

/// A rounded rectangle with continuous (curvature-matched) corners, like the system's
/// app-icon mask. Corner curve constants from the widely published reconstruction of
/// Apple's continuous corner (PaintCode, "The Corner"); mirrored so every corner is symmetric.
/// Works in a y-down space: corners are walked clockwise from the top edge.
func continuousRoundedRect(_ rect: CGRect, radius: CGFloat) -> CGPath {
    let k: CGFloat = 1.52866483
    let r = min(radius, min(rect.width, rect.height) / 2 / k)
    // One corner, in local units of r: (a = distance along the edge we arrive on,
    // b = distance in from that edge). Starts on the incoming edge, ends on the next edge.
    typealias P = (CGFloat, CGFloat)
    let start: P = (k, 0)
    let segments: [(to: P, c1: P?, c2: P?)] = [
        ((0.66993427, 0.06549600), (1.08849323, 0), (0.86840689, 0)),
        ((0.63149399, 0.07491100), nil, nil),
        ((0.07491100, 0.63149399), (0.37282392, 0.16905899), (0.16905899, 0.37282392)),
        ((0.06549600, 0.66993427), nil, nil),
        ((0, k), (0, 0.86840689), (0, 1.08849323)),
    ]
    // Maps a local corner point to the canvas for each corner, clockwise in y-down space.
    let corners: [(P) -> CGPoint] = [
        { p in CGPoint(x: rect.maxX - p.0 * r, y: rect.minY + p.1 * r) },  // top-right
        { p in CGPoint(x: rect.maxX - p.1 * r, y: rect.maxY - p.0 * r) },  // bottom-right
        { p in CGPoint(x: rect.minX + p.0 * r, y: rect.maxY - p.1 * r) },  // bottom-left
        { p in CGPoint(x: rect.minX + p.1 * r, y: rect.minY + p.0 * r) },  // top-left
    ]
    let path = CGMutablePath()
    for (i, map) in corners.enumerated() {
        if i == 0 { path.move(to: map(start)) } else { path.addLine(to: map(start)) }
        for s in segments {
            if let c1 = s.c1, let c2 = s.c2 {
                path.addCurve(to: map(s.to), control1: map(c1), control2: map(c2))
            } else {
                path.addLine(to: map(s.to))
            }
        }
    }
    path.closeSubpath()
    return path
}

// MARK: - Drawing

/// Renders the icon at `px` × `px` pixels.
func drawIcon(px: Int) -> CGImage {
    let s = CGFloat(px)
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    // Work in a y-down, 1024-unit canvas so every number below matches the icon grid.
    ctx.translateBy(x: 0, y: s)
    ctx.scaleBy(x: s / 1024, y: -s / 1024)

    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = continuousRoundedRect(body, radius: 185.4)

    // Soft shadow under the body (y-down space: positive y offset is downward on screen,
    // but CG shadow offsets ignore the CTM flip, so a negative height means "down").
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * s / 1024), blur: 22 * s / 1024,
                  color: rgb(0x000000, 0.28))
    ctx.addPath(squircle)
    ctx.setFillColor(backgroundBottom)
    ctx.fillPath()
    ctx.restoreGState()

    // Background: a quiet top-to-bottom gradient inside the squircle.
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: sRGB, colors: [backgroundTop, backgroundBottom] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: body.minY),
                           end: CGPoint(x: 512, y: body.maxY), options: [])

    // Sound-wave bars: (height as a fraction of the body, opacity). Opacity steps give depth
    // without painted effects; the system adds its own lighting on newer macOS.
    let small = px <= 32
    let bars: [(CGFloat, CGFloat)] = small
        ? [(0.36, 0.85), (0.66, 1.0), (0.44, 0.85)]
        : [(0.26, 0.72), (0.48, 0.88), (0.64, 1.0), (0.42, 0.88), (0.30, 0.72)]
    let barWidth: CGFloat = small ? 128 : 72
    let gap: CGFloat = small ? 72 : 46
    let total = CGFloat(bars.count) * barWidth + CGFloat(bars.count - 1) * gap
    var x = 512 - total / 2
    for (height, alpha) in bars {
        let h = height * body.height
        let bar = CGRect(x: x, y: 512 - h / 2, width: barWidth, height: h)
        ctx.addPath(CGPath(roundedRect: bar, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2,
                           transform: nil))
        ctx.setFillColor(rgb(barColor, alpha))
        ctx.fillPath()
        x += barWidth + gap
    }

    // A hairline inner edge keeps the shape defined on light and dark desktops. The stroke is
    // centred on the path and clipped, so only its inner half shows (4 units at 1024 px).
    // Skipped at 16/32 px, where it would read as a bright rim instead of an edge.
    if !small {
        ctx.addPath(squircle)
        ctx.setStrokeColor(rgb(0xFFFFFF, 0.12))
        ctx.setLineWidth(max(8, 2 * 1024 / s))
        ctx.strokePath()
    }
    ctx.restoreGState()

    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
    // "public.png" literal: kUTTypePNG is deprecated and UTType needs macOS 11.
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw NSError(domain: "make_icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "can't write \(url.path)"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "make_icon", code: 2, userInfo: [NSLocalizedDescriptionKey: "can't finish \(url.path)"])
    }
}

// MARK: - Iconset → icns

let fm = FileManager.default
let iconset = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("SaysoIcon-\(ProcessInfo.processInfo.processIdentifier).iconset", isDirectory: true)
try? fm.removeItem(at: iconset)
do {
    try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
    // iconutil wants icon_<pt>x<pt>.png and icon_<pt>x<pt>@2x.png for 16, 32, 128, 256, 512 pt.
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
    try iconutil.run()
    iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else {
        fputs("make_icon: iconutil failed (status \(iconutil.terminationStatus))\n", stderr)
        exit(1)
    }
    if let preview = previewPath {
        try writePNG(drawIcon(px: 1024), to: URL(fileURLWithPath: preview))
    }
    try? fm.removeItem(at: iconset)
    print("make_icon: wrote \(out.path)")
} catch {
    try? fm.removeItem(at: iconset)
    fputs("make_icon: \(error.localizedDescription)\n", stderr)
    exit(1)
}
