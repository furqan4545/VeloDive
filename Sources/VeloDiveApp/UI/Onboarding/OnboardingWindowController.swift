// "Welcome to VeloDive": the setup window. One question per page, in this order:
//   1. How should VeloDive think? On this Mac / my ChatGPT plan / my own API key
//   2. Set that one up: download a model, sign in with ChatGPT, or paste a key
//   3. Permissions
//   4. A voice model (flown past when one is ready by the time you get there)
//   5. Try it
// The window is see-through glass in VeloDive's winter palette (GlassKit.swift); the mark on
// the step track flies to the next step on Continue (WingTrack.swift) while the page slides
// across. No step can be skipped (the person asked for it: a working model, the permissions and
// a voice are what VeloDive needs); Continue turns on when the step is done, and the line at
// the bottom left says what is still missing. A download in progress counts as done: it keeps
// going and takes over when ready. Closing the window leaves setup unfinished, so it opens
// again next launch on the same page (also after the relaunch a Screen Recording grant needs).

import AppKit
import VeloDiveShared

/// Takes keyboard focus like a normal window although it has a transparent title bar.
final class GlassWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    enum Page: String, CaseIterable { case brain, setup, permissions, voice, myVoice, speaking, ready }

    static let contentSize = NSSize(width: 720, height: 640)
    static let columnWidth: CGFloat = 560
    private static let pageKey = "ui.onboardingPage"
    private static let choiceKey = "ui.onboardingBrain"

    var onClose: (() -> Void)?
    private unowned let model: AppModel
    private let pages: [Page]
    private(set) var index = 0
    private(set) var choice: BrainChoice

    private let backdrop = GlassBackdrop(cornerRadius: 0)
    private var track: WingTrackView!
    private let stage = NSView()
    private var current: (container: NSView, page: OnboardingPage, title: NSTextField, subtitle: NSTextField)?
    private var leaving: [NSView] = []
    private var backButton: GlassButton!
    private var nextButton: GlassButton!
    /// What the current step still needs, while Continue is off.
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let hintIcon = UI.symbol(.info, size: 12, tint: .secondaryLabelColor)
    /// When the page appeared: a second click of a double-click on Continue must not press
    /// the next page's main button, which sits in the same place and means something else.
    private var shownAt: CFTimeInterval = 0

    /// Only the permissions step (setup was finished, a permission went missing): Done closes it.
    let permissionsOnly: Bool

    init(model: AppModel, permissionsOnly: Bool = false) {
        self.model = model
        self.permissionsOnly = permissionsOnly
        // Every page has a stop on the track; the voice page is flown past when a voice model is
        // ready by then (the launch scan may still be running when this window opens).
        pages = permissionsOnly ? [.permissions] : Page.allCases

        // The saved choice only while the guide is unfinished (like the saved page).
        let saved = model.settings.onboardingDone ? nil
            : model.settings.defaults.string(forKey: OnboardingWindowController.choiceKey).flatMap(BrainChoice.init(rawValue:))
        choice = saved ?? OnboardingWindowController.choiceFromState(model)

        let window = GlassWindow(contentRect: NSRect(origin: .zero, size: OnboardingWindowController.contentSize),
                                 styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: true)
        window.title = "Welcome to VeloDive"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        // Pages rebuild their rows from the store; Tab must reach the new ones.
        window.autorecalculatesKeyViewLoop = true
        super.init(window: window)
        window.delegate = self
        buildChrome()

        var start = 0
        if !permissionsOnly, !model.settings.onboardingDone,
           let raw = model.settings.defaults.string(forKey: OnboardingWindowController.pageKey),
           let page = Page(rawValue: raw), let i = pages.firstIndex(of: page) {
            start = i
        }
        go(to: start, animated: false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// What the first page starts on: what is set up already.
    static func choiceFromState(_ model: AppModel) -> BrainChoice {
        guard model.brainMode == .online else { return .local }
        if model.cloudStatus(.chatGPT)?.connected == true, model.store.planner?.server == .chatGPT { return .chatGPT }
        return .apiKey
    }

    func show() {
        guard let w = window else { return }
        if !w.isVisible { w.center() }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        focusPage()
    }

    func windowWillClose(_ notification: Notification) {
        stopOwnConnect()
        onClose?()
    }

    /// A sign-in or key check this window started stops when you leave its page or close the
    /// window. One started in Settings › AI Model keeps going.
    private func stopOwnConnect() {
        guard let page = current?.page, page.startedConnect, model.store.cloudBusy != nil else { return }
        model.cancelCloudConnect()
        page.startedConnect = false
    }

    /// The page whose hint the label shows (a new page's hint is read with its title, once).
    private weak var hintOwner: OnboardingPage?

    // MARK: - Layout

    private func buildChrome() {
        guard let window = window else { return }
        window.contentView = backdrop
        let content = backdrop.content

        track = WingTrackView(count: pages.count)
        stage.translatesAutoresizingMaskIntoConstraints = false
        stage.wantsLayer = true

        backButton = GlassButton("Back", style: .secondary) { [weak self] in self?.back() }
        backButton.keyEquivalent = "["
        backButton.keyEquivalentModifierMask = .command
        nextButton = GlassButton("Continue", style: .primary) { [weak self] in self?.primaryPressed() }
        nextButton.makeDefault()
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.isSelectable = false
        hint.preferredMaxLayoutWidth = 360
        let hintRow = UI.hstack([hintIcon, hint], spacing: Space.xs + 2, alignment: .centerY)

        let right = UI.hstack([backButton, nextButton], spacing: Space.s)
        [track, stage, hintRow, right].forEach { content.addSubview($0!); $0!.translatesAutoresizingMaskIntoConstraints = false }
        let col = OnboardingWindowController.columnWidth
        NSLayoutConstraint.activate([
            track.topAnchor.constraint(equalTo: content.topAnchor, constant: 30),
            track.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            track.widthAnchor.constraint(equalToConstant: min(440, CGFloat(pages.count) * 96)),

            stage.topAnchor.constraint(equalTo: track.bottomAnchor, constant: 10),
            stage.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stage.widthAnchor.constraint(equalToConstant: col + 40),
            stage.bottomAnchor.constraint(equalTo: right.topAnchor, constant: -Space.l),

            hintRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Space.xl),
            hintRow.centerYAnchor.constraint(equalTo: right.centerYAnchor),
            hintRow.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -Space.l),
            right.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Space.xl),
            right.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Space.xl + 2),
        ])
    }

    /// Title, subtitle and the page's content (scrolls if it runs long), as one sliding piece.
    private func makeContainer(for page: OnboardingPage) -> (NSView, NSTextField, NSTextField) {
        let col = OnboardingWindowController.columnWidth
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        let title = Glass.title(page.pageTitle)
        title.preferredMaxLayoutWidth = col
        let subtitle = Glass.subtitle(page.pageSubtitle, width: col - 40)
        // 8 pt of room on each side inside the scroll view, so focus rings and card shadows
        // aren't cut off at its edges.
        let pad = NSView()
        pad.translatesAutoresizingMaskIntoConstraints = false
        UI.pin(page, in: pad, insets: NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8))
        let scroll = makeScrollContainer(pad, width: col + 16)
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        // Insets bigger than the fades (6 and 28 pt), so focus rings and shadows stay sharp.
        scroll.contentInsets = NSEdgeInsets(top: 14, left: 0, bottom: 36, right: 0)
        let faded = EdgeFadeView(scroll)
        [title, subtitle, faded].forEach { container.addSubview($0); $0.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: container.topAnchor),
            title.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            title.widthAnchor.constraint(lessThanOrEqualToConstant: col),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: Space.s),
            subtitle.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            faded.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: Space.l),
            faded.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            faded.widthAnchor.constraint(equalToConstant: col + 16),
            faded.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return (container, title, subtitle)
    }

    private func makePage(_ p: Page) -> OnboardingPage {
        let w = OnboardingWindowController.columnWidth
        switch p {
        case .brain:
            let page = BrainChoicePage(model: model, width: w, choice: choice)
            page.onChoose = { [weak self] c in
                self?.choice = c
                self?.model.settings.defaults.set(c.rawValue, forKey: OnboardingWindowController.choiceKey)
                self?.updateButtons()
            }
            return page
        case .setup:
            switch choice {
            case .local: return LocalModelsPage(model: model, width: w)
            case .chatGPT: return ChatGPTPage(model: model, width: w)
            case .apiKey:
                let page = APIKeyPage(model: model, width: w)
                page.onReturn = { [weak self] in self?.primaryPressed() }
                return page
            }
        case .permissions: return OnboardingPermissionsPage(model: model, width: w)
        case .voice: return OnboardingVoicePage(model: model, width: w)
        case .myVoice: return OnboardingMyVoicePage(model: model, width: w)
        case .speaking: return OnboardingSpeakingPage(model: model, width: w)
        case .ready: return ReadyPage(model: model, width: w)
        }
    }

    // MARK: - Steps

    /// For --render-ui and tests: shows `page` with `choice`, no animation.
    func render(_ page: Page, choice: BrainChoice) {
        self.choice = choice
        if let i = pages.firstIndex(of: page) { go(to: i, animated: false) }
    }

    func go(to newIndex: Int, animated: Bool) {
        let target = max(0, min(pages.count - 1, newIndex))
        let forward = target >= index
        index = target
        model.settings.defaults.set(pages[target].rawValue, forKey: OnboardingWindowController.pageKey)

        let page = makePage(pages[target])
        page.onGoTo = { [weak self] p in
            guard let self = self, let i = self.pages.firstIndex(of: p) else { return }
            self.stopOwnConnect()
            self.go(to: i, animated: true)
        }
        page.onStateChange = { [weak self, weak page] in
            guard let self = self, let page = page, self.current?.page === page else { return }
            self.updateButtons()
            self.updateHeading()
        }
        let (container, title, subtitle) = makeContainer(for: page)
        let old = current?.container
        current = (container, page, title, subtitle)
        page.refresh(force: true)
        let showsModels = pages[target] == .brain || (pages[target] == .setup && choice == .local)
        if showsModels, model.store.llmScan == .done { model.rescanLLMs() }

        // Anything still sliding out from a fast click goes at once.
        leaving.forEach { $0.removeFromSuperview() }
        leaving.removeAll()
        stage.addSubview(container)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: stage.topAnchor),
            container.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
        ])
        stage.layoutSubtreeIfNeeded()

        if animated, let old = old {
            leaving.append(old)
            slide(out: old, in: container, forward: forward)
            track.fly(to: target)
        } else {
            old?.removeFromSuperview()
            track.jump(to: target)
        }
        updateButtons()
        shownAt = CACurrentMediaTime()
        window?.recalculateKeyViewLoop()
        focusPage()
        if animated {
            let need = page.primaryEnabled ? nil : page.blockedHint
            A11y.announce("Step \(target + 1) of \(pages.count). \(page.pageTitle)" + (need.map { ". \($0)" } ?? ""))
        }
    }

    /// The old page leaves quickly toward where the wing came from; the new one arrives from
    /// where it flies to, settling softly (exit faster than enter). Reduce Motion: crossfade.
    private func slide(out old: NSView, in new: NSView, forward: Bool) {
        guard let ol = old.layer, let nl = new.layer else { old.removeFromSuperview(); return }
        let dir: CGFloat = forward ? 1 : -1
        let reduce = Brand.reduceMotion
        let enterEase = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
        let exitEase = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.7, 0.2)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak old] in
            guard let old = old else { return }
            old.removeFromSuperview()
            self?.leaving.removeAll { $0 === old }
        }
        let fadeOut = CABasicAnimation(keyPath: "opacity")
        // Starts from where the page is on screen (it may still be arriving from a fast click).
        let fromX = (ol.presentation()?.value(forKeyPath: "transform.translation.x") as? NSNumber)?.doubleValue ?? 0
        fadeOut.fromValue = ol.presentation()?.opacity ?? 1
        fadeOut.toValue = 0
        fadeOut.duration = reduce ? 0.2 : 0.16
        fadeOut.timingFunction = exitEase
        ol.opacity = 0
        ol.add(fadeOut, forKey: "fade")
        if !reduce {
            let moveOut = CABasicAnimation(keyPath: "transform.translation.x")
            moveOut.fromValue = fromX
            moveOut.toValue = -56 * dir
            moveOut.duration = 0.2
            moveOut.timingFunction = exitEase
            ol.setValue(-56 * dir, forKeyPath: "transform.translation.x")
            ol.add(moveOut, forKey: "move")
        }

        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = 0
        fadeIn.toValue = 1
        fadeIn.duration = reduce ? 0.2 : 0.42
        fadeIn.beginTime = CACurrentMediaTime() + (reduce ? 0 : 0.14)
        fadeIn.fillMode = .backwards
        fadeIn.timingFunction = enterEase
        nl.opacity = 1
        nl.add(fadeIn, forKey: "fade")
        if !reduce {
            let moveIn = CABasicAnimation(keyPath: "transform.translation.x")
            moveIn.fromValue = 72 * dir
            moveIn.toValue = 0
            moveIn.duration = 0.62
            moveIn.beginTime = CACurrentMediaTime() + 0.14
            moveIn.fillMode = .backwards
            moveIn.timingFunction = enterEase
            nl.add(moveIn, forKey: "move")
        }
        CATransaction.commit()
    }

    private func updateButtons() {
        guard let page = current?.page else { return }
        nextButton.title = permissionsOnly ? "Done" : page.primaryTitle
        nextButton.isEnabled = page.primaryEnabled
        nextButton.style = page.primaryProminent ? .primary : .secondary
        backButton.isHidden = index == 0
        let need = page.primaryEnabled ? nil : page.blockedHint
        if hint.stringValue != (need ?? "") {
            hint.stringValue = need ?? ""
            // Read aloud only when it changes on the same page, and only on screen.
            if let n = need, hintOwner === page, window?.isVisible == true { A11y.announce(n) }
        }
        hintOwner = page
        hint.isHidden = need == nil
        hintIcon.isHidden = need == nil
        nextButton.setAccessibilityHelp(need)
    }

    /// A page's heading can change with its state ("Sign in with ChatGPT" → "You're signed in").
    private func updateHeading() {
        guard let c = current else { return }
        if c.title.stringValue != c.page.pageTitle {
            let t = Glass.title(c.page.pageTitle)
            c.title.attributedStringValue = t.attributedStringValue
            A11y.announce(c.page.pageTitle)
        }
        if c.subtitle.stringValue != c.page.pageSubtitle { c.subtitle.stringValue = c.page.pageSubtitle }
    }

    private func focusPage() {
        guard let w = window, let page = current?.page else { return }
        // Keyboard users who pressed Continue or Back keep their place on that button.
        if let fr = w.firstResponder as? GlassButton, [nextButton, backButton].contains(where: { $0 === fr }),
           !fr.isHidden, fr.isEnabled, page.firstFocus == nil { return }
        if let f = page.firstFocus { w.makeFirstResponder(f) } else { w.makeFirstResponder(nil) }
    }

    private func primaryPressed() {
        guard CACurrentMediaTime() - shownAt > 0.35 else { return }
        pressPrimary()
    }

    private func pressPrimary() {
        guard let page = current?.page, nextButton.isEnabled else { return }
        guard page.primaryPressed() else { updateButtons(); return }
        if index == pages.count - 1 {
            forgetProgress()
            model.finishOnboarding()
            return
        }
        if pages[index] == .brain {
            model.settings.defaults.set(choice.rawValue, forKey: OnboardingWindowController.choiceKey)
            if choice == .local, model.brainMode == .online { model.setBrainMode(.local) }
        }
        advance()
    }

    /// The next page in a direction. No step is skipped: each one shows what's set up and lets
    /// the person change it.
    private func step(_ dir: Int) -> Int? {
        let i = index + dir
        return i >= 0 && i < pages.count ? i : nil
    }

    private func advance() {
        guard let i = step(1) else { return }
        stopOwnConnect()
        go(to: i, animated: true)
    }

    private func back() {
        guard let i = step(-1) else { return }
        stopOwnConnect()
        go(to: i, animated: true)
    }

    private func forgetProgress() {
        model.settings.defaults.removeObject(forKey: OnboardingWindowController.pageKey)
        model.settings.defaults.removeObject(forKey: OnboardingWindowController.choiceKey)
    }


    // MARK: - Tests (--allow-cli)

    /// "next", "back", or "page:<name>[:<choice>]".
    func testAction(_ action: String) {
        let parts = action.split(separator: ":").map(String.init)
        switch parts.first ?? "" {
        case "next": pressPrimary()
        case "back": back()
        case "close": window?.close()
        case "download":   // download:<model name> on the model page
            let name = parts.dropFirst().joined(separator: ":")
            (current?.page as? LocalModelsPage)?.testDownload(name)
        case "sample":   // sample:<voice id> plays a voice sample (tests: the voice step's Play)
            if parts.count > 1 { model.playVoiceSample(parts[1]) }
        case "permission":   // permission:<name> presses that row's Turn On… (tests)
            if parts.count > 1, let p = Permission(rawValue: parts[1]) { model.requestPermission(p) }
        case "scroll":   // to the bottom of the page (screenshots of long pages)
            if let doc = current?.page.enclosingScrollView?.documentView {
                doc.scroll(NSPoint(x: 0, y: max(0, doc.bounds.height)))
            }
        case "page":
            if parts.count > 2, let c = BrainChoice(rawValue: parts[2]) { choice = c }
            if parts.count > 1, let p = Page(rawValue: parts[1]), let i = pages.firstIndex(of: p) { go(to: i, animated: true) }
        case "choose":
            if parts.count > 1, let c = BrainChoice(rawValue: parts[1]), let page = current?.page as? BrainChoicePage {
                page.choice = c
                page.onChoose?(c)
            }
        default: break
        }
    }
}
