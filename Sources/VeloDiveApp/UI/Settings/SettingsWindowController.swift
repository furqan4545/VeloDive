// "VeloDive Settings" (redesigned 21 Dec 2026): the setup window's glass and colours, a sidebar
// of eight pages with one topic each, and the page on the right under its title. It reopens on
// the last page used (settings.md › Desktop). Minimize stays available; the window doesn't resize.
//
// Motion: a page change cross-fades with a 6 pt rise (0.2 s, strong ease-out); Reduce Motion
// fades only. The sidebar's selection changes in place (it's pressed often).

import AppKit
import QuartzCore
import VeloDiveShared

final class SettingsWindowController: NSWindowController {
    private static let paneKey = "ui.settingsPane"
    static let size = NSSize(width: 900, height: 680)
    static let sidebarWidth: CGFloat = 220
    static let columnWidth: CGFloat = 600

    private unowned let model: AppModel
    private let backdrop = GlassBackdrop(cornerRadius: 0)
    private let main = NSView()
    private var items: [SettingsPane: SidebarItem] = [:]
    private var pages: [SettingsPane: OnboardingPage] = [:]
    private var shown: (pane: SettingsPane, view: NSView)?

    init(model: AppModel) {
        self.model = model
        let window = GlassWindow(contentRect: NSRect(origin: .zero, size: SettingsWindowController.size),
                                 styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                                 backing: .buffered, defer: true)
        window.title = "VeloDive Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.autorecalculatesKeyViewLoop = true
        window.initialFirstResponder = nil
        super.init(window: window)
        buildChrome()
        let last = model.settings.defaults.string(forKey: SettingsWindowController.paneKey).flatMap { SettingsPane(rawValue: $0) }
        select(last ?? .general, animated: false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(pane: SettingsPane?) {
        if let p = pane { select(p, animated: false) }
        guard let w = window else { return }
        if !w.isVisible { w.center() }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        if w.firstResponder is NSTextView { w.makeFirstResponder(nil) }
    }

    func select(_ pane: SettingsPane) { select(pane, animated: false) }

    // MARK: - Layout

    private func buildChrome() {
        guard let window = window else { return }
        window.contentView = backdrop
        let content = backdrop.content

        // Sidebar: the mark and name, then one item per page.
        let sidebar = SidebarGround()
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 30).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 30).isActive = true
        icon.setAccessibilityElement(false)
        let name = UI.label("VeloDive", .headline)
        name.font = .systemFont(ofSize: 15, weight: .bold)
        let brand = UI.hstack([icon, name], spacing: Space.s, alignment: .centerY)
        let list = UI.vstack([], spacing: 2, alignment: .leading)
        for pane in SettingsPane.allCases {
            let item = SidebarItem(pane: pane) { [weak self] in self?.select(pane, animated: true) }
            items[pane] = item
            list.addFullWidth(item)
        }
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.list)
        list.setAccessibilityLabel("Settings pages")
        [brand, list].forEach { sidebar.addSubview($0); $0.translatesAutoresizingMaskIntoConstraints = false }

