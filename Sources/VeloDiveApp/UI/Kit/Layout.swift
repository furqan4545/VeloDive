// Small AppKit layout kit: labels, stacks, buttons with closures, and drawn surfaces.
// Everything sits on an 8 pt grid (Space) and uses the system font with semantic colours
// (typography.md › macOS built-in text styles: body 13, subheadline 11, title 1 22).

import AppKit

/// Spacing on an 8 pt grid (4 is the half step for tight pairs like title + subtitle).
enum Space {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
}

/// Text styles taken from the macOS built-in text styles table.
enum TextStyle {
    case largeTitle   // 22 pt bold: window headings
    case title        // 17 pt semibold: section headings
    case headline     // 13 pt semibold: row titles
    case body         // 13 pt regular
    case secondary    // 11 pt, secondary label colour
    case tertiary     // 11 pt, tertiary label colour

    var font: NSFont {
        switch self {
        case .largeTitle: return .systemFont(ofSize: 22, weight: .bold)
        case .title: return .systemFont(ofSize: 17, weight: .semibold)
        case .headline: return .systemFont(ofSize: 13, weight: .semibold)
        case .body: return .systemFont(ofSize: 13)
        case .secondary, .tertiary: return .systemFont(ofSize: 11)
        }
    }

    var color: NSColor {
        switch self {
        case .secondary: return .secondaryLabelColor
        case .tertiary: return .tertiaryLabelColor
        default: return .labelColor
        }
    }
}

enum UI {
    /// A one-line, non-editable label.
    static func label(_ text: String, _ style: TextStyle = .body) -> NSTextField {
        let f = NSTextField(labelWithString: text)
        f.font = style.font
        f.textColor = style.color
        f.lineBreakMode = .byTruncatingTail
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return f
    }

    /// A label that wraps onto as many lines as it needs within `width`.
    static func wrapping(_ text: String, _ style: TextStyle = .body, width: CGFloat) -> NSTextField {
        let f = NSTextField(wrappingLabelWithString: text)
        f.font = style.font
        f.textColor = style.color
        f.preferredMaxLayoutWidth = width
        f.isSelectable = false
        f.setContentCompressionResistancePriority(.required, for: .vertical)
        return f
    }

    static func vstack(_ views: [NSView], spacing: CGFloat = Space.s,
                       alignment: NSLayoutConstraint.Attribute = .leading) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = alignment
        s.spacing = spacing
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }

    static func hstack(_ views: [NSView], spacing: CGFloat = Space.s,
                       alignment: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.alignment = alignment
        s.spacing = spacing
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }

    /// A flexible gap that pushes neighbours apart inside a horizontal stack.
    static func spacer() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.setContentHuggingPriority(.init(1), for: .horizontal)
        v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return v
    }

    /// An image view for a symbol, tinted (template images only).
    static func symbol(_ glyph: Glyph, size: CGFloat = 16, weight: NSFont.Weight = .regular,
                       tint: NSColor? = nil, label: String? = nil) -> NSImageView {
        let iv = NSImageView(image: Symbols.image(glyph, pointSize: size, weight: weight))
        iv.contentTintColor = tint
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.widthAnchor.constraint(equalToConstant: size + 4).isActive = true
        iv.heightAnchor.constraint(equalToConstant: size + 4).isActive = true
        if let label = label {
            iv.setAccessibilityLabel(label)
        } else {
            iv.setAccessibilityElement(false)
        }
        return iv
    }

    static func fixedSize(_ v: NSView, width: CGFloat? = nil, height: CGFloat? = nil) {
        v.translatesAutoresizingMaskIntoConstraints = false
        if let w = width { v.widthAnchor.constraint(equalToConstant: w).isActive = true }
        if let h = height { v.heightAnchor.constraint(equalToConstant: h).isActive = true }
    }

    /// Pins `child` to all edges of `parent` with the given insets.
    static func pin(_ child: NSView, in parent: NSView, insets: NSEdgeInsets = NSEdgeInsetsZero) {
        child.translatesAutoresizingMaskIntoConstraints = false
        if child.superview !== parent { parent.addSubview(child) }
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: insets.left),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -insets.right),
            child.topAnchor.constraint(equalTo: parent.topAnchor, constant: insets.top),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -insets.bottom),
        ])
    }

    /// "System Settings" on macOS 13 and later, "System Preferences" before.
    static var systemSettingsName: String {
        if #available(macOS 13.0, *) { return "System Settings" }
        return "System Preferences"
    }
}

/// NSButton that runs a closure. Accepts the first click so it works inside
/// non-activating panels (the HUD) without first making them key.
final class ClosureButton: NSButton {
    var onPress: (() -> Void)?

