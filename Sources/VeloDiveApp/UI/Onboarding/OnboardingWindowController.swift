// "Welcome to VeloDive": four short steps — Permissions, Voice, Brain, Try it. Skippable at any
// point ("Set Up Later") and reopened from the menu (onboarding.md › "If you let people skip
// the tutorial … make sure it's easy for people to find"). Continue never waits for a
// download. The current step is remembered so the relaunch macOS asks for after a Screen
// Recording grant lands back on the same step.

import AppKit
import VeloDiveShared

final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    static let contentSize = NSSize(width: 640, height: 600)
    private static let stepKey = "ui.onboardingStep"
    static let stepCount = 4

    var onClose: (() -> Void)?
    private unowned let model: AppModel
    private(set) var step = 0

    private let titleLabel = UI.label("", .largeTitle)
    private let subtitleLabel = UI.wrapping("", .body, width: 576)
    private let body = NSView()
    private let dots = PageDotsView(count: OnboardingWindowController.stepCount)
    private var backButton: ClosureButton!
    private var nextButton: ClosureButton!
    private var laterButton: ClosureButton!

    init(model: AppModel) {
        self.model = model
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: OnboardingWindowController.contentSize),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = "Welcome to VeloDive"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildChrome()
        let saved = model.settings.defaults.integer(forKey: OnboardingWindowController.stepKey)
        go(to: model.settings.onboardingDone ? 0 : min(max(0, saved), OnboardingWindowController.stepCount - 1))
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func show() {
        guard let w = window else { return }
        if !w.isVisible { w.center() }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { onClose?() }

    // MARK: - Layout

    private func buildChrome() {
        guard let content = window?.contentView else { return }
        subtitleLabel.textColor = .secondaryLabelColor
        let header = UI.vstack([titleLabel, subtitleLabel], spacing: Space.s)

        body.translatesAutoresizingMaskIntoConstraints = false

        backButton = ClosureButton(title: "Back") { [weak self] in self?.back() }
        nextButton = ClosureButton(title: "Continue") { [weak self] in self?.next() }
        nextButton.makeDefault()
        laterButton = ClosureButton(title: "Set Up Later") { [weak self] in self?.later() }
        laterButton.setAccessibilityHelp("Closes the setup guide. Open it again from the VeloDive menu.")

        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        let line = HairlineView()
        let buttons = UI.hstack([backButton, nextButton], spacing: Space.s)
        [line, laterButton, dots, buttons].forEach { bar.addSubview($0); $0.translatesAutoresizingMaskIntoConstraints = false }

        [header, body, bar].forEach { content.addSubview($0) }
        let m = Space.xxl
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: m),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -m),
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: Space.xl),

            body.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            body.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Space.xl),
            body.bottomAnchor.constraint(equalTo: bar.topAnchor),

            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 60),

            line.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            line.topAnchor.constraint(equalTo: bar.topAnchor),

            laterButton.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: m - 6),
            laterButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            dots.centerXAnchor.constraint(equalTo: bar.centerXAnchor),
            dots.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            buttons.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -(m - 6)),
            buttons.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
    }

    // MARK: - Steps

    func go(to newStep: Int) {
        step = max(0, min(OnboardingWindowController.stepCount - 1, newStep))
        model.settings.defaults.set(step, forKey: OnboardingWindowController.stepKey)
        let width: CGFloat = 576
        let section: SectionView
        switch step {
        case 0:
            titleLabel.stringValue = "Let VeloDive hear you and use your Mac"
            subtitleLabel.stringValue = "Everything happens on this Mac. Turn on what VeloDive needs — you can change these anytime in Settings."
            section = PermissionsSection(model: model, width: width)
        case 1:
            titleLabel.stringValue = "Choose a voice model"
            subtitleLabel.stringValue = "VeloDive turns your voice into text right here on this Mac. Nothing you say is sent anywhere."
            section = VoiceModelsSection(model: model, width: width)
        case 2:
            titleLabel.stringValue = "Choose a brain for longer requests"
            subtitleLabel.stringValue = "Simple commands work without one. For longer requests, a model looks at the app and decides each step: one on this Mac (free and private) or an online account you already have. You can switch anytime."
            let b = BrainModelsSection(model: model, width: width)
            section = b
            if model.store.llmScan == .done { model.rescanLLMs() }
        default:
            titleLabel.stringValue = "Try it"
            subtitleLabel.stringValue = "Talk to VeloDive from any app. It works in the background, so you can keep working."
            section = TryItSection(model: model, width: width)
        }
        body.subviews.forEach { $0.removeFromSuperview() }
        let scroll = makeScrollContainer(section, width: width)
        body.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: Space.xxl),
            scroll.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -Space.xxl + 0),
            scroll.topAnchor.constraint(equalTo: body.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -Space.l),
        ])
        section.refresh(force: true)

        dots.current = step
        backButton.isEnabled = step > 0
        let last = step == OnboardingWindowController.stepCount - 1
        nextButton.title = last ? "Done" : "Continue"
        laterButton.isHidden = last
        window?.recalculateKeyViewLoop()
    }

    private func next() {
        if step == OnboardingWindowController.stepCount - 1 {
            model.settings.defaults.set(0, forKey: OnboardingWindowController.stepKey)
            model.finishOnboarding()
        } else {
            go(to: step + 1)
        }
    }

    private func back() { go(to: step - 1) }

    /// Skipping counts as done: the guide doesn't come back on its own (onboarding.md).
    private func later() {
        model.settings.onboardingDone = true
        close()
    }
}

/// "● ○ ○ ○" step indicator; VoiceOver reads "Step 2 of 4".
final class PageDotsView: NSView {
    private let count: Int
    var current = 0 {
        didSet {
            needsDisplay = true
            setAccessibilityValue("Step \(current + 1) of \(count)")
        }
    }

    init(count: Int) {
        self.count = count
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Setup progress")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: CGFloat(count) * 7 + CGFloat(count - 1) * Space.s, height: 8)
    }

    override func draw(_ dirtyRect: NSRect) {
        for i in 0..<count {
            let r = NSRect(x: CGFloat(i) * (7 + Space.s), y: (bounds.height - 7) / 2, width: 7, height: 7)
            (i == current ? NSColor.labelColor : NSColor.tertiaryLabelColor).setFill()
            NSBezierPath(ovalIn: r).fill()
        }
    }
}
