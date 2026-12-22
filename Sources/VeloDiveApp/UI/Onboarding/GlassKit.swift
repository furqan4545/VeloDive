// The setup window's own look: see-through glass tinted with VeloDive's winter palette
// (sky #72B5EC, ice #94C2DE, snow #FBF9FB, frost #F7F6F3, dusk #BDB6D3), choice cards,
// capsule buttons and a key field. System glass where macOS has it (NSGlassEffectView,
// macOS 26+), the behind-window blur before that, and solid frost when Reduce Transparency
// is on (liquid-glass.md › "Reduce Transparency gets an opaque fallback").
//
// Colour budget (liquid-glass.md › Color on glass): brand colour only on the one primary
// button and the selected card; text stays the system label colours so it reads on any
// desktop. Text on sky is navy ink, not white (white on #72B5EC is 2.2:1, ink is 6.8:1).

import AppKit

enum Brand {
    static func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
    static let sky = rgb(0x72B5EC)
    static let ice = rgb(0x94C2DE)
    static let snow = rgb(0xFBF9FB)
    static let frost = rgb(0xF7F6F3)
    static let dusk = rgb(0xBDB6D3)
    /// The lower half of the primary button's sky gradient (a deeper sky, same hue).
    static let skyDeep = rgb(0x5A9FDB)
    /// Navy ink for text and checks on sky (5.3:1 on skyDeep, 6.8:1 on sky).
    static let ink = rgb(0x0E2742)

    static func isDark(_ a: NSAppearance) -> Bool { a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
    static var reduceTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    static var increaseContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// A card or panel on the glass: snow, see-through.
    static let cardFill = NSColor(name: nil) { a in
        if reduceTransparency { return isDark(a) ? rgb(0x222A36) : rgb(0xFFFFFF) }
        return isDark(a) ? NSColor(white: 1, alpha: 0.07) : rgb(0xFBF9FB, 0.58)
    }
    static let cardFillHover = NSColor(name: nil) { a in
        if reduceTransparency { return isDark(a) ? rgb(0x2A3340) : rgb(0xF4F7FB) }
        return isDark(a) ? NSColor(white: 1, alpha: 0.11) : rgb(0xFFFFFF, 0.78)
    }
    /// The rim of a card: bright like light on a glass edge.
    static let cardStroke = NSColor(name: nil) { a in
        if increaseContrast { return isDark(a) ? NSColor(white: 1, alpha: 0.45) : NSColor(white: 0, alpha: 0.4) }
        return isDark(a) ? NSColor(white: 1, alpha: 0.13) : NSColor(white: 1, alpha: 0.85)
    }
    static let selectedFill = NSColor(name: nil) { a in
        isDark(a) ? rgb(0x72B5EC, 0.20) : rgb(0x72B5EC, 0.17)
    }
    /// The rim of a picked card, chip or row: sky, or in light under Increase Contrast a deeper sky (4.7:1; in
    /// dark sky itself is 5.9:1 and the deeper one 2.5:1).
    static let selectedRim = NSColor(name: nil) { a in increaseContrast && !isDark(a) ? rgb(0x2F6FAE) : sky }
    /// The bubble with the person's own words in the listening window (label text on it: 9:1 or more).
    static let heardFill = NSColor(name: nil) { a in
        isDark(a) ? rgb(0x72B5EC, 0.26) : rgb(0x72B5EC, 0.30)
    }
    /// The listening window's ground, over the glass: firm enough that its words read the same over a
    /// white page and a dark one (22 Dec 2026: over Gmail they were white on pale grey, 1.9:1).
    /// Worst case now, over pure white or black: text 9:1, secondary text 4.6:1.
    static let hudGround = NSColor(name: nil) { a in
        isDark(a) ? rgb(0x131A25, 0.86) : rgb(0xF8FBFE, 0.88)
    }
    static let answerFill = NSColor(name: nil) { a in isDark(a) ? NSColor(white: 1, alpha: 0.10) : NSColor(white: 1, alpha: 0.95) }
    static let answerRim = NSColor(name: nil) { a in
        if increaseContrast { return isDark(a) ? NSColor(white: 1, alpha: 0.7) : NSColor(white: 0, alpha: 0.6) }
        return isDark(a) ? NSColor(white: 1, alpha: 0.34) : NSColor(white: 0, alpha: 0.30)
    }
    /// A file's row in the listening window at rest: enough to read as a button, quieter than the answer box.
    static let rowFill = NSColor(name: nil) { a in isDark(a) ? NSColor(white: 1, alpha: 0.07) : NSColor(white: 0, alpha: 0.045) }
    /// A row's second line and its number. Stronger than secondaryLabelColor, which is 3.8:1 on a row (this: 5.2:1
    /// or more, 4.6:1 on the marked one in dark).
    static let quietText = NSColor(name: nil) { a in
        if increaseContrast { return isDark(a) ? NSColor(white: 1, alpha: 0.85) : NSColor(white: 0, alpha: 0.82) }
        return isDark(a) ? NSColor(white: 1, alpha: 0.66) : NSColor(white: 0, alpha: 0.62)
    }
    /// Solid ground behind everything when Reduce Transparency is on (and in --render-ui).
    static let solidGround = NSColor(name: nil) { a in
        isDark(a) ? rgb(0x161C26) : rgb(0xF7F6F3)
    }
}

// MARK: - The glass ground

/// The window's background: system glass with the palette's tint, a sheen across the top and
/// a bright rim, all under `content`.
final class GlassBackdrop: NSView {
    /// --render-ui draws offscreen, where no blur can sample the desktop: use the solid ground.
    static var forceSolid = false

