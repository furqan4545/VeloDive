// The AI cursor (redesigned 21 Dec 2026, the user: "when I say background, plot a beautiful cursor
// on the screen that we can see when performing action and moving around"): in background mode
// VeloDive never moves the real pointer, so its own cursor shows where it works. An arrow in the
// brand's sky-to-dusk gradient with a white edge and a soft shadow, and a small pill saying what
// it's doing (Clicking, Typing, Scrolling). It glides from target to target, ripples where it
// clicks, and stays up through the run (it fades 4 s after its last action, and when the run
// ends). Foreground runs move the real pointer (EventPoster glides it), so this one stays hidden.
//
// VeloDiveControl posts `VeloDiveActionTarget` (NotificationCenter.default, in process) before each
// action with the target in global points (Quartz space: origin top-left of the main display,
// y down), "kind" and "background". Accepted userInfo shapes: ["x": Double, "y": Double],
// ["point": CGPoint / NSValue / "x,y"], ["frame" or "rect": CGRect / NSValue] (its centre).
//
// Window: a click-through, non-activating, borderless panel on every Space, above menus, so it
// can never take a click or focus from the app being driven.
// Motion (apple-motion: continuous, interruptible; Emil Kowalski: ease-out for arrivals): it
// fades in where it last was (or at the first target), glides 0.25-0.55 s by distance with an
// ease-in-out (a new target mid-glide retargets from where it is), then a 0.45 s ripple and a
// small press on a click. Reduce Motion: no glide or ripple; it jumps and fades.

import AppKit
import QuartzCore
import VeloDiveShared

final class AICursorController {
    static let targetNotification = Notification.Name("VeloDiveActionTarget")
    /// The panel holds the arrow, its label and the ripple; the arrow's tip sits at `tip`.
    static let size = NSSize(width: 190, height: 78)
    static let tip = NSPoint(x: 26, y: 78 - 26)
    private static let linger: TimeInterval = 4
    private static let fadeOut: TimeInterval = 0.3

    /// Checked per target (Settings › General › Show the Listening Window).
    var isEnabled: () -> Bool = { true }

    private let panel: NSPanel
    private let view = AICursorView(frame: NSRect(origin: .zero, size: AICursorController.size))
    private var observer: NSObjectProtocol?
    private var lingerTimer: Timer?
    private var generation = 0
    /// Where it last pointed (AppKit points), to fade back in there and glide on.
    private var lastPoint: NSPoint?
    private var hiddenAt: Double = 0

