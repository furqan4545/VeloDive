// Visual settle: after an action, wait until the target window stops changing on screen (and,
// for a web page, until it is no longer a blank or loading page), then hand that picture to
// the next planner turn, so the model never plans on a half-loaded page and the turn needs no
// second capture. A fixed 418 ms settle after opening instagram.com gave the model an 18 KB
// blank page; it then pressed the browser's own buttons instead of the page.
//
// Control may provide its own settler (wire it with BrainModule.makeAgent(…, settler:), or
// make the screen reader conform to VisualSettling); otherwise PictureSettler below does it
// with ScreenReading.windowScreenshot and a 64-pixel fingerprint of each picture.

import Foundation
import CoreGraphics
import ImageIO
import VeloDiveShared

public protocol VisualSettling: AnyObject {
    /// Pictures `pid`'s window until two pictures in a row look alike (and, when
    /// `expectContent`, the picture is not a blank or loading page), or `maxWait` seconds pass.
    /// Returns the last picture taken (nil when none could be taken). Completion on the main queue.
    func settledScreenshot(pid: pid_t, maxWait: TimeInterval, maxLongEdge: Int, expectContent: Bool,
                           completion: @escaping (Screenshot?) -> Void)
}

/// The built-in settler: polls the window picture every ~160 ms (a little longer than the
/// reader's 150 ms frame cache, so each poll is a new frame) and compares tiny grayscale
/// fingerprints off the main thread.
final class PictureSettler: VisualSettling {
    private let screen: ScreenReading
    private let work = DispatchQueue(label: "velodive.brain.settle", qos: .userInitiated)
    static let interval: TimeInterval = 0.16

    init(screen: ScreenReading) { self.screen = screen }

    func settledScreenshot(pid: pid_t, maxWait: TimeInterval, maxLongEdge: Int, expectContent: Bool,
                           completion: @escaping (Screenshot?) -> Void) {
        let start = nowMillis()
        // An unchanged screen is accepted only after this long: a click's navigation or an
        // app's first paint can take a moment to start.
        let quiet = maxWait >= 2.5 ? 0.6 : (maxWait >= 1 ? 0.3 : 0.12)
        var last: Screenshot?
        var lastPrint: [UInt8]?
        var firstPrint: [UInt8]?
        var sawChange = false
        let work = self.work
        let screen = self.screen
        func step() {
            screen.windowScreenshot(pid: pid, maxLongEdge: maxLongEdge) { shot in
                guard let shot = shot else { completion(last); return }
                work.async {
                    let fp = PictureSettler.fingerprint(shot.jpeg)
                    DispatchQueue.main.async {
                        let elapsed = (nowMillis() - start) / 1000
                        var alike = false
                        if let a = fp, let b = lastPrint, last.map({ $0.globalFrame == shot.globalFrame }) ?? false {
                            alike = PictureSettler.alike(a, b)
                        }
                        if let a = fp, let f = firstPrint, !PictureSettler.alike(a, f) { sawChange = true }
                        if firstPrint == nil { firstPrint = fp }
                        let blank = expectContent && (fp.map(PictureSettler.isBlank) ?? false)
                        last = shot
                        lastPrint = fp
                        if (alike && !blank && (sawChange || elapsed >= quiet)) || elapsed >= maxWait {
                            completion(shot)
                            return
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + PictureSettler.interval) { step() }
                    }
                }
            }
        }
        step()
    }

    static let printWidth = 64
    static let printHeight = 40

    /// A 64×40 grayscale thumbnail of the picture (nil when it can't be decoded).
    static func fingerprint(_ jpeg: Data) -> [UInt8]? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 128]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        var px = [UInt8](repeating: 0, count: printWidth * printHeight)
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: printWidth, height: printHeight, bitsPerComponent: 8,
                                      bytesPerRow: printWidth, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: printWidth, height: printHeight))
            return true
        }
        return ok ? px : nil
    }

    /// Two pictures look the same: at most 4% of the thumbnail's pixels moved by more than 10
    /// levels (a blinking caret or a small spinner doesn't count; a page that loads does).
    static func alike(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        var changed = 0
        for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > 10 { changed += 1 }
        return Double(changed) / Double(a.count) <= 0.04
    }

    /// A blank or loading page: below the top 15% (the browser's own bars), at least 97% of
    /// the thumbnail is one flat shade (a white page with a small logo or spinner).
    static func isBlank(_ p: [UInt8]) -> Bool {
        let top = printHeight * 15 / 100
        let body = Array(p[(top * printWidth)...])
        guard !body.isEmpty else { return false }
        var hist = [Int](repeating: 0, count: 256)
        for v in body { hist[Int(v)] += 1 }
        let peak = hist.indices.max { hist[$0] < hist[$1] } ?? 0
        var near = 0
        for v in max(0, peak - 8)...min(255, peak + 8) { near += hist[v] }
        return Double(near) / Double(body.count) >= 0.97
    }
}