    let content = NSView()
    private let sheen = SheenView()
    private var effect: NSView?
    private var observer: NSObjectProtocol?
    private let cornerRadius: CGFloat

    init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        build()
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.build()
        }
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    deinit { observer.map { NSWorkspace.shared.notificationCenter.removeObserver($0) } }

    private var solid: Bool { GlassBackdrop.forceSolid || Brand.reduceTransparency }

    /// (Re)builds the ground for the current accessibility settings; `content` moves along.
    private func build() {
        effect?.removeFromSuperview()
        sheen.removeFromSuperview()
        content.removeFromSuperview()
        let host = NSView()
        host.translatesAutoresizingMaskIntoConstraints = false
        UI.pin(sheen, in: host)
        UI.pin(content, in: host)
        sheen.solid = solid

        if solid {
            let fill = FillView(fill: Brand.solidGround, radius: 0)
            UI.pin(host, in: fill)
            UI.pin(fill, in: self)
            effect = fill
        } else if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.translatesAutoresizingMaskIntoConstraints = false
            glass.style = .regular
            glass.cornerRadius = cornerRadius
            glass.tintColor = NSColor(name: nil) { a in Brand.isDark(a) ? Brand.rgb(0x2B4A6E, 0.30) : Brand.rgb(0xDCEBFA, 0.34) }
            glass.contentView = host
            UI.pin(glass, in: self)
            effect = glass
        } else {
            let blur = NSVisualEffectView()
            blur.translatesAutoresizingMaskIntoConstraints = false
            blur.blendingMode = .behindWindow
            blur.material = .underWindowBackground
            blur.state = .active
            UI.pin(host, in: blur)
            UI.pin(blur, in: self)
            effect = blur
        }
        needsLayout = true
    }
}

/// The palette's light inside the glass: sky from the top left, dusk from the bottom right,
/// a soft sheen across the top and a bright one-pixel rim. Drawn per appearance.
final class SheenView: NSView {
    var solid = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let dark = Brand.isDark(effectiveAppearance)
        let b = bounds
        // Tint: two soft washes, kept low so the desktop still shows through.
        let k: CGFloat = solid ? 0.6 : 1
        let skyWash = NSGradient(colors: [Brand.rgb(0x72B5EC, (dark ? 0.20 : 0.26) * k), Brand.rgb(0x72B5EC, 0)])
        skyWash?.draw(fromCenter: NSPoint(x: b.minX + b.width * 0.12, y: b.maxY - b.height * 0.05), radius: 0,
                      toCenter: NSPoint(x: b.minX + b.width * 0.12, y: b.maxY - b.height * 0.05), radius: b.width * 0.75,
                      options: [])
        let duskWash = NSGradient(colors: [Brand.rgb(0xBDB6D3, (dark ? 0.16 : 0.30) * k), Brand.rgb(0xBDB6D3, 0)])
        duskWash?.draw(fromCenter: NSPoint(x: b.maxX - b.width * 0.08, y: b.minY + b.height * 0.04), radius: 0,
                       toCenter: NSPoint(x: b.maxX - b.width * 0.08, y: b.minY + b.height * 0.04), radius: b.width * 0.7,
                       options: [])
        guard !solid else { return }
        // Sheen: light falling on the top of the glass.
        let sheen = NSGradient(colors: [NSColor(white: 1, alpha: dark ? 0.10 : 0.34), NSColor(white: 1, alpha: 0)])
        sheen?.draw(in: NSRect(x: b.minX, y: b.maxY - b.height * 0.42, width: b.width, height: b.height * 0.42), angle: -90)
        // Rim: a bright top edge that fades down the sides.
        let rim = NSBezierPath(rect: NSRect(x: b.minX, y: b.maxY - 1, width: b.width, height: 1))
        NSColor(white: 1, alpha: dark ? 0.22 : 0.75).setFill()
        rim.fill()
    }
}

