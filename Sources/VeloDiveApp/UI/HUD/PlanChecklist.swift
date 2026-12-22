// The plan, shown small in the HUD while VeloDive acts: under the step line, one quiet line per
// step of the thinking model's plan — ✓ done, ● the step it is on, ○ still to come. At most
// five steps show (the one before the current step, the current one, and what comes next);
// the rest fold into one line, "2 done · +3 more". A long request ("open the Trash, then
// delete only the videos") stays readable as a sequence instead of one changing line.
//
// Feed: VeloDiveBrain posts `VeloDivePlan` (NotificationCenter.default, in process, any thread)
// when it makes or revises a plan and each time it moves to the next step. userInfo:
//   "steps":   [String]   the plan in order, short imperative phrases ("Open the Trash")
//   "current": Int        0-based index of the step being worked on; = steps.count when all
//                         are done (optional, default 0)
// Also understood: "plan" for "steps" (an array, or one string with one step per line;
// "1. " / "- " bullets are stripped), "index" for "current", "done" as a count or as [Bool].
// No steps (or an empty array) clears the checklist. A plan of one step isn't shown: the step
// line already says it.
//
// panels.md › HUD-style panels: "Keep HUDs small" — five lines at most, 12.5 pt (11 was too small
// to read from a normal distance and in recordings, 22 Dec 2026); no colour:
// the current step is in labelColor, the others in secondaryLabelColor, and the marker's shape
// (not its colour) says done / now / next. Motion: the checklist updates in place; a 0.15 s
// crossfade when the current step moves, none with Reduce Motion (motion.md › "make motion
// optional").

import AppKit
import VeloDiveShared

/// One plan and how far along it is.
struct PlanProgress: Equatable {
    var steps: [String]
    /// 0-based index of the step being worked on; == steps.count when every step is done.
    var current: Int
    /// Not a plan but what was done so far (the brain gave no steps): each line is a done one.
    var trail = false

    /// Worth a checklist: two steps or more (one step is just the step line again).
    var showsChecklist: Bool { steps.count >= (trail ? 1 : 2) }

    /// The same steps, all done.
    var finished: PlanProgress { PlanProgress(steps: steps, current: steps.count, trail: trail) }

    /// Reads a `VeloDivePlan` notification's userInfo; nil = no plan (clear the checklist).
    static func parse(_ info: [AnyHashable: Any]?) -> PlanProgress? {
        guard let info = info else { return nil }
        var raw: [String] = []
        switch info["steps"] ?? info["plan"] {
        case let a as [String]: raw = a
        case let a as [Any]:
            raw = a.compactMap { item in
                if let s = item as? String { return s }
                if let d = item as? [String: Any] { return (d["text"] ?? d["title"] ?? d["step"]) as? String }
                return nil
            }
        case let s as String: raw = s.components(separatedBy: .newlines)
        default: break
        }
        let steps = raw.map(clean).filter { !$0.isEmpty }
        guard !steps.isEmpty else { return nil }
        var current = 0
        if let n = int(info["current"] ?? info["index"] ?? info["currentIndex"]) { current = n }
        if let flags = info["done"] as? [Bool] {
            current = max(current, flags.firstIndex(of: false) ?? flags.count)
        } else if let n = int(info["done"] ?? info["doneCount"]) {
            current = max(current, n)
        }
        return PlanProgress(steps: steps, current: max(0, min(current, steps.count)))
    }

    private static func int(_ v: Any?) -> Int? {
        if let n = v as? Int { return n }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    /// "  2. Open the Trash." → "Open the Trash"; bullets, checkboxes and runs of spaces go.
    static func clean(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["- [ ] ", "- [x] ", "[ ] ", "[x] ", "- ", "* ", "• ", "○ ", "● ", "✓ "] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count)); break
        }
        // "1. " / "12) " / "Step 3: "
        if let r = s.range(of: #"^(step\s+)?\d{1,2}[.):]\s+"#, options: [.regularExpression, .caseInsensitive]) {
            s = String(s[r.upperBound...])
        }
        s = s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        while let last = s.last, last == "." || last == ";" { s.removeLast() }
        return s
    }

    /// The steps that show (at most `limit`): one done step before the current one when
    /// there's room, the current one, then what comes next.
    static func visibleRange(count: Int, current: Int, limit: Int) -> Range<Int> {
        guard count > limit else { return 0..<count }
        let start = max(0, min(current - 1, count - limit))
        return start..<(start + limit)
    }
}

