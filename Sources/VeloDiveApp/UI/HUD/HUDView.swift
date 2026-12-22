// The listening window's content (redesigned 21 Dec 2026, the user: "so big… make it a small
// liquid glass window"): liquid glass in the brand's colours with continuous rounded corners.
// Listening and transcribing are a small pill (320 pt: a sky tile, the words, and a
// live sky-to-dusk waveform of the mic); steps, questions and problems a 360 pt card. One row
// (visual · text · optional trailing view) plus a button row for confirmations and problems.
// Drag it anywhere (HUDController remembers where); right-click for Move Back / Hide.
// While acting, one quiet line under the step says which model is doing what ("Planning with
// qwen4…", "Clicking with Qwen3.5-4B", "Pop-up appeared — asking qwen4 what to do";
// ModelRoles.swift), the plan shows under it as a small checklist (PlanChecklist.swift), and
// a last row shows the picture the AI was last given (AIView.swift). Files an answer or a question is about
// stand under it as buttons (FileRows.swift).
//
// panels.md › HUD-style panels: "Keep HUDs small", "Use color sparingly in HUDs" — brand sky
// only in the listening tile and the waveform, green for done and orange for warnings, each
// with a symbol so nothing relies on colour alone.

import AppKit
import VeloDiveShared

final class HUDView: NSView {
    /// The pill (listening, transcribing, notices) and the card (everything else).
    static let pillWidth: CGFloat = 320
    static let cardWidth: CGFloat = 400
    /// A long reply opens to this width: ~62 characters a line at 14 pt.
    static let readingWidth: CGFloat = 484
    /// The most lines a reply may take in the card before it opens the reading size.
    private static let cardReplyLines: CGFloat = 6
    private static let pillInset = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 16)
    private static let cardInset = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
    /// The width and insets of the state on show.
    private(set) var w: CGFloat = HUDView.pillWidth
    private var inset = HUDView.pillInset
    private(set) var isPill = true
    private var widthConstraint: NSLayoutConstraint!
    private var contentConstraints: [NSLayoutConstraint] = []

    var onStop: (() -> Void)?
    var onConfirm: (() -> Void)?
    var onCancel: (() -> Void)?
    var onProblemAction: ((Problem.Action) -> Void)?
    var onClick: (() -> Void)?
    /// The window was dragged to a new place (HUDController saves it).
    var onMoved: (() -> Void)?
    /// A drag began: the controller stops any resize animation and keeps its hands off.
    var onDragStart: (() -> Void)?
    private(set) var isDragging = false
    /// Copy and Close on a long reply.
    var onCloseReply: (() -> Void)?
    /// The answer typed under a question, and closing the question.
    var onAnswer: ((String) -> Void)?
    var onCloseQuestion: (() -> Void)?
    /// What is typed so far, kept for its question while something else shows for a moment.
    private var draft: (question: String, text: String) = ("", "")
    /// The person picked a file, asked for the rest of them, or points at one (nil = the pointer left the
    /// rows, or they went away).
    var onOpenFile: ((FoundFile) -> Void)?
    var onMoreFiles: (() -> Void)?
    var onPointFile: ((String?) -> Void)?
    /// The file "this one" means right now (Controller/FilePicks.swift): its row stays marked.
    var pointedFile: String? { didSet { fileRows?.meant = pointedFile } }
    private(set) var fileRows: FileListView?
    /// Something is typed under the question on show.
    var hasDraft: Bool {
        if case .question(let q, _, _, _, _)? = state { return draft.question == q && !draft.text.isEmpty }
        return false
    }
    /// The tallest a long reply's text may be on this screen (HUDController sets it).
    var maxReplyHeight: CGFloat = 420
    /// A long reply is open at the reading size: it stays until it is closed.
    private(set) var isReading = false
    private var replyView: ReplyTextView?
    /// The right-click menu (built by HUDController).
    var makeMenu: (() -> NSMenu?)?
    /// The pointer is over the window: Stop shows only then (it stays in VoiceOver's reach).
    private(set) var hovering = false
    private weak var stopButton: NSView?

    /// Solid background instead of the glass (Reduce Transparency, and --render-ui, where the
    /// glass can't be captured).
    var solidBackground: Bool = A11y.reduceTransparency { didSet { rebuildBackground() } }

    private(set) var state: HUDState?
    /// The mic's live level, read by the waveform every frame while listening.
    private var level: Float = 0
    let wave = WaveformView(height: 22, count: 16)
    private var background: NSView?
    private let rim = HUDRim()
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
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
        widthConstraint = widthAnchor.constraint(equalToConstant: w)
        widthConstraint.isActive = true
        rebuildBackground()
        addSubview(content)
        applyInsets()
        wave.level = { [weak self] in self?.level ?? 0 }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("VeloDive")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func applyInsets() {
        NSLayoutConstraint.deactivate(contentConstraints)
        let i = inset
        contentConstraints = [
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: i.left),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -i.right),
            content.topAnchor.constraint(equalTo: topAnchor, constant: i.top),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -i.bottom),
        ]
        NSLayoutConstraint.activate(contentConstraints)
    }

    /// A pill is fully round at its ends; a card has 20 pt corners.
    override func layout() {
        super.layout()
        layer?.cornerRadius = isPill ? bounds.height / 2 : 20
        rim.radius = layer?.cornerRadius ?? 20
    }

    /// Click: what the controller wants (closes a finished state). Drag: moves the window,
    /// and the controller remembers the place.
    override func mouseDown(with event: NSEvent) {
        guard let win = window else { onClick?(); return }
        let start = NSEvent.mouseLocation
        let origin = win.frame.origin
        var dragged = false
        while let e = win.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let p = NSEvent.mouseLocation
            if e.type == .leftMouseUp { break }
            if !dragged, hypot(p.x - start.x, p.y - start.y) < 3 { continue }
            if !dragged { dragged = true; isDragging = true; onDragStart?() }
            win.setFrameOrigin(NSPoint(x: origin.x + p.x - start.x, y: origin.y + p.y - start.y))
        }
        isDragging = false
        if dragged { onMoved?() } else { onClick?() }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? { makeMenu?() }

    private func rebuildBackground() {
        background?.removeFromSuperview()
        let bg: NSView
        if solidBackground {
            let fill = FillView(fill: Brand.solidGround, radius: 0)
            let sheen = SheenView()
            sheen.solid = true
            UI.pin(sheen, in: fill)
            bg = fill
        } else {
            bg = NSView()
            UI.pin(GlassBackdrop(cornerRadius: 0), in: bg)
            UI.pin(FillView(fill: Brand.hudGround, radius: 0), in: bg)
        }
        bg.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bg, positioned: .below, relativeTo: subviews.first)
        UI.pin(bg, in: self)
        background = bg
        // A bright rim like light on a glass edge; stronger with Increase Contrast.
        rim.removeFromSuperview()
        addSubview(rim, positioned: .above, relativeTo: bg)
        UI.pin(rim, in: self)
    }

    /// The pointer came over the window or left it: Stop fades in or out (0.15 s).
    func setHover(_ on: Bool) {
        hovering = on
        guard let b = stopButton else { return }
        if A11y.reduceMotion { b.alphaValue = on ? 1 : 0; return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            b.animator().alphaValue = on ? 1 : 0
        }
    }

    /// The mic's level (0...1), from the recorder, many times a second.
    func push(level l: Float) { level = l }

    /// --render-ui: a still waveform at a speaking level.
    func showSampleLevel() { level = 0.7 }

    // MARK: - State

    /// Forget the shown state (after prewarming) so the next show() announces and rebuilds.
    func forgetState() {
        state = nil
        wave.mode = .idle      // no 60 Hz timer for a window nobody sees
    }

    func show(_ newState: HUDState) {
        if case .listening = newState { wave.mode = .playing } else { wave.mode = .idle }
        if let old = state, sameShape(old, newState), updateInPlace(newState) {
            state = newState
            return
        }
        state = newState
        rebuild(newState)
    }

    private func sameShape(_ a: HUDState, _ b: HUDState) -> Bool {
        switch (a, b) {
        case (.listening, .listening), (.transcribing, .transcribing): return true
        case (.acting(_, let h1), .acting(_, let h2)): return h1 == h2
        case (.confirming(let p1, _), .confirming(let p2, _)): return p1 == p2
        case (.question, .question): return a == b      // shown again: what is typed stays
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
        case .acting(let step, _):
            // A line that needs a second row (or gives it back) is laid out afresh.
            guard let p = primary, let f = p.font else { return false }
            let fits = { (t: String) in (t as NSString).size(withAttributes: [.font: f]).width < p.preferredMaxLayoutWidth - 4 }
            guard fits(step), fits(p.stringValue) else { return p.stringValue == step }
            p.stringValue = step
        case .confirming(_, let left):
            secondary?.stringValue = HUDView.confirmHint(left)
        case .question:
            break
        default:
            return false
        }
        return true
    }

    private static func confirmHint(_ secondsLeft: Int) -> String {
        "Say “yes” or “no” · Cancels in \(secondsLeft) s"
    }

    private func rebuild(_ s: HUDState) {
        switch s {
        case .listening, .transcribing: isPill = true
        default: isPill = false
        }
        isReading = false
        replyView = nil
        fileRows = nil
        if let reply = s.reply { isReading = HUDView.needsReading(reply) }
        w = isPill ? HUDView.pillWidth : isReading ? HUDView.readingWidth : HUDView.cardWidth
        inset = isPill ? HUDView.pillInset : HUDView.cardInset
        widthConstraint.constant = w
        applyInsets()
        needsLayout = true
        content.arrangedSubviews.forEach { content.removeArrangedSubview($0); $0.removeFromSuperview() }
        primary = nil; secondary = nil; spinner = nil
        aiRow = nil; aiThumb = nil; aiCaption = nil
        planView = nil; stepRow = nil
        roleRow = nil; roleLabel = nil

        switch s {
        case .listening(let hint):
            level = 0
            wave.removeFromSuperview()
            addRow(visual: HUDTile(symbol: "mic.fill"), title: "Listening", subtitle: hint, trailing: wave)
        case .transcribing(let detail):
            addRow(visual: makeSpinner(), title: "Transcribing", subtitle: detail, trailing: nil)
        case .acting(let step, let heard):
            let stop = GlassButton("Stop", style: .secondary, small: true) { [weak self] in self?.onStop?() }
            stop.setAccessibilityLabel("Stop VeloDive")
            stop.alphaValue = hovering ? 1 : 0
            stopButton = stop
            addHeard(heard, lines: 0)
            addRow(visual: makeSpinner(), title: step, subtitle: nil, trailing: stop, titleLines: 20)
            stepRow = content.arrangedSubviews.last
            if let r = roleNote { addRoleRow(r) }
            if let p = plan, p.showsChecklist { addPlanRow(p) }
            if let picture = aiView { addAIRow(picture) }
        case .confirming(let prompt, let left):
            let icon = UI.symbol(.warning, size: 18, weight: .medium, tint: Palette.warning, label: "Needs confirmation")
            addRow(visual: icon, title: prompt, subtitle: HUDView.confirmHint(left), trailing: nil, titleLines: 0)
            let cancel = GlassButton("Cancel", style: .secondary, small: true) { [weak self] in self?.onCancel?() }
            // Not a default (Return) button: this confirms something risky, and people should
            // read it rather than press Return out of habit (alerts.md › Buttons; buttons.md ›
            // Role: don't give a destructive action the primary role).
            let confirm = GlassButton("Confirm", style: .secondary, small: true) { [weak self] in self?.onConfirm?() }
            cancel.setAccessibilityHelp("Or press Esc, or say no")
            confirm.setAccessibilityHelp("Or say yes")
            content.addFullWidth(buttonRow([cancel, confirm]))
        case .done(let summary, let heard, let steps, _):
            addHeard(heard, lines: 0)
            addDoneSteps(steps)
            if isReading { addLongReply(summary, files: s.files) } else { addReply(summary, files: s.files, closes: s.files != nil) }
        case .problem(let p):
            let icon = UI.symbol(.warning, size: 18, weight: .medium, tint: Palette.warning, label: "Problem")
            addRow(visual: icon, title: p.message, subtitle: p.fix, trailing: nil, titleLines: 0, subtitleLines: 0)
            if let title = p.actionTitle, let action = p.action {
                let b = GlassButton(title, style: .secondary, small: true) { [weak self] in self?.onProblemAction?(action) }
                content.addFullWidth(buttonRow([b]))
            }
        case .notice(let text, let detail, let glyph):
            let icon = UI.symbol(glyph, size: 16, weight: .regular, tint: .secondaryLabelColor, label: nil)
            addRow(visual: icon, title: text, subtitle: detail, trailing: nil, titleLines: 2, subtitleLines: 2, quiet: true)
        case .question(let text, let heard, let steps, _, let answer):
            addHeard(heard, lines: 0)
            addDoneSteps(steps)
            if draft.question != text { draft = (text, "") }
            let box = AnswerField(draft: draft.text, onChange: { [weak self] in self?.draft = (text, $0) },
                                  onEscape: { [weak self] in self?.onCloseQuestion?() },
                                  onSend: { [weak self] in
                self?.draft = ("", "")
                self?.onAnswer?($0)
            })
            let ask = questionRow(text, copies: isReading ? answer : nil)
            // What a file says comes first, like any reply, then the file; the offer stands right above the box.
            if let a = answer, isReading {
                addLongReply(a, files: s.files, under: [ask, box])
            } else if let a = answer {
                addReply(a, files: s.files, closes: false)
                [ask, box].forEach { content.addFullWidth($0) }
            } else {
                content.addFullWidth(ask)
                if let f = s.files { addFiles(f) }
                content.addFullWidth(box)
            }
            // ↑ from the box to the files, ↓ back to it.
            box.onUp = fileRows.map { rows in { [weak rows] in rows?.focusLast() } }
            fileRows?.onLeaveDown = { [weak box] in box?.focus() }
        }
        setAccessibilityLabel(HUDView.spokenText(s))
    }

    // MARK: - The conversation (ReplyViews.swift)

    /// What the person said, at the top from the first step to the reply.
    private func addHeard(_ heard: String?, lines: Int) {
        guard let h = heard?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty else { return }
        let bubble = HeardBubble(h, width: (w - inset.left - inset.right) * 0.86, lines: lines)
        content.addFullWidth(UI.hstack([UI.spacer(), bubble], spacing: 0, alignment: .top))
    }

    /// The steps it took, above the answer or the question.
    private func addDoneSteps(_ steps: PlanProgress?) {
        guard let p = steps, p.showsChecklist else { return }
        let v = PlanChecklistView(width: w - inset.left - inset.right)
        v.show(p)
        content.addFullWidth(v)
    }

    // MARK: - The files it is about (FileRows.swift)

    /// The files under what stands above them, and the line for the rest. At most `tallest` high, then they scroll.
    private func addFiles(_ list: FileList, tallest: CGFloat? = nil) {
        let width = w - inset.left - inset.right
        if let above = content.arrangedSubviews.last { content.setCustomSpacing(Space.s, after: above) }
        if !list.files.isEmpty {
            let rows = FileListView(list, width: width, maxHeight: tallest ?? max(150, maxReplyHeight * 0.8))
            rows.meant = pointedFile
            rows.onOpen = { [weak self] in self?.onOpenFile?($0) }
            rows.onPoint = { [weak self] in self?.onPointFile?($0?.path) }
            content.addFullWidth(rows)
            // The space between rows is inside them: half of one is above the next thing already.
            content.setCustomSpacing(Space.m - PressableRow.gap / 2, after: rows)
            fileRows = rows
        }
        guard list.more > 0 else { return }
        if let rows = fileRows { content.setCustomSpacing(0, after: rows) }
        let more = MoreFilesRow(list.more, width: width)
        more.onPress = { [weak self] in self?.onMoreFiles?() }
        content.addFullWidth(more)
        content.setCustomSpacing(Space.s, after: more)
    }

    /// The rows fade in while the window opens.
    func revealFiles() { fileRows?.reveal() }

    /// The text column of a short reply in the card.
    private static let cardReplyWidth = cardWidth - cardInset.left - cardInset.right - textIndent

    /// More than fits the card comfortably: it opens at the reading size.
    static func needsReading(_ reply: String) -> Bool {
        let line = ReplyText.height(ReplyText.attributed("x"), width: cardReplyWidth)
        return ReplyText.height(ReplyText.attributed(reply), width: cardReplyWidth) > line * cardReplyLines + 24
    }

    /// [?] [the question] [Close]. `copies`: the long answer above it, for the Copy button every long reply has.
    private func questionRow(_ text: String, copies: String?) -> NSView {
        // The accent, not the warning colour: a question is not a problem.
        let icon = UI.symbol(.question, size: 18, weight: .medium, tint: Brand.skyDeep, label: "Question")
        let close = GlassButton("Close", style: .plain, small: true) { [weak self] in self?.onCloseQuestion?() }
        close.setAccessibilityLabel("Close the question")
        guard let reply = copies else { return row(visual: icon, title: text, subtitle: nil, trailing: close, titleLines: 0) }
        let copy = copyButton(reply, style: .plain)
        copy.toolTip = "Copies the answer"
        // As wide as "Copied" from the start, so the question beside it doesn't move.
        let copied = GlassButton("Copied", style: .plain, small: true)
        copy.widthAnchor.constraint(equalToConstant: copied.intrinsicContentSize.width).isActive = true
        return row(visual: icon, title: text, subtitle: nil, trailing: UI.hstack([copy, close], spacing: 0), titleLines: 0)
    }

    private func copyButton(_ reply: String, style: GlassButton.Style) -> GlassButton {
        let copy = GlassButton("Copy", style: style, small: true)
        copy.onPress = { [weak copy] in
            HUDView.copy(reply)
            copy?.title = "Copied"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copy?.title = "Copy" }
        }
        copy.setAccessibilityLabel("Copy the reply")
        return copy
    }

    /// A short reply, all of it: [✓] [text]. `closes`: it stays two minutes (files under it), so it has a way out
    /// like a question: Close.
    private func addReply(_ reply: String, files: FileList?, closes: Bool) {
        let icon = UI.symbol(.check, size: 16, weight: .medium, tint: Palette.success, label: "Done")
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(icon)
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: 22), box.heightAnchor.constraint(equalToConstant: 18),
            icon.centerXAnchor.constraint(equalTo: box.centerXAnchor), icon.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        var close: GlassButton?
        if closes {
            close = GlassButton("Close", style: .plain, small: true) { [weak self] in self?.onCloseQuestion?() }
            close?.setAccessibilityLabel("Close the answer")
        }
        let taken = close.map { ceil($0.fittingSize.width) + Space.s } ?? 0
        let text = ReplyTextView(ReplyText.attributed(reply), width: HUDView.cardReplyWidth - taken, maxHeight: .greatestFiniteMagnitude)
        let words = UI.hstack([box, text], spacing: Space.m, alignment: .top)
        if let c = close {
            // The first line and the 28 pt button share one middle, however many lines there are.
            words.edgeInsets.top = (28 - 18) / 2
            content.addFullWidth(UI.hstack([words, c], spacing: Space.s, alignment: .top))
        } else {
            content.addFullWidth(words)
        }
        replyView = text
        if let f = files { addFiles(f) }
    }

    /// A long reply: the whole width, scrolling when it is taller than the screen allows, and a
    /// button row like the other cards' (or `under`: an offer and its answer box).
    private func addLongReply(_ reply: String, files: FileList?, under: [NSView]? = nil) {
        let close = GlassButton("Close", style: .secondary, small: true) { [weak self] in self?.onCloseReply?() }
        close.setAccessibilityHelp("Or press Esc after clicking the text")
        let last = under ?? [buttonRow([copyButton(reply, style: .secondary), close])]
        // What stands above and under it (their words, the steps, the files, an offer) takes from its height, so the
        // window stays on the screen.
        let rowsMost = maxReplyHeight * 0.55
        let rows = files.map { FileListView.shownHeight($0.files.map(FileRow.height), most: rowsMost) + ($0.more > 0 ? MoreFilesRow.height : 0) } ?? 0
        let taken = max(0, (content.arrangedSubviews + last).reduce(rows) { $0 + $1.fittingSize.height + Space.m } - 158)
        let text = ReplyTextView(ReplyText.attributed(reply), width: w - inset.left - inset.right, maxHeight: max(180, maxReplyHeight - taken))
        content.addFullWidth(text)
        replyView = text
        if let f = files { addFiles(f, tallest: rowsMost) }
        last.forEach { content.addFullWidth($0) }
    }

    static func copy(_ reply: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(reply, forType: .string)
    }

    /// The reply on show, for Copy Reply in the right-click menu.
    var shownReply: String? { state?.reply }

    /// The long reply's words appear from the top down while the window opens.
    func revealReply() { if isReading { replyView?.reveal() } }

    private func addRow(visual: NSView, title: String, subtitle: String?, trailing: NSView?,
                        titleLines: Int = 1, subtitleLines: Int = 1, quiet: Bool = false) {
        content.addFullWidth(row(visual: visual, title: title, subtitle: subtitle, trailing: trailing,
                                 titleLines: titleLines, subtitleLines: subtitleLines, quiet: quiet))
    }

    /// One row: [visual] [title / subtitle] [trailing]. Text is vertically centred against
    /// the visual for one-line states and top-aligned when it wraps.
    private func row(visual: NSView, title: String, subtitle: String?, trailing: NSView?,
                     titleLines: Int = 1, subtitleLines: Int = 1, quiet: Bool = false) -> NSView {
        let visualWidth = max(visual.intrinsicContentSize.width, 22)
        let trailingWidth = trailing.map { $0.fittingSize.width + Space.m } ?? 0
        let textWidth = w - inset.left - inset.right - visualWidth - Space.m - trailingWidth

        let t = HUDView.text(title, .headline, width: textWidth, lines: titleLines)
        t.font = .systemFont(ofSize: 13, weight: .semibold)
        if quiet { t.font = .systemFont(ofSize: 13, weight: .medium); t.textColor = .secondaryLabelColor }
        let s = HUDView.text(subtitle ?? "", .secondary, width: textWidth, lines: subtitleLines)
        s.font = .systemFont(ofSize: 12)
        s.isHidden = subtitle == nil || subtitle?.isEmpty == true

        let text = UI.vstack([t, s], spacing: 2, alignment: .leading)
        // Wrapped text: top-align, with the icon, the first line and a button on one middle.
        // One line: centre everything in a 28 pt tall row.
        let textHeight = t.fittingSize.height
        let wraps = textHeight > 20 || (!s.isHidden && s.fittingSize.height > 16)
        let first = trailing == nil ? max(18, visual.intrinsicContentSize.height) : max(28, visual.intrinsicContentSize.height)
        if wraps { text.edgeInsets.top = (first - 18) / 2 }
        let visualBox = NSView()
        visualBox.translatesAutoresizingMaskIntoConstraints = false
        visualBox.addSubview(visual)
        visual.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            visualBox.widthAnchor.constraint(equalToConstant: visualWidth),
            visualBox.heightAnchor.constraint(equalToConstant: wraps ? first : max(28, visual.intrinsicContentSize.height)),
            visual.centerXAnchor.constraint(equalTo: visualBox.centerXAnchor),
            visual.centerYAnchor.constraint(equalTo: visualBox.centerYAnchor),
        ])
        // The spacer takes the slack so the row stays leading-aligned with or without a button.
        var views: [NSView] = [visualBox, text, UI.spacer()]
        if let tr = trailing { views.append(tr) }
        let row = UI.hstack(views, spacing: Space.m, alignment: wraps ? .top : .centerY)
        row.setCustomSpacing(0, after: text)        // textWidth counts one gap before the button, not two
        primary = t
        secondary = s
        return row
    }

    /// A label limited to `lines` (0 = no limit): one line truncates with "…"; more lines word-wrap and
    /// only the last visible line truncates (a truncating line-break mode never wraps).
    private static func text(_ s: String, _ style: TextStyle, width: CGFloat, lines: Int) -> NSTextField {
        let f = UI.wrapping(s, style, width: width)
        f.maximumNumberOfLines = lines
        f.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        f.cell?.truncatesLastVisibleLine = true
        f.cell?.wraps = lines != 1        // 0 = as many lines as it needs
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
            if let v = planView {
                if v.plan?.trail == p.trail { return v.show(p) }
                content.removeArrangedSubview(v)      // the brain's steps take the place of the done ones
                v.removeFromSuperview()
            }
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
            content.setCustomSpacing(planView != nil && planView?.plan?.trail == false ? Space.s : NSStackView.useDefaultSpacing, after: step)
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
        let width = w - inset.left - inset.right - HUDView.textIndent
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
        l.font = .systemFont(ofSize: 12, weight: n.isInterruption ? .medium : .regular)
        l.setAccessibilityLabel(n.line)
    }

    /// The checklist goes right under the step line, above the AI's picture.
    private func addPlanRow(_ p: PlanProgress) {
        let v = PlanChecklistView(width: w - inset.left - inset.right)
        v.show(p)
        if p.trail, let step = stepRow, let i = content.arrangedSubviews.firstIndex(of: step) {
            content.insertArrangedSubview(v, at: i)       // what is done comes before what it is on
            v.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
            content.setCustomSpacing(Space.xs, after: v)
        } else if let row = aiRow, let i = content.arrangedSubviews.firstIndex(of: row) {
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
        let captionWidth = w - inset.left - inset.right - HUDView.textIndent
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
        case .done(let reply, _, _, _): return [reply, s.files.map(FileWords.spoken)].compactMap { $0 }.joined(separator: " ")
        case .problem(let p): return [p.message, p.fix].compactMap { $0 }.joined(separator: " ")
        case .notice(let t, let d, _): return [t, d].compactMap { $0 }.joined(separator: ". ")
        case .question(let q, _, _, _, let answer):
            let files = s.files.map(FileWords.spoken)
            if let a = answer { return [a, files, "VeloDive asks: \(q) Say your answer, or type it in the window."].compactMap { $0 }.joined(separator: " ") }
            guard let f = files else { return "VeloDive asks: \(q) Say your answer, or type it in the window." }
            return "VeloDive asks: \(q) \(f) Say which one, or press it in the window."
        }
    }
}