// MARK: - Scroll edge fade

/// Holds a scroll view and fades its content out at the top and bottom edges, so a long list
/// melts into the glass instead of being cut off (liquid-glass.md › Scroll edge effect).
final class EdgeFadeView: NSView {
    private let fade = CAGradientLayer()

    init(_ scroll: NSScrollView) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        UI.pin(scroll, in: self)
        fade.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        layer?.mask = fade
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        fade.frame = bounds
        let h = max(bounds.height, 1)
        // Layer y runs bottom-up here: the 28 pt bottom fade sits above the buttons.
        fade.locations = [0, NSNumber(value: Double(28 / h)), NSNumber(value: Double(1 - 6 / h)), 1]
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        CATransaction.commit()
    }
}

// MARK: - A frosted panel for rows

/// Rows on a frosted card (snow, see-through) with a bright rim and a soft drop shadow.
final class GlassPanel: NSView {
    private let stack = UI.vstack([], spacing: 0, alignment: .leading)
    var radius: CGFloat = 14 { didSet { needsDisplay = true } }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.shadowColor = Brand.rgb(0x2A3A55).cgColor
        layer?.shadowOpacity = 0.10
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -3)
        UI.pin(stack, in: self)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let p = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        Brand.cardFill.setFill(); p.fill()
        Brand.cardStroke.setStroke(); p.lineWidth = 1; p.stroke()
    }

    func setRows(_ rows: [NSView]) {
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        for (i, row) in rows.enumerated() {
            if i > 0 {
                let line = HairlineView()
                let wrap = NSView()
                wrap.translatesAutoresizingMaskIntoConstraints = false
                wrap.addSubview(line)
                NSLayoutConstraint.activate([
                    line.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: Space.l),
                    line.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -Space.l),
                    line.topAnchor.constraint(equalTo: wrap.topAnchor),
                    line.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
                ])
                stack.addFullWidth(wrap)
            }
            stack.addFullWidth(row)
        }
    }
}

// MARK: - Press feedback shared by the controls

extension NSView {
    /// Scales the view's layer about its centre (layers of NSViews anchor at the corner).
    func setPressScale(_ s: CGFloat, animated: Bool) {
        guard let layer = layer else { return }
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        var t = CATransform3DMakeTranslation(-c.x, -c.y, 0)
        t = CATransform3DConcat(t, CATransform3DMakeScale(s, s, 1))
        t = CATransform3DConcat(t, CATransform3DMakeTranslation(c.x, c.y, 0))
        if animated && !Brand.reduceMotion {
            let a = CABasicAnimation(keyPath: "transform")
            a.fromValue = layer.presentation()?.transform ?? layer.transform
            a.toValue = t
            a.duration = s < 1 ? 0.10 : 0.18
            a.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            layer.add(a, forKey: "press")
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.transform = t
        CATransaction.commit()
    }
}

// MARK: - Choice card (one of a few, like a big radio button)

/// [icon tile]  Title                         (◯ / ✓)
///              One line on what it means
/// Click or Space picks it; ↑ ↓ move between the cards of one group (radio group).
final class ChoiceCard: NSView {
    var isSelected = false { didSet { needsDisplay = true; updateAccessibility(); mark.needsDisplay = true } }
    var onSelect: (() -> Void)?
    /// The cards of one group, for arrow keys.
    weak var previous: ChoiceCard?
    weak var next: ChoiceCard?