/// Listens for `VeloDivePlan` and hands the latest plan to the HUD on the main queue.
final class PlanFeed {
    static let notification = Notification.Name("VeloDivePlan")

    /// Main queue: the latest plan, or nil after a reset / an empty plan.
    var onChange: ((PlanProgress?) -> Void)?
    /// Plans are taken only while this answers true (a run is going), so a late post from a
    /// stopped run can't come back. Nil = always.
    var accepts: (() -> Bool)?
    private(set) var current: PlanProgress?
    private(set) var receivedAt: Double = 0
    private var observer: NSObjectProtocol?

    deinit { stop() }

    func start() {
        guard observer == nil else { return }
        // queue nil + our own hop: a block queue would make the poster wait for the main thread.
        observer = NotificationCenter.default.addObserver(forName: PlanFeed.notification, object: nil, queue: nil) { [weak self] n in
            let plan = PlanProgress.parse(n.userInfo)
            DispatchQueue.main.async { self?.receive(plan) }
        }
    }

    func stop() {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
        observer = nil
    }

    /// A new run (or the end of one): forget the plan. Main queue.
    func reset() {
        guard current != nil else { return }
        current = nil
        onChange?(nil)
    }

    private func receive(_ plan: PlanProgress?) {
        if let ok = accepts, !ok() { return }
        guard plan != current else { return }
        current = plan
        receivedAt = nowMillis()
        onChange?(plan)
    }
}

/// The checklist itself: [marker] [step] lines in the HUD's visual and text columns.
final class PlanChecklistView: NSView {
    static let maxSteps = 5
    /// The marker column is the HUD's visual column (22 pt), so markers sit under the spinner.
    static let markerColumn: CGFloat = 22

    private let stack = UI.vstack([], spacing: 5, alignment: .leading)
    private let textWidth: CGFloat
    private var lines: [(marker: PlanMarker, label: NSTextField)] = []
    private var summary: NSTextField?
    private(set) var plan: PlanProgress?

