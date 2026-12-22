// The files under an answer or a question, as buttons (23 Dec 2026, the user: "suggest all those files …
// and then there should be action buttons, so I can write: yeah, this file, or just say with the mouth,
// open this file"). One row per file: its number (people say "the second one"), its kind's icon, the name,
// and where it is, when it changed and how big it is. A press opens it. The row the pointer was last on
// stays marked for as long as "this one" means it (Controller/FilePicks.swift).
//
// lists-and-tables.md › Content: "an ellipsis in the middle of text can make an item easier to distinguish".
// buttons.md › Best practices: "Always include a press state for a custom button". Rows are as wide as the
// answer box and share its corners, so the card stays one column of controls.
//
// Everything is drawn from what the agent sent: no file is looked at here, and the icons are made off the
// main thread, by kind.

import AppKit
import UniformTypeIdentifiers
import VeloDiveShared

// MARK: - The words of a row

enum FileWords {
    /// A name on one line (a file's name may hold a line break).
    static func name(_ f: FoundFile) -> String {
        f.name.components(separatedBy: .newlines).joined(separator: " ")
    }

    /// "Documents", "Old downloads in Documents", "Your home folder"; two files of one name in folders of one name:
    /// "Ann › Invoices in Documents".
    static func places(_ files: [FoundFile]) -> [String] {
        FilePlaces.apart(files).map { $0.prefix(1).uppercased() + $0.dropFirst() }
    }

    /// The whole place and name, for the row's tooltip: "~/Documents/Clients/Ann/Invoices/Invoice 07.pdf".
    static func whole(_ f: FoundFile) -> String {
        "\(f.shortFolder)/\(f.name)".components(separatedBy: .newlines).joined(separator: " ").replacingOccurrences(of: "//", with: "/")
    }

    /// "Today", "Yesterday", "Nov 14", "Nov 14, 2025"; "made Nov 14" for a file that was asked for by a time and was
    /// made then: the day it was last changed would look wrong there. `long`: "November 14", for VoiceOver.
    static func date(_ f: FoundFile, now: Date = Date(), long: Bool = false) -> String? {
        let made = f.madeThen && f.made > 0
        let seconds = made || f.changed <= 0 ? f.made : f.changed
        guard seconds > 0 else { return nil }
        let d = Date(timeIntervalSince1970: seconds), cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return made ? "made today" : "Today" }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) { return made ? "made yesterday" : "Yesterday" }
        let thisYear = cal.component(.year, from: d) == cal.component(.year, from: now)
        return (made ? "made " : "") + (long ? (thisYear ? longDay : longDayYear) : (thisYear ? day : dayYear)).string(from: d)
    }

    static func size(_ f: FoundFile) -> String? { f.isFolder || f.bytes < 0 ? nil : formatBytes(f.bytes) }

    /// "12 more fit. Say “show more”, or say more about it."
    static func more(_ n: Int) -> String {
        "\(count.string(from: NSNumber(value: n)) ?? "\(n)") more \(n == 1 ? "fits" : "fit"). Say “show more”, or say more about it."
    }

    /// For VoiceOver: "1, Lease 2026.pdf, in Documents. 2, …", as many as show at once.
    static func spoken(_ list: FileList) -> String {
        let one = list.files.count == 1 && list.more == 0, places = FilePlaces.apart(list.files)
        var out = list.files.prefix(FileListView.mostRows).enumerated().map { i, f in
            "\(one ? "" : "\(i + 1), ")\(name(f)), in \(FilePlaces.aloud(places[i]))."
        }
        let rest = list.files.count - out.count + list.more
        if rest > 0 { out.append("\(rest) more.") }
        return out.joined(separator: " ")
    }

    private static let day = dates("MMMd"), dayYear = dates("yMMMd"), longDay = dates("MMMMd"), longDayYear = dates("yMMMMd")
    private static func dates(_ template: String) -> DateFormatter {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(template)
        return f
    }
    private static let count: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    /// The words around what was looked for, cut to `width`. What was looked for is in the middle of them, so a
    /// piece from inside the text loses as much at both ends; one that begins where the text does loses its end.
    static func inside(_ text: String, font: NSFont, width: CGFloat) -> String {
        func fits(_ s: String) -> Bool { (s as NSString).size(withAttributes: [.font: font]).width <= width }
        var line = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        guard !line.isEmpty else { return "" }
        let whole = "“\(line)”"
        if fits(whole) { return whole }
        let dots = CharacterSet(charactersIn: "…. ")
        let before = line.hasPrefix("…") || line.hasPrefix("..."), after = line.hasSuffix("…") || line.hasSuffix("...")
        line = line.trimmingCharacters(in: dots)
        var words = line.split(separator: " ")[...]
        var cutFront = before, cutBack = after
        func quoted() -> String { "“\(cutFront ? "… " : "")\(words.joined(separator: " "))\(cutBack ? " …" : "")”" }
        // From the end that stands for more text; both: the longer half first, so the middle stays.
        var left = 0, right = 0
        while words.count > 1, !fits(quoted()) {
            let front = before && (!after || left < right)
            if front { left += words.removeFirst().count + 1; cutFront = true } else { right += words.removeLast().count + 1; cutBack = true }
        }
        return quoted()       // one endless word: the row's own drawing cuts it
    }
}