    private let title: String
    private let detail: String
    private let mark = SelectionMark()
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private let radius: CGFloat = 16

    init(symbol: String, title: String, detail: String, width: CGFloat) {
        self.title = title
        self.detail = detail
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.shadowColor = Brand.rgb(0x2A3A55).cgColor
        layer?.shadowOpacity = 0.10
        layer?.shadowRadius = 12
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        let tile = IconTile(symbol: symbol)
        let t = UI.label(title, .title)
        t.font = .systemFont(ofSize: 15, weight: .semibold)
        // Insets 16 + 18, tile 44, mark 22, two 16 pt gaps: the text gets the rest, exactly.
        let textWidth = width - (Space.l + Space.l + 2) - 44 - 22 - Space.l * 2
        let d = UI.wrapping(detail, .body, width: textWidth)
        d.textColor = .secondaryLabelColor
        d.font = .systemFont(ofSize: 12.5)
        let text = UI.vstack([t, d], spacing: 3)
        text.widthAnchor.constraint(equalToConstant: textWidth).isActive = true
        let row = UI.hstack([tile, text, mark], spacing: Space.l, alignment: .centerY)
        UI.pin(row, in: self, insets: NSEdgeInsets(top: Space.l, left: Space.l, bottom: Space.l, right: Space.l + 2))
        widthAnchor.constraint(equalToConstant: width).isActive = true
        mark.card = self

        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(title)
        setAccessibilityHelp(detail)
        updateAccessibility()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func updateAccessibility() {
        setAccessibilityValue(isSelected ? 1 : 0)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }
    override func accessibilityPerformPress() -> Bool { choose(); return true }

    func choose() {
        guard !isSelected else { return }
        onSelect?()
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: isSelected ? 1 : 0.5, dy: isSelected ? 1 : 0.5)
        let p = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        (hovering && !isSelected ? Brand.cardFillHover : Brand.cardFill).setFill()
        p.fill()
        if isSelected {
            Brand.selectedFill.setFill(); p.fill()
            Brand.selectedRim.setStroke(); p.lineWidth = 2; p.stroke()
        } else {
            Brand.cardStroke.setStroke(); p.lineWidth = 1; p.stroke()
        }
    }

    // Pointer: hover brightens, press scales to 0.985, release inside picks.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        setPressScale(0.985, animated: true)
        var inside = true
        while let e = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            inside = bounds.contains(convert(e.locationInWindow, from: nil))
            if e.type == .leftMouseUp { break }
        }
        setPressScale(1, animated: true)
        if inside { window?.makeFirstResponder(self); choose() }
    }

    // Keyboard: a focus ring the shape of the card, Space picks, arrows move.
    override var acceptsFirstResponder: Bool { true }
    /// One Tab stop for the group, on the picked card; arrows move within it.
    override var canBecomeKeyView: Bool { isSelected }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else {
            super.keyDown(with: event); return
        }
        switch event.keyCode {
        case 49: choose()                                                     // Space
        case 125, 124: if let n = next { window?.makeFirstResponder(n); n.choose() }     // ↓ →
        case 126, 123: if let p = previous { window?.makeFirstResponder(p); p.choose() } // ↑ ←
        default: super.keyDown(with: event)
        }
    }
}

/// The ◯ / ✓ at the end of a choice card (shape, not colour alone, says which is picked).
private final class SelectionMark: NSView {
    weak var card: ChoiceCard?
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 22).isActive = true
        heightAnchor.constraint(equalToConstant: 22).isActive = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        if card?.isSelected == true {
            Brand.sky.setFill()
            NSBezierPath(ovalIn: r).fill()
            let check = NSBezierPath()
            check.move(to: NSPoint(x: r.minX + r.width * 0.28, y: r.midY))
            check.line(to: NSPoint(x: r.minX + r.width * 0.44, y: r.minY + r.height * 0.32))
            check.line(to: NSPoint(x: r.maxX - r.width * 0.26, y: r.maxY - r.height * 0.32))
            check.lineWidth = 2; check.lineCapStyle = .round; check.lineJoinStyle = .round
            Brand.ink.setStroke(); check.stroke()
        } else {
            let ring = NSBezierPath(ovalIn: r.insetBy(dx: 0.5, dy: 0.5))
            (Brand.increaseContrast ? NSColor.labelColor : NSColor.secondaryLabelColor).setStroke()
            ring.lineWidth = 1.5; ring.stroke()
        }
    }
}