    init() {
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: AICursorController.size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        // Above app windows, the menu bar and open menus (a target can be a menu item).
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle, .transient]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.alphaValue = 0
        panel.contentView = view
        panel.title = "VeloDive pointer"
        // Decoration: the listening window already says each step for VoiceOver.
        panel.setAccessibilityElement(false)
        // The AI's own screenshots already leave VeloDive's windows out; screen recordings keep it.
    }

    deinit { stop() }

    func start() {
        guard observer == nil else { return }
        // queue nil + our own async hop: a block queue would make the poster wait for main.
        observer = NotificationCenter.default.addObserver(forName: AICursorController.targetNotification,
                                                          object: nil, queue: nil) { [weak self] n in
            guard let p = AICursorController.globalPoint(from: n) else { return }
            let kind = n.userInfo?["kind"] as? String ?? "click"
            let background = n.userInfo?["background"] as? Bool ?? true
            DispatchQueue.main.async { self?.show(atGlobal: p, kind: kind, background: background) }
        }
    }

    func stop() {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
        observer = nil
        lingerTimer?.invalidate(); lingerTimer = nil
        panel.orderOut(nil)
    }

    /// The run ended: fade out soon.
    func runEnded() {
        lingerTimer?.invalidate()
        let gen = generation
        lingerTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in self?.fade(gen) }
    }

    private func frame(tipAt p: NSPoint) -> NSRect {
        NSRect(x: round(p.x - AICursorController.tip.x), y: round(p.y - AICursorController.tip.y),
               width: AICursorController.size.width, height: AICursorController.size.height)
    }

    /// Glides the cursor's tip to `global` (Quartz global points).
    func show(atGlobal global: CGPoint, kind: String = "click", background: Bool = true) {
        guard isEnabled(), background else { return }
        let p = AICursorController.appKitPoint(fromGlobal: global)
        guard NSScreen.screens.contains(where: { NSMouseInRect(p, $0.frame, false) }) else { return }
        lingerTimer?.invalidate(); lingerTimer = nil
        generation += 1
        let gen = generation
        view.setLabel(AICursorController.label(kind))

        let visible = panel.isVisible && panel.alphaValue > 0.05
        // Coming back within a minute: appear where it last was, then glide on.
        var from = visible ? NSPoint(x: panel.frame.minX + AICursorController.tip.x, y: panel.frame.minY + AICursorController.tip.y) : p
        if !visible, let last = lastPoint, nowMillis() - hiddenAt < 60_000 { from = last }
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.setFrame(frame(tipAt: from), display: false)
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = visible ? 0 : 0.15
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            panel.animator().alphaValue = 1
        }
        let distance = hypot(p.x - from.x, p.y - from.y)
        var travel: TimeInterval = 0
        if distance > 1 && !A11y.reduceMotion {
            travel = min(0.55, 0.25 + Double(distance) / 3000)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = travel
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.45, 0, 0.2, 1)
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(frame(tipAt: p), display: true)
            }
        } else {
            panel.setFrame(frame(tipAt: p), display: true)
        }
        lastPoint = p
        if (kind == "click" || kind == "press") && !A11y.reduceMotion {
            DispatchQueue.main.asyncAfter(deadline: .now() + travel) { [weak self] in
                guard let self = self, self.generation == gen else { return }
                self.view.click()
            }
        }
        lingerTimer = Timer.scheduledTimer(withTimeInterval: AICursorController.linger + travel, repeats: false) { [weak self] _ in
            self?.fade(gen)
        }
    }

    private static func label(_ kind: String) -> String {
        switch kind {
        case "type": return "Typing"
        case "scroll": return "Scrolling"
        case "press": return "Pressing"
        case "draw": return "Drawing"
        default: return "Clicking"
        }
    }

    private func fade(_ gen: Int) {
        guard gen == generation, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = AICursorController.fadeOut
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self, self.generation == gen else { return }
            self.panel.orderOut(nil)
            self.hiddenAt = nowMillis()
        })
    }

    // MARK: - Coordinates

    /// Quartz global points → AppKit screen coordinates. Both spaces are anchored to the
    /// primary display (the one with the menu bar, NSScreen.screens[0], AppKit origin 0,0):
    /// Quartz has its origin at that display's top-left with y down, AppKit at its bottom-left
    /// with y up. So y flips around the primary display's height, on every display — NOT
    /// around NSScreen.main (the screen with the key window).
    static func appKitPoint(fromGlobal p: CGPoint, screens: [NSScreen] = NSScreen.screens) -> NSPoint {
        let primary = screens.first(where: { $0.frame.origin == .zero }) ?? screens.first
        let height = primary?.frame.height ?? 0
        return NSPoint(x: p.x, y: height - p.y)
    }

    /// The pure flip, for tests: `primaryHeight` is the primary display's height in points.
    static func appKitPoint(fromGlobal p: CGPoint, primaryHeight: CGFloat) -> NSPoint {
        return NSPoint(x: p.x, y: primaryHeight - p.y)
    }

    /// Reads the target from the notification (see the header for the shapes accepted).
    static func globalPoint(from n: Notification) -> CGPoint? {
        let info = n.userInfo ?? [:]
        if let x = number(info["x"]), let y = number(info["y"]) { return finite(CGPoint(x: x, y: y)) }
        if let x = number(info["globalX"]), let y = number(info["globalY"]) { return finite(CGPoint(x: x, y: y)) }
        for key in ["point", "global", "target"] {
            if let p = point(info[key]) { return finite(p) }
        }
        for key in ["frame", "rect"] {
            if let r = rect(info[key]) { return finite(CGPoint(x: r.midX, y: r.midY)) }
        }
        if let p = point(n.object) { return finite(p) }
        return nil
    }

    private static func finite(_ p: CGPoint) -> CGPoint? {
        return p.x.isFinite && p.y.isFinite ? p : nil
    }

    private static func number(_ v: Any?) -> CGFloat? {
        switch v {
        case let d as Double: return CGFloat(d)
        case let f as CGFloat: return f
        case let i as Int: return CGFloat(i)
        case let n as NSNumber: return CGFloat(n.doubleValue)
        case let s as String: return Double(s.trimmingCharacters(in: .whitespaces)).map { CGFloat($0) }
        default: return nil
        }
    }

    private static func point(_ v: Any?) -> CGPoint? {
        switch v {
        case let p as CGPoint: return p
        case let value as NSValue:
            let type = String(cString: value.objCType)
            if type.contains("CGRect") || type.contains("NSRect") {
                let r = value.rectValue
                return CGPoint(x: r.midX, y: r.midY)
            }
            return value.pointValue
        case let d as [String: Any]:
            if let x = number(d["x"]), let y = number(d["y"]) { return CGPoint(x: x, y: y) }
            return nil
        case let a as [Any] where a.count == 2:
            if let x = number(a[0]), let y = number(a[1]) { return CGPoint(x: x, y: y) }
            return nil
        case let s as String:
            let parts = s.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { Double($0) }
            return parts.count == 2 ? CGPoint(x: parts[0], y: parts[1]) : nil
        default: return nil
        }
    }

    private static func rect(_ v: Any?) -> CGRect? {
        switch v {
        case let r as CGRect: return r
        case let value as NSValue: return value.rectValue
        case let d as [String: Any]:
            if let x = number(d["x"]), let y = number(d["y"]), let w = number(d["width"]), let h = number(d["height"]) {
                return CGRect(x: x, y: y, width: w, height: h)
            }
            return nil
        default: return nil
        }
    }
}

