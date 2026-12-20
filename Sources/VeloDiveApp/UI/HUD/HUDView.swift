// The listening HUD's content: one row (visual · text · optional trailing button) plus a
// button row for confirmations and fixable problems. 420 pt wide, height follows content.
// While acting, one quiet line under the step says which model is doing what ("Planning with
// qwen4…", "Clicking with Qwen3.5-4B", "Pop-up appeared — asking qwen4 what to do";
// ModelRoles.swift), the plan shows under it as a small checklist (PlanChecklist.swift), and
// a last row shows the picture the AI was last given (AIView.swift).
//
// panels.md › HUD-style panels: "Keep HUDs small", "Use color sparingly in HUDs" — colour
// appears only in the level bars (accent), the done tick (green) and warnings (orange),
// and each is paired with a symbol so nothing relies on colour alone.

import AppKit
import VeloDiveShared

final class HUDView: NSView {
    static let width: CGFloat = 420
    private static let inset = NSEdgeInsets(top: Space.m, left: Space.l, bottom: Space.m, right: Space.l)

    var onStop: (() -> Void)?
    var onConfirm: (() -> Void)?
    var onCancel: (() -> Void)?
    var onProblemAction: ((Problem.Action) -> Void)?
    var onClick: (() -> Void)?

    /// Solid background instead of the translucent material (Reduce Transparency, and
    /// --render-ui, where NSVisualEffectView can't be captured).
    var solidBackground: Bool = A11y.reduceTransparency { didSet { rebuildBackground() } }

    private(set) var state: HUDState?
    let bars = LevelBarsView()
    private var background: NSView?
    private let border = FillView(fill: nil, stroke: nil, radius: 14)
    private let content = UI.vstack([], spacing: Space.m, alignment: .leading)

    // Kept so repeated states update in place (no flicker, the spinner keeps turning).
    private var primary: NSTextField?
    private var secondary: NSTextField?
    private var spinner: NSProgressIndicator?

    /// The AI's latest picture. While acting it shows as a second row under the step:
    /// [picture 160×100] "AI is viewing <App>", lined up with the step's text.
    private(set) var aiView: AIViewPicture?
    private var aiRow: NSView?
    private var aiThumb: AIViewThumbnail?
    private var aiCaption: NSTextField?
    /// Where the step's text starts: the visual's 22 pt box plus the row spacing.
    private static let textIndent: CGFloat = 22 + Space.m

    /// The thinking model's plan. While acting it shows under the step line:
    /// ✓ done · ● now · ○ next, at most five steps (PlanChecklist.swift).
    private(set) var plan: PlanProgress?
    private var planView: PlanChecklistView?
    private var stepRow: NSView?