/// A rounded tile with an SF Symbol: snow glass with the symbol in sky-to-dusk ink.
final class IconTile: NSView {
    init(symbol: String, size: CGFloat = 44) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size).isActive = true
        heightAnchor.constraint(equalToConstant: size).isActive = true
        let iv = NSImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        if #available(macOS 11.0, *) {
            let cfg = NSImage.SymbolConfiguration(pointSize: size * 0.43, weight: .medium)
            iv.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        }
        iv.contentTintColor = NSColor(name: nil) { a in Brand.isDark(a) ? Brand.rgb(0xA9D2F5) : Brand.rgb(0x2F6FAE) }
        iv.setAccessibilityElement(false)
        addSubview(iv)
        NSLayoutConstraint.activate([iv.centerXAnchor.constraint(equalTo: centerXAnchor),
                                     iv.centerYAnchor.constraint(equalTo: centerYAnchor)])
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func draw(_ dirtyRect: NSRect) {
        let dark = Brand.isDark(effectiveAppearance)
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let p = NSBezierPath(roundedRect: r, xRadius: bounds.width * 0.27, yRadius: bounds.width * 0.27)
        let g = NSGradient(colors: dark ? [Brand.rgb(0x72B5EC, 0.30), Brand.rgb(0xBDB6D3, 0.18)]
                                        : [Brand.rgb(0xE6F2FC), Brand.rgb(0xEDEAF4)])
        g?.draw(in: p, angle: -60)
        NSColor(white: 1, alpha: dark ? 0.18 : 0.9).setStroke(); p.lineWidth = 1; p.stroke()
    }
}

// MARK: - Capsule buttons