// MARK: - The icons

/// The icon of a kind of file (a PDF's, a folder's), by the name's ending: the file itself is never touched.
/// Made off the main thread (the first one of a kind takes the system several milliseconds) and kept.
enum FileIcons {
    static let side: CGFloat = 28
    /// --render-ui: made at once.
    static var atOnce = false
    // Main thread only.
    private static var kept: [String: NSImage] = [:]
    private static var asked: [String: [() -> Void]] = [:]
    private static let queue = DispatchQueue(label: "velodive.fileicons", qos: .userInitiated)

    /// The files are about to show: their icons are on the way.
    static func prepare(_ files: [FoundFile]) {
        let dark = Brand.isDark(NSApp.effectiveAppearance)
        files.forEach { _ = icon(for: $0, dark: dark) }
    }

    /// nil: being made, and `then` runs once it is there.
    static func icon(for f: FoundFile, dark: Bool, then: (() -> Void)? = nil) -> NSImage? {
        let ending = (f.path as NSString).pathExtension.lowercased(), folder = f.isFolder
        let key = "\(dark ? "d" : "l")\(folder ? "/" : ".")\(ending)"
        if let i = kept[key] { return i }
        if atOnce {
            let i = make(ending: ending, folder: folder, dark: dark)
            kept[key] = i
            return i
        }
        if asked[key] != nil {
            if let t = then { asked[key]?.append(t) }
            return nil
        }
        asked[key] = then.map { [$0] } ?? []
        queue.async {
            let i = make(ending: ending, folder: folder, dark: dark)
            DispatchQueue.main.async {
                kept[key] = i
                asked.removeValue(forKey: key)?.forEach { $0() }
            }
        }
        return nil
    }

    private static func make(ending: String, folder: Bool, dark: Bool) -> NSImage {
        // Drawn into a bitmap here, so the main thread only ever copies pixels.
        let px = Int(side * 2)
        let out = NSImage(size: NSSize(width: side, height: side))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return out }
        rep.size = out.size        // before the context, which takes its scale from it
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return out }
        let look = NSAppearance(named: dark ? .darkAqua : .aqua)
        let draw = {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            system(ending: ending, folder: folder).draw(in: NSRect(origin: .zero, size: out.size), from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
        }
        if #available(macOS 11.0, *), let a = look { a.performAsCurrentDrawingAppearance(draw) } else { draw() }
        out.addRepresentation(rep)
        return out
    }

    private static func system(ending: String, folder: Bool) -> NSImage {
        if #available(macOS 11.0, *) {
            let type = ending.isEmpty ? nil : UTType(filenameExtension: ending)
            // A folder that is one thing to a person (an app, a Pages document) has its kind's icon.
            if folder { return NSWorkspace.shared.icon(for: type.flatMap { $0.conforms(to: .package) ? $0 : nil } ?? .folder) }
            return NSWorkspace.shared.icon(for: type ?? .data)
        }
        if folder && FileKind.of(ending: ending) == .other {
            return NSWorkspace.shared.icon(forFileType: NSFileTypeForHFSTypeCode(OSType(kGenericFolderIcon)))
        }
        return NSWorkspace.shared.icon(forFileType: ending)
    }
}

// MARK: - A row that is a button