    convenience init(title: String, style: NSButton.BezelStyle = .rounded, onPress: (() -> Void)? = nil) {
        self.init(frame: .zero)
        self.title = title
        self.bezelStyle = style
        self.setButtonType(.momentaryPushIn)
        self.onPress = onPress
        self.target = self
        self.action = #selector(fire)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        self.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @objc private func fire() { onPress?() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Makes Return trigger this button inside its window.
    func makeDefault() { keyEquivalent = "\r" }
    /// Makes Esc trigger this button inside its window.
    func makeCancel() { keyEquivalent = "\u{1b}" }
}

/// A button that looks like a link (for "ollama.com" and similar plain links).
final class LinkButton: NSButton {
    private var url: URL?

    convenience init(title: String, url: URL) {
        self.init(frame: .zero)
        self.url = url
        isBordered = false
        setButtonType(.momentaryChange)
        attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: NSColor.linkColor,
            .font: NSFont.systemFont(ofSize: 13),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ])
        target = self
        action = #selector(open)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.link)
        setAccessibilityLabel(title)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    @objc private func open() { if let u = url { NSWorkspace.shared.open(u) } }
}

/// A rounded surface drawn in draw(_:) so semantic colours always resolve with the
/// view's own appearance (light/dark, Increase Contrast) — no cached CGColors.
final class FillView: NSView {
    var fill: NSColor? { didSet { needsDisplay = true } }
    var stroke: NSColor? { didSet { needsDisplay = true } }
    var radius: CGFloat = 8 { didSet { needsDisplay = true } }

    init(fill: NSColor?, stroke: NSColor? = nil, radius: CGFloat = 8) {
        self.fill = fill; self.stroke = stroke; self.radius = radius
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        if let f = fill { f.setFill(); path.fill() }
        if let s = stroke { s.setStroke(); path.lineWidth = 1; path.stroke() }
    }
}

/// A one-pixel horizontal rule in the separator colour.
final class HairlineView: NSView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 1).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func draw(_ dirtyRect: NSRect) {
        // One device pixel thick, whatever the display scale.
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1 / scale).fill()
    }
}

/// Colours that are not in the system palette but are derived from it for each appearance.
enum Palette {
    /// The quiet fill behind grouped rows (like System Settings' grouped forms).
    static let groupFill = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark ? NSColor(white: 1, alpha: 0.05) : NSColor(white: 0, alpha: 0.035)
    }
    /// Hairline around grouped rows.
    static let groupStroke = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 0, alpha: 0.08)
    }
    /// Success tint for "Allowed" / done ticks (paired with a symbol, never colour alone).
    static var success: NSColor { .systemGreen }
    static var warning: NSColor { .systemOrange }
}

/// A grouped list: rows inside a rounded surface, separated by hairlines.
final class GroupBox: NSView {
    private let surface = FillView(fill: Palette.groupFill, stroke: Palette.groupStroke, radius: 8)
    private let stack = UI.vstack([], spacing: 0, alignment: .leading)

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        UI.pin(surface, in: self)
        UI.pin(stack, in: self)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func setRows(_ rows: [NSView]) {
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        for (i, row) in rows.enumerated() {
            if i > 0 {
                let line = HairlineView()
                let wrap = NSView()
                wrap.translatesAutoresizingMaskIntoConstraints = false
                wrap.addSubview(line)
                NSLayoutConstraint.activate([
                    line.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: Space.m),
                    line.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -Space.m),
                    line.topAnchor.constraint(equalTo: wrap.topAnchor),
                    line.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
                ])
                stack.addFullWidth(wrap)
            }
            stack.addFullWidth(row)
        }
    }
}

extension NSStackView {
    /// Adds `view` and makes it as wide as the stack (vertical stacks only). NSStackView's
    /// own `.width` alignment doesn't stretch rows reliably, so this is explicit.
    func addFullWidth(_ view: NSView) {
        addArrangedSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }
}

/// A fixed vertical gap inside a stack: more air above a heading than below it.
func gap(_ height: CGFloat) -> NSView {
    let v = NSView()
    v.translatesAutoresizingMaskIntoConstraints = false
    v.heightAnchor.constraint(equalToConstant: height).isActive = true
    v.setAccessibilityElement(false)
    return v
}

/// Wraps content in a row with the standard 12 pt padding (accessibility.md › Mobility:
/// "about 12 points of padding around elements that include a bezel").
func paddedRow(_ content: NSView, vertical: CGFloat = Space.m) -> NSView {
    let row = NSView()
    row.translatesAutoresizingMaskIntoConstraints = false
    UI.pin(content, in: row, insets: NSEdgeInsets(top: vertical, left: Space.m, bottom: vertical, right: Space.m))
    return row
}

/// "650 MB" / "3.3 GB" in decimal units, like Finder.
func formatBytes(_ bytes: Int64) -> String {
    let f = ByteCountFormatter()
    f.countStyle = .file
    f.allowsNonnumericFormatting = false
    return f.string(fromByteCount: bytes)
}
