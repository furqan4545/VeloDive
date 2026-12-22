// The listening window: a non-activating floating panel that never takes focus from the app
// you're working in. By default it sits at the bottom right of the screen with the pointer,
// above the Dock (21 Dec 2026, the user: "it's so big and in the centre of the notch… by default
// on the right side"). Drag it anywhere: it remembers the corner it's nearest and how far from
// it, and grows away from that corner. Right-click: Move Back to the Right, Hide This Window.
//
// Motion: it arrives quickly — a 0.22 s spring from 92 % with a fade (it answers a key press, so
// it must not feel late), changes size with a 0.22 s ease-out, and leaves in 0.15 s, shrinking a
// little. Reduce Motion: fades only.

import AppKit
import VeloDiveShared

final class HUDPanel: NSPanel {
    /// Only a long reply and a question's answer box may take the keyboard, and only when clicked
    /// (to select and copy, to type, or Esc to close). The app underneath stays the active one.
    var allowsKey = false
    var onEscape: (() -> Void)?
    /// A row was clicked (not picked with the keyboard or VoiceOver), and where on the screen.
    var onRowClick: ((NSPoint) -> Void)?
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
    /// Cmd+C, Cmd+V … : VeloDive has no Edit menu in front to route them (as in CommandPanel).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if CommandPanel.edit(event, from: self) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Files are opened with a double click in the Finder, and people do the same here. The first click opens the file and
/// the window shrinks at once, so the second one would land in whatever is behind it (a link, a button in another
/// app) or on a button that has just come up there. A clear square under the pointer takes that one click.
private final class SecondClick {
    private static let side: CGFloat = 48          // a little more than a row
    private lazy var panel: HUDPanel = {
        let p = HUDPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)      // over the listening window
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.hidesOnDeactivate = false
        p.animationBehavior = .none
        p.isReleasedWhenClosed = false
        p.hasShadow = false
        p.isOpaque = false
        // Too faint to see, but there: a clear window lets clicks through unless it is told not to.
        p.backgroundColor = NSColor(white: 0.5, alpha: 0.01)
        p.ignoresMouseEvents = false
        let v = Taker()
        v.onTaken = { [weak self] in self?.end() }
        p.contentView = v
        p.setAccessibilityElement(false)
        return p
    }()
    private var timer: Timer?