/// Press, hover, keyboard and VoiceOver for the window's rows. A press works on the first click and never
/// takes the keyboard from the app the person is in.
class PressableRow: NSView {
    var onPress: (() -> Void)?
    /// The keyboard came to this row, or left it.
    var onFocus: ((Bool) -> Void)?
    /// ↑ (-1) or ↓ (1) from here.
    var onStep: ((Int) -> Void)?
    var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    fileprivate(set) var pressed = false { didSet { if pressed != oldValue { needsDisplay = true } } }
    /// It has the keyboard (settable for --render-ui).
    var focused = false { didSet { if focused != oldValue { needsDisplay = true } } }
    /// The rows touch, with the space between them inside each: the pointer is always on one of them.
    static let gap: CGFloat = 4
    static let radius: CGFloat = 9            // the answer box's
    private let shownAt = nowMillis()
    private var keyObservers: [NSObjectProtocol] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        focusRingType = .none                 // drawn inside the row (a scroll view would cut it off outside)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    deinit { keyObservers.forEach { NotificationCenter.default.removeObserver($0) } }

    var box: NSRect { bounds.insetBy(dx: 0, dy: PressableRow.gap / 2) }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let m = menu(for: event) { NSMenu.popUpContextMenu(m, with: event, for: self); return }
        // The card came up under a pointer that was already clicking somewhere else.
        guard nowMillis() - shownAt > 300 else { return }
        press(true)
        // It follows the pointer: off the row lets go of it, back on it presses again.
        while let e = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let inside = bounds.contains(convert(e.locationInWindow, from: nil))
            if e.type == .leftMouseUp {
                let fires = pressed && inside
                press(false)
                guard fires else { return }
                // Before the press: the window shrinks away from under the pointer (HUDController.SecondClick).
                if let w = window as? HUDPanel { w.onRowClick?(w.convertPoint(toScreen: e.locationInWindow)) }
                onPress?()
                return
            }
            if inside != pressed { press(inside) }
        }
        press(false)
    }
    private func press(_ on: Bool) {
        pressed = on
        setPressScale(on ? 0.985 : 1, animated: true)      // a wide row, like the choice cards
    }

    override func accessibilityPerformPress() -> Bool { onPress?(); return true }

    // Keyboard: Tab reaches it, Space or Return presses it, ↑ ↓ go from row to row, Esc closes the card.
    // A click doesn't move the keyboard to it (no ring flashes up), like any button.
    override var acceptsFirstResponder: Bool { NSApp.currentEvent?.type != .leftMouseDown }
    override func becomeFirstResponder() -> Bool { focused = true; onFocus?(true); return true }
    override func resignFirstResponder() -> Bool { focused = false; onFocus?(false); return true }
    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 49, 36, 76: if !event.isARepeat { onPress?() }
        case 126: onStep?(-1)
        case 125: onStep?(1)
        case 53: window?.cancelOperation(nil)
        default: super.keyDown(with: event)
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyObservers.forEach { NotificationCenter.default.removeObserver($0) }
        keyObservers = []
        guard let w = window else { return }
        // The ring shows only while the window has the keyboard.
        keyObservers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: w, queue: .main) { [weak self] _ in
                if self?.focused == true { self?.needsDisplay = true }
            }
        }
    }
    /// --render-ui has no window with the keyboard.
    static var alwaysShowsFocus = false

    fileprivate func drawFocus() {
        guard focused, window?.isKeyWindow == true || PressableRow.alwaysShowsFocus else { return }
        let p = NSBezierPath(roundedRect: box.insetBy(dx: 1.5, dy: 1.5), xRadius: PressableRow.radius - 1.5, yRadius: PressableRow.radius - 1.5)
        p.lineWidth = 3
        NSColor.keyboardFocusIndicatorColor.setStroke()
        p.stroke()
    }

    /// One line of text at `x`, its baseline at `y`, cut to `width`. A name in Arabic runs its own way and still
    /// starts at `x`. `ours`: VeloDive's own words, which keep their order around such a name.
    fileprivate func put(_ s: String, _ font: NSFont, _ color: NSColor, x: CGFloat, baseline y: CGFloat, width: CGFloat, cut: NSLineBreakMode, ours: Bool = false) {
        let style = NSMutableParagraphStyle()
        if ours { style.baseWritingDirection = .leftToRight }
        style.lineBreakMode = cut
        style.alignment = .left
        // Every script on one line height, so an emoji or Arabic name doesn't move its line.
        let line: CGFloat = 18
        style.minimumLineHeight = line
        style.maximumLineHeight = line
        let r = NSRect(x: x, y: y - line - font.descender, width: width, height: line + 4)
        (s as NSString).draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                             attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }
}

