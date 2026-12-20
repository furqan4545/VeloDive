// Building blocks shared by the onboarding steps and the settings panes: list rows, a small
// tag, a keycap, a determinate progress line, and a vertical scroll container.

import AppKit

enum Rows {
    /// A list row: [icon] [title + tag / subtitle / note] … [accessory].
    /// `dimmed` greys the text for things VeloDive can't use (with the note saying why).
    static func make(icon: NSView? = nil, title: String, tag: NSView? = nil, subtitle: String? = nil,
                     note: String? = nil, extra: NSView? = nil, accessory: NSView? = nil,
                     dimmed: Bool = false, textWidth: CGFloat) -> NSView {
        let t = UI.label(title, .body)
        t.font = .systemFont(ofSize: 13, weight: .medium)
        if dimmed { t.textColor = .secondaryLabelColor }
        var titleRow: [NSView] = [t]
        if let tag = tag { titleRow.append(tag) }
        titleRow.append(UI.spacer())   // takes the slack, so a tag keeps its own size
        let titleLine = UI.hstack(titleRow, spacing: Space.s, alignment: .centerY)

        var lines: [NSView] = [titleLine]
        if let s = subtitle, !s.isEmpty {
            let l = UI.wrapping(s, dimmed ? .tertiary : .secondary, width: textWidth)
            lines.append(l)
        }
        if let n = note, !n.isEmpty {
            let l = UI.wrapping(n, .tertiary, width: textWidth)
            lines.append(l)
        }
        if let e = extra { lines.append(e) }
        let text = UI.vstack([], spacing: 2, alignment: .leading)
        for (i, l) in lines.enumerated() {
            if i == 0 { text.addFullWidth(l) } else { text.addArrangedSubview(l) }
            // A progress line sits a little apart from the words above it.
            if l === extra { text.setCustomSpacing(Space.s, after: lines[max(0, i - 1)]) }
        }
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // Prefer the planned width, but give way if the accessory turns out wider.
        text.widthAnchor.constraint(lessThanOrEqualToConstant: textWidth).isActive = true
        let preferred = text.widthAnchor.constraint(equalToConstant: textWidth)
        preferred.priority = .init(200)
        preferred.isActive = true

        var parts: [NSView] = []
        if let i = icon { parts.append(i) }
        parts.append(text)
        parts.append(UI.spacer())
        if let a = accessory { parts.append(a) }
        let row = UI.hstack(parts, spacing: Space.m, alignment: .centerY)
        if let i = icon { i.setContentHuggingPriority(.required, for: .horizontal) }
        let wrapped = paddedRow(row)
        wrapped.setAccessibilityElement(false)
        return wrapped
    }

    /// "✓ Allowed" / "✓ In Use": a status shown with a symbol and words, never colour alone.
    static func status(_ text: String, glyph: Glyph = .check, tint: NSColor = Palette.success) -> NSView {
        let icon = UI.symbol(glyph, size: 14, weight: .medium, tint: tint)
        let l = UI.label(text, .secondary)
        l.font = .systemFont(ofSize: 12)
        let s = UI.hstack([icon, l], spacing: Space.xs)
        s.setAccessibilityElement(true)
        s.setAccessibilityRole(.staticText)
        s.setAccessibilityLabel(text)
        return s
    }

    /// A small spinner with words ("Loading…").
    static func busy(_ text: String) -> NSView {
        let p = NSProgressIndicator()
        p.style = .spinning
        p.controlSize = .small
        p.translatesAutoresizingMaskIntoConstraints = false
        p.widthAnchor.constraint(equalToConstant: 16).isActive = true
        p.heightAnchor.constraint(equalToConstant: 16).isActive = true
        p.startAnimation(nil)
        let l = UI.label(text, .secondary)
        l.font = .systemFont(ofSize: 12)
        return UI.hstack([p, l], spacing: Space.s)
    }

    /// A rounded outline tag: "Can see the screen", "Recommended", "Optional".
    static func tag(_ text: String, glyph: Glyph? = nil) -> NSView {
        let box = FillView(fill: nil, stroke: .tertiaryLabelColor, radius: 4)
        var parts: [NSView] = []
        if let g = glyph { parts.append(UI.symbol(g, size: 10, weight: .medium, tint: .secondaryLabelColor)) }
        let l = UI.label(text, .secondary)
        l.font = .systemFont(ofSize: 10, weight: .medium)
        parts.append(l)
        let s = UI.hstack(parts, spacing: 3)
        UI.pin(s, in: box, insets: NSEdgeInsets(top: 1, left: 5, bottom: 1, right: 5))
        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setAccessibilityElement(true)
        box.setAccessibilityRole(.staticText)
        box.setAccessibilityLabel(text)
        return box
    }

    /// A determinate progress bar with a caption under it ("45 MB of 90 MB").
    static func progress(fraction: Double, caption: String, width: CGFloat) -> NSView {
        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.doubleValue = max(0, min(1, fraction))
        bar.controlSize = .small
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.widthAnchor.constraint(equalToConstant: width).isActive = true
        bar.setAccessibilityLabel(caption)
        let c = UI.label(caption, .secondary)
        c.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        return UI.vstack([bar, c], spacing: Space.xs)
    }

    /// A section heading above a group (17 pt semibold).
    static func heading(_ text: String) -> NSTextField {
        let h = UI.label(text, .headline)
        h.setAccessibilityRole(.staticText)
        return h
    }
}

/// A key drawn like a keycap, for "Hold [Right ⌥] and speak".
final class KeycapView: NSView {
    private let text: String

    init(_ text: String) {
        self.text = text
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(text)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private var attrs: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: NSColor.labelColor]
    }

    override var intrinsicContentSize: NSSize {
        let s = (text as NSString).size(withAttributes: attrs)
        return NSSize(width: max(36, ceil(s.width) + 24), height: 32)
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 1.5)
        // A slightly darker "skirt" under the cap gives it depth without a halo.
        let skirt = NSBezierPath(roundedRect: r.offsetBy(dx: 0, dy: -1), xRadius: 6, yRadius: 6)
        NSColor.labelColor.withAlphaComponent(0.18).setFill()
        skirt.fill()
        let cap = NSBezierPath(roundedRect: r.insetBy(dx: 0, dy: 0).offsetBy(dx: 0, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor.controlBackgroundColor.setFill()
        cap.fill()
        NSColor.labelColor.withAlphaComponent(0.15).setStroke()
        cap.lineWidth = 1
        cap.stroke()
        let s = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2 + 1),
                                withAttributes: attrs)
    }
}

/// A flipped document view so scroll content starts at the top.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Wraps `content` (an Auto Layout view of fixed width) in a vertical scroll view.
func makeScrollContainer(_ content: NSView, width: CGFloat) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.translatesAutoresizingMaskIntoConstraints = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    let doc = FlippedView()
    doc.translatesAutoresizingMaskIntoConstraints = false
    doc.addSubview(content)
    content.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
        content.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
        content.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
        content.topAnchor.constraint(equalTo: doc.topAnchor),
        content.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        content.widthAnchor.constraint(equalToConstant: width),
    ])
    scroll.documentView = doc
    NSLayoutConstraint.activate([
        doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
        doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
        doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
    ])
    return scroll
}
