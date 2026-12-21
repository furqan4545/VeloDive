// Base for the views shared by Onboarding and Settings. Rebuilds its rows when the shared
// store changes (coalesced), when VeloDive becomes active again (back from System Settings),
// and — if `pollsPermissions` — once a second while its window is on screen, because macOS
// posts no notification when a privacy switch is flipped. A closed window keeps its views
// (Settings is reused), so the poll stops when the window closes or is hidden and starts
// again when it comes back.

import AppKit
import VeloDiveShared

class SectionView: NSView {
    unowned let model: AppModel
    let width: CGFloat
    let stack = UI.vstack([], spacing: Space.s, alignment: .leading)
    var pollsPermissions = false
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var windowObservers: [NSObjectProtocol] = []
    private var lastSignature = ""

    init(model: AppModel, width: CGFloat) {
        self.model = model
        self.width = width
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        UI.pin(stack, in: self)
        stack.widthAnchor.constraint(equalToConstant: width).isActive = true
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: ModelStore.changed, object: model.store, queue: .main) { [weak self] _ in
            self?.refresh()
        })
        observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        })
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        timer?.invalidate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate(); timer = nil
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers.removeAll()
        guard let w = window else { return }
        refresh()
        guard pollsPermissions else { return }
        let nc = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification,
                     NSWindow.willCloseNotification] {
            windowObservers.append(nc.addObserver(forName: name, object: w, queue: .main) { [weak self] n in
                self?.updatePolling(closing: n.name == NSWindow.willCloseNotification)
            })
        }
        updatePolling(closing: false)
    }

    /// Polls only while the window is on screen.
    private func updatePolling(closing: Bool) {
        let onScreen = !closing && window.map { $0.isVisible && $0.occlusionState.contains(.visible) } == true
        guard onScreen else { timer?.invalidate(); timer = nil; return }
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            // Belt and braces: a window hidden without a notification stops the poll here.
            guard self.window?.isVisible == true else { self.updatePolling(closing: true); return }
            self.refresh()
        }
    }

    /// Rebuilds only when `signature()` changed, so polling costs almost nothing.
    func refresh(force: Bool = false) {
        let sig = signature()
        guard force || sig != lastSignature else { return }
        lastSignature = sig
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        for v in decorate(build()) { stack.addFullWidth(v) }   // wrap lone buttons in an hstack
    }

    /// Subclasses: a last look at the built views (the setup pages add their main button when
    /// they sit in Settings).
    func decorate(_ views: [NSView]) -> [NSView] { views }

    /// Subclasses: everything that would change what's shown.
    func signature() -> String { "" }
    /// Subclasses: the views to show, top to bottom.
    func build() -> [NSView] { [] }

    /// Text width inside a GroupBox row with an icon and an accessory of `accessoryWidth`.
    func rowTextWidth(icon: Bool = true, accessoryWidth: CGFloat = 150) -> CGFloat {
        width - Space.m * 2 - (icon ? 22 + Space.m : 0) - accessoryWidth - Space.m
    }
}
