// The AI cursor: a small ring in the system accent colour that shows where VeloDive is about to
// act, so you can follow it while your own pointer never moves (background mode).
//
// VeloDiveControl posts `VeloDiveActionTarget` (NotificationCenter.default, in process) before each
// action with the target in global points (Quartz space: origin top-left of the main display,
// y down). Accepted userInfo shapes: ["x": Double, "y": Double], ["point": CGPoint / NSValue /
// "x,y"], ["frame" or "rect": CGRect / NSValue] (its centre); the object may also be an NSValue.
//
// Window: a click-through (ignoresMouseEvents), non-activating, borderless panel on every
// Space, above menus, so it can never take a click or focus from the app being driven.
// Motion (apple-look motion.md › "Aim for brevity and precision in feedback animations";
// Emil Kowalski: ease-out, under 300 ms, interruptible): it appears at the first target with a
// 0.1 s fade (no fly-in from nowhere), glides 0.18 s ease-out to each next target (a new target
// mid-glide retargets from where it is), and fades out 0.8 s after the last one. Reduce
// Motion: no glide — it jumps and only fades.

import AppKit
import VeloDiveShared

final class AICursorController {
    static let targetNotification = Notification.Name("VeloDiveActionTarget")
    /// The panel is a little larger than the ring so its shadow isn't clipped.
    private static let box: CGFloat = 40
    private static let glide: TimeInterval = 0.18
    private static let linger: TimeInterval = 0.8
    private static let fadeOut: TimeInterval = 0.25

    /// Checked per target (Settings › "Show what VeloDive is doing").
    var isEnabled: () -> Bool = { true }

    private let panel: NSPanel
    private let ring = AICursorRingView(frame: NSRect(x: 0, y: 0, width: AICursorController.box, height: AICursorController.box))
    private var observer: NSObjectProtocol?
    private var lingerTimer: Timer?
    private var generation = 0

    init() {
        let box = AICursorController.box
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: box, height: box),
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
        panel.contentView = ring
        panel.title = "VeloDive pointer"
        // Decoration: the HUD already says each step for VoiceOver.
        panel.setAccessibilityElement(false)
    }

    deinit { stop() }

    func start() {
        guard observer == nil else { return }
        // queue nil + our own async hop: a block queue would make the poster (the executor's
        // queue) wait for the main thread.
        observer = NotificationCenter.default.addObserver(forName: AICursorController.targetNotification,
                                                          object: nil, queue: nil) { [weak self] n in
            guard let p = AICursorController.globalPoint(from: n) else { return }
            DispatchQueue.main.async { self?.show(atGlobal: p) }
        }
    }

    func stop() {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
        observer = nil
        lingerTimer?.invalidate(); lingerTimer = nil
        panel.orderOut(nil)
    }

    /// Moves the ring to `global` (Quartz global points).
    func show(atGlobal global: CGPoint) {
        guard isEnabled() else { return }
        let p = AICursorController.appKitPoint(fromGlobal: global)
        // A point on no display (stale coordinates, a display just unplugged): show nothing.
        guard NSScreen.screens.contains(where: { NSMouseInRect(p, $0.frame, false) }) else { return }
        let box = AICursorController.box
        let target = NSRect(x: round(p.x - box / 2), y: round(p.y - box / 2), width: box, height: box)

        lingerTimer?.invalidate(); lingerTimer = nil
        generation += 1
        let gen = generation
        let showing = panel.isVisible && panel.alphaValue > 0.05
        ring.refreshColors()

        if !panel.isVisible {
            panel.alphaValue = 0
            panel.setFrame(target, display: false)
            panel.orderFrontRegardless()
        }
        if showing && !A11y.reduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = AICursorController.glide
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)   // strong ease-out
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(target, display: true)
                panel.animator().alphaValue = 1
            }
        } else {
            panel.setFrame(target, display: true)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = showing ? 0 : 0.1
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
        let wait = AICursorController.linger + (showing ? AICursorController.glide : 0)
        lingerTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            self?.fade(gen)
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

/// The ring: a 2.5 pt accent stroke (3.5 pt with Increase Contrast) around a faint accent fill
/// and a centre dot marking the exact point, with a soft offset shadow so it reads on any
/// background. Drawn in draw(_:) so the accent and appearance always resolve fresh.
final class AICursorRingView: NSView {
    private static let radius: CGFloat = 11

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func refreshColors() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let c = NSPoint(x: bounds.midX, y: bounds.midY)
        let r = AICursorRingView.radius
        let accent = NSColor.controlAccentColor
        let strong = A11y.increaseContrast

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 3
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.set()
        let ring = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        accent.withAlphaComponent(0.16).setFill()
        ring.fill()
        ring.lineWidth = strong ? 3.5 : 2.5
        accent.setStroke()
        ring.stroke()
        NSGraphicsContext.restoreGraphicsState()

        // A hairline of white just outside the stroke keeps it visible on accent-coloured UI.
        let edge = NSBezierPath(ovalIn: NSRect(x: c.x - r - 1.75, y: c.y - r - 1.75, width: (r + 1.75) * 2, height: (r + 1.75) * 2))
        edge.lineWidth = 1
        NSColor.white.withAlphaComponent(strong ? 0.9 : 0.55).setStroke()
        edge.stroke()

        let dot: CGFloat = 2.5
        accent.setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - dot, y: c.y - dot, width: dot * 2, height: dot * 2)).fill()
    }
}