// MARK: - Browsers on screen

enum BrowserScreen {
    /// Browser names for snapshots without a bundle id.
    private static let names = ["safari", "google chrome", "chrome", "microsoft edge", "firefox", "arc", "brave browser",
                                "opera", "vivaldi", "chromium", "zen", "orion", "dia", "sigmaos"]

    static func isBrowser(_ s: ScreenSnapshot) -> Bool {
        if let b = s.bundleID?.lowercased(), InstantPhrases.browsers.contains(b) { return true }
        let n = s.appName.lowercased()
        return !n.isEmpty && names.contains(n)
    }

    /// Height of the band at the top of a browser window that holds its own controls (title
    /// bar, tabs, toolbar, favorites bar).
    static let chromeBand: CGFloat = 150

    /// The element is the browser's own control, not part of the page: in the menu bar, a
    /// toolbar, a tab, or in the band at the top of the window.
    static func isChrome(_ e: UIElement, _ s: ScreenSnapshot, band: CGFloat = chromeBand) -> Bool {
        let r = e.role.lowercased()
        if r == "menubaritem" || e.context == "menubar" || e.context == "toolbar" || r == "tab" { return true }
        guard let w = s.windowFrame, w.height > 0 else { return false }
        return e.center.y < w.minY + band
    }

    /// The web page itself is in the element list: links, headings or page text, or at least
    /// three controls below the browser's own bars.
    static func hasWebContent(_ s: ScreenSnapshot) -> Bool {
        var below = 0
        for e in s.elements {
            let r = e.role.lowercased()
            if r.contains("link") || r == "heading" || r.contains("webarea") || r == "text" || r == "statictext" { return true }
            if let c = e.context, PlannerPrompt.transientContexts.contains(c) { continue }
            if !isChrome(e, s) { below += 1 }
        }
        return below >= 3
    }

    /// The few browser controls worth listing when the page isn't in the list: the address
    /// bar, back, forward, reload/stop, whatever has focus, and anything in an open menu,
    /// sheet, dialog or alert.
    static func keepWithoutPage(_ e: UIElement) -> Bool {
        if e.focused { return true }
        if let c = e.context, PlannerPrompt.transientContexts.contains(c) { return true }
        let r = e.role.lowercased()
        if r == "menubaritem" || r == "tab" { return false }
        let t = e.title.lowercased()
        if PlannerPrompt.isTextInput(r) {
            return ["address", "search", "url", "location", "web"].contains { t.contains($0) } || t.isEmpty
        }
        guard r.contains("button") else { return false }
        return ["back", "forward", "reload", "refresh", "stop"].contains { t == $0 || t.hasPrefix($0 + " ") || t.hasPrefix($0 + "(") }
    }

    /// Tabs beyond `max`: keeps the selected tab, tabs the request names, then the first ones.
    static func capTabs(_ elements: [UIElement], request: String, max: Int = 5) -> (kept: [UIElement], dropped: Int) {
        let tabs = elements.filter { $0.role.lowercased() == "tab" }
        guard tabs.count > max else { return (elements, 0) }
        let wanted = PlannerPrompt.requestWords(request)
        var keep = Set<Int>()
        func selected(_ e: UIElement) -> Bool {
            let v = (e.value ?? "").lowercased()
            return e.focused || v == "on" || v == "1" || v == "true" || v == "selected"
        }
        for e in tabs where selected(e) && keep.count < max { keep.insert(e.index) }
        for e in tabs where keep.count < max && !keep.contains(e.index) {
            let words = PlannerPrompt.words(e.title)
            if wanted.contains(where: { w in words.contains { $0 == w || ($0.count >= 4 && w.count >= 4 && $0.hasPrefix(w)) } }) {
                keep.insert(e.index)
            }
        }
        for e in tabs where keep.count < max { keep.insert(e.index) }
        let kept = elements.filter { $0.role.lowercased() != "tab" || keep.contains($0.index) }
        return (kept, elements.count - kept.count)
    }