        main.translatesAutoresizingMaskIntoConstraints = false
        main.wantsLayer = true
        [sidebar, main].forEach { content.addSubview($0) }
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: content.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: SettingsWindowController.sidebarWidth),
            brand.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 52),
            brand.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: Space.l + 2),
            list.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: Space.l),
            list.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: Space.s + 2),
            list.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -(Space.s + 2)),
            main.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            main.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            main.topAnchor.constraint(equalTo: content.topAnchor),
            main.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
    }

    private func page(for pane: SettingsPane) -> OnboardingPage {
        if let p = pages[pane] { return p }
        let w = SettingsWindowController.columnWidth
        let p: OnboardingPage
        switch pane {
        case .general: p = GeneralSettingsPage(model: model, width: w)
        case .handsFree: p = HandsFreeSettingsPage(model: model, width: w)
        case .listening: p = OnboardingVoicePage(model: model, width: w)
        case .voice: p = VoiceSettingsPage(model: model, width: w)
        case .brain: p = BrainSettingsPage(model: model, width: w)
        case .screen: p = ScreenSettingsPage(model: model, width: w)
        case .memory: p = MemorySettingsPage(model: model, width: w)
        case .permissions: p = OnboardingPermissionsPage(model: model, width: w)
        }
        p.showsPrimaryInline = true
        pages[pane] = p
        return p
    }

    /// The page under its title and one line, in a scroll view that fades at its edges.
    private func container(for pane: SettingsPane) -> NSView {
        let col = SettingsWindowController.columnWidth
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        let title = UI.label(pane.title, .headline)
        title.attributedStringValue = NSAttributedString(string: pane.title, attributes: [
            .font: NSFont.systemFont(ofSize: 24, weight: .bold), .kern: -0.4, .foregroundColor: NSColor.labelColor,
        ])
        title.setAccessibilityRole(.staticText)
        let subtitle = UI.wrapping(pane.subtitle, .secondary, width: col)
        subtitle.font = .systemFont(ofSize: 13)
        let p = page(for: pane)
        p.removeFromSuperview()
        let pad = NSView()
        pad.translatesAutoresizingMaskIntoConstraints = false
        UI.pin(p, in: pad, insets: NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8))
        let scroll = makeScrollContainer(pad, width: col + 16)
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 12, left: 0, bottom: 32, right: 0)
        let faded = EdgeFadeView(scroll)
        [title, subtitle, faded].forEach { box.addSubview($0); $0.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: box.topAnchor, constant: 46),
            title.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 40),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: Space.xs),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            faded.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: Space.m),
            faded.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 32),
            faded.widthAnchor.constraint(equalToConstant: col + 16),
            faded.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        p.refresh(force: true)
        if pane == .brain, model.store.llmScan == .done { model.rescanLLMs() }   // fresh numbers
        return box
    }

    private func select(_ pane: SettingsPane, animated: Bool) {
        for (p, item) in items { item.selected = p == pane }
        model.settings.defaults.set(pane.rawValue, forKey: SettingsWindowController.paneKey)
        guard shown?.pane != pane else { return }
        let old = shown?.view
        let box = container(for: pane)
        main.addSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: main.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: main.trailingAnchor),
            box.topAnchor.constraint(equalTo: main.topAnchor),
            box.bottomAnchor.constraint(equalTo: main.bottomAnchor),
        ])
        shown = (pane, box)
        window?.title = "VeloDive Settings – \(pane.title)"
        // No text box takes the caret by itself (it would blink until clicked away).
        DispatchQueue.main.async { [weak self] in
            if let w = self?.window, w.firstResponder is NSTextView { w.makeFirstResponder(nil) }
        }
        guard animated, let leaving = old, window?.isVisible == true else { old?.removeFromSuperview(); return }
        main.layoutSubtreeIfNeeded()
        let move = !Brand.reduceMotion
        let ease = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
        if let l = box.layer {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0; fade.toValue = 1; fade.duration = 0.2; fade.timingFunction = ease
            l.add(fade, forKey: "in")
            if move {
                let rise = CABasicAnimation(keyPath: "transform.translation.y")
                rise.fromValue = -6; rise.toValue = 0; rise.duration = 0.2; rise.timingFunction = ease
                l.add(rise, forKey: "rise")
            }
        }
        // The old page goes faster than the new one arrives.
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            leaving.animator().alphaValue = 0
        }, completionHandler: { leaving.removeFromSuperview() })
    }
}

// MARK: - Sidebar