// MARK: - One file

final class FileRow: PressableRow {
    let file: FoundFile
    private let number: Int?
    private let place: String
    /// "This one" means this file: the pointer was on it last, a moment ago.
    var meant = false { didSet { if meant != oldValue { needsDisplay = true } } }

    static let nameFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let lineFont = NSFont.systemFont(ofSize: 12)
    private static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

    static func height(_ f: FoundFile) -> CGFloat { (hasInside(f) ? 60 : 43) + gap }
    private static func hasInside(_ f: FoundFile) -> Bool { f.inside?.contains { !$0.isWhitespace } ?? false }

    /// `number`: "the second one" of `total` that fit; nil for a single file.
    init(_ file: FoundFile, number: Int?, of total: Int, place: String, width: CGFloat) {
        self.file = file
        self.number = number
        self.place = place
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: FileRow.height(file)))
        toolTip = FileWords.whole(file)
        setAccessibilityLabel(FileWords.name(file))
        // Everything the row shows, the number to say first.
        let inside = file.inside.map { FileWords.inside($0, font: FileRow.lineFont, width: .greatestFiniteMagnitude) }
        setAccessibilityValue([number.map { "\($0) of \(total)" }, FilePlaces.aloud(place), FileWords.date(file, long: true), FileWords.size(file), inside]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        setAccessibilityHelp("Opens it")
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Show in Finder") { [weak self] in self?.showInFinder(); return true },
            NSAccessibilityCustomAction(name: "Copy Path") { [weak self] in self?.copyPath(); return true },
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let b = box
        let shape = NSBezierPath(roundedRect: b, xRadius: PressableRow.radius, yRadius: PressableRow.radius)
        (hovering || meant || pressed ? Brand.selectedFill : Brand.rowFill).setFill()
        shape.fill()
        if pressed { shape.fill() }           // twice the tint: the press shows without the scale too (Reduce Motion)
        // Under the pointer: a rim. Still meant after the pointer left: the tint alone. Increase Contrast: always
        // a rim, thicker on the one that is meant.
        if hovering || pressed || Brand.increaseContrast {
            let on = hovering || meant || pressed
            let line: CGFloat = on && Brand.increaseContrast ? 2 : 1
            let rim = NSBezierPath(roundedRect: b.insetBy(dx: line / 2, dy: line / 2), xRadius: PressableRow.radius - line / 2, yRadius: PressableRow.radius - line / 2)
            rim.lineWidth = line
            (on ? Brand.selectedRim : Brand.answerRim).setStroke()
            rim.stroke()
        }

        // The number stands under the card's own icon and the file's icon under its words.
        var x: CGFloat = 6
        if let n = number {
            let s = "\(n)" as NSString, attrs: [NSAttributedString.Key: Any] = [.font: FileRow.numberFont, .foregroundColor: Brand.quietText]
            let size = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: 12 - size.width / 2, y: b.midY - size.height / 2), withAttributes: attrs)
            x = 24
        }
        let side = FileIcons.side
        FileIcons.icon(for: file, dark: Brand.isDark(effectiveAppearance)) { [weak self] in self?.needsDisplay = true }?
            .draw(in: NSRect(x: x, y: b.midY - side / 2, width: side, height: side), from: .zero, operation: .sourceOver, fraction: 1,
                  respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
        x += side + 8
        let width = b.maxX - 10 - x
        put(FileWords.name(file), FileRow.nameFont, .labelColor, x: x, baseline: b.minY + 18, width: width, cut: .byTruncatingMiddle)

        // The date and the size always show whole: a long place gives way.
        let tail = [FileWords.date(file), FileWords.size(file)].compactMap { $0 }.map { " · " + $0 }.joined()
        func wide(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: [.font: FileRow.lineFont]).width }
        let tailWidth = wide(tail), room = width - tailWidth
        let placeWidth = min(wide(place), room)
        put(place, FileRow.lineFont, Brand.quietText, x: x, baseline: b.minY + 34, width: min(placeWidth + 1, room), cut: .byTruncatingMiddle, ours: true)
        if !tail.isEmpty { put(tail, FileRow.lineFont, Brand.quietText, x: x + placeWidth, baseline: b.minY + 34, width: tailWidth + 2, cut: .byClipping, ours: true) }
        if FileRow.hasInside(file), let i = file.inside {
            put(FileWords.inside(i, font: FileRow.lineFont, width: width), FileRow.lineFont, Brand.quietText, x: x, baseline: b.minY + 51, width: width, cut: .byTruncatingTail)
        }
        drawFocus()
    }

    // MARK: Right-click

    override func menu(for event: NSEvent) -> NSMenu? {
        let m = NSMenu()
        m.addItem(ClosureMenuItem("Open") { [weak self] in self?.onPress?() })
        m.addItem(.separator())
        m.addItem(ClosureMenuItem("Show in Finder") { [weak self] in self?.showInFinder() })
        m.addItem(ClosureMenuItem("Copy Path") { [weak self] in self?.copyPath() })
        return m
    }

    /// Off the main thread: it looks at the disk, which may be asleep or on a network. Moved away meanwhile: its folder.
    func showInFinder() {
        let file = self.file
        DispatchQueue.global(qos: .userInitiated).async {
            let there = FileManager.default.fileExists(atPath: file.path)
            NSWorkspace.shared.activateFileViewerSelecting([there ? URL(fileURLWithPath: file.path, isDirectory: file.isFolder)
                                                                  : URL(fileURLWithPath: file.folder, isDirectory: true)])
        }
    }
    func copyPath() { HUDView.copy(file.path) }
}