    /// The browser's own profile, account, settings, extension, sidebar or menu bar control,
    /// pressed or clicked while the request doesn't ask for it ("open my Instagram" pressed
    /// Edge's "Personal Profile" button). The reason to refuse it, or nil.
    static func chromeMisuse(_ e: UIElement, _ s: ScreenSnapshot, request: String) -> String? {
        // A link is the page's own (Instagram's "Profile"), and near the top only the browser's
        // own bars count (110 pt), so a site's header buttons are never refused.
        guard isBrowser(s), !e.role.lowercased().contains("link"), isChrome(e, s, band: 110) else { return nil }
        let words = Set(PlannerPrompt.words(request))
        let title = e.title.lowercased()
        let r = e.role.lowercased()
        // "switch my Edge profile", "open Chrome's settings": the browser itself is meant.
        let browserNamed = words.contains("browser") || PlannerPrompt.words(s.appName).contains { words.contains($0) }
        if r == "menubaritem" || e.context == "menubar" {
            if words.contains("menu") || PlannerPrompt.words(e.title).contains(where: { words.contains($0) }) { return nil }
            return "“\(e.title)” is the browser's menu bar, not the web page. Click what you need on the picture (click x y)"
        }
        let own = ["profile", "account", "settings", "extension", "favorites", "collections", "copilot", "chat",
                   "sidebar", "workspaces", "essentials", "split screen", "downloads", "share", "more tools"]
        guard let hit = own.first(where: { title.contains($0) }) else { return nil }
        if browserNamed && words.contains(where: { $0.hasPrefix(hit.split(separator: " ").first.map(String.init) ?? hit) }) {
            return nil
        }
        return "“\(e.title)” is the browser's own \(hit) button, not the web page. Click what you need on the picture (click x y)"
    }

    /// "https://www.instagram.com/" and "instagram.com" are the same page; nil for an app name.
    /// On this Mac, on the home network or with a port number, http:// is its own page: live 22 Dec, https://localhost:8765
    /// showed a network error, and the right http:// address was refused as "already open" until the
    /// run gave up. (With no scheme, AppLauncher opens an address on this Mac as http://.)
    static func pageKey(_ target: String) -> String? {
        var s = target.trimmingCharacters(in: .whitespaces).lowercased()
        let plain = s.hasPrefix("http://")
        let bare = !s.contains("://")
        let web = s.contains("://") || (!s.contains(" ") && !s.hasPrefix("/") && !s.hasPrefix("~") && s.contains(".")
                                       && !s.hasSuffix(".app"))
        guard web else { return nil }
        if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
        if s.hasPrefix("www.") { s.removeFirst(4) }
        if let h = s.firstIndex(of: "#") { s = String(s[..<h]) }
        while s.hasSuffix("/") { s.removeLast() }
        guard !s.isEmpty else { return nil }
        let site = s.prefix { $0 != "/" && $0 != "?" }
        let host = site.prefix { $0 != ":" }
        let onThisMac = host == "localhost" || host == "127.0.0.1"
        // A router or another machine at home (192.168.1.1, nas.local) often has no https either.
        let nearby = site.contains(":") || host.hasSuffix(".local") || host.allSatisfy { $0.isNumber || $0 == "." }
        return (plain && (onThisMac || nearby)) || (bare && onThisMac) ? "http://" + s : s
    }

    /// The screen shows a login form: a password field, or a control, text or window title
    /// about logging in.
    static func showsLoginForm(_ s: ScreenSnapshot) -> Bool {
        if let t = s.windowTitle, loginWords.matches(t) { return true }
        let browser = isBrowser(s)
        return s.elements.contains { e in
            if e.isSecure { return true }
            // Tabs, the menu bar and a browser's own bars ("Sign in to sync") are not the page.
            if e.role.lowercased() == "tab" || e.role.lowercased() == "menubaritem" || (browser && isChrome(e, s, band: 110)) {
                return false
            }
            return loginWords.matches(e.title + " " + (e.value ?? ""))
        }
    }

    /// Whole words only: "website design inspiration" is not "sign in".
    private static let loginWords = Rx(#"\b(?:log ?in|sign ?in|sign-in|password|username)\b"#)

    /// "You are not logged in", "I don't have your credentials", "log in first".
    static func claimsLoggedOut(_ text: String) -> Bool {
        return loggedOut.matches(text.replacingOccurrences(of: "’", with: "'"))
    }

    private static let loggedOut = Rx(#"not (?:logged|signed) (?:in|into)|(?:isn't|aren't|wasn't|weren't) (?:logged|signed) in|(?:log|sign) ?in first|needs? (?:you )?to (?:log|sign) ?in|no (?:saved )?(?:credentials|login details|password)|(?:don't|do not|doesn't|does not) have (?:your |the |any )?(?:credentials|login|password)|without (?:your )?(?:credentials|login)|login (?:is )?required|requires? (?:a |you to )?(?:log ?in|sign ?in)"#)
}
