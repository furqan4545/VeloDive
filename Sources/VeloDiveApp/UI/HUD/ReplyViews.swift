// The conversation in the listening window (22 Dec 2026, the user: "why there is no text on screen
// showing what we are talking about, model response should be shown on screen instead of just
// saying done or hiding it. if it is detail response, detail long window should open with
// animation"). What the person said sits in a sky bubble at the top from the first step to the
// reply; the reply is shown whole under it. A short one makes the card taller. A long one opens
// the reading size: wider, scrolling, text you can select, Copy and Close, and no timer.

import AppKit
import VeloDiveShared

/// What the person said: a sky-tinted bubble against the trailing edge.
final class HeardBubble: NSView {
    static let font = NSFont.systemFont(ofSize: 12.5)
    private static let pad = NSEdgeInsets(top: 6, left: 11, bottom: 7, right: 11)

    /// `width`: the most the bubble may take. It hugs shorter words. `lines`: 0 = all of them.
    init(_ text: String, width: CGFloat, lines: Int) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let p = HeardBubble.pad
        let most = width - p.left - p.right
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // As wide as its longest line, also when it wraps (+5: the label's own side padding).
        let widest = (words as NSString).boundingRect(with: NSSize(width: most - 5, height: .greatestFiniteMagnitude),
                                                      options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                      attributes: [.font: HeardBubble.font]).width
        let textWidth = min(most, ceil(widest) + 5)
        let label = UI.wrapping(words, .body, width: textWidth)
        label.font = HeardBubble.font
        label.textColor = .labelColor
        label.maximumNumberOfLines = lines
        label.lineBreakMode = .byWordWrapping
        label.cell?.truncatesLastVisibleLine = true
        label.widthAnchor.constraint(equalToConstant: textWidth).isActive = true
        let fill = FillView(fill: Brand.heardFill, stroke: Brand.increaseContrast ? Brand.selectedRim : nil, radius: 13)
        UI.pin(fill, in: self)
        UI.pin(label, in: self, insets: p)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("You said: \(words)")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }     // dragging the window works on it
}

/// A reply as text: paragraphs, "- " and "1. " lists with hanging indents, **bold**, "# " headings.
enum ReplyText {
    static let size: CGFloat = 14

    static func attributed(_ text: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for (i, raw) in lines.enumerated() {
            var line = raw
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            style.paragraphSpacing = 8
            var font = NSFont.systemFont(ofSize: size)
            if let r = line.range(of: #"^#{1,4}\s+"#, options: .regularExpression) {
                line = String(line[r.upperBound...])
                font = .systemFont(ofSize: size, weight: .semibold)
                style.paragraphSpacing = 4
                if i > 0 { style.paragraphSpacingBefore = 6 }
            } else if let r = line.range(of: #"^[-*•]\s+"#, options: .regularExpression) {
                line = "•\t" + line[r.upperBound...]
                indent(style, 14)
            } else if let r = line.range(of: #"^\d{1,2}[.)]\s+"#, options: .regularExpression) {
                line = line[r].trimmingCharacters(in: .whitespaces) + "\t" + line[r.upperBound...]
                indent(style, 22)
            }
            // After a list's last line, a paragraph's own space again.
            if style.headIndent > 0, i < lines.count - 1, lines[i + 1].range(of: #"^([-*•]|\d{1,2}[.)])\s+"#, options: .regularExpression) == nil {
                style.paragraphSpacing = 8
            }
            let from = out.length
            appendBold(line, font, to: out)
            if i < lines.count - 1 { out.append(NSAttributedString(string: "\n", attributes: [.font: font])) }
            out.addAttributes([.paragraphStyle: style, .foregroundColor: NSColor.labelColor],
                              range: NSRange(location: from, length: out.length - from))
        }
        return out
    }

    private static func indent(_ s: NSMutableParagraphStyle, _ x: CGFloat) {
        s.tabStops = [NSTextTab(textAlignment: .left, location: x)]
        s.headIndent = x
        s.paragraphSpacing = 5
    }

    /// "Add **two** files": the starred words in semibold, without their stars.
    private static func appendBold(_ line: String, _ font: NSFont, to out: NSMutableAttributedString) {
        let strong = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
        let parts = line.components(separatedBy: "**")
        for (i, p) in parts.enumerated() where !p.isEmpty {
            // An odd one out ("2 ** 3") keeps its stars.
            let unpaired = parts.count % 2 == 0 && i == parts.count - 1
            out.append(NSAttributedString(string: unpaired ? "**" + p : p, attributes: [.font: i % 2 == 1 && !unpaired ? strong : font]))
        }
    }

    static func height(_ s: NSAttributedString, width: CGFloat) -> CGFloat {
        ceil(s.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                            options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
    }
}

/// The reply itself: text you can select, as tall as it needs up to `maxHeight`, then it scrolls.
final class ReplyTextView: NSView {
    let scroll = NSScrollView()
    private let text: NSTextView

    init(_ reply: NSAttributedString, width: CGFloat, maxHeight: CGFloat) {
        let full = ReplyText.height(reply, width: width) + 2
        let shown = min(full, maxHeight)
        text = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: full))
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.maxSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        text.selectedTextAttributes = [.backgroundColor: Brand.heardFill]
        text.textStorage?.setAttributedString(reply)
        text.setAccessibilityLabel("VeloDive's reply")
        scroll.documentView = text
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = full > maxHeight
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = full > maxHeight ? .automatic : .none
        wantsLayer = true
        if full > maxHeight {
            // More below: the text melts away at the bottom edge instead of ending on a clean line,
            // and the last line can scroll clear of it.
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 26, right: 0)
            UI.pin(EdgeFadeView(scroll), in: self)
        } else {
            UI.pin(scroll, in: self)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: shown),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    var scrolls: Bool { scroll.hasVerticalScroller }

    /// The words appear from the top down (0.5 s), as the window opens. Not with Reduce Motion.
    func reveal() {
        guard !A11y.reduceMotion, let l = layer, bounds.height > 0 else { return }
        let mask = CAGradientLayer()
        mask.frame = l.bounds
        mask.colors = [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0).cgColor]
        // The layer's y runs up: the top edge is 1.
        mask.startPoint = CGPoint(x: 0.5, y: 1)
        mask.endPoint = CGPoint(x: 0.5, y: 0)
        mask.locations = [1, 1.4]
        l.mask = mask
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak l, weak mask] in if let m = mask, l?.mask === m { l?.mask = nil } }
        let a = CABasicAnimation(keyPath: "locations")
        a.fromValue = [-0.4, 0.05]
        a.toValue = [1, 1.4]
        a.duration = 0.5
        a.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
        mask.add(a, forKey: "reveal")
        CATransaction.commit()
        if scrolls { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.scroll.flashScrollers() } }
    }
}
