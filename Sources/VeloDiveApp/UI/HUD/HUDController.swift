// The HUD window: a non-activating floating panel, top-centre just below the menu bar on
// the screen with the pointer. It never takes focus from the app you're working in.
//
// Motion: it appears instantly — it answers a key press made many times a day, and
// animating keyboard-initiated feedback only makes it feel late (Emil Kowalski: "Never
// animate keyboard-initiated actions"). It fades out over 0.15 s. Size changes between
// states are instant. Reduce Motion: no fades either.

import AppKit
import VeloDiveShared

final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class HUDController {
    let view = HUDView()
    private let panel: HUDPanel
    private var hideTimer: Timer?
    private var fadeGeneration = 0
    private var hovering = false
    private var pendingHideDelay: TimeInterval?
    private var displayObserver: NSObjectProtocol?

    var isVisible: Bool { panel.isVisible && panel.alphaValue > 0 }

    /// True while VeloDive itself may post a real (HID) click: the HUD sits top-centre over the
    /// user's apps (a browser's tab strip or address bar), so it must let that click through
    /// to the app below instead of swallowing it. Screenshots and the executor's "is another
    /// window covering that spot" check both skip VeloDive's own windows, so nothing else would
    /// notice. Never on while a question with buttons shows.
    var passesClicksThrough = false { didSet { applyMouseHandling() } }

    init() {
        panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: HUDView.width, height: 56),
                         styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.title = "VeloDive"
        panel.setAccessibilityTitle("VeloDive")

        let host = HoverView { [weak self] inside in self?.hoverChanged(inside) }
        host.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = host
        UI.pin(view, in: host)

        displayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: A11y.displayOptionsChanged, object: nil, queue: .main) { [weak self] _ in
            self?.view.solidBackground = A11y.reduceTransparency
            self?.view.bars.reduceMotion = A11y.reduceMotion
        }
    }

    deinit {
        if let o = displayObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
    }

    /// Shows `state`. `hideAfter` (seconds) schedules a fade-out; hovering pauses it.
    func show(_ state: HUDState, hideAfter: TimeInterval? = nil, announce: Bool = true) {
        let wasShowing = view.state
        view.show(state)
        applyMouseHandling()
        layoutAndPlace()
        fadeGeneration += 1            // cancels a fade-out in progress
        panel.alphaValue = 1
        if !panel.isVisible { panel.orderFrontRegardless() }
        scheduleHide(hideAfter)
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
        if case .confirming? = view.state { ignore = false }   // Confirm / Cancel must work
        if panel.ignoresMouseEvents != ignore { panel.ignoresMouseEvents = ignore }
    }

    /// The AI's latest picture (nil clears it); shown under the step while acting.
    func setAIView(_ picture: AIViewPicture?) {
        if view.setAIView(picture), panel.isVisible { layoutAndPlace() }
    }

    /// Which model is at work (nil clears it); one line under the step while acting. An
    /// interruption ("Pop-up appeared — asking qwen4 what to do") is also read out.
    func setRole(_ note: ModelRoleNote?) {
        let was = view.roleNote
        if view.setRole(note), panel.isVisible { layoutAndPlace() }
        if let n = note, n.isInterruption, n != was, panel.isVisible { A11y.announce(n.line, high: false) }
    }

    /// The thinking model's plan (nil clears it); a checklist under the step while acting.
    func setPlan(_ plan: PlanProgress?) {
        if view.setPlan(plan), panel.isVisible { layoutAndPlace() }
    }

    func pushLevel(_ level: Float) {
        guard case .listening? = view.state else { return }
        view.bars.push(level)
    }

    func hide(animated: Bool = true) {
        hideTimer?.invalidate(); hideTimer = nil
        pendingHideDelay = nil
        guard panel.isVisible else { return }
        fadeGeneration += 1
        let gen = fadeGeneration
        if !animated || A11y.reduceMotion {
            panel.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self, self.fadeGeneration == gen else { return }
            self.panel.orderOut(nil)
            self.panel.alphaValue = 1
        })
    }

    private func scheduleHide(_ delay: TimeInterval?) {
        hideTimer?.invalidate(); hideTimer = nil
        pendingHideDelay = delay
        guard let d = delay, !hovering else { return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: d, repeats: false) { [weak self] _ in self?.hide() }
    }

    /// Pointer over the HUD pauses the auto-hide, so a problem can be read at any pace
    /// (accessibility.md › "Minimize use of time-boxed interface elements").
    private func hoverChanged(_ inside: Bool) {
        hovering = inside
        if inside {
            hideTimer?.invalidate(); hideTimer = nil
        } else if let d = pendingHideDelay {
            scheduleHide(max(1.5, d / 2))
        }
    }

    private func layoutAndPlace() {
        guard let host = panel.contentView else { return }
        host.layoutSubtreeIfNeeded()
        let size = NSSize(width: HUDView.width, height: ceil(view.fittingSize.height))
        let screen = HUDController.pointerScreen()
        let vf = screen.visibleFrame
        let origin = NSPoint(x: round(vf.midX - size.width / 2), y: round(vf.maxY - size.height - Space.s))
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    static func pointerScreen() -> NSScreen {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }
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