    /// `width`: the whole row, from the HUD's content edge to its other edge.
    init(width: CGFloat) {
        textWidth = width - PlanChecklistView.markerColumn - Space.m
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        UI.pin(stack, in: self)
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows `p`. Returns true when the number of lines changed (the HUD must be sized again);
    /// otherwise the lines update in place.
    @discardableResult
    func show(_ p: PlanProgress) -> Bool {
        let old = plan
        plan = p
        let range = PlanProgress.visibleRange(count: p.steps.count, current: p.current, limit: PlanChecklistView.maxSteps)
        let summaryText = PlanChecklistView.summary(before: range.lowerBound, after: p.steps.count - range.upperBound)
        let reshape = lines.count != range.count || (summary != nil) != (summaryText != nil)
        if reshape { rebuild(count: range.count, withSummary: summaryText != nil) }
        let tall = lines.map { $0.label.intrinsicContentSize.height }
        for (line, i) in zip(lines, range) {
            let state: PlanMarker.State = i < p.current ? .done : (i == p.current ? .current : .next)
            line.marker.state = state
            line.label.stringValue = p.steps[i]
            line.label.textColor = state == .current ? .labelColor : .secondaryLabelColor
            line.label.font = .systemFont(ofSize: 12.5, weight: state == .current ? .semibold : .regular)
            line.label.setAccessibilityLabel("\(PlanChecklistView.spokenState(state)): \(p.steps[i])")
        }
        summary?.stringValue = summaryText ?? ""
        let shown = min(p.current + 1, p.steps.count)
        setAccessibilityLabel(p.current >= p.steps.count ? "\(p.steps.count) steps, all done" : "Steps, on \(shown) of \(p.steps.count)")
        // The step moved on: a short crossfade, so the change reads as progress (none with
        // Reduce Motion, and none when the lines were just built).
        if !reshape, let o = old, o != p, !A11y.reduceMotion {
            let t = CATransition()
            t.type = .fade
            t.duration = 0.15
            t.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer?.add(t, forKey: "planChange")
        }
        return reshape || lines.map { $0.label.intrinsicContentSize.height } != tall      // a longer step wraps
    }

    private func rebuild(count: Int, withSummary: Bool) {
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        lines = []
        summary = nil
        for _ in 0..<count {
            let marker = PlanMarker()
            let label = PlanChecklistView.line(width: textWidth)
            stack.addFullWidth(row(marker, label))
            lines.append((marker, label))
        }
        if withSummary {
            let l = PlanChecklistView.line(width: textWidth)
            l.textColor = .secondaryLabelColor
            stack.addFullWidth(row(nil, l))
            summary = l
        }
    }

    /// [marker beside the first line, centred in the visual column] [12 pt] [the step, all of it]
    private func row(_ marker: PlanMarker?, _ label: NSTextField) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalToConstant: PlanChecklistView.markerColumn).isActive = true
        if let m = marker {
            box.addSubview(m)
            NSLayoutConstraint.activate([
                m.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                m.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                box.heightAnchor.constraint(equalToConstant: PlanChecklistView.lineHeight),
            ])
        } else {
            box.heightAnchor.constraint(equalToConstant: 1).isActive = true
        }
        return UI.hstack([box, label, UI.spacer()], spacing: Space.m, alignment: .top)
    }

    /// One line of a step: the marker's box is as tall, so it sits beside the first line.
    private static let lineHeight: CGFloat = 16

    private static func line(width: CGFloat) -> NSTextField {
        let l = UI.label("", .secondary)
        l.font = .systemFont(ofSize: 12.5)
        l.maximumNumberOfLines = 0
        l.lineBreakMode = .byWordWrapping
        l.cell?.wraps = true
        l.preferredMaxLayoutWidth = width
        l.widthAnchor.constraint(lessThanOrEqualToConstant: width).isActive = true
        l.setAccessibilityRole(.staticText)
        return l
    }

    /// "2 done · +3 more", "+2 more", "4 done"; nil when every step shows.
    static func summary(before: Int, after: Int) -> String? {
        var parts: [String] = []
        if before > 0 { parts.append("\(before) done") }
        if after > 0 { parts.append("+\(after) more") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func spokenState(_ s: PlanMarker.State) -> String {
        switch s {
        case .done: return "Done"
        case .current: return "Now"
        case .next: return "Next"
        }
    }
}

/// ✓ / ● / ○ drawn in code: the same on macOS 10.15 to 27, crisp at any scale, and its
/// colours resolve against the HUD's appearance at draw time.
final class PlanMarker: NSView {
    enum State { case done, current, next }
    var state: State = .next { didSet { if state != oldValue { needsDisplay = true } } }

    override var intrinsicContentSize: NSSize { NSSize(width: 10, height: 10) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setAccessibilityElement(false)   // the line's label says the state
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        switch state {
        case .done:
            let p = NSBezierPath()
            p.move(to: NSPoint(x: b.minX + 1.5, y: b.midY + 0.2))
            p.line(to: NSPoint(x: b.minX + 4, y: b.minY + 2.2))
            p.line(to: NSPoint(x: b.maxX - 1.2, y: b.maxY - 2))
            p.lineWidth = 1.5
            p.lineCapStyle = .round
            p.lineJoinStyle = .round
            NSColor.secondaryLabelColor.setStroke()
            p.stroke()
        case .current:
            NSColor.labelColor.setFill()
            NSBezierPath(ovalIn: b.insetBy(dx: 1.5, dy: 1.5)).fill()
        case .next:
            let ring = NSBezierPath(ovalIn: b.insetBy(dx: 2, dy: 2))
            ring.lineWidth = 1
            NSColor.secondaryLabelColor.setStroke()
            ring.stroke()
        }
    }
}