/// The listening tile: a sky circle with a navy glyph (ink on sky is 6.8:1).
final class HUDTile: NSView {
    private let symbol: String
    init(symbol: String) {
        self.symbol = symbol
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 28).isActive = true
        heightAnchor.constraint(equalToConstant: 28).isActive = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var intrinsicContentSize: NSSize { NSSize(width: 28, height: 28) }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        NSGradient(colors: [Brand.sky, Brand.skyDeep])?.draw(in: circle, angle: -90)
        // SF Symbols exist from macOS 11; on 10.15 the sky circle shows alone.
        guard #available(macOS 11.0, *) else { return }
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        guard let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config),
              let tinted = img.copy() as? NSImage else { return }
        tinted.lockFocus()
        Brand.ink.set()
        NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
        tinted.unlockFocus()
        let sz = tinted.size
        tinted.draw(in: NSRect(x: bounds.midX - sz.width / 2, y: bounds.midY - sz.height / 2, width: sz.width, height: sz.height))
    }
}

/// The window's edge: a bright one-pixel rim, like light on glass (stronger with Increase
/// Contrast so the window stands out on any wallpaper).
final class HUDRim: NSView {
    var radius: CGFloat = 20 { didSet { needsDisplay = true } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let dark = Brand.isDark(effectiveAppearance)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
        path.lineWidth = 1
        let color: NSColor = Brand.increaseContrast ? NSColor.labelColor.withAlphaComponent(0.5)
            : (dark ? NSColor(white: 1, alpha: 0.16) : NSColor(white: 1, alpha: 0.7))
        color.setStroke()
        path.stroke()
    }
}