/// A capsule button drawn for the glass. `.primary`: the one sky button per screen (navy ink).
/// `.secondary`: frosted snow with a bright rim. `.plain`: text only. `.chosen`: the picked
/// chip of a group (sky tint and rim, like a selected card).
final class GlassButton: NSButton {
    enum Style { case primary, secondary, plain, chosen }
    /// A small drawn check before the title (a connected account), not a text glyph.
    var showsCheck = false { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var style: Style = .secondary { didSet { needsDisplay = true; invalidateIntrinsicContentSize() } }
    var onPress: (() -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private var height: CGFloat = 34

    convenience init(_ title: String, style: Style, small: Bool = false, onPress: (() -> Void)? = nil) {
        self.init(frame: .zero)
        self.title = title
        self.style = style
        self.onPress = onPress
        self.height = small ? 28 : 34
        isBordered = false
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(fire)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @objc private func fire() { onPress?() }
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true; setAccessibilityLabel(title) } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    func makeDefault() { keyEquivalent = "\r" }

    private var labelFont: NSFont {
        .systemFont(ofSize: height < 30 ? 12.5 : 14, weight: style == .primary || style == .chosen ? .semibold : .medium)
    }
    private var textColor: NSColor {
        switch style {
        case .primary, .chosen: return Brand.ink
        case .secondary: return .labelColor
        case .plain: return hovering ? .labelColor : .secondaryLabelColor
        }
    }

    override var intrinsicContentSize: NSSize {
        let w = (title as NSString).size(withAttributes: [.font: labelFont]).width
        let pad: CGFloat = style == .plain ? 10 : (height < 30 ? 14 : 20)
        return NSSize(width: ceil(w) + pad * 2 + (showsCheck ? 16 : 0), height: height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        // The listening window is almost never the key one, and its buttons still answer the pointer.
        let active: NSTrackingArea.Options = window?.styleMask.contains(.nonactivatingPanel) == true ? .activeAlways : .activeInKeyWindow
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, active, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    // A button hidden or removed under the pointer never hears mouseExited.
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); hovering = false; pressed = false }
    override func viewDidHide() { super.viewDidHide(); hovering = false }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
        setPressScale(0.97, animated: true)
        super.mouseDown(with: event)       // tracks until the mouse goes up, then fires the action
        pressed = false
        setPressScale(1, animated: true)
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = Brand.isDark(effectiveAppearance)
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let p = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        // Disabled stays readable: the fill fades more than the words.
        let alpha: CGFloat = isEnabled ? 1 : 0.5
        switch style {
        case .primary:
            let top = hovering ? Brand.rgb(0x82C0F0) : Brand.sky
            let bottom = pressed ? Brand.rgb(0x4E93D0) : Brand.skyDeep
            NSGradient(colors: [top.withAlphaComponent(alpha), bottom.withAlphaComponent(alpha)])?.draw(in: p, angle: -90)
            // Light on the top edge of the capsule.
            NSColor(white: 1, alpha: 0.45 * alpha).setStroke(); p.lineWidth = 1; p.stroke()
        case .secondary:
            let fill = dark ? NSColor(white: 1, alpha: hovering ? 0.16 : 0.10) : Brand.rgb(0xFFFFFF, hovering ? 0.85 : 0.6)
            fill.withAlphaComponent(fill.alphaComponent * alpha).setFill(); p.fill()
            let rim = Brand.cardStroke
            rim.withAlphaComponent(rim.alphaComponent * alpha).setStroke(); p.lineWidth = 1; p.stroke()
        case .plain:
            if hovering && isEnabled {
                (dark ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 1, alpha: 0.45)).setFill(); p.fill()
            }
        case .chosen:
            // The picked chip of a group: solid sky with ink (fill, weight and words differ, not a tint).
            NSGradient(colors: [Brand.sky.withAlphaComponent(alpha), Brand.skyDeep.withAlphaComponent(alpha)])?.draw(in: p, angle: -90)
            Brand.selectedRim.setStroke(); p.lineWidth = 1; p.stroke()
        }
        let textAlpha: CGFloat = isEnabled ? 1 : (style == .primary ? 0.75 : 0.5)
        let ink = textColor
        let attrs: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: ink.withAlphaComponent(ink.alphaComponent * textAlpha)]
        let s = (title as NSString).size(withAttributes: attrs)
        let checkW: CGFloat = showsCheck ? 16 : 0
        let x = (bounds.width - s.width - checkW) / 2
        if showsCheck {
            let cy = bounds.midY, cx = x + 5
            let up: CGFloat = isFlipped ? -1 : 1   // NSButton draws flipped: y grows downward
            let c = NSBezierPath()
            c.move(to: NSPoint(x: cx - 4, y: cy))
            c.line(to: NSPoint(x: cx - 1.2, y: cy - 3 * up))
            c.line(to: NSPoint(x: cx + 4.5, y: cy + 3.5 * up))
            c.lineWidth = 1.8; c.lineCapStyle = .round; c.lineJoinStyle = .round
            (style == .chosen ? Brand.ink : Palette.success).setStroke(); c.stroke()
        }
        (title as NSString).draw(at: NSPoint(x: x + checkW, y: (bounds.height - s.height) / 2 + 0.5), withAttributes: attrs)
    }
}

// MARK: - Key field

/// A text field on a frosted capsule (secure for API keys). The focus ring follows the capsule.
final class GlassKeyField: NSView {
    let field: NSTextField

    init(placeholder: String, width: CGFloat, secure: Bool = true) {
        field = secure ? KeyTextField() : RingTextField()
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        field.translatesAutoresizingMaskIntoConstraints = false
        field.isBezeled = false
        field.drawsBackground = false
        field.font = .systemFont(ofSize: 14)
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilityLabel(placeholder)
        addSubview(field)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 40),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    // The whole capsule is the field: a click anywhere puts the caret in it.
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(field) }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() {
        guard field.isEnabled else { return }
        addCursorRect(bounds, cursor: .iBeam)
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let p = NSBezierPath(roundedRect: r, xRadius: 12, yRadius: 12)
        Brand.cardFillHover.setFill(); p.fill()
        Brand.cardStroke.setStroke(); p.lineWidth = 1; p.stroke()
    }
}

/// The ring is drawn around the whole capsule (12 pt radius), not the bare text area.
final class KeyTextField: NSSecureTextField {
    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: -16, dy: -(20 - bounds.height / 2)) }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 12, yRadius: 12).fill()
    }
}

/// The same for plain text (a model name).
final class RingTextField: NSTextField {
    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: -16, dy: -(20 - bounds.height / 2)) }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 12, yRadius: 12).fill()
    }
}

