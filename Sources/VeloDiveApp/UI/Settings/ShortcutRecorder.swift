// Click, then press the new talk shortcut. Esc cancels. Shortcuts macOS or every app already
// uses are refused with a reason, as are Option-only combos. Two or more modifier keys pressed
// together and let go with no other key ("fn + ⌃") are recorded as a modifiers-alone combo; the
// title shows them live while they're held.

import AppKit
import Carbon

final class ShortcutRecorderButton: NSButton {
    var combo: KeyCombo { didSet { updateTitle() } }
    var onChange: ((KeyCombo) -> Void)?
    var onRecordingChanged: ((Bool) -> Void)?
    var onRefused: ((String) -> Void)?
    private var monitor: Any?
    private(set) var isRecording = false
    /// The most modifiers held at once since the last key, and whether a key came in between.
    private var peak: NSEvent.ModifierFlags = []
    private static let chordFlags: NSEvent.ModifierFlags = [.function, .control, .option, .shift, .command]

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
        title = isRecording ? "Press Keys…" : combo.display
        setAccessibilityLabel(isRecording ? "Recording a new shortcut. Press Escape to cancel." : "Talk shortcut, \(combo.spoken)")
        setAccessibilityHelp("Click, then press the new shortcut.")
    }

    @objc private func toggle() { isRecording ? stop() : start() }

    private var resignObservers: [NSObjectProtocol] = []

    private func start() {
        isRecording = true
        // Leaving the window (or VeloDive) ends the recording: the talk keys are paused while
        // it lasts, and nobody should be left without them.
        let nc = NotificationCenter.default
        resignObservers.forEach { nc.removeObserver($0) }
        resignObservers = [
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                if self?.isRecording == true { self?.stop() }
            },
        ]
        if let w = window {
            resignObservers.append(nc.addObserver(forName: NSWindow.didResignKeyNotification, object: w, queue: .main) { [weak self] _ in
                if self?.isRecording == true { self?.stop() }
            })
        }
        updateTitle()
        onRecordingChanged?(true)
        peak = []
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self = self, self.isRecording else { return event }
            if event.type == .flagsChanged { self.handleFlags(event) } else { self.handle(event) }
            return nil
        }
    }

    private func stop() {
        resignObservers.forEach { NotificationCenter.default.removeObserver($0) }
        resignObservers.removeAll()
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        isRecording = false
        updateTitle()
        onRecordingChanged?(false)
    }

    /// Modifiers alone: shown live while held; recorded when all are let go, if two or more
    /// were held together.
    private func handleFlags(_ e: NSEvent) {
        let held = e.modifierFlags.intersection(ShortcutRecorderButton.chordFlags)
        if !held.isEmpty {
            if held.isSuperset(of: peak) { peak = held }
            title = KeyCombo(keyCode: KeyCombo.noKey, carbonModifiers: KeyCombo.carbonModifiers(from: held)).display + "…"
            return
        }
        // All let go.
        let got = peak
        peak = []
        guard !got.isEmpty else { return }
        guard got.rawValue.nonzeroBitCount >= 2 else {
            title = "Press Keys…"
            onRefused?("Hold two keys together, like fn + ⌃, or add a key, like ⌃⌥Space.")
            NSSound.beep()
            return
        }
        // Two everyday modifiers alone (⇧⌘, ⌥⇧, ⌃⇧, ⌃⌥) start text-editing shortcuts all day,
        // and ⌃⌥ is VeloDive's own ⌃⌥K / ⌃⌥H: with fn, or three or more, they're fine.
        guard got.contains(.function) || got.rawValue.nonzeroBitCount >= 3 else {
            title = "Press Keys…"
            onRefused?("Those two keys start other shortcuts all the time. Hold fn with them (like fn + ⌃), or add a letter.")
            NSSound.beep()
            return
        }
        let candidate = KeyCombo(keyCode: KeyCombo.noKey, carbonModifiers: KeyCombo.carbonModifiers(from: got))
        combo = candidate
        stop()
        onChange?(candidate)
    }

    private func handle(_ e: NSEvent) {
        peak = []   // a key came in: this is a key combo, not modifiers alone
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