    func wait(at p: NSPoint) {
        let s = SecondClick.side
        panel.setFrame(NSRect(x: p.x - s / 2, y: p.y - s / 2, width: s, height: s), display: true)
        panel.orderFrontRegardless()
        timer?.invalidate()
        let t = Timer(timeInterval: NSEvent.doubleClickInterval, repeats: false) { [weak self] _ in self?.end() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func end() {
        guard timer != nil else { return }
        timer?.invalidate(); timer = nil
        panel.orderOut(nil)
    }

    private final class Taker: NSView {
        var onTaken: (() -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { self }
        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) { onTaken?() }
    }
}

final class HUDController {
    let view = HUDView()
    private let panel: HUDPanel
    private var hideTimer: Timer?
    private var fadeGeneration = 0
    private var hovering = false
    private var pendingHideDelay: TimeInterval?
    private let secondClick = SecondClick()
    /// What is on show asked to stay until then (uptime ms): a pointer passing over it never makes it close sooner.
    private var staysUntil: Double = 0
    /// The window went away (or is going).
    var onGone: (() -> Void)?
    private var displayObserver: NSObjectProtocol?

    var isVisible: Bool { panel.isVisible && panel.alphaValue > 0 }

    /// Where the person put the window: [corner, x, y], the corner it's nearest ("br", "tr",
    /// "bl", "tl") and that corner's place as fractions of the screen's visible area.
    static let positionKey = "ui.hudPosition"
    /// Hide This Window and Open Settings (wired by the app controller).
    var onHideWindow: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    /// VeloDive is still saying the reply: it stays on screen until the voice is done.
    var holdsOpen: (() -> Bool)?
    private var placing = false
    /// On screen (from appear until hide starts): a show while it's arriving doesn't restart it.
    private var shown = false
    /// The display it appeared on: it stays there while visible (no jumping between displays).
    private var screen: NSScreen?

    /// True while VeloDive itself may post a real (HID) click: the HUD sits top-centre over the
    /// user's apps (a browser's tab strip or address bar), so it must let that click through
    /// to the app below instead of swallowing it. Screenshots and the executor's "is another
    /// window covering that spot" check both skip VeloDive's own windows, so nothing else would
    /// notice. Never on while a question with buttons shows.
    var passesClicksThrough = false {
        didSet {
            applyMouseHandling()
            if passesClicksThrough { secondClick.end() }
        }
    }

    init() {
        panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: HUDView.pillWidth, height: 48),
                         styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = true      // dragged by HUDView itself
        panel.isReleasedWhenClosed = false
        panel.title = "VeloDive"
        panel.allowsToolTipsWhenApplicationIsInactive = true      // a file's whole name (VeloDive is never the active app here)
        panel.autorecalculatesKeyViewLoop = true                  // Tab: the files, the answer box
        panel.setAccessibilityTitle("VeloDive")

        let host = HoverView { [weak self] inside in self?.hoverChanged(inside) }
        host.translatesAutoresizingMaskIntoConstraints = false
        host.wantsLayer = true
        panel.contentView = host
        UI.pin(view, in: host)
        view.onMoved = { [weak self] in self?.savePosition() }
        view.onDragStart = { [weak self] in
            // Stop a resize in flight so it doesn't fight the drag.
            guard let self = self else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                self.panel.animator().setFrame(self.panel.frame, display: false)
            }
        }
        view.makeMenu = { [weak self] in self?.makeMenu() }
        // An answer with files is still open for a word about them: closing it sets it aside, like a question.
        view.onCloseReply = { [weak self] in
            guard let self = self else { return }
            if self.view.state?.isOpen == true { self.view.onCloseQuestion?() } else { self.hide() }
        }
        panel.onRowClick = { [weak self] in self?.secondClick.wait(at: $0) }
        panel.onEscape = { [weak self] in
            guard let self = self else { return }
            if self.view.isReading { self.view.onCloseReply?() } else if self.takesKeyboard { self.view.onCloseQuestion?() }
        }

        displayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: A11y.displayOptionsChanged, object: nil, queue: .main) { [weak self] _ in
            self?.view.solidBackground = A11y.reduceTransparency
        }
    }

    deinit {
        if let o = displayObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
    }

    /// A long reply (to select its text), a question (to type the answer) or files (to go through them) are on show.
    private var takesKeyboard: Bool {
        view.state?.isOpen == true || view.isReading
    }

    /// Shows `state`. `hideAfter` (seconds) schedules a fade-out; hovering pauses it.
    func show(_ state: HUDState, hideAfter: TimeInterval? = nil, announce: Bool = true) {
        let wasShowing = view.state
        let appearing = !shown
        if appearing { screen = HUDController.pointerScreen() }
        // The text of a long reply: at most ~60 % of the screen, the rest scrolls.
        view.maxReplyHeight = min(620, max(200, (screen ?? HUDController.pointerScreen()).visibleFrame.height * 0.6))
        view.show(state)
        panel.allowsKey = takesKeyboard
        // The answer was sent (or something else took its place): the keyboard goes back to the app
        // the person was in, before VeloDive types or presses anything there.
        if !takesKeyboard, panel.isKeyWindow {
            panel.makeFirstResponder(nil)
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
        applyMouseHandling()
        layoutAndPlace(animated: !appearing)
        fadeGeneration += 1            // cancels a fade-out in progress
        if appearing { appear() }
        if view.isReading, wasShowing != state { view.revealReply() }
        if wasShowing != state { view.revealFiles() }
        staysUntil = nowMillis() + (hideAfter ?? 0) * 1000
        scheduleHide(view.isReading ? nil : hideAfter)     // reading is never on a timer
        if announce, wasShowing.map({ HUDView.spokenText($0) }) != HUDView.spokenText(state) {
            let high: Bool
            switch state {
            case .confirming, .problem, .question: high = true
            default: high = false
            }
            A11y.announce(HUDView.spokenText(state), high: high)
        }
    }

    /// Builds and lays out the panel and the common states once at idle, so the first talk
    /// press doesn't pay ~10 ms of one-time AppKit setup on the main thread.
    /// One state per main-queue turn, so no single block is long. `isBusy` stops it if the
    /// user starts talking meanwhile.
    func prewarm(isBusy: @escaping () -> Bool) {
        var states: [HUDState] = [.transcribing(detail: nil), .acting(step: "Working", heard: nil), .listening(hint: "")]
        func next() {
            guard !states.isEmpty, !isBusy(), !panel.isVisible else { return }
            view.show(states.removeFirst())
            panel.contentView?.layoutSubtreeIfNeeded()
            _ = view.fittingSize
            view.forgetState()
            DispatchQueue.main.async(execute: next)
        }
        next()
    }

    private func applyMouseHandling() {
        var ignore = passesClicksThrough
        // Confirm / Cancel, the answer box and the files must work.
        if case .confirming? = view.state { ignore = false } else if view.state?.isOpen == true { ignore = false }
        if panel.ignoresMouseEvents != ignore { panel.ignoresMouseEvents = ignore }
    }

    /// The AI's latest picture (nil clears it); shown under the step while acting.
    func setAIView(_ picture: AIViewPicture?) {
        if view.setAIView(picture), panel.isVisible { layoutAndPlace(animated: true) }
    }

    /// Which model is at work (nil clears it); one line under the step while acting. An
    /// interruption ("Pop-up appeared — asking qwen4 what to do") is also read out.
    func setRole(_ note: ModelRoleNote?) {
        let was = view.roleNote
        if view.setRole(note), panel.isVisible { layoutAndPlace(animated: true) }
        if let n = note, n.isInterruption, n != was, panel.isVisible { A11y.announce(n.line, high: false) }
    }

    /// The thinking model's plan (nil clears it); a checklist under the step while acting.
    func setPlan(_ plan: PlanProgress?) {
        if view.setPlan(plan), panel.isVisible { layoutAndPlace(animated: true) }
    }

    func pushLevel(_ level: Float) {
        guard case .listening? = view.state else { return }
        view.push(level: level)
    }

    func hide(animated: Bool = true) {
        hideTimer?.invalidate(); hideTimer = nil
        pendingHideDelay = nil
        onGone?()       // also when it was off the screen already: with the status display off, talking takes it away
        guard panel.isVisible else { return }
        shown = false
        fadeGeneration += 1
        let gen = fadeGeneration
        if !animated || A11y.reduceMotion {
            panel.orderOut(nil)
            gone()
            return
        }
        // A little smaller as it goes, faster than it came.
        if let l = panel.contentView?.layer {
            let shrink = CABasicAnimation(keyPath: "transform")
            shrink.fromValue = CATransform3DIdentity
            shrink.toValue = HUDController.scale(0.96, in: l.bounds)
            shrink.duration = 0.15
            shrink.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            shrink.fillMode = .forwards
            shrink.isRemovedOnCompletion = false
            l.add(shrink, forKey: "leave")
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self, self.fadeGeneration == gen else { return }
            self.panel.orderOut(nil)
            self.panel.contentView?.layer?.removeAnimation(forKey: "leave")
            self.panel.alphaValue = 1
            self.gone()
        })
    }

    private func scheduleHide(_ delay: TimeInterval?) {
        hideTimer?.invalidate(); hideTimer = nil
        pendingHideDelay = delay
        guard let d = delay, !hovering else { return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: d, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            // Nor while the person types an answer in it.
            // Nor under a pointer that lay still where the files came up (no mouseEntered comes for that one).
            let pointed = self.view.state?.files != nil && NSMouseInRect(NSEvent.mouseLocation, self.panel.frame, false)
            if self.holdsOpen?() == true || self.panel.isKeyWindow || self.view.hasDraft || pointed { self.scheduleHide(1.5) } else { self.hide() }
        }
    }

    /// Pointer over the HUD pauses the auto-hide, so a problem can be read at any pace
    /// (accessibility.md › "Minimize use of time-boxed interface elements").
    private func hoverChanged(_ inside: Bool) {
        hovering = inside
        view.setHover(inside)
        if inside {
            hideTimer?.invalidate(); hideTimer = nil
        } else if let d = pendingHideDelay {
            scheduleHide(max(1.5, d / 2, (staysUntil - nowMillis()) / 1000))
        }
    }

    /// Ordered out: no waveform timer, and no hover left over (AppKit sends no mouseExited for
    /// a window that goes away under the pointer, and a stale hover would block auto-hide).
    private func gone() {
        view.wave.mode = .idle
        hovering = false
        view.setHover(false)
    }

    /// Arrives: a quick spring from 92 % with a fade; Reduce Motion: the fade alone. A show
    /// during a fade-out just fades back in from where it is.
    private func appear() {
        shown = true
        let returning = panel.isVisible
        panel.contentView?.layer?.removeAnimation(forKey: "leave")
        if !returning { panel.alphaValue = 0; panel.orderFrontRegardless() }
        hovering = NSMouseInRect(NSEvent.mouseLocation, panel.frame, false)
        view.setHover(hovering)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = A11y.reduceMotion ? 0.12 : 0.16
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            panel.animator().alphaValue = 1
        }
        guard !A11y.reduceMotion, !returning, let l = panel.contentView?.layer else { return }
        let grow = CASpringAnimation(keyPath: "transform")
        grow.fromValue = HUDController.scale(0.92, in: l.bounds)
        grow.toValue = CATransform3DIdentity
        grow.mass = 1
        grow.stiffness = 420      // ~0.3 s response
        grow.damping = 34         // a touch under critical: settles without a visible bounce
        grow.duration = grow.settlingDuration
        l.add(grow, forKey: "arrive")
    }

    /// A scale about the centre of `bounds` (an NSView layer's anchor is its corner).
    private static func scale(_ k: CGFloat, in bounds: CGRect) -> CATransform3D {
        let cx = bounds.midX, cy = bounds.midY
        var t = CATransform3DMakeTranslation(cx, cy, 0)
        t = CATransform3DScale(t, k, k, 1)
        return CATransform3DTranslate(t, -cx, -cy, 0)
    }

    private func layoutAndPlace(animated: Bool) {
        guard let host = panel.contentView else { return }
        host.layoutSubtreeIfNeeded()
        let size = NSSize(width: view.w, height: ceil(view.fittingSize.height))
        // Being dragged: only the size changes; the person decides where it goes.
        if view.isDragging {
            panel.setFrame(NSRect(origin: panel.frame.origin, size: size), display: true)
            panel.invalidateShadow()
            return
        }
        let frame = HUDController.frame(for: size, saved: Settings.shared.defaults.array(forKey: HUDController.positionKey),
                                        on: screen ?? HUDController.pointerScreen())
        placing = true
        if animated && !A11y.reduceMotion && panel.frame.size != size {
            // A long reply opens out of the card, from the corner the window sits in: slower, on a
            // drawer's curve, so the eye can follow it. Everything else is quick.
            let opening = view.isReading
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = opening ? 0.42 : 0.22
                ctx.timingFunction = opening ? CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1)
                    : CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
                panel.animator().setFrame(frame, display: true)
            }, completionHandler: { [weak self] in self?.panel.invalidateShadow() })
        } else {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
        placing = false
    }

    /// Where a window of `size` goes: the saved corner and place on the screen with the
    /// pointer, else the bottom right above the Dock; always inside the visible area.
    static func frame(for size: NSSize, saved: [Any]?, on screen: NSScreen) -> NSRect {
        let vf = screen.visibleFrame
        let margin: CGFloat = 16
        var corner = "br"
        var anchor = NSPoint(x: vf.maxX - margin, y: vf.minY + margin)
        if let s = saved, s.count == 3, let c = s[0] as? String, let fx = s[1] as? Double, let fy = s[2] as? Double {
            corner = c
            anchor = NSPoint(x: vf.minX + CGFloat(fx) * vf.width, y: vf.minY + CGFloat(fy) * vf.height)
        }
        var o = anchor
        if corner.hasSuffix("r") { o.x -= size.width }
        if corner.hasPrefix("t") { o.y -= size.height }
        o.x = min(max(o.x, vf.minX + 4), vf.maxX - size.width - 4)
        o.y = min(max(o.y, vf.minY + 4), vf.maxY - size.height - 4)
        return NSRect(origin: NSPoint(x: round(o.x), y: round(o.y)), size: size)
    }

    /// After a drag: remember the corner the window is nearest, and where that corner is.
    private func savePosition() {
        let f = panel.frame
        let s = panel.screen ?? HUDController.pointerScreen()
        screen = s     // dropped on this display: it stays here
        let vf = s.visibleFrame
        let right = f.midX > vf.midX, top = f.midY > vf.midY
        let corner = (top ? "t" : "b") + (right ? "r" : "l")
        let x = right ? f.maxX : f.minX
        let y = top ? f.maxY : f.minY
        let fx = Double((x - vf.minX) / max(1, vf.width)), fy = Double((y - vf.minY) / max(1, vf.height))
        Settings.shared.defaults.set([corner, min(1, max(0, fx)), min(1, max(0, fy))], forKey: HUDController.positionKey)
        Log.info("listening window moved (\(corner))", "hud")
    }

    /// Back to the bottom right.
    func resetPosition() {
        Settings.shared.defaults.removeObject(forKey: HUDController.positionKey)
        if panel.isVisible { layoutAndPlace(animated: true) }
    }

    private func makeMenu() -> NSMenu {
        let m = NSMenu()
        let back = NSMenuItem(title: "Move Back to the Right", action: #selector(MenuTarget.run(_:)), keyEquivalent: "")
        back.isEnabled = Settings.shared.defaults.array(forKey: HUDController.positionKey) != nil
        let hideItem = NSMenuItem(title: "Hide This Window", action: #selector(MenuTarget.run(_:)), keyEquivalent: "")
        let settingsItem = NSMenuItem(title: "Listening Window Settings…", action: #selector(MenuTarget.run(_:)), keyEquivalent: "")
        menuTarget.actions = [
            ObjectIdentifier(back): { [weak self] in self?.resetPosition() },
            ObjectIdentifier(hideItem): { [weak self] in self?.onHideWindow?() },
            ObjectIdentifier(settingsItem): { [weak self] in self?.onOpenSettings?() },
        ]
        if let reply = view.shownReply {
            let copy = NSMenuItem(title: "Copy Reply", action: #selector(MenuTarget.run(_:)), keyEquivalent: "")
            menuTarget.actions[ObjectIdentifier(copy)] = { HUDView.copy(reply) }
            copy.target = menuTarget
            m.addItem(copy)
            m.addItem(.separator())
        }
        for item in [back, hideItem] { item.target = menuTarget; m.addItem(item) }
        m.addItem(.separator())
        settingsItem.target = menuTarget
        m.addItem(settingsItem)
        return m
    }
    private let menuTarget = MenuTarget()

    static func pointerScreen() -> NSScreen {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }
}

/// Runs a menu item's closure.
private final class MenuTarget: NSObject {
    var actions: [ObjectIdentifier: () -> Void] = [:]
    @objc func run(_ sender: NSMenuItem) { actions[ObjectIdentifier(sender)]?() }
    override func responds(to aSelector: Selector!) -> Bool { super.responds(to: aSelector) }
}

/// Reports the pointer entering and leaving (for the hover pause).
private final class HoverView: NSView {
    private let onHover: (Bool) -> Void
    private var area: NSTrackingArea?

    init(onHover: @escaping (Bool) -> Void) {
        self.onHover = onHover
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = area { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }

    override func mouseEntered(with event: NSEvent) { onHover(true) }
    override func mouseExited(with event: NSEvent) { onHover(false) }
}