/// "12 more fit. Say “show more”, or say more about it.": quiet words that are a button.
final class MoreFilesRow: PressableRow {
    private let words: String
    static let height: CGFloat = 28 + gap

    init(_ more: Int, width: CGFloat) {
        words = FileWords.more(more)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: MoreFilesRow.height))
        translatesAutoresizingMaskIntoConstraints = false
        UI.fixedSize(self, width: width, height: MoreFilesRow.height)
        setAccessibilityLabel("Show more")
        setAccessibilityValue(words)
        setAccessibilityHelp("Shows the other files")
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if hovering || pressed {
            let p = NSBezierPath(roundedRect: box, xRadius: PressableRow.radius, yRadius: PressableRow.radius)
            Brand.rowFill.setFill()
            p.fill()
            if pressed { p.fill() }
        }
        put(words, .systemFont(ofSize: 12, weight: .medium), hovering || pressed ? .labelColor : Brand.quietText,
            x: 8, baseline: box.midY + 4.5, width: bounds.width - 16, cut: .byTruncatingTail)
        drawFocus()
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("not used") }
    @objc private func fire() { run() }
}

// MARK: - The list

/// The rows, best first: at most six show, the rest scroll. One tracking area for all of them, so scrolling
/// under a still pointer moves the mark along too.
final class FileListView: NSView {
    static let mostRows = 6

    var onOpen: ((FoundFile) -> Void)?
    /// The file under the pointer (or with the keyboard); nil = the pointer left the rows, or they went away.
    var onPoint: ((FoundFile?) -> Void)?
    /// ↓ from the last row.
    var onLeaveDown: (() -> Void)?
    /// The path "this one" means.
    var meant: String? { didSet { rows.forEach { $0.meant = $0.file.path == meant } } }

    let rows: [FileRow]
    let scroll = NSScrollView()
    private let fade = CAGradientLayer()
    private weak var hovered: FileRow?
    private var scrollObserver: NSObjectProtocol?