    /// Which model is at work. While acting: one 11 pt line under the step, in the text column.
    private(set) var roleNote: ModelRoleNote?
    private var roleRow: NSView?
    private var roleLabel: NSTextField?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: HUDView.width).isActive = true
        rebuildBackground()
        addSubview(content)
        let i = HUDView.inset
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: i.left),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -i.right),
            content.topAnchor.constraint(equalTo: topAnchor, constant: i.top),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -i.bottom),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("VeloDive")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func mouseDown(with event: NSEvent) { onClick?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func rebuildBackground() {
        background?.removeFromSuperview()
        let bg: NSView
        if solidBackground {
            bg = FillView(fill: .windowBackgroundColor, stroke: .separatorColor, radius: 14)
        } else {
            let fx = NSVisualEffectView()
            fx.material = .hudWindow
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.maskImage = HUDView.roundedMask(radius: 14)
            bg = fx
        }
        addSubview(bg, positioned: .below, relativeTo: subviews.first)
        UI.pin(bg, in: self)
        background = bg
        // Hairline edge for definition on busy wallpapers; stronger with Increase Contrast.
        border.removeFromSuperview()
        border.stroke = A11y.increaseContrast ? NSColor.labelColor.withAlphaComponent(0.45)
                                              : NSColor.labelColor.withAlphaComponent(0.08)
        addSubview(border, positioned: .above, relativeTo: bg)
        UI.pin(border, in: self)
    }

    /// A stretchable rounded-rect mask for the visual effect view.
    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let img = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }

    // MARK: - State

    /// Forget the shown state (after prewarming) so the next show() announces and rebuilds.
    func forgetState() { state = nil }

    func show(_ newState: HUDState) {
        if let old = state, sameShape(old, newState), updateInPlace(newState) {
            state = newState
            return
        }
        state = newState
        rebuild(newState)
    }

    private func sameShape(_ a: HUDState, _ b: HUDState) -> Bool {
        switch (a, b) {
        case (.listening, .listening), (.transcribing, .transcribing), (.acting, .acting): return true
        case (.confirming(let p1, _), .confirming(let p2, _)): return p1 == p2
        default: return false
        }
    }

    private func updateInPlace(_ s: HUDState) -> Bool {
        switch s {
        case .listening(let hint):
            secondary?.stringValue = hint
        case .transcribing(let detail):
            secondary?.stringValue = detail ?? ""
            secondary?.isHidden = detail == nil
        case .acting(let step, let heard):
            primary?.stringValue = step
            secondary?.stringValue = heard.map { "“\($0)”" } ?? ""
            secondary?.isHidden = heard == nil
        case .confirming(_, let left):
            secondary?.stringValue = HUDView.confirmHint(left)
        default:
            return false
        }
        return true
    }

    private static func confirmHint(_ secondsLeft: Int) -> String {
        "Say “yes” or “no” · Cancels in \(secondsLeft) s"
    }

    private func rebuild(_ s: HUDState) {
        content.arrangedSubviews.forEach { content.removeArrangedSubview($0); $0.removeFromSuperview() }
        primary = nil; secondary = nil; spinner = nil
        aiRow = nil; aiThumb = nil; aiCaption = nil
        planView = nil; stepRow = nil
        roleRow = nil; roleLabel = nil

        switch s {
        case .listening(let hint):
            bars.reset()
            addRow(visual: bars, title: "Listening", subtitle: hint, trailing: nil)
        case .transcribing(let detail):
            addRow(visual: makeSpinner(), title: "Transcribing", subtitle: detail, trailing: nil)
        case .acting(let step, let heard):
            let stop = ClosureButton(title: "Stop", style: .rounded) { [weak self] in self?.onStop?() }
            stop.controlSize = .small
            stop.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            stop.setAccessibilityLabel("Stop VeloDive")
            addRow(visual: makeSpinner(), title: step, subtitle: heard.map { "“\($0)”" }, trailing: stop)
            stepRow = content.arrangedSubviews.last
            if let r = roleNote { addRoleRow(r) }
            if let p = plan, p.showsChecklist { addPlanRow(p) }
            if let picture = aiView { addAIRow(picture) }
        case .confirming(let prompt, let left):
            let icon = UI.symbol(.warning, size: 18, weight: .medium, tint: Palette.warning, label: "Needs confirmation")
            addRow(visual: icon, title: prompt, subtitle: HUDView.confirmHint(left), trailing: nil, titleLines: 3)
            let cancel = ClosureButton(title: "Cancel") { [weak self] in self?.onCancel?() }
            // Not a default (Return) button: this confirms something risky, and people should
            // read it rather than press Return out of habit (alerts.md › Buttons; buttons.md ›
            // Role: don't give a destructive action the primary role).
            let confirm = ClosureButton(title: "Confirm") { [weak self] in self?.onConfirm?() }
            cancel.setAccessibilityHelp("Or press Esc, or say no")
            confirm.setAccessibilityHelp("Or say yes")
            content.addFullWidth(buttonRow([cancel, confirm]))
        case .done(let summary, let heard):
            let icon = UI.symbol(.check, size: 18, weight: .medium, tint: Palette.success, label: "Done")
            addRow(visual: icon, title: summary, subtitle: heard.map { "“\($0)”" }, trailing: nil, titleLines: 2)
        case .problem(let p):
            let icon = UI.symbol(.warning, size: 18, weight: .medium, tint: Palette.warning, label: "Problem")
            addRow(visual: icon, title: p.message, subtitle: p.fix, trailing: nil, titleLines: 3, subtitleLines: 3)
            if let title = p.actionTitle, let action = p.action {
                let b = ClosureButton(title: title) { [weak self] in self?.onProblemAction?(action) }
                content.addFullWidth(buttonRow([b]))
            }
        case .notice(let text, let detail, let glyph):
            let icon = UI.symbol(glyph, size: 16, weight: .regular, tint: .secondaryLabelColor, label: nil)
            addRow(visual: icon, title: text, subtitle: detail, trailing: nil, quiet: true)
        case .question(let text, let hint):
            // The accent, not the warning colour: a question is not a problem.
            let icon = UI.symbol(.question, size: 18, weight: .medium, tint: .controlAccentColor, label: "Question")
            addRow(visual: icon, title: text, subtitle: hint, trailing: nil, titleLines: 3)
        }
        setAccessibilityLabel(HUDView.spokenText(s))
    }

    /// One row: [visual] [title / subtitle] [trailing]. Text is vertically centred against
    /// the visual for one-line states and top-aligned when it wraps.
    private func addRow(visual: NSView, title: String, subtitle: String?, trailing: NSView?,
                        titleLines: Int = 1, subtitleLines: Int = 1, quiet: Bool = false) {
        let visualWidth = max(visual.intrinsicContentSize.width, 22)
        let trailingWidth = trailing.map { $0.fittingSize.width + Space.m } ?? 0
        let textWidth = HUDView.width - HUDView.inset.left - HUDView.inset.right - visualWidth - Space.m - trailingWidth

        let t = HUDView.text(title, .headline, width: textWidth, lines: titleLines)
        if quiet { t.font = .systemFont(ofSize: 13, weight: .medium); t.textColor = .secondaryLabelColor }
        let s = HUDView.text(subtitle ?? "", .secondary, width: textWidth, lines: subtitleLines)
        s.isHidden = subtitle == nil || subtitle?.isEmpty == true

        let text = UI.vstack([t, s], spacing: 2, alignment: .leading)
        // Wrapped text: top-align, and size the visual's box to the first line so the icon
        // sits on that line. One line: centre everything in a 28 pt tall row.
        let textHeight = t.fittingSize.height
        let wraps = textHeight > 20 || (!s.isHidden && s.fittingSize.height > 16)
        let visualBox = NSView()
        visualBox.translatesAutoresizingMaskIntoConstraints = false
        visualBox.addSubview(visual)
        visual.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            visualBox.widthAnchor.constraint(equalToConstant: visualWidth),
            visualBox.heightAnchor.constraint(equalToConstant: wraps ? 18 : max(28, visual.intrinsicContentSize.height)),
            visual.centerXAnchor.constraint(equalTo: visualBox.centerXAnchor),
            visual.centerYAnchor.constraint(equalTo: visualBox.centerYAnchor),
        ])
        // The spacer takes the slack so the row stays leading-aligned with or without a button.
        var views: [NSView] = [visualBox, text, UI.spacer()]
        if let tr = trailing { views.append(tr) }
        let row = UI.hstack(views, spacing: Space.m, alignment: wraps ? .top : .centerY)
        content.addFullWidth(row)
        primary = t
        secondary = s
    }

    /// A label limited to `lines`: one line truncates with "…"; more lines word-wrap and
    /// only the last visible line truncates (a truncating line-break mode never wraps).
    private static func text(_ s: String, _ style: TextStyle, width: CGFloat, lines: Int) -> NSTextField {
        let f = UI.wrapping(s, style, width: width)
        f.maximumNumberOfLines = lines
        f.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        f.cell?.truncatesLastVisibleLine = true
        f.cell?.wraps = lines > 1
        return f
    }

    // MARK: - The plan

    /// Sets the plan (nil removes it). Returns true when the panel must be sized again (the
    /// checklist appeared, went away or changed its number of lines); a moved step updates
    /// in place.
    @discardableResult
    func setPlan(_ p: PlanProgress?) -> Bool {
        plan = p
        guard case .acting? = state else { return false }
        if let p = p, p.showsChecklist {
            if let v = planView { return v.show(p) }
            addPlanRow(p)
            return true
        }
        guard let v = planView else { return false }
        content.removeArrangedSubview(v)
        v.removeFromSuperview()
        planView = nil
        fixStepSpacing()
        return true
    }

    /// The step's details (role line, checklist) sit closer to it than the 12 pt between rows.
    private func fixStepSpacing() {
        guard let step = stepRow else { return }
        if let r = roleRow {
            content.setCustomSpacing(Space.xs, after: step)
            content.setCustomSpacing(Space.s, after: r)
        } else {
            content.setCustomSpacing(planView != nil ? Space.s : NSStackView.useDefaultSpacing, after: step)
        }
    }

    // MARK: - Which model is at work

    /// Sets the role line (nil removes it). Returns true when the panel must be sized again;
    /// a new note in a shown line updates in place (one line: the height never changes).
    @discardableResult
    func setRole(_ note: ModelRoleNote?) -> Bool {
        roleNote = note
        guard case .acting? = state else { return false }
        if let n = note {
            if let l = roleLabel {
                HUDView.styleRole(l, n)
                return false
            }
            addRoleRow(n)
            return true
        }
        guard let row = roleRow else { return false }
        content.removeArrangedSubview(row)
        row.removeFromSuperview()
        roleRow = nil; roleLabel = nil
        fixStepSpacing()
        return true
    }

    /// [indent to the text column] [one truncating 11 pt line], right under the step.
    private func addRoleRow(_ n: ModelRoleNote) {
        let width = HUDView.width - HUDView.inset.left - HUDView.inset.right - HUDView.textIndent
        let l = HUDView.text("", .secondary, width: width, lines: 1)
        HUDView.styleRole(l, n)
        let indent = NSView()
        indent.translatesAutoresizingMaskIntoConstraints = false
        indent.widthAnchor.constraint(equalToConstant: HUDView.textIndent).isActive = true
        indent.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let row = UI.hstack([indent, l, UI.spacer()], spacing: 0, alignment: .centerY)
        if let step = stepRow, let i = content.arrangedSubviews.firstIndex(of: step) {
            content.insertArrangedSubview(row, at: i + 1)
            row.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        } else {
            content.addFullWidth(row)
        }
        roleRow = row
        roleLabel = l
        fixStepSpacing()
    }

    /// Quiet (secondary) for who is working; the primary colour and medium weight when
    /// something interrupted the plan, so the news reads first (words carry it, not colour).
    private static func styleRole(_ l: NSTextField, _ n: ModelRoleNote) {
        if l.stringValue != n.line { l.stringValue = n.line }
        l.textColor = n.isInterruption ? .labelColor : .secondaryLabelColor
        l.font = .systemFont(ofSize: 11, weight: n.isInterruption ? .medium : .regular)
        l.setAccessibilityLabel(n.line)
    }

    /// The checklist goes right under the step line, above the AI's picture.
    private func addPlanRow(_ p: PlanProgress) {
        let v = PlanChecklistView(width: HUDView.width - HUDView.inset.left - HUDView.inset.right)
        v.show(p)
        if let row = aiRow, let i = content.arrangedSubviews.firstIndex(of: row) {
            content.insertArrangedSubview(v, at: i)
            v.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        } else {
            content.addFullWidth(v)
        }
        planView = v
        fixStepSpacing()
    }

    // MARK: - What the AI sees

    /// Sets the AI's latest picture (nil removes it). Returns true when the row appeared or
    /// went away, so the panel must be sized again; a new picture in a shown row updates in
    /// place (fixed tile size, caption limited to two lines: the height never changes).
    @discardableResult
    func setAIView(_ picture: AIViewPicture?) -> Bool {
        aiView = picture
        guard case .acting? = state else { return false }
        if let p = picture {
            if let thumb = aiThumb, let caption = aiCaption {
                caption.stringValue = p.caption
                thumb.show(p)
                return false
            }
            addAIRow(p)
            return true
        }
        guard let row = aiRow else { return false }
        content.removeArrangedSubview(row)
        row.removeFromSuperview()
        aiRow = nil; aiThumb = nil; aiCaption = nil
        return true
    }

    private func addAIRow(_ p: AIViewPicture) {
        let thumb = AIViewThumbnail()
        thumb.show(p)
        let captionWidth = HUDView.width - HUDView.inset.left - HUDView.inset.right - HUDView.textIndent
            - AIViewThumbnail.size.width - Space.m
        let caption = HUDView.text(p.caption, .secondary, width: captionWidth, lines: 2)
        // VoiceOver reads the picture, whose label is the same sentence.
        caption.setAccessibilityElement(false)
        let indent = NSView()
        indent.translatesAutoresizingMaskIntoConstraints = false
        indent.widthAnchor.constraint(equalToConstant: HUDView.textIndent).isActive = true
        indent.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let row = UI.hstack([indent, thumb, caption, UI.spacer()], spacing: 0, alignment: .top)
        row.setCustomSpacing(Space.m, after: thumb)
        content.addFullWidth(row)
        aiRow = row; aiThumb = thumb; aiCaption = caption
    }

    private func buttonRow(_ buttons: [NSView]) -> NSView {
        let row = UI.hstack([UI.spacer()] + buttons, spacing: Space.s)
        return row
    }

    private func makeSpinner() -> NSView {
        let p = NSProgressIndicator()
        p.style = .spinning
        p.controlSize = .small
        p.isIndeterminate = true
        p.isDisplayedWhenStopped = true
        p.translatesAutoresizingMaskIntoConstraints = false
        p.widthAnchor.constraint(equalToConstant: 16).isActive = true
        p.heightAnchor.constraint(equalToConstant: 16).isActive = true
        p.startAnimation(nil)
        p.setAccessibilityElement(false)
        spinner = p
        return p
    }

    /// What VoiceOver says for a state.
    static func spokenText(_ s: HUDState) -> String {
        switch s {
        case .listening: return "Listening"
        case .transcribing: return "Transcribing"
        case .acting(let step, _): return step
        case .confirming(let prompt, _): return "\(prompt). Say yes or no, or choose Confirm or Cancel."
        case .done(let summary, _): return "Done. \(summary)"
        case .problem(let p): return [p.message, p.fix].compactMap { $0 }.joined(separator: " ")
        case .notice(let t, let d, _): return [t, d].compactMap { $0 }.joined(separator: ". ")
        case .question(let q, let hint): return "VeloDive asks: \(q) \(hint)"
        }
    }
}
