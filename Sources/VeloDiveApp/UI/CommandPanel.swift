// "Type a Command" (⌃⌥K): a Spotlight-like field. Return runs, Esc closes, ↑/↓ walk recent
// commands. It is a non-activating panel that can still become key, so you can type while
// the app you were using stays frontmost — the agent then works on that app, not on VeloDive.
// No open/close animation: it's opened from the keyboard, often (Emil Kowalski: never
// animate keyboard-initiated actions; Raycast has none either).

import AppKit
import VeloDiveShared

final class CommandPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    /// VeloDive is usually not the active app while this panel is key, so the main menu's Edit
    /// items don't see ⌘V/⌘C/⌘X/⌘A/⌘Z. Route them to the field editor here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if CommandPanel.edit(event, from: self) { return true }
        return super.performKeyEquivalent(with: event)
    }

    /// Runs an editing shortcut on the text that has the keyboard; false when it isn't one.
    static func edit(_ event: NSEvent, from sender: Any) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard mods == .command || mods == [.command, .shift], let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        let action: Selector?
        switch (key, mods == .command) {
        case ("v", true): action = #selector(NSText.paste(_:))
        case ("c", true): action = #selector(NSText.copy(_:))
        case ("x", true): action = #selector(NSText.cut(_:))
        case ("a", true): action = #selector(NSText.selectAll(_:))
        case ("z", true): action = Selector(("undo:"))
        case ("z", false): action = Selector(("redo:"))
        default: action = nil
        }
        guard let a = action else { return false }
        return NSApp.sendAction(a, to: nil, from: sender)
    }
}

final class CommandPanelController: NSObject, NSTextFieldDelegate {
    static let width: CGFloat = 600
    static let height: CGFloat = 56

    var onSubmit: ((String) -> Void)?
    /// After the panel was shown or closed (the controller moves Esc between panel and question).
    var onVisibilityChange: (() -> Void)?
    let panel: CommandPanel
    let field = NSTextField()
    private var background: NSView?
    private var history: [String] = []
    private var historyIndex: Int?

    override init() {
        panel = CommandPanel(contentRect: NSRect(x: 0, y: 0, width: CommandPanelController.width, height: CommandPanelController.height),
                             styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                             backing: .buffered, defer: true)
        super.init()
        panel.isFloatingPanel = true
        panel.level = .modalPanel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.title = "Type a Command"
        panel.onCancel = { [weak self] in self?.close() }
        buildContent(solid: A11y.reduceTransparency)
    }

    /// Builds the panel's content. `solid` = Reduce Transparency (and --render-ui).
    func buildContent(solid: Bool) {
        let root = NSView()
        let bg: NSView
        if solid {
            bg = FillView(fill: .windowBackgroundColor, stroke: .separatorColor, radius: 12)
        } else {
            let fx = NSVisualEffectView()
            fx.material = .popover
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.wantsLayer = true
            fx.layer?.cornerRadius = 12
            fx.layer?.masksToBounds = true
            bg = fx
        }
        UI.pin(bg, in: root)
        background = bg

        let icon = UI.symbol(.waveform, size: 18, weight: .medium, tint: .secondaryLabelColor)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 20)
        field.placeholderString = "Tell VeloDive what to do"
        field.delegate = self
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setAccessibilityLabel("Command")
        field.setAccessibilityHelp("Type what VeloDive should do, then press Return. Press Escape to close.")

        let returnHint = UI.label("↩", .secondary)
        returnHint.font = .systemFont(ofSize: 13, weight: .medium)
        returnHint.setAccessibilityElement(false)

        let row = UI.hstack([icon, field, returnHint], spacing: Space.m)
        root.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Space.l + 2),
            row.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Space.l - 2),
            row.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])
        panel.contentView = root
    }

    func show() {
        let screen = HUDController.pointerScreen()
        let vf = screen.visibleFrame
        // Upper third of the screen, like Spotlight.
        let origin = NSPoint(x: round(vf.midX - CommandPanelController.width / 2),
                             y: round(vf.maxY - vf.height / 3 - CommandPanelController.height / 2))
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: CommandPanelController.width, height: CommandPanelController.height)),
                       display: true)
        field.stringValue = ""
        historyIndex = nil
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        onVisibilityChange?()
    }

    func close() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        onVisibilityChange?()
    }

    var isVisible: Bool { panel.isVisible }

    // MARK: NSTextFieldDelegate

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return true }
            history.removeAll { $0 == text }
            history.append(text)
            if history.count > 20 { history.removeFirst() }
            close()   // close first, so the agent sees the user's app, not this panel
            onSubmit?(text)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            close()
            return true
        case #selector(NSResponder.moveUp(_:)):
            guard !history.isEmpty else { return false }
            let i = max(0, (historyIndex ?? history.count) - 1)
            historyIndex = i
            field.stringValue = history[i]
            field.currentEditor()?.moveToEndOfDocument(nil)
            return true
        case #selector(NSResponder.moveDown(_:)):
            guard let i = historyIndex else { return false }
            if i + 1 < history.count {
                historyIndex = i + 1
                field.stringValue = history[i + 1]
            } else {
                historyIndex = nil
                field.stringValue = ""
            }
            field.currentEditor()?.moveToEndOfDocument(nil)
            return true
        default:
            return false
        }
    }
}

extension VeloDiveAppController {
    func makeCommandPanel() {
        let p = CommandPanelController()
        p.onSubmit = { [weak self] text in self?.handleRequestText(text, origin: .typed) }
        p.onVisibilityChange = { [weak self] in self?.updateConfirmKeys() }
        commandPanel = p
    }

    func showCommandPanel() {
        // Without the permissions VeloDive can't act: the setup window asks for them instead.
        if missingRequiredPermission {
            showOnboarding(permissionsOnly: settings.onboardingDone)
            return
        }
        if commandPanel == nil { makeCommandPanel() }
        guard let p = commandPanel else { return }
        if p.isVisible { p.close() } else { p.show() }
    }
}