    init(_ list: FileList, width: CGFloat, maxHeight: CGFloat) {
        let files = list.files, total = files.count + list.more, places = FileWords.places(files)
        // A single file has no number: there is no second one to tell it from.
        rows = files.enumerated().map { FileRow($1, number: total > 1 ? $0 + 1 : nil, of: total, place: places[$0], width: width) }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let page = FlippedView()
        var y: CGFloat = 0
        for r in rows {
            r.setFrameOrigin(NSPoint(x: 0, y: y))
            y += r.frame.height
            page.addSubview(r)
            r.onPress = { [weak self, weak r] in if let r = r { self?.onOpen?(r.file) } }
            r.onFocus = { [weak self, weak r] on in
                if on, let r = r { r.scrollToVisible(r.bounds) }
                self?.onPoint?(on ? r?.file : nil)
            }
            r.onStep = { [weak self, weak r] by in if let r = r { self?.step(from: r, by) } }
        }
        page.frame = NSRect(x: 0, y: 0, width: width, height: y)
        let shown = FileListView.shownHeight(rows.map { $0.frame.height }, most: maxHeight)
        let scrolls = shown < y
        scroll.documentView = page
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = scrolls
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = scrolls ? .automatic : .none
        scroll.horizontalScrollElasticity = .none
        UI.pin(scroll, in: self)
        UI.fixedSize(self, width: width, height: shown)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        if scrolls {
            wantsLayer = true
            fade.startPoint = CGPoint(x: 0.5, y: 1)      // the layer's y runs up: 1 is the top edge
            fade.endPoint = CGPoint(x: 0.5, y: 0)
            layer?.mask = fade
            scroll.contentView.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: nil) { [weak self] _ in
                self?.scrolled()
            }
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(files.count == 1 ? "File" : "Files")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    deinit { scrollObserver.map { NotificationCenter.default.removeObserver($0) } }

    var isScrolling: Bool { scroll.hasVerticalScroller }

    /// All of them when they fit in `most` and are six or fewer. Else it ends halfway down a row, which says
    /// better than any scroll bar that there are more below.
    static func shownHeight(_ heights: [CGFloat], most: CGFloat) -> CGFloat {
        let all = heights.reduce(0, +), six = heights.prefix(mostRows).reduce(0, +)
        if all <= min(six, most) { return all }
        var top: CGFloat = 0, best: CGFloat = 0
        for h in heights.prefix(mostRows) {
            if top + h * 0.55 > most { break }
            best = top + (h * 0.55).rounded()
            top += h
        }
        return best
    }

    // MARK: The pointer

    override func mouseEntered(with event: NSEvent) { follow(event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { follow(event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { hover(nil) }

    private func follow(_ p: NSPoint) {
        guard bounds.contains(convert(p, from: nil)), let page = scroll.documentView else { hover(nil); return }
        let at = page.convert(p, from: nil)
        hover(rows.first { $0.frame.contains(at) })
    }

    func hover(_ r: FileRow?) {
        guard r !== hovered else { return }
        hovered?.hovering = false
        hovered = r
        r?.hovering = true
        onPoint?(r?.file)
    }

    override func viewWillMove(toWindow w: NSWindow?) {
        super.viewWillMove(toWindow: w)
        if w == nil { hover(nil) }           // taken away under the pointer: no mouseExited comes
    }

    // MARK: The keyboard

    private func step(from r: FileRow, _ by: Int) {
        guard let i = rows.firstIndex(where: { $0 === r }) else { return }
        if rows.indices.contains(i + by) { window?.makeFirstResponder(rows[i + by]) } else if by > 0 { onLeaveDown?() }
    }
    /// ↑ from the answer box.
    func focusLast() { if let r = rows.last { window?.makeFirstResponder(r) } }

    // MARK: Scrolling

    private func scrolled() {
        updateFade()
        if hovered != nil, let w = window { follow(w.mouseLocationOutsideOfEventStream) }
    }

    override func layout() { super.layout(); updateFade() }

    /// Rows melt away at an edge only while there are more beyond it.
    private func updateFade() {
        guard isScrolling, bounds.height > 0, let page = scroll.documentView else { return }
        let seen = scroll.contentView.bounds, h = bounds.height
        let above = max(0, min(1, seen.minY / 12)), below = max(0, min(1, (page.frame.height - seen.maxY) / 12))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        fade.frame = bounds
        fade.colors = [NSColor.black.withAlphaComponent(1 - above).cgColor, NSColor.black.cgColor, NSColor.black.cgColor,
                       NSColor.black.withAlphaComponent(1 - below).cgColor]
        fade.locations = [0, NSNumber(value: Double(18 / h)), NSNumber(value: Double(1 - 30 / h)), 1]
        CATransaction.commit()
    }

    /// The rows come in with the card: a quick fade, one just after the other (0.1 s from first to last). Not with
    /// Reduce Motion. They can be pressed all along.
    func reveal() {
        if isScrolling { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.scroll.flashScrollers() } }
        guard !A11y.reduceMotion else { return }
        for (i, r) in rows.prefix(FileListView.mostRows).enumerated() {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 0
            a.toValue = 1
            a.duration = 0.16
            a.beginTime = CACurrentMediaTime() + Double(i) * 0.02
            a.fillMode = .backwards
            a.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            r.layer?.add(a, forKey: "reveal")
        }
    }
}