/// The arrow: the classic pointer shape filled with the brand's sky-to-dusk gradient, a white
/// edge and a soft shadow; a pill beside it says what it's doing; a sky ripple marks a click.
final class AICursorView: NSView {
    private let arrow = CAShapeLayer()
    private let arrowFill = CAGradientLayer()
    private let arrowHolder = CALayer()
    private let pill = CAGradientLayer()
    private let pillText = CATextLayer()
    private let ripple = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        guard let root = layer else { return }
        let tip = AICursorController.tip

        // Ripple, under everything, centred on the tip.
        ripple.path = CGPath(ellipseIn: CGRect(x: -20, y: -20, width: 40, height: 40), transform: nil)
        ripple.position = tip
        ripple.fillColor = Brand.sky.withAlphaComponent(0.25).cgColor
        ripple.strokeColor = Brand.sky.cgColor
        ripple.lineWidth = 2
        ripple.opacity = 0
        root.addSublayer(ripple)

        // The arrow, 22 pt tall, tip at its top-left (y up).
        let s: CGFloat = 1.25
        let pts: [CGPoint] = [(0, 0), (0, -17), (4.4, -13), (7.4, -19.6), (10.2, -18.4), (7.3, -12), (12.8, -12)]
            .map { CGPoint(x: $0.0 * s, y: $0.1 * s) }
        let path = CGMutablePath()
        path.addLines(between: pts)
        path.closeSubpath()
        arrowHolder.frame = CGRect(x: tip.x, y: tip.y, width: 1, height: 1)
        arrowHolder.anchorPoint = .zero
        arrowHolder.position = tip
        arrow.path = path
        arrow.fillColor = NSColor.black.cgColor
        arrowFill.frame = CGRect(x: -2, y: -27, width: 20, height: 29)
        arrowFill.colors = [Brand.sky.cgColor, Brand.rgb(0xA49DCB).cgColor]
        arrowFill.startPoint = CGPoint(x: 0.5, y: 1)
        arrowFill.endPoint = CGPoint(x: 0.5, y: 0)
        let mask = CAShapeLayer()
        mask.path = path
        mask.frame = CGRect(x: 2, y: 27, width: 0, height: 0)
        mask.position = CGPoint(x: 2, y: 27)
        arrowFill.mask = mask
        let edge = CAShapeLayer()
        edge.path = path
        edge.fillColor = nil
        edge.strokeColor = NSColor.white.cgColor
        edge.lineWidth = 1.6
        edge.lineJoin = .round
        arrowHolder.shadowColor = NSColor.black.cgColor
        arrowHolder.shadowOpacity = 0.35
        arrowHolder.shadowRadius = 3
        arrowHolder.shadowOffset = CGSize(width: 0, height: -1.5)
        arrowHolder.shadowPath = path
        arrowHolder.addSublayer(arrowFill)
        arrowHolder.addSublayer(edge)
        root.addSublayer(arrowHolder)

        // The pill, down and to the right of the arrow.
        pill.colors = [Brand.sky.cgColor, Brand.skyDeep.cgColor]
        pill.startPoint = CGPoint(x: 0.5, y: 1)
        pill.endPoint = CGPoint(x: 0.5, y: 0)
        pill.cornerRadius = 10
        pill.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor
        pill.borderWidth = 1
        pill.shadowColor = NSColor.black.cgColor
        pill.shadowOpacity = 0.25
        pill.shadowRadius = 3
        pill.shadowOffset = CGSize(width: 0, height: -1)
        pillText.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        pillText.fontSize = 11
        pillText.foregroundColor = Brand.ink.cgColor
        pillText.alignmentMode = .center
        pillText.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        pill.addSublayer(pillText)
        root.addSublayer(pill)
        setLabel("Clicking")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setLabel(_ text: String) {
        let w = ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)]).width) + 18
        let tip = AICursorController.tip
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pill.frame = CGRect(x: tip.x + 14, y: tip.y - 40, width: w, height: 20)
        pillText.frame = CGRect(x: 0, y: 3, width: w, height: 15)
        pillText.string = text
        CATransaction.commit()
    }

    /// A click: the arrow presses in a little and a sky ripple spreads from the tip.
    func click() {
        let press = CAKeyframeAnimation(keyPath: "transform.scale")
        press.values = [1, 0.86, 1.04, 1]
        press.keyTimes = [0, 0.3, 0.7, 1]
        press.duration = 0.3
        arrowHolder.add(press, forKey: "press")

        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.25
        grow.toValue = 1.15
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.9
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [grow, fade]
        group.duration = 0.45
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
        ripple.add(group, forKey: "ripple")
    }
}
