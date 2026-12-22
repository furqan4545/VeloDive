// "Did anything on the screen change?" for whole-screen turns. The element list only covers the app
// in front, so a click in the menu bar, the Dock or another app's window changes none of its
// elements, and the model was told "No visible change after click …" when the Wi-Fi panel had
// opened. That pushed GUI-Owl to click again (open, close, open). Now, on the whole screen, an
// element list that didn't change is only reported as "no change" when the screen didn't change
// either.
//
// Who answers, in order:
//  1. Control's live view of the screen (it diffs every frame of the whole display), through
//     ScreenChangeSensing: wired with BrainModule.makeAgent(…, changes:), or the screen reader or
//     the settler conforming to it. Until Control has such a signal, nothing conforms, and:
//  2. The Brain compares the picture the step was planned on with the next turn's picture
//     (PictureChange: two 96×60 grayscale thumbnails, ~3 ms each, off the main thread).
// The repeat guard (same commands three turns in a row → stop) still judges by the element list,
// so a click that toggles a panel open and shut can't loop until the turn limit.

import Foundation
import CoreGraphics
import ImageIO
import VeloDiveShared

public protocol ScreenChangeSensing: AnyObject {
    /// true = something on the display that holds `region` (global points) changed after `since`
    /// (a nowMillis() time); false = nothing did; nil = can't tell (no live view, no permission).
    func screenChanged(since: Double, region: CGRect) -> Bool?
    /// Not one spot of the screen moved for `millis` after the last action; false when unknown.
    func nothingMoved(for millis: Double) -> Bool
}

public extension ScreenChangeSensing {
    func nothingMoved(for millis: Double) -> Bool { return false }
}

enum PictureChange {
    static let width = 96
    static let height = 60

    /// A small grayscale thumbnail of a picture (nil when it can't be decoded).
    static func thumb(_ jpeg: Data) -> [UInt8]? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 192]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        var px = [UInt8](repeating: 0, count: width * height)
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? px : nil
    }

    /// Cells (each ~1% of a side) that moved by more than `level` grey levels.
    static func changedCells(_ a: [UInt8], _ b: [UInt8], level: Int = 18) -> Int {
        guard a.count == b.count else { return Int.max }
        var n = 0
        for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > level { n += 1 }
        return n
    }

    /// The two pictures of the same display differ somewhere: at least 3 cells of 5,760 moved (a
    /// menu, panel, window or Dock bounce does; JPEG noise and a blinking caret don't). nil when
    /// they can't be compared (another region, undecodable).
    static func changed(_ before: Screenshot, _ after: Screenshot) -> Bool? {
        guard before.globalFrame == after.globalFrame, let a = thumb(before.jpeg), let b = thumb(after.jpeg) else { return nil }
        return changedCells(a, b) >= 3
    }
}