/// The sidebar's ground: a little more frost than the page, and a hairline on its right edge.
private final class SidebarGround: NSView {
    override var wantsUpdateLayer: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func updateLayer() {
        let dark = Brand.isDark(effectiveAppearance)
        layer?.backgroundColor = (Brand.reduceTransparency
            ? (dark ? Brand.rgb(0x1B222D) : Brand.rgb(0xEEF1F5))
            : (dark ? NSColor(white: 1, alpha: 0.035) : NSColor(white: 1, alpha: 0.32))).cgColor
        let edge = layer?.sublayers?.first(where: { $0.name == "edge" }) ?? {
            let e = CALayer(); e.name = "edge"; layer?.addSublayer(e); return e
        }()
        edge.backgroundColor = (dark ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 0, alpha: 0.07)).cgColor
        edge.frame = CGRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height)
    }
    override func layout() { super.layout(); needsDisplay = true; updateLayer() }
}

/// One page in the sidebar: a sky symbol and its name. Picked: a soft sky fill with a sky rim.
private final class SidebarItem: NSButton {
    var selected = false { didSet { needsDisplay = true; setAccessibilityValue(selected ? 1 : 0) } }
    private var hovering = false { didSet { needsDisplay = true } }
    private let onPick: () -> Void
    private let symbol: NSImage?
    private let pane: SettingsPane

    init(pane: SettingsPane, onPick: @escaping () -> Void) {
        self.pane = pane
        self.onPick = onPick
        // SF Symbols exist from macOS 11; on 10.15 the sidebar shows the page names alone.
        if #available(macOS 11.0, *) {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            symbol = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        } else {
            symbol = nil
        }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        title = pane.title
        target = self
        action = #selector(pressed)
        heightAnchor.constraint(equalToConstant: 32).isActive = true
        setAccessibilityRole(.button)
        setAccessibilityLabel(pane.title)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func pressed() { onPick() }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); hovering = false }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill() }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let shape = NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8)
        if selected {
            // A frosted pill that reads on any desktop behind the glass, with a sky rim.
            Brand.cardFillHover.setFill(); shape.fill()
            Brand.selectedFill.setFill(); shape.fill()
            Brand.selectedRim.withAlphaComponent(0.7).setStroke(); shape.lineWidth = 1; shape.stroke()
        } else if hovering || isHighlighted {
            // A soft grey on dark glass (white text stays 7:1+), a light frost on light glass;
            // a touch stronger while pressed.
            let dark = Brand.isDark(effectiveAppearance)
            let a: CGFloat = dark ? (isHighlighted ? 0.12 : 0.07) : (isHighlighted ? 0.6 : 0.42)
            NSColor(white: dark ? 1 : 1, alpha: a).setFill(); shape.fill()
            if dark { NSColor(white: 1, alpha: 0.06).setStroke(); shape.lineWidth = 1; shape.stroke() }
        }
        // The symbol in a small sky square; on the picked row it is filled sky with ink.
        let tile = NSRect(x: 8, y: (bounds.height - 22) / 2, width: 22, height: 22)
        let tileShape = NSBezierPath(roundedRect: tile, xRadius: 6, yRadius: 6)
        (selected ? Brand.sky : Brand.sky.withAlphaComponent(0.2)).setFill()
        tileShape.fill()
        if let img = symbol {
            let tint: NSColor = selected ? Brand.ink : (Brand.isDark(effectiveAppearance) ? Brand.ice : Brand.skyDeep)
            let tinted = img.copy() as! NSImage
            tinted.isTemplate = false
            tinted.lockFocus()
            tint.set()
            NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
            tinted.unlockFocus()
            let s = tinted.size
            tinted.draw(in: NSRect(x: tile.midX - s.width / 2, y: tile.midY - s.height / 2, width: s.width, height: s.height))
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: selected ? .semibold : .regular),
            .foregroundColor: NSColor.labelColor,
        ]
        let text = NSAttributedString(string: pane.title, attributes: attrs)
        let h = text.size().height
        text.draw(at: NSPoint(x: tile.maxX + 10, y: (bounds.height - h) / 2))
    }
}
