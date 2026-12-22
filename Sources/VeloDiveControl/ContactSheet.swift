// `look <folder or pattern> [from]` (22 Dec 2026): up to 26 pictures from a folder, as one picture
// of numbered thumbnails (A-Z) the model sees next turn, with a list of which letter is which file.
// The person: "make sure we feed a grid of 26 images at a time so it doesn't take forever". Before
// this, the only way to see what a picture file shows was Finder's gallery view, one file a turn.
//
// Paths follow ShellGuard's rules for reading: inside the home folder, never hidden or Library
// folders. Only pictures are shown (png, jpg, jpeg, heic, gif, webp, tiff, bmp).

import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers
import VeloDiveShared

public enum ContactSheet {
    public static let perSheet = 26
    /// Columns and pixels per thumbnail cell (the label sits under the picture). Fewer pictures get
    /// bigger cells, so the words on a receipt or a page can be read; the sheet stays ~1440 wide.
    static func grid(_ count: Int) -> (columns: Int, tile: Int) {
        switch count {
        case ...2: return (2, 720)
        case ...6: return (3, 480)
        case ...12: return (4, 360)
        default: return (6, 240)
        }
    }
    static let label = 30
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tif", "tiff", "bmp"]

    public struct Sheet {
        public let jpeg: Data
        public let legend: String     // "A = Screenshot … .png" lines, plus what comes next
        public let shown: Int
        public let total: Int
    }

    /// The pictures `spec` names, sorted by name: a folder (its pictures), or a pattern with *.
    /// nil + why when the path isn't allowed or nothing matches.
    public static func files(_ spec: String) -> (files: [String], problem: String?) {
        let home = NSHomeDirectory()
        var p = spec.trimmingCharacters(in: .whitespaces)
        for v in ["${HOME}", "$HOME"] where p == v || p.hasPrefix(v + "/") { p = home + p.dropFirst(v.count) }
        if p == "~" || p.hasPrefix("~/") { p = home + p.dropFirst() }
        p = p.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "'", with: "")
        if !p.hasPrefix("/") { p = home + "/Desktop/" + p }
        let std = (p as NSString).standardizingPath
        guard std == home || std.hasPrefix(home + "/") else { return ([], "look shows pictures inside your home folder only") }
        let rel = std.dropFirst(home.count).split(separator: "/")
        if rel.contains(where: { $0.hasPrefix(".") }) || rel.first == "Library" {
            return ([], "look doesn't open hidden or Library folders")
        }
        var isDir: ObjCBool = false
        var found: [String] = []
        if !std.contains("*"), FileManager.default.fileExists(atPath: std, isDirectory: &isDir), isDir.boolValue {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: std)) ?? []
            found = names.filter { !$0.hasPrefix(".") }.map { std + "/" + $0 }
        } else if std.contains("*") {
            var g = glob_t()
            defer { globfree(&g) }
            if glob(std, 0, nil, &g) == 0 {
                for i in 0..<Int(g.gl_pathc) { if let c = g.gl_pathv[i] { found.append(String(cString: c)) } }
            }
        } else if FileManager.default.fileExists(atPath: std) {
            found = [std]
        }
        let pictures = found.filter { imageExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted { ($0 as NSString).lastPathComponent.localizedStandardCompare(($1 as NSString).lastPathComponent) == .orderedAscending }
        if pictures.isEmpty { return ([], found.isEmpty ? "nothing is at \(spec)" : "no pictures at \(spec)") }
        return (pictures, nil)
    }

    /// Up to 26 of `spec`'s pictures, starting at `from` (1 = the first), as one JPEG.
    public static func make(_ spec: String, from: Int = 1) -> (Sheet?, String?) {
        let (all, problem) = files(spec)
        if let problem = problem { return (nil, problem) }
        let start = max(0, from - 1)
        guard start < all.count else { return (nil, "there are only \(all.count) pictures at \(spec)") }
        let page = Array(all[start..<min(all.count, start + perSheet)])
        let (columns, tile) = grid(page.count)
        let rows = (page.count + columns - 1) / columns
        let cellH = tile + label
        let w = columns * tile, h = rows * cellH
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            return (nil, "the picture couldn't be made")
        }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        var legend: [String] = []
        for (i, path) in page.enumerated() {
            let col = i % columns, row = i / columns
            // CoreGraphics counts y from the bottom.
            let cellX = col * tile, cellTop = h - row * cellH
            let box = CGRect(x: cellX + 6, y: cellTop - tile + 6, width: tile - 12, height: tile - 12)
            if let img = thumbnail(path, max: tile) {
                let s = min(box.width / CGFloat(img.width), box.height / CGFloat(img.height))
                let dw = CGFloat(img.width) * s, dh = CGFloat(img.height) * s
                ctx.draw(img, in: CGRect(x: box.midX - dw / 2, y: box.midY - dh / 2, width: dw, height: dh))
            }
            ctx.setStrokeColor(CGColor(gray: 0.82, alpha: 1))
            ctx.stroke(CGRect(x: cellX, y: cellTop - cellH, width: tile, height: cellH))
            drawLabel(ctx, String(letters[i]), at: CGPoint(x: cellX + tile / 2, y: cellTop - tile - label / 2))
            legend.append("\(letters[i]) = \((path as NSString).lastPathComponent)")
        }
        guard let cg = ctx.makeImage() else { return (nil, "the picture couldn't be made") }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.72]) else {
            return (nil, "the picture couldn't be made")
        }
        let end = start + page.count
        var text = "Pictures \(start + 1)-\(end) of \(all.count) at \(spec), lettered under each thumbnail:\n" + legend.joined(separator: "\n")
        if end < all.count { text += "\nThe next \(min(perSheet, all.count - end)): look \"\(spec)\" \(end + 1)" }
        return (Sheet(jpeg: jpeg, legend: text, shown: page.count, total: all.count), nil)
    }

    static func thumbnail(_ path: String, max: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: max]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    static func drawLabel(_ ctx: CGContext, _ text: String, at center: CGPoint) {
        let font = NSFont.boldSystemFont(ofSize: 22)
        let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black])
        let line = CTLineCreateWithAttributedString(attr)
        let b = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        ctx.saveGState()
        ctx.setFillColor(CGColor(red: 1, green: 0.92, blue: 0.3, alpha: 1))
        let pad: CGFloat = 6
        ctx.fill(CGRect(x: center.x - b.width / 2 - pad, y: center.y - b.height / 2 - pad / 2, width: b.width + pad * 2, height: b.height + pad))
        ctx.textPosition = CGPoint(x: center.x - b.width / 2, y: center.y - b.height / 2 + 2)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