// MARK: - Small pieces

enum Glass {
    /// The page title: 26 pt bold, tight tracking (large type reads too loose at 0).
    static func title(_ text: String) -> NSTextField {
        let f = NSTextField(wrappingLabelWithString: text)
        f.isSelectable = false
        f.alignment = .center
        f.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 26, weight: .bold), .kern: -0.5, .foregroundColor: NSColor.labelColor,
            .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .center; return p }(),
        ])
        f.setAccessibilityRole(.staticText)
        return f
    }

    static func subtitle(_ text: String, width: CGFloat) -> NSTextField {
        let f = UI.wrapping(text, .body, width: width)
        f.font = .systemFont(ofSize: 14)
        f.textColor = .secondaryLabelColor
        f.alignment = .center
        return f
    }

    /// "✓ Allowed" in green with a symbol (never colour alone).
    static func done(_ text: String) -> NSView {
        Rows.status(text)
    }

    /// A row on a GlassPanel: [tile] title / subtitle … accessory.
    static func row(symbol: String, title: String, tag: String? = nil, subtitle: String?, lines: [NSView] = [],
                    accessory: NSView?, width: CGFloat) -> NSView {
        let tile = IconTile(symbol: symbol, size: 34)
        let t = UI.label(title, .headline)
        t.font = .systemFont(ofSize: 13.5, weight: .semibold)
        var head: [NSView] = [t]
        if let tag = tag { head.append(Rows.tag(tag)) }
        head.append(UI.spacer())
        let headLine = UI.hstack(head, spacing: Space.s)
        // 150 pt for the control on the right; a switch or a key cap needs less, a shortcut with
        // its Default button more.
        let accessoryWidth: CGFloat = accessory.map { a -> CGFloat in
            let fit = ceil(a.fittingSize.width)
            if a is BrandSwitch || a is KeycapView { return max(38, fit) }
            return min(300, max(150, fit))
        } ?? 0
        let textWidth = width - Space.l * 2 - 34 - Space.m - accessoryWidth - Space.m
        let text = UI.vstack([], spacing: 3)
        text.addFullWidth(headLine)
        if let s = subtitle, !s.isEmpty {
            let l = UI.wrapping(s, .secondary, width: textWidth)
            l.font = .systemFont(ofSize: 12)
            text.addArrangedSubview(l)
        }
        for l in lines { text.addArrangedSubview(l) }
        text.widthAnchor.constraint(equalToConstant: textWidth).isActive = true
        var items: [NSView] = [tile, text, UI.spacer()]
        if let a = accessory {
            a.setContentHuggingPriority(.required, for: .horizontal)
            items.append(a)
        }
        let row = UI.hstack(items, spacing: Space.m, alignment: .centerY)
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        UI.pin(row, in: wrap, insets: NSEdgeInsets(top: Space.m + 2, left: Space.l, bottom: Space.m + 2, right: Space.l))
        return wrap
    }

    /// A one-line note with a symbol: warning (orange triangle) or info.
    static func note(_ text: String, warning: Bool = false, width: CGFloat) -> NSView {
        let icon = UI.symbol(warning ? .warning : .info, size: 12, tint: warning ? Palette.warning : .secondaryLabelColor)
        let l = UI.wrapping(text, .secondary, width: width - 22)
        l.font = .systemFont(ofSize: 12)
        if warning { l.textColor = .labelColor }
        return UI.hstack([icon, l], spacing: Space.xs + 2, alignment: .top)
    }

    /// A small determinate bar with "1.2 of 3.3 GB · 45%".
    static func progress(fraction: Double, caption: String, name: String, width: CGFloat) -> (NSView, NSProgressIndicator, NSTextField) {
        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0; bar.maxValue = 1
        bar.doubleValue = max(0, min(1, fraction))
        bar.controlSize = .small
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.widthAnchor.constraint(equalToConstant: width).isActive = true
        bar.setAccessibilityLabel("Downloading \(name)")
        bar.setAccessibilityValueDescription(caption)
        let cap = UI.label(caption, .secondary)
        cap.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        cap.setAccessibilityElement(false)
        return (UI.vstack([bar, cap], spacing: 0), bar, cap)
    }
}
