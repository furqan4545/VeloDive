// Click, then press the new talk shortcut. Esc cancels. Shortcuts macOS or every app already
// uses are refused with a reason, as are Option-only combos.

import AppKit
import Carbon

final class ShortcutRecorderButton: NSButton {
    var combo: KeyCombo { didSet { updateTitle() } }
    var onChange: ((KeyCombo) -> Void)?
    var onRecordingChanged: ((Bool) -> Void)?
    var onRefused: ((String) -> Void)?
    private var monitor: Any?
    private(set) var isRecording = false

    init(combo: KeyCombo) {
        self.combo = combo
        super.init(frame: .zero)
        bezelStyle = .rounded
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(toggle)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        updateTitle()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func updateTitle() {
        title = isRecording ? "Type a Shortcut…" : combo.display
        setAccessibilityLabel(isRecording ? "Recording a new shortcut. Press Escape to cancel." : "Talk shortcut, \(combo.spoken)")
        setAccessibilityHelp("Click, then press the new shortcut.")
    }

    @objc private func toggle() { isRecording ? stop() : start() }

    private func start() {
        isRecording = true
        updateTitle()
        onRecordingChanged?(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self = self, self.isRecording else { return event }
            self.handle(event)
            return nil
        }
    }

    private func stop() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        isRecording = false
        updateTitle()
        onRecordingChanged?(false)
    }

    private func handle(_ e: NSEvent) {
        let flags = e.modifierFlags.intersection([.control, .option, .shift, .command])
        if e.keyCode == UInt16(kVK_Escape) && flags.isEmpty { stop(); return }
        let candidate = KeyCombo(keyCode: UInt32(e.keyCode), carbonModifiers: KeyCombo.carbonModifiers(from: flags))
        if !candidate.hasUsableModifiers {
            onRefused?("Use ⌃ or ⌘ in the shortcut, like ⌃⌥Space.")
            NSSound.beep()
            return
        }
        if candidate.isReserved {
            onRefused?("\(candidate.display) is already used by macOS or most apps. Try another.")
            NSSound.beep()
            return
        }
        combo = candidate
        stop()
        onChange?(candidate)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil && isRecording { stop() }
    }
}
