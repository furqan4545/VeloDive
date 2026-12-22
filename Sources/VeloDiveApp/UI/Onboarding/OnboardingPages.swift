// The setup window's pages, one question each (onboarding.md › "a brief, enjoyable
// experience"): where the AI runs, setting that up, permissions, a voice model (only when none
// is ready) and a first try. Each page rebuilds from the shared store like Settings does
// (SectionView), and tells the window what its main button says.

import AppKit
import VeloDiveShared

/// Where the AI runs, as the first page asks it.
enum BrainChoice: String { case local, chatGPT, apiKey }

class OnboardingPage: SectionView {
    var pageTitle: String { "" }
    var pageSubtitle: String { "" }
    /// The bottom right button: its words, and whether it is the sky one.
    var primaryTitle: String { "Continue" }
    var primaryEnabled: Bool { true }
    var primaryProminent: Bool { true }
    /// No step can be skipped: while the main button is off, this says what is still needed
    /// (shown at the bottom left).
    var blockedHint: String? { nil }
    /// The window asks first; false keeps the page (it started something, like checking a key).
    func primaryPressed() -> Bool { true }
    /// Called after every rebuild and whenever the main button may have changed.
    var onStateChange: (() -> Void)?
    /// What gets keyboard focus when the page appears.
    var firstFocus: NSView? { nil }
    /// This page started a sign-in or key check (the window stops only those, never one
    /// started in Settings).
    var startedConnect = false
    /// In Settings there is no bottom bar: the main button (Check Key, Sign In…) sits under the
    /// page instead, and "Continue" (which only moves on) isn't shown.
    var showsPrimaryInline = false

    override func decorate(_ views: [NSView]) -> [NSView] {
        guard showsPrimaryInline, primaryTitle != "Continue" else { return views }
        let b = GlassButton(primaryTitle, style: primaryProminent ? .primary : .secondary) { [weak self] in
            guard let self = self else { return }
            _ = self.primaryPressed()
            self.refresh(force: true)
        }
        b.isEnabled = primaryEnabled
        return views + [gap(Space.xs), UI.hstack([UI.spacer(), b])]
    }

    /// A rebuild replaces the rows; the control that had keyboard focus gets it back (found by
    /// its accessibility label), so keyboard and VoiceOver users don't lose their place.
    override func refresh(force: Bool = false) {
        var focusedLabel: String?
        let selection = (window?.firstResponder as? NSTextView)?.selectedRanges
        if let w = window, let fr = w.firstResponder {
            let view = (fr as? NSText)?.delegate as? NSView ?? fr as? NSView
            if let v = view, v.isDescendant(of: stack) { focusedLabel = v.accessibilityLabel() }
        }
        super.refresh(force: force)
        if let label = focusedLabel, let w = window, w.firstResponder === w || w.firstResponder == nil,
           let again = OnboardingPage.find(label, in: stack) {
            w.makeFirstResponder(again)
            // Focusing a field selects all its text; put the caret back where it was.
            if let sel = selection, let ed = (again as? NSTextField)?.currentEditor() as? NSTextView {
                let len = (ed.string as NSString).length
                ed.selectedRanges = sel.map { r -> NSValue in
                    let x = r.rangeValue
                    return NSValue(range: NSRange(location: min(x.location, len), length: min(x.length, max(0, len - min(x.location, len)))))
                }
            }
        }
        onStateChange?()
    }

    private static func find(_ label: String, in view: NSView) -> NSView? {
        for sub in view.subviews {
            if sub.accessibilityLabel() == label, sub.acceptsFirstResponder { return sub }
            if let hit = find(label, in: sub) { return hit }
        }
        return nil
    }

    /// Leaves this page for another step (the last page's "Go to …" buttons).
    var onGoTo: ((OnboardingWindowController.Page) -> Void)?

    /// The provider whose model plans right now (nil: a model on this Mac or none).
    var providerInUse: CloudProvider? {
        model.store.planner.flatMap { $0.isCloud ? CloudProvider(serverKind: $0.server) : nil }
    }

    /// Centres `v` in a full-width row.
    func centred(_ v: NSView) -> NSView {
        let a = UI.spacer(), b = UI.spacer()
        let row = UI.hstack([a, v, b])
        a.widthAnchor.constraint(equalTo: b.widthAnchor).isActive = true
        return row
    }
}

// MARK: - 1. Where the AI runs

final class BrainChoicePage: OnboardingPage {
    var choice: BrainChoice { didSet { cards.forEach { $0.value.isSelected = $0.key == choice } } }
    var onChoose: ((BrainChoice) -> Void)?
    private var cards: [BrainChoice: ChoiceCard] = [:]

    init(model: AppModel, width: CGFloat, choice: BrainChoice) {
        self.choice = choice
        super.init(model: model, width: width)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var pageTitle: String { "How should VeloDive think?" }
    override var pageSubtitle: String {
        "Short commands like “open Safari” work right away. Longer requests need an AI model. Pick where it runs; you can switch anytime in Settings."
    }

    /// The picked card takes focus only with Full Keyboard Access (a custom view draws its
    /// ring whenever it is first responder).
    override var firstFocus: NSView? { NSApp.isFullKeyboardAccessEnabled ? cards[choice] : nil }

    override func build() -> [NSView] {
        let specs: [(BrainChoice, String, String, String)] = [
            (.local, "laptopcomputer", "On This Mac",
             "Free and private. You download a model once and nothing leaves your Mac."),
            (.chatGPT, "person.crop.circle.badge.checkmark", "My ChatGPT Plan",
             "Sign in with ChatGPT and use the plan you already have. No key needed."),
            (.apiKey, "key.horizontal.fill", "My Own API Key",
             "Paste a key from OpenAI, Claude, OpenRouter or DeepSeek. They bill you for what you use."),
        ]
        cards = [:]
        var made: [ChoiceCard] = []
        for (c, symbol, title, detail) in specs {
            let card = ChoiceCard(symbol: symbol, title: title, detail: detail, width: width)
            card.isSelected = c == choice
            card.onSelect = { [weak self] in
                guard let self = self else { return }
                self.choice = c
                self.onChoose?(c)
            }
            made.last?.next = card
            card.previous = made.last
            made.append(card)
            cards[c] = card
        }
        let list = UI.vstack(made, spacing: Space.m - 2)
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.radioGroup)
        list.setAccessibilityLabel("Where the AI runs")
        return [list]
    }
}

// MARK: - 2a. A model on this Mac

final class LocalModelsPage: OnboardingPage, NSTextFieldDelegate {
    private weak var liveBar: NSProgressIndicator?
    private weak var liveCaption: NSTextField?
    /// Muse Glimmer's and Kinglet's own downloads: both can run at once.
    private var installBars: [LocalModel: (bar: NSProgressIndicator, caption: NSTextField)] = [:]
    private var lastInstallErrors: [LocalModel: String] = [:]
    private var activeObserver: NSObjectProtocol?
    /// "Download any model": kept across rebuilds so typing survives store changes.
    private let nameField: GlassKeyField
    private let getButton: GlassButton
    private var nameProblem: String?
    private var lastPullError: String?

    override init(model: AppModel, width: CGFloat) {
        nameField = GlassKeyField(placeholder: "Model name, like qwen3.5:9b", width: width - 130, secure: false)
        getButton = GlassButton("Download", style: .secondary)
        super.init(model: model, width: width)
        nameField.field.delegate = self
        nameField.field.target = self
        nameField.field.action = #selector(downloadNamed)
        nameField.field.setAccessibilityLabel("Model name to download with Ollama")
        getButton.onPress = { [weak self] in self?.downloadNamed() }
        getButton.isEnabled = false
        getButton.setAccessibilityLabel("Download the model named above")
        // Back from installing or opening Ollama: look again by itself.
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.window != nil, self.model.store.llmScan == .done,
                  self.model.store.llmReport?.servers.contains(where: { $0.kind == .ollama && $0.running }) != true else { return }
            self.model.rescanLLMs()
        }
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    deinit { activeObserver.map { NotificationCenter.default.removeObserver($0) } }

    override var pageTitle: String { pairFits ? "Pick your models" : "Pick a model" }
    override var pageSubtitle: String {
        pairFits
            ? "Kinglet does short commands at once, Muse Glimmer does the longer jobs. Both are free on this Mac; downloads keep going while you continue."
            : "One model does everything, free on this Mac. Use one you have or download one; a download keeps going while you continue."
    }

    // MARK: The pair: Muse Glimmer (longer jobs) and Kinglet (short commands)

    private var canRun: Bool { model.store.naturalVoicePossible }
    /// Muse Glimmer is what does the longer jobs here, or is about to be.
    private var besideGlimmer: Bool {
        let s = model.store
        if s.modelInstalls[.glimmer]?.active == true || s.startingGlimmer { return true }
        if let p = s.planner, !p.isCloud { return p.isMuseGlimmer }
        return s.localModels.contains(.glimmer)
    }
    /// Why `m` can't run on this Mac, nil when it can.
    private func tooSmall(_ m: LocalModel) -> String? {
        guard canRun else { return "Needs \(LocalModel.lacking ?? "Apple silicon")" }
        return m.missingMemory(besideGlimmer: besideGlimmer, memory: model.store.memory).map { "Needs \($0) GB of memory" }
    }
    /// Both at once.
    private var pairFits: Bool {
        canRun && LocalModel.kinglet.missingMemory(besideGlimmer: true, memory: model.store.memory) == nil
    }
    private var glimmerFits: Bool { tooSmall(.glimmer) == nil }
    /// Kinglet takes the short commands right now.
    private var kingletOn: Bool {
        model.store.localModels.contains(.kinglet) && model.settings.quickPicks && tooSmall(.kinglet) == nil
    }
    /// Kinglet alone is enough to go on with (22 Dec 2026, the user: "user can only download Kinglet
    /// without downloading Glimmer and can still use the tool but we will notify the user vision will
    /// not work"): it is here and on, or on its way.
    static func kingletServes(_ s: ModelStore, _ settings: Settings) -> Bool {
        (s.localModels.contains(.kinglet) && settings.quickPicks) || s.modelInstalls[.kinglet]?.active == true
    }

    /// Ready: a model on this Mac is at work, or one is downloading or switching over (the last
    /// page checks again, so a download that fails later still has to be fixed).
    private var ready: Bool {
        let s = model.store
        let local = [s.planner, s.vision].contains { $0 != nil && $0?.isCloud == false }
        return local || s.pullBusy || s.modelInstalls[.glimmer]?.active == true || s.startingGlimmer
            || LocalModelsPage.kingletServes(s, model.settings)
    }
    override var primaryEnabled: Bool { ready }
    override var blockedHint: String? {
        guard !ready else { return nil }
        let modern = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0))
        if !modern { return "Downloads need macOS 14. Go Back to use ChatGPT or a key, or open a model in LM Studio and click Look Again." }
        return "Pick or download a model to continue."
    }

    private var ollamaUp: Bool {
        model.store.llmReport?.servers.contains { $0.kind == .ollama && $0.running } == true
    }

    override func signature() -> String {
        let s = model.store
        let models = s.llmReport?.models.map { "\($0.id)\($0.vision)" }.joined(separator: "|") ?? "-"
        let servers = s.llmReport?.servers.map { "\($0.kind)\($0.running)\($0.installedAppPath ?? "")" }.joined() ?? ""
        let pull = s.pull.map { "\($0.tag)\($0.finished)\($0.error ?? "")\($0.fraction > 0)" } ?? "-"
        let pair = LocalModel.brains.map { m in
            "\(s.localModels.contains(m))\(s.modelParts[m] ?? 0)\(s.modelInstalls[m].map { "\($0.step)\($0.fraction != nil)\($0.error ?? "")" } ?? "-")"
        }.joined() + "\(model.settings.quickPicks)\(s.startingGlimmer)\(s.glimmerGaveUpAt)\(s.kingletFailed)"
        return "\(pair)#\(s.llmScan)#\(models)#\(servers)#\(pull)#\(s.planner?.id ?? "")#\(s.vision?.id ?? "")#\(s.startingOllama)#\(s.modelCatalog.map { $0.id }.joined())#\(nameProblem ?? "")"
    }

    override func refresh(force: Bool = false) {
        let focused = nameField.field.currentEditor() != nil
        super.refresh(force: force)
        if focused, nameField.window != nil, nameField.field.currentEditor() == nil {
            window?.makeFirstResponder(nameField.field)
            nameField.field.currentEditor()?.selectedRange = NSRange(location: nameField.field.stringValue.count, length: 0)
        }
        updateGetButton()
        let err = model.store.pull?.error
        if let e = err, e != lastPullError { A11y.announce("Didn't download: \(e)", high: true) }
        lastPullError = err
        for m in LocalModel.brains {
            let i = model.store.modelInstalls[m]
            if let e = i?.error, e != lastInstallErrors[m] { A11y.announce("\(m.name) didn't download: \(e)", high: true) }
            lastInstallErrors[m] = i?.error
            guard let i = i, let live = installBars[m] else { continue }
            if let f = i.fraction { live.bar.doubleValue = f }
            if live.caption.stringValue != i.caption { live.caption.stringValue = i.caption }
            live.bar.setAccessibilityValueDescription(i.caption)
        }
        guard let p = model.store.pull, p.active else { return }
        liveBar?.doubleValue = max(0, min(1, p.fraction))
        if liveCaption?.stringValue != p.caption { liveCaption?.stringValue = p.caption }
        liveBar?.setAccessibilityValueDescription(p.caption)
    }

    func controlTextDidChange(_ obj: Notification) {
        if nameProblem != nil { nameProblem = nil; refresh() }
        updateGetButton()
    }

    private var typedName: String { nameField.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func updateGetButton() {
        getButton.isEnabled = ollamaUp && !model.store.pullBusy && !typedName.isEmpty
    }

    /// Any model Ollama can pull: a name from ollama.com, or a Hugging Face GGUF as hf.co/user/repo:quant.
    @objc private func downloadNamed() {
        let tag = LocalModelsPage.normalizedName(typedName)
        guard !tag.isEmpty, ollamaUp, !model.store.pullBusy else { return }
        nameField.field.stringValue = tag   // what will be pulled, as Ollama names it
        let ok = !tag.contains("://") && tag.range(of: "^[A-Za-z0-9][A-Za-z0-9._:/@+-]*$", options: .regularExpression) != nil
        guard ok else {
            nameProblem = "Type the name as ollama.com shows it, like qwen3.5:9b, or a Hugging Face model as hf.co/user/repo:Q4_K_M."
            A11y.announce(nameProblem!, high: true)
            refresh()
            return
        }
        nameProblem = nil
        let choice = ModelChoice(id: "custom:\(tag)", name: tag, maker: "Ollama", goodAt: "", ollamaTag: tag,
                                 sizeBytes: 0, clicksRight: nil, finishesTasks: nil, speed: "")
        download(choice)
        nameField.field.stringValue = ""
        refresh(force: true)
    }

    /// No model on this Mac at work yet: the download becomes it. Otherwise it only joins the
    /// list, and the model in use stays until the person clicks Use.
    private func download(_ c: ModelChoice) {
        let s = model.store
        if s.planner == nil || s.planner?.isCloud == true { model.downloadAndUseForEverything(c) }
        else { model.downloadOnly(c) }
    }

    /// Tests (--allow-cli): types `name` into Download Any Model and presses Download.
    func testDownload(_ name: String) {
        nameField.field.stringValue = name
        downloadNamed()
    }

    /// What people paste: "ollama run qwen3.5:9b", an ollama.com page, a Hugging Face page.
    static func normalizedName(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for cmd in ["ollama run ", "ollama pull "] where t.lowercased().hasPrefix(cmd) {
            t = String(t.dropFirst(cmd.count)).trimmingCharacters(in: .whitespaces)
        }
        let lower = t.lowercased()
        for host in ["https://huggingface.co/", "http://huggingface.co/", "https://hf.co/", "huggingface.co/"] where lower.hasPrefix(host) {
            return "hf.co/" + t.dropFirst(host.count)
        }
        for host in ["https://ollama.com/library/", "https://www.ollama.com/library/", "ollama.com/library/"] where lower.hasPrefix(host) {
            return String(t.dropFirst(host.count))
        }
        for host in ["https://ollama.com/", "https://www.ollama.com/", "ollama.com/"] where lower.hasPrefix(host) {
            return String(t.dropFirst(host.count))
        }
        return t
    }

    override func build() -> [NSView] {
        let s = model.store
        guard let report = s.llmReport else {
            let panel = GlassPanel()
            panel.setRows([paddedRow(Rows.busy("Looking for models on this Mac…"), vertical: Space.l)])
            return [panel]
        }
        var views: [NSView] = []
        installBars = [:]

        // Two jobs: longer jobs (one model of the person's choice, Muse Glimmer by default) and
        // short commands (Kinglet, on or off). 1. The models at work. 2. The others already on this
        // Mac (Ollama, llama.cpp, LM Studio, Jan). 3. Ones to download, what suits this Mac first.
        let here = report.models.filter { !$0.isCloud }
        let inUse = s.planner.flatMap { p in p.isCloud ? nil : here.first { $0.id == p.id } }
        let others = here.filter { $0.id != inUse?.id }.sorted { a, b in
            (a.isMuseGlimmer ? 0 : 1, ModelNames.display(a, catalog: s.modelCatalog).lowercased())
                < (b.isMuseGlimmer ? 0 : 1, ModelNames.display(b, catalog: s.modelCatalog).lowercased())
        }
        // Muse Glimmer is on this Mac but its server isn't running, so no scan lists it.
        let glimmerAsleep = s.localModels.contains(.glimmer) && !here.contains { $0.isMuseGlimmer }
        var working = inUse.map { [installedRow($0, inUse: true)] } ?? []
        if glimmerAsleep, s.startingGlimmer { working.append(sleepingGlimmerRow()) }
        if s.localModels.contains(.kinglet) { working.append(kingletRow(bigModel: inUse)) }
        if !working.isEmpty, !s.seesScreen, !s.startingGlimmer { working.append(cantSeeRow()) }
        if !working.isEmpty {
            views.append(heading("In Use", again: false))
            let panel = GlassPanel()
            panel.setRows(working)
            views.append(panel)
            views.append(gap(Space.m))
        }
        views.append(heading(working.isEmpty ? "On This Mac" : "Other Models on This Mac", again: true))
        let herePanel = GlassPanel()
        var rest = others.map { installedRow($0, inUse: false) }
        if glimmerAsleep, !s.startingGlimmer { rest.insert(sleepingGlimmerRow(), at: 0) }
        if rest.isEmpty {
            let empty = working.isEmpty ? "No models on this Mac yet. Download one below." : "No other models on this Mac yet."
            rest = [paddedRow(UI.wrapping(empty, .secondary, width: width - Space.xl), vertical: Space.l)]
        }
        herePanel.setRows(rest)
        views.append(herePanel)

        // VeloDive's own pair needs no other app; the smaller models come through Ollama.
        let pairToGet = LocalModel.brains.filter { !s.localModels.contains($0) }
        let smaller = s.modelCatalog.filter { s.installed($0) == nil }
        let step = ollamaUp ? nil : ollamaStep(report)
        let addPair = { (title: String, pair: [LocalModel]) in
            guard !pair.isEmpty else { return }
            views.append(gap(Space.m))
            views.append(self.heading(title, again: false))
            let panel = GlassPanel()
            panel.setRows(pair.map { self.pairDownloadRow($0) })
            views.append(panel)
        }
        let addSmaller = { (title: String) in
            guard !smaller.isEmpty || step != nil else { return }
            views.append(gap(Space.m))
            views.append(self.heading(title, again: false))
            if let step = step { views.append(step) }
            guard !smaller.isEmpty else { return }
            let panel = GlassPanel()
            panel.setRows(smaller.map { self.catalogRow($0) })
            views.append(panel)
        }
        if glimmerFits {
            addPair("Download", pairToGet)
            addSmaller("Smaller Models")
        } else {
            // Kinglet may fit where Muse Glimmer doesn't; one that sees the screen is among the smaller ones.
            let fits = pairToGet.filter { self.tooSmall($0) == nil }
            addSmaller("Download")
            addPair("For Short Commands", fits)
            addPair("For a Bigger Mac", pairToGet.filter { !fits.contains($0) })
        }

        // 3. Any other model, by name.
        views.append(gap(Space.m))
        views.append(heading("Download Any Model", again: false))
        nameField.removeFromSuperview()
        getButton.removeFromSuperview()
        nameField.field.isEnabled = ollamaUp
        nameField.alphaValue = ollamaUp ? 1 : 0.5
        views.append(UI.hstack([nameField, UI.spacer(), getButton], spacing: Space.s))
        if let p = nameProblem { views.append(Glass.note(p, warning: true, width: width)) }
        if let p = s.pull, !s.modelCatalog.contains(where: { ModelNames.sameTag($0.ollamaTag, p.tag) }) {
            views.append(customPullRow(p))
        }
        let browse = LinkButton(title: "Browse models at ollama.com", url: URL(string: "https://ollama.com/search")!)
        browse.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
        views.append(UI.hstack([browse, UI.spacer()]))
        views.append(Glass.note(ollamaUp
            ? "Hugging Face models work too: type hf.co/user/repo:Q4_K_M. Models in LM Studio, llama.cpp and Jan show up in the list above by themselves."
            : "Downloads need Ollama (above). Models in LM Studio, llama.cpp and Jan show up in the list above by themselves.",
            width: width))
        return views
    }

    private func heading(_ text: String, again: Bool) -> NSView {
        let h = UI.label(text, .headline)
        h.font = .systemFont(ofSize: 13, weight: .semibold)
        guard again else { return UI.hstack([h, UI.spacer()]) }
        let b = GlassButton("Look Again", style: .plain, small: true) { [weak self] in self?.model.rescanLLMs() }
        b.isEnabled = model.store.llmScan != .scanning
        b.toolTip = "Checks Ollama, LM Studio, llama.cpp and Jan again."
        return UI.hstack([h, UI.spacer(), b])
    }

    private func installedRow(_ m: LLMModelInfo, inUse: Bool) -> NSView {
        let s = model.store
        let name = ModelNames.display(m, catalog: s.modelCatalog)
        var bits = [BrainModelsSection.serverName(m.server)]
        if let size = m.sizeBytes, size > 0 { bits.append(ModelNames.size(size)) }
        var sub = bits.joined(separator: " · ")
        if m.isMuseGlimmer { sub += "\nSees the screen and does every step, like cleaning up your Desktop." }
        else if let c = s.modelCatalog.first(where: { $0.matches(m) }) { sub += "\n" + c.goodAt }
        let accessory: NSView
        if inUse {
            accessory = Glass.done("In Use")
        } else if !m.vision {
            // It can't see the screen, so it can't do every step alone.
            accessory = UI.label("Can't see the screen", .secondary)
        } else {
            let use = GlassButton("Use", style: .secondary, small: true) { [weak self] in self?.model.useForEverything(m) }
            use.setAccessibilityLabel("Use \(name) instead")
            use.isEnabled = !s.pullBusy
            accessory = use
        }
        return Glass.row(symbol: m.isMuseGlimmer ? "sparkles" : "cpu", title: name, tag: inUse && kingletOn ? "Longer Jobs" : nil,
                         subtitle: sub, accessory: accessory, width: width)
    }

    /// Muse Glimmer's files are here and its server isn't answering: Use starts it.
    private func sleepingGlimmerRow() -> NSView {
        let s = model.store
        let accessory: NSView
        var lines: [NSView] = []
        if s.startingGlimmer {
            accessory = Rows.busy("Starting…")
        } else if let why = tooSmall(.glimmer) {
            accessory = UI.label(why, .secondary)
        } else {
            let use = GlassButton("Use", style: .secondary, small: true) { [weak self] in self?.model.useGlimmer() }
            use.setAccessibilityLabel("Use \(LocalModel.glimmer.name) instead")
            accessory = use
            if s.glimmerGaveUpAt > 0 {
                lines.append(Glass.note("It didn't start. Quit big apps and any other llama.cpp server, then try again.", warning: true, width: rowTextWidth))
            }
        }
        return Glass.row(symbol: "sparkles", title: LocalModel.glimmer.name,
                         subtitle: "Sees the screen and does every step, like cleaning up your Desktop.",
                         lines: lines, accessory: accessory, width: width)
    }

    /// Kinglet, on this Mac: its switch.
    private func kingletRow(bigModel: LLMModelInfo?) -> NSView {
        guard bigModel != nil || model.store.startingGlimmer || model.store.planner?.isCloud == true else { return kingletAloneRow() }
        let big = bigModel.map { ModelNames.display($0, catalog: model.store.modelCatalog) } ?? "the bigger model"
        let why = tooSmall(.kinglet)
        let sw = BrandSwitch(isOn: kingletOn, label: "\(LocalModel.kinglet.name) for short commands") { [weak self] on in
            self?.model.setQuickPicks(on)
        }
        sw.isEnabled = why == nil
        let sub = kingletOn
            ? "Does “new tab” or “open Notes” in under half a second. Longer jobs go to \(big)."
            : "Does “new tab” or “open Notes” in under half a second. While it's off, \(big) does everything."
        var lines = why.map { [Glass.note("\($0) to run next to \(big).", width: rowTextWidth)] } ?? []
        if kingletOn, model.store.kingletFailed {
            lines.append(Glass.note("It didn't start, so \(big) does everything. Turn it off and on to try again.", warning: true, width: rowTextWidth))
        }
        return Glass.row(symbol: "bolt.fill", title: LocalModel.kinglet.name, tag: "Short Commands", subtitle: sub,
                         lines: lines,
                         accessory: sw, width: width)
    }

    /// Kinglet is the only model here.
    private func kingletAloneRow() -> NSView {
        let why = tooSmall(.kinglet)
        let sw = BrandSwitch(isOn: kingletOn, label: "\(LocalModel.kinglet.name) for short commands") { [weak self] on in
            self?.model.setQuickPicks(on)
        }
        sw.isEnabled = why == nil
        var lines = why.map { [Glass.note("\($0).", width: rowTextWidth)] } ?? []
        if kingletOn, model.store.kingletFailed {
            lines.append(Glass.note("It didn't start. Turn it off and on to try again.", warning: true, width: rowTextWidth))
        }
        return Glass.row(symbol: "bolt.fill", title: LocalModel.kinglet.name, tag: "Short Commands",
                         subtitle: "Does “new tab” or “open Notes” in under half a second." + (kingletOn ? "" : " It's off, so only a few fixed phrases work."),
                         lines: lines, accessory: sw, width: width)
    }

    /// Nothing at work can look at the screen: what that means, and what fixes it.
    private func cantSeeRow() -> NSView {
        let s = model.store
        let coming = s.modelInstalls[.glimmer]?.active == true
        let fix = coming ? "That works when Muse Glimmer is here; it is downloading now."
            : s.localModels.contains(.glimmer) && glimmerFits ? "Turn on Muse Glimmer below for that."
            : glimmerFits ? "Download Muse Glimmer below for that." : "Add one of the models below for that."
        return Glass.row(symbol: "eye.slash.fill", title: "VeloDive can't see your screen yet",
                         subtitle: "Short commands work. Longer jobs, and anything it has to look at, need a model with vision. \(fix)",
                         accessory: nil, width: width)
    }

    private var rowTextWidth: CGFloat { width - Space.l * 2 - 34 - Space.m - 150 - Space.m }

    /// Muse Glimmer or Kinglet, not on this Mac yet: VeloDive downloads it itself.
    private func pairDownloadRow(_ m: LocalModel) -> NSView {
        let s = model.store
        let install = s.modelInstalls[m]
        let why = tooSmall(m)
        var lines: [NSView] = []
        let accessory: NSView
        if let i = install, i.active {
            let (v, bar, cap) = Glass.progress(fraction: i.fraction ?? 0, caption: i.caption, name: m.name, width: min(rowTextWidth, 260))
            bar.isIndeterminate = i.fraction == nil
            if i.fraction == nil { bar.startAnimation(nil) }
            installBars[m] = (bar, cap)
            lines.append(v)
            let cancel = GlassButton("Cancel", style: .secondary, small: true) { [weak self] in self?.model.cancelLocalModelInstall(m) }
            cancel.setAccessibilityLabel("Cancel downloading \(m.name)")
            accessory = cancel
        } else if let w = why {
            accessory = UI.label(w, .secondary)
        } else {
            let part = s.modelParts[m] ?? 0
            let b = GlassButton(install?.error != nil ? "Try Again" : part > 50_000_000 ? "Continue" : "Download", style: .secondary, small: true) {
                [weak self] in self?.model.installLocalModel(m)
            }
            b.setAccessibilityLabel("Download \(m.name), \(m.sizeText)")
            accessory = b
            if let e = install?.error { lines.append(Glass.note(e, warning: true, width: rowTextWidth)) }
            else if part > 50_000_000 { lines.append(Glass.note("Stopped at \(ModelNames.size(part)). It goes on from there.", width: rowTextWidth)) }
        }
        let does = m == .glimmer
            ? "For longer jobs: sees the screen and does every step."
            : "For short commands: does “new tab” or “open Notes” in under half a second. Works alone, but can't see your screen. Free unless your company earns over $10 million a year."
        let recommended = why == nil && (m == .glimmer || pairFits || s.planner?.isCloud == false)
        return Glass.row(symbol: m == .glimmer ? "sparkles" : "bolt.fill", title: m.name, tag: recommended ? "Recommended" : nil,
                         subtitle: "\(m.maker) · \(m.sizeText)\n\(does)", lines: lines, accessory: accessory, width: width)
    }

    private func catalogRow(_ c: ModelChoice) -> NSView {
        let s = model.store
        let pull = s.pull.flatMap { ModelNames.sameTag($0.tag, c.ollamaTag) ? $0 : nil }
        var lines: [NSView] = []
        let accessory: NSView
        let textWidth = width - Space.l * 2 - 34 - Space.m - 150 - Space.m
        if let p = pull, p.active {
            let (v, bar, cap) = Glass.progress(fraction: p.fraction, caption: p.caption, name: c.name, width: min(textWidth, 260))
            liveBar = bar; liveCaption = cap
            lines.append(v)
            let cancel = GlassButton("Cancel", style: .secondary, small: true) { [weak self] in self?.model.cancelPull() }
            cancel.setAccessibilityLabel("Cancel downloading \(c.name)")
            accessory = cancel
        } else if let p = pull, p.finished {
            accessory = Rows.busy("Switching…")
        } else {
            let b = GlassButton(pull?.error != nil ? "Try Again" : "Download", style: .secondary, small: true) { [weak self] in
                guard let self = self else { return }
                self.download(c)
            }
            b.isEnabled = ollamaUp && !s.pullBusy
            b.setAccessibilityLabel("Download \(c.name), \(ModelNames.size(c.sizeBytes))")
            if !ollamaUp { b.toolTip = "Downloads need Ollama running." }
            accessory = b
            if let err = pull?.error { lines.append(Glass.note("Didn't download: \(err)", warning: true, width: textWidth)) }
        }
        let sub = "\(c.maker) · \(ModelNames.size(c.sizeBytes)) · \(c.speed)\n\(c.goodAt)"
        return Glass.row(symbol: "arrow.down.circle", title: c.name, tag: c.isDefault && !glimmerFits ? "Recommended" : nil,
                         subtitle: sub, lines: lines, accessory: accessory, width: width)
    }

    /// The model typed by name, while it downloads (or why it didn't).
    private func customPullRow(_ p: ModelStore.Pull) -> NSView {
        let panel = GlassPanel()
        let textWidth = width - Space.l * 2 - 34 - Space.m - 150 - Space.m
        var lines: [NSView] = []
        let accessory: NSView
        if p.active {
            let (v, bar, cap) = Glass.progress(fraction: p.fraction, caption: p.caption, name: p.name, width: min(textWidth, 260))
            liveBar = bar; liveCaption = cap
            lines.append(v)
            let cancel = GlassButton("Cancel", style: .secondary, small: true) { [weak self] in self?.model.cancelPull() }
            cancel.setAccessibilityLabel("Cancel downloading \(p.name)")
            accessory = cancel
        } else if p.finished {
            accessory = Rows.busy("Switching…")
        } else if p.error == ModelSetupText.notListed {
            lines.append(Glass.note("Downloaded, but Ollama doesn't list it yet.", warning: true, width: textWidth))
            accessory = GlassButton("Look Again", style: .secondary, small: true) { [weak self] in self?.model.rescanLLMs() }
        } else {
            var why = p.error ?? "unknown problem"
            while why.hasSuffix(".") { why.removeLast() }
            lines.append(Glass.note("Didn't download: \(why). Check the name on ollama.com.", warning: true, width: textWidth))
            accessory = GlassButton("Dismiss", style: .plain, small: true) { [weak self] in self?.model.cancelPull() }
        }
        panel.setRows([Glass.row(symbol: "arrow.down.circle", title: p.name, subtitle: "From Ollama", lines: lines,
                                 accessory: accessory, width: width)])
        return panel
    }

    private func ollamaStep(_ report: LLMScanReport) -> NSView? {
        let modern = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0))
        let panel = GlassPanel()
        if !modern {
            panel.setRows([Glass.row(symbol: "info.circle", title: "Downloads need macOS 14 or later",
                                     subtitle: "VeloDive downloads models with Ollama, which needs macOS 14. Models from LM Studio, llama.cpp or Jan still work.",
                                     accessory: nil, width: width)])
            return panel
        }
        let ollama = report.servers.first { $0.kind == .ollama }
        if let path = ollama?.installedAppPath, !path.isEmpty {
            let accessory: NSView = model.store.startingOllama
                ? Rows.busy("Starting…")
                : GlassButton("Start Ollama", style: .secondary, small: true) { [weak self] in self?.model.startOllama() }
            panel.setRows([Glass.row(symbol: "power", title: "Ollama is installed but not running",
                                     subtitle: "Start it to download these.", accessory: accessory, width: width)])
            return panel
        }
        let get = GlassButton("Get Ollama", style: .secondary, small: true) {
            NSWorkspace.shared.open(URL(string: "https://ollama.com/download")!)
        }
        get.toolTip = "Opens ollama.com in your browser."
        panel.setRows([Glass.row(symbol: "shippingbox", title: "To download these, get Ollama",
                                 subtitle: "A free app that runs models on this Mac. Install it, open it, then come back here.",
                                 accessory: get, width: width)])
        return panel
    }
}

// MARK: - 2b. Sign in with ChatGPT

final class ChatGPTPage: OnboardingPage {
    private var status: CloudStatus? { model.cloudStatus(.chatGPT) }
    private var connected: Bool { status?.connected == true }
    private var busy: Bool { model.store.cloudBusy == .chatGPT }
    private var inUse: Bool { providerInUse == .chatGPT }
    private var wasConnected: Bool?
    private var lastError: String?

    override var pageTitle: String { connected ? "You're signed in" : "Sign in with ChatGPT" }
    override var pageSubtitle: String {
        connected ? "VeloDive uses your ChatGPT plan for longer requests. You can sign out anytime in Settings › AI Model."
                  : "VeloDive uses your ChatGPT plan for longer requests. Your browser opens to sign in; VeloDive never sees your password."
    }
    // The button says what it does; while waiting it keeps its words and is dimmed (the page
    // says "Waiting…"), never status text in a disabled button.
    override var primaryTitle: String {
        if connected { return inUse ? "Continue" : "Use ChatGPT" }
        return model.store.cloudErrors[.chatGPT] != nil && !busy ? "Try Again" : "Sign In with ChatGPT…"
    }
    override var primaryEnabled: Bool { model.store.cloudBusy == nil }

    override func primaryPressed() -> Bool {
        if connected {
            guard !inUse else { return true }
            model.useCloud(.chatGPT)        // at once when its models are listed, else lists first
            return inUse
        }
        startedConnect = true
        model.connectChatGPT(differentAccount: false)
        return false
    }

    /// VoiceOver hears the result: signed in, or what went wrong.
    override func refresh(force: Bool = false) {
        super.refresh(force: force)
        let err = model.store.cloudErrors[.chatGPT]
        if let was = wasConnected, !was, connected { A11y.announce("Signed in with ChatGPT.") }
        if let e = err, e != lastError { A11y.announce(e, high: true) }
        wasConnected = connected
        lastError = err
    }

    override func signature() -> String {
        let st = status
        return "\(st?.connected ?? false)#\(st?.account ?? "")#\(st?.remembered ?? "")#\(st?.models.first?.id ?? "")#\(busy)#\(model.store.cloudErrors[.chatGPT] ?? "")#\(model.store.planner?.id ?? "")"
    }

    override func build() -> [NSView] {
        let s = model.store
        let panel = GlassPanel()
        if connected {
            let who = status?.account.map { "Signed in as \($0)" } ?? "Signed in"
            let using: String
            if inUse, let p = s.planner {
                using = "VeloDive now uses \(model.cloudName(p)) from your plan."
            } else if busy {
                using = "Getting the models your plan offers…"
            } else {
                using = "Click Use ChatGPT to let it plan and click for VeloDive."
            }
            let out = GlassButton("Sign Out", style: .plain, small: true) { [weak self] in self?.model.disconnectCloud(.chatGPT) }
            out.isEnabled = s.cloudBusy == nil
            panel.setRows([Glass.row(symbol: "checkmark.seal.fill", title: who, subtitle: using, accessory: out, width: width)])
            var views: [NSView] = [panel]
            if let err = s.cloudErrors[.chatGPT] {
                views.append(gap(Space.xs))
                views.append(Glass.note(err, warning: true, width: width))
            }
            return views
        }
        var rows: [NSView] = [
            step(1, "Your browser opens chatgpt.com."),
            step(2, "Sign in and allow VeloDive."),
            step(3, "Come back here. VeloDive picks the best model your plan offers."),
        ]
        if busy {
            let cancel = GlassButton("Cancel", style: .secondary, small: true) { [weak self] in self?.model.cancelCloudConnect() }
            cancel.keyEquivalent = "\u{1b}"
            cancel.setAccessibilityLabel("Cancel signing in")
            rows.append(Glass.row(symbol: "safari", title: "Continue in your browser",
                                  subtitle: "This page updates by itself when you're done.",
                                  lines: [Rows.busy("Waiting…")], accessory: cancel, width: width))
        }
        panel.setRows(rows)
        var views: [NSView] = [panel]
        if let err = s.cloudErrors[.chatGPT] {
            views.append(gap(Space.xs))
            views.append(Glass.note(err, warning: true, width: width))
        } else if let r = status?.remembered, !busy {
            views.append(gap(Space.xs))
            let other = GlassButton("Use Another Account", style: .plain, small: true) { [weak self] in
                self?.startedConnect = true
                self?.model.connectChatGPT(differentAccount: true)
            }
            other.isEnabled = s.cloudBusy == nil
            let l = UI.label("Last used: \(r)", .secondary)
            views.append(UI.hstack([l, UI.spacer(), other]))
        }
        views.append(gap(Space.xs))
        views.append(Glass.note(OnlineWords.sent(to: "OpenAI") + " Requests count toward your ChatGPT plan's limits. Sign out anytime in Settings › AI Model.", width: width))
        return views
    }

    private func step(_ n: Int, _ text: String) -> NSView {
        let num = NumberBadge(n)
        let l = UI.wrapping(text, .body, width: width - 80)
        l.font = .systemFont(ofSize: 13.5)
        let row = UI.hstack([num, l, UI.spacer()], spacing: Space.m)
        return paddedRow(row, vertical: Space.m)
    }
}

/// "1" in a small sky circle, for real sequences only.
final class NumberBadge: NSView {
    private let n: Int
    init(_ n: Int) {
        self.n = n
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 24).isActive = true
        heightAnchor.constraint(equalToConstant: 24).isActive = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func draw(_ dirtyRect: NSRect) {
        Brand.selectedFill.setFill()
        let p = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
        p.fill()
        Brand.sky.setStroke(); p.lineWidth = 1; p.stroke()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor]
        let s = ("\(n)" as NSString).size(withAttributes: attrs)
        ("\(n)" as NSString).draw(at: NSPoint(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2), withAttributes: attrs)
    }
}

// MARK: - 2c. Your own API key

final class APIKeyPage: OnboardingPage, NSTextFieldDelegate {
    private(set) var provider: CloudProvider
    private var replacing = false
    private let keyField: GlassKeyField
    private let fieldLabel = UI.label("", .secondary)
    /// Return in the key field presses the main button.
    var onReturn: (() -> Void)?
    private var wasBusy = false
    private var lastError: String?

    static let providers: [CloudProvider] = [.openAI, .claude, .openRouter, .deepSeek]

    override init(model: AppModel, width: CGFloat) {
        // Open on the provider at work, else the first one connected, else OpenAI.
        let inUse = model.store.planner.flatMap { $0.isCloud ? CloudProvider(serverKind: $0.server) : nil }
        let connected = APIKeyPage.providers.first { model.cloudStatus($0)?.connected == true }
        provider = inUse.flatMap { APIKeyPage.providers.contains($0) ? $0 : nil } ?? connected ?? .openAI
        keyField = GlassKeyField(placeholder: "", width: width)
        super.init(model: model, width: width)
        keyField.field.delegate = self
        keyField.field.target = self
        keyField.field.action = #selector(returnPressed)
        fieldLabel.font = .systemFont(ofSize: 12, weight: .medium)
        updatePlaceholder()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private var status: CloudStatus? { model.cloudStatus(provider) }
    private var connected: Bool { status?.connected == true }
    private var busy: Bool { model.store.cloudBusy == provider }
    /// Any sign-in or key check at all (only one runs at a time, here or in Settings).
    private var anyBusy: Bool { model.store.cloudBusy != nil }
    private var inUse: Bool { providerInUse == provider }
    private var typed: String { keyField.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var showsField: Bool { !connected || replacing }

    override var pageTitle: String { "Add your API key" }
    override var pageSubtitle: String {
        "Requests are billed to your account with that company. The key stays on this Mac, readable only by you."
    }
    // The button says what it does next; while a check runs it keeps its words, dimmed.
    override var primaryTitle: String {
        if showsField { return "Check Key" }
        return inUse ? "Continue" : "Use \(provider.title)"
    }
    override var primaryEnabled: Bool { !anyBusy && (showsField ? !typed.isEmpty : connected) }
    override var blockedHint: String? {
        guard !anyBusy else { return nil }
        return showsField && typed.isEmpty ? "Paste a key to continue." : nil
    }
    override var firstFocus: NSView? { showsField ? keyField.field : nil }

    override func primaryPressed() -> Bool {
        if showsField {
            guard !typed.isEmpty else { return false }
            startedConnect = true
            model.addCloudKey(typed, for: provider)
            return false
        }
        guard connected else { return false }
        guard !inUse else { return true }
        model.useCloud(provider)            // at once when its models are listed, else lists first
        return inUse
    }

    override func refresh(force: Bool = false) {
        // A check that just finished well: leave replace mode and forget the typed key.
        if wasBusy && !busy && model.store.cloudErrors[provider] == nil && connected {
            replacing = false
            keyField.field.stringValue = ""
            A11y.announce("\(provider.title) key connected.")
        }
        wasBusy = busy
        let err = model.store.cloudErrors[provider]
        if let e = err, e != lastError { A11y.announce(e, high: true) }
        lastError = err

        // A rebuild re-adds the same field; keep the caret in it if it had it.
        let focused = keyField.field.currentEditor() != nil
        super.refresh(force: force)
        if focused, showsField, keyField.window != nil, keyField.field.currentEditor() == nil {
            window?.makeFirstResponder(keyField.field)
            keyField.field.currentEditor()?.selectedRange = NSRange(location: keyField.field.stringValue.count, length: 0)
        }
    }

    @objc private func returnPressed() {
        guard !typed.isEmpty else { return }
        onReturn?()
    }

    func controlTextDidChange(_ obj: Notification) { onStateChange?() }

    override func signature() -> String {
        let st = status
        return "\(provider.rawValue)#\(replacing)#\(st?.connected ?? false)#\(st?.account ?? "")#\(st?.models.first?.id ?? "")#\(model.store.cloudBusy?.rawValue ?? "")#\(model.store.cloudErrors[provider] ?? "")#\(model.store.planner?.id ?? "")#\(model.store.vision?.id ?? "")#"
            + APIKeyPage.providers.map { "\(model.cloudStatus($0)?.connected ?? false)" }.joined()
    }

    private func updatePlaceholder() {
        let p: String
        switch provider {
        case .claude: p = "Paste your Claude key (sk-ant-…)"
        case .openRouter: p = "Paste your OpenRouter key (sk-or-…)"
        case .deepSeek: p = "Paste your DeepSeek key (sk-…)"
        default: p = "Paste your OpenAI key (sk-…)"
        }
        keyField.field.placeholderString = p
        keyField.field.setAccessibilityLabel("\(provider.title) API key")
        fieldLabel.stringValue = "\(provider.title) API key"
    }

    private func pick(_ p: CloudProvider) {
        guard p != provider, !anyBusy else { return }
        provider = p
        replacing = false
        keyField.field.stringValue = ""
        lastError = model.store.cloudErrors[p]
        updatePlaceholder()
        refresh(force: true)
        if showsField, window?.firstResponder === window { window?.makeFirstResponder(keyField.field) }
    }

    override func build() -> [NSView] {
        let s = model.store
        var views: [NSView] = []

        // Which company: four chips, one picked (a radio group). Locked while a check runs.
        var chipViews: [NSView] = []
        for p in APIKeyPage.providers {
            let on = p == provider
            let has = model.cloudStatus(p)?.connected == true
            let chip = GlassButton(p.title, style: on ? .chosen : .secondary, small: true) { [weak self] in
                self?.pick(p)
            }
            chip.showsCheck = has
            chip.isEnabled = !anyBusy || on
            chip.setAccessibilityRole(.radioButton)
            chip.setAccessibilityValue(on ? 1 : 0)
            chip.setAccessibilityLabel(has ? "\(p.title), connected" : p.title)
            chipViews.append(chip)
        }
        let chipRow = UI.hstack(chipViews + [UI.spacer()], spacing: Space.s)
        chipRow.setAccessibilityElement(true)
        chipRow.setAccessibilityRole(.radioGroup)
        chipRow.setAccessibilityLabel("Key provider")
        views.append(chipRow)
        views.append(gap(Space.s))

        if connected && !replacing {
            let st = status
            var using = ""
            if inUse, let p = s.planner {
                using = "VeloDive uses \(model.cloudName(p))."
            } else if busy {
                using = "Getting the models this key can use…"
            } else if let m = st?.defaultModel {
                using = "Click Use \(provider.title) to switch to \(model.cloudName(m))."
            }
            var buttons: [NSView] = []
            if provider == .openRouter || provider == .deepSeek {
                let choose = GlassButton("Choose Model…", style: .secondary, small: true) { [weak self] in
                    guard let self = self else { return }
                    self.model.chooseCloudModel(self.provider)
                }
                choose.isEnabled = !anyBusy
                buttons.append(choose)
            }
            let replace = GlassButton("Replace Key", style: .plain, small: true) { [weak self] in
                self?.replacing = true
                self?.keyField.field.stringValue = ""
                self?.refresh(force: true)
                if let f = self?.keyField.field { self?.window?.makeFirstResponder(f) }
            }
            replace.isEnabled = !anyBusy
            buttons.append(replace)
            let panel = GlassPanel()
            let acct = st?.account ?? ""
            let keyName = acct.lowercased().hasPrefix("key") ? acct : "key \(acct)"
            panel.setRows([Glass.row(symbol: "checkmark.seal.fill", title: "Connected with \(keyName)",
                                     subtitle: using, accessory: nil, width: width),
                           paddedRow(UI.hstack(buttons + [UI.spacer()], spacing: Space.s), vertical: Space.s)])
            views.append(panel)
            if let err = s.cloudErrors[provider] {
                views.append(gap(Space.xs))
                views.append(Glass.note(err, warning: true, width: width))
            }
        } else {
            // A label you can see (the placeholder disappears once typing starts).
            views.append(fieldLabel)
            keyField.removeFromSuperview()
            views.append(keyField)
            views.append(gap(Space.xs))
            let site = provider.keySite
            let link = LinkButton(title: "Get a key at \(site)", url: URL(string: "https://\(site)")!)
            link.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
            if busy {
                views.append(UI.hstack([Rows.busy("Checking your key with \(provider.title)…"), UI.spacer()]))
            } else if let err = s.cloudErrors[provider] {
                views.append(Glass.note(err, warning: true, width: width))
                views.append(UI.hstack([link, UI.spacer()]))
            } else {
                views.append(UI.hstack([link, UI.spacer()]))
            }
            if replacing {
                let keep = GlassButton("Keep the Old Key", style: .plain, small: true) { [weak self] in
                    self?.replacing = false
                    self?.keyField.field.stringValue = ""
                    self?.refresh(force: true)
                }
                keep.keyEquivalent = "\u{1b}"
                views.append(UI.hstack([keep, UI.spacer()]))
            }
        }
        views.append(gap(Space.s))
        views.append(Glass.note(OnlineWords.sent(to: provider.company) + " " + note(provider), width: width))
        return views
    }

    private func note(_ p: CloudProvider) -> String {
        switch p {
        case .openRouter: return "OpenRouter keys start with sk-or-. One key works for every model it offers, DeepSeek included; pick one after connecting."
        case .deepSeek: return "DeepSeek keys start with sk-. Its model that sees the screen clicks; its text model plans."
        case .claude: return "Claude keys start with sk-ant-. Max, Ultra and Team plans include monthly API credits you can claim on claude.ai."
        default: return "OpenAI keys start with sk-. VeloDive checks the key with OpenAI before using it."
        }
    }
}

// MARK: - 3. Permissions

final class OnboardingPermissionsPage: OnboardingPage {
    override init(model: AppModel, width: CGFloat) {
        super.init(model: model, width: width)
        pollsPermissions = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var pageTitle: String { "Let VeloDive hear, see and act" }
    override var pageSubtitle: String {
        "macOS asks you about each one. You can change them anytime in \(UI.systemSettingsName) › Privacy & Security."
    }

    /// Every one is needed: VeloDive hears you, sees the screen and acts in your apps.
    private var missing: [Permission] { OnboardingPermissionsPage.missing(model) }
    static func needed(_ model: AppModel) -> [Permission] {
        var list: [Permission] = [.microphone, .accessibility, .screenRecording]
        if model.store.activeSpeech?.format == .appleBuiltIn { list.append(.speechRecognition) }
        return list
    }
    /// Not turned on yet (Speech Recognition counts once it isn't refused: it asks on first use).
    static func missing(_ model: AppModel) -> [Permission] {
        needed(model).filter { p in
            let st = model.permissions.state(p)
            return p == .speechRecognition ? st == .denied : st != .granted
        }
    }
    static func hint(_ missing: [Permission]) -> String? {
        guard !missing.isEmpty else { return nil }
        let names = missing.map { PermissionsSection.name($0) }
        let list = names.count == 1 ? names[0]
            : names.dropLast().joined(separator: ", ") + " and " + names.last!
        return "Turn on \(list) to continue."
    }
    override var primaryEnabled: Bool { missing.isEmpty }
    override var blockedHint: String? { OnboardingPermissionsPage.hint(missing) }

    private var shown: [Permission] { OnboardingPermissionsPage.needed(model) }

    override func signature() -> String {
        shown.map { "\($0.rawValue)=\(model.permissions.state($0).rawValue)" }.joined(separator: ",")
    }

    override func build() -> [NSView] {
        let panel = GlassPanel()
        panel.setRows(shown.map { row($0) })
        var views: [NSView] = [panel]
        let missing = model.permissions.state(.accessibility) != .granted || model.permissions.state(.screenRecording) != .granted
        if missing {
            views.append(gap(Space.xs))
            views.append(Glass.note("Turned on but still not working? In \(UI.systemSettingsName), remove VeloDive from the list with −, then add it again with +.",
                                    width: width))
        }
        return views
    }

    private func row(_ p: Permission) -> NSView {
        let state = model.permissions.state(p)
        let accessory: NSView
        if state == .granted {
            accessory = Glass.done("Allowed")
        } else {
            let denied = state == .denied && p == .speechRecognition
            let title = denied ? "Open Settings…" : "Turn On…"
            let b = GlassButton(title, style: .secondary, small: true) { [weak self] in self?.model.requestPermission(p) }
            b.setAccessibilityLabel("\(title.replacingOccurrences(of: "…", with: "")) \(PermissionsSection.name(p))")
            accessory = b
        }
        let symbol: String
        switch p {
        case .microphone: symbol = "mic.fill"
        case .accessibility: symbol = "hand.point.up.left.fill"
        case .screenRecording: symbol = "rectangle.dashed.badge.record"
        case .speechRecognition: symbol = "waveform"
        }
        var lines: [NSView] = []
        if p == .screenRecording, state == .denied {
            lines.append(Glass.note("In the list, switch on VeloDive. macOS then asks to quit and reopen it, and setup comes back to this step.",
                                    width: width - 260))
        }
        return Glass.row(symbol: symbol, title: PermissionsSection.name(p),
                         subtitle: PermissionsSection.why(p, denied: state == .denied), lines: lines, accessory: accessory, width: width)
    }
}

// MARK: - 4. How VeloDive hears you (speech to text)

final class OnboardingVoicePage: OnboardingPage, NSTextFieldDelegate {
    private weak var liveBar: NSProgressIndicator?
    private weak var liveCaption: NSTextField?
    /// "Your own model": kept across rebuilds so a pasted link survives store changes.
    private lazy var linkField: GlassKeyField = {
        let f = GlassKeyField(placeholder: "huggingface.co/user/repo/blob/main/model.gguf", width: width - 130, secure: false)
        f.field.delegate = self
        f.field.target = self
        f.field.action = #selector(downloadLink)
        f.field.setAccessibilityLabel("Hugging Face link to a listening model file")
        return f
    }()
    private lazy var linkButton: GlassButton = {
        let b = GlassButton("Download", style: .secondary) { [weak self] in self?.downloadLink() }
        b.setAccessibilityLabel("Download the model at the link")
        return b
    }()

    @objc private func downloadLink() {
        let t = linkField.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, model.store.download == nil else { return }
        model.downloadSpeechModel(from: t)
    }

    func controlTextDidChange(_ obj: Notification) {
        linkButton.isEnabled = !linkField.field.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
            && model.store.download == nil && !model.store.customSpeechBusy
    }

    override var pageTitle: String { "Pick how VeloDive hears you" }
    override var pageSubtitle: String {
        "This model turns what you say into text, right here on this Mac. Nothing you say is sent anywhere."
    }

    /// Ready: a listening model is in use (or loading), or one is downloading (it's used when done).
    static func ready(_ model: AppModel) -> Bool {
        let s = model.store
        let appleBlocked = s.activeSpeech?.format == .appleBuiltIn && model.permissions.state(.speechRecognition) == .denied
        return (!appleBlocked && s.activeSpeech != nil && (s.voiceReady || s.engineState == .loading)) || s.download != nil
    }
    override var primaryEnabled: Bool { OnboardingVoicePage.ready(model) }
    override var blockedHint: String? { primaryEnabled ? nil : "Pick or download a listening model to continue." }

    override func signature() -> String {
        let s = model.store
        let models = s.speechModels.map { "\($0.id)\($0.runnable)" }.joined(separator: "|")
        let dl = s.download.map { "\($0.option.id)" } ?? "-"
        return "\(s.speechScan)#\(models)#\(s.appleModel?.id ?? "")#\(s.activeSpeech?.id ?? "")#\(s.engineState)#\(dl)#\(s.downloadError?.id ?? "")#\(s.speechEngineAvailable)#\(model.permissions.state(.speechRecognition).rawValue)#\(s.customSpeechNote ?? "")#\(s.customSpeechBusy)"
    }

    override func refresh(force: Bool = false) {
        super.refresh(force: force)
        guard let d = model.store.download else { return }
        liveBar?.doubleValue = max(0, min(1, d.fraction))
        let cap = "\(formatBytes(d.received)) of \(formatBytes(d.total))"
        if liveCaption?.stringValue != cap { liveCaption?.stringValue = cap }
        liveBar?.setAccessibilityValueDescription(cap)
    }

    override func build() -> [NSView] {
        let s = model.store
        var views: [NSView] = []
        if s.speechScan != .done && s.speechModels.isEmpty && s.activeSpeech == nil {
            let panel = GlassPanel()
            panel.setRows([paddedRow(Rows.busy("Looking for listening models on this Mac…"), vertical: Space.l)])
            return [panel]
        }
        // Everything on this Mac that can listen: downloaded models, and Apple's own.
        var here = s.speechModels.filter { $0.runnable }
        if let apple = s.appleModel { here.append(apple) }
        let inUse = s.activeSpeech.flatMap { a in here.first { $0.id == a.id } ?? a }
        let others = here.filter { $0.id != inUse?.id }

        if let m = inUse {
            views.append(heading("In Use", again: false))
            let panel = GlassPanel()
            panel.setRows([installedRow(m, inUse: true)])
            views.append(panel)
            views.append(gap(Space.m))
        }
        views.append(heading(inUse == nil ? "On This Mac" : "Other Models on This Mac", again: true))
        let herePanel = GlassPanel()
        if others.isEmpty {
            let empty = inUse == nil ? "No listening models on this Mac yet. Download one below." : "No other listening models on this Mac yet."
            herePanel.setRows([paddedRow(UI.wrapping(empty, .secondary, width: width - Space.xl), vertical: Space.l)])
        } else {
            herePanel.setRows(others.map { installedRow($0, inUse: false) })
        }
        views.append(herePanel)

        // Downloads: only where a downloaded model can run.
        guard s.speechEngineAvailable else {
            views.append(gap(Space.s))
            views.append(Glass.note(VoiceModelsSection.noEngineFix(apple: s.appleModel != nil), warning: true, width: width))
            return views
        }
        let toGet = s.catalog.filter { o in !s.speechModels.contains { ($0.path as NSString).lastPathComponent == o.fileName } }
            .sorted { $0.recommended && !$1.recommended }
        if !toGet.isEmpty {
            views.append(gap(Space.m))
            views.append(heading("Download", again: false))
            let panel = GlassPanel()
            panel.setRows(toGet.map { catalogRow($0) })
            views.append(panel)
            views.append(gap(Space.xs))
            views.append(Glass.note("Downloads come from Hugging Face and are checked before VeloDive uses them.", width: width))
        }
        views += ownModelSection()
        return views
    }

    /// Your own model: a file on this Mac, or a Hugging Face link to one file.
    private func ownModelSection() -> [NSView] {
        let s = model.store
        var views: [NSView] = [gap(Space.m), heading("Your Own Model", again: false)]
        let busy = s.customSpeechBusy || s.download != nil
        let choose = SettingsUI.button("Choose File…", enabled: !busy) { [weak self] in self?.model.chooseSpeechModelFile() }
        let fileRow = Glass.row(symbol: "doc.badge.plus", title: "A Model File on This Mac",
                                subtitle: "A .gguf or whisper.cpp .bin speech model. VeloDive checks it, then uses it.",
                                accessory: choose, width: width)
        views.append(GlassPanel.with([fileRow]))
        views.append(gap(Space.s))
        linkField.removeFromSuperview()
        linkButton.removeFromSuperview()
        linkField.field.isEnabled = !busy
        linkButton.isEnabled = !busy && !linkField.field.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        views.append(UI.hstack([linkField, UI.spacer(), linkButton], spacing: Space.s))
        if s.customSpeechBusy { views.append(Rows.busy("Checking…")) }
        if let d = s.download, d.option.id.hasPrefix("custom:") {
            let (v, bar, cap) = Glass.progress(fraction: d.fraction, caption: "\(formatBytes(d.received)) of \(formatBytes(d.total))",
                                               name: d.option.name, width: 260)
            liveBar = bar; liveCaption = cap
            let cancel = SettingsUI.button("Cancel") { [weak self] in self?.model.cancelDownload() }
            views.append(GlassPanel.with([Glass.row(symbol: "arrow.down.circle", title: d.option.name, subtitle: "From Hugging Face",
                                                    lines: [v], accessory: cancel, width: width)]))
        }
        if let err = s.downloadError, err.id.hasPrefix("custom:") {
            views.append(Glass.note("Didn't download: \(err.message)", warning: true, width: width))
        }
        if let n = s.customSpeechNote { views.append(Glass.note(n, warning: true, width: width)) }
        views.append(Glass.note("Paste a Hugging Face link to one model file, like huggingface.co/ggerganov/whisper.cpp/blob/main/ggml-base.en.bin.",
                                width: width))
        return views
    }

    private func heading(_ text: String, again: Bool) -> NSView {
        let h = UI.label(text, .headline)
        h.font = .systemFont(ofSize: 13, weight: .semibold)
        guard again else { return UI.hstack([h, UI.spacer()]) }
        let b = GlassButton("Look Again", style: .plain, small: true) { [weak self] in self?.model.rescanSpeechModels() }
        b.isEnabled = model.store.speechScan != .scanning
        return UI.hstack([h, UI.spacer(), b])
    }

    private func installedRow(_ m: SpeechModelInfo, inUse: Bool) -> NSView {
        let s = model.store
        let apple = m.format == .appleBuiltIn
        var bits: [String] = [apple ? "Built into macOS" : m.source]
        if m.sizeBytes > 0 { bits.append(formatBytes(m.sizeBytes)) }
        if m.englishOnly == true { bits.append("English only") }
        var sub = bits.joined(separator: " · ")
        if apple { sub += "\nNeeds Speech Recognition, which macOS asks for the first time you talk." }
        var lines: [NSView] = []
        let accessory: NSView
        if inUse {
            switch s.engineState {
            case .loading: accessory = Rows.busy("Loading…")
            case .failed:
                accessory = Rows.status("Didn't load", glyph: .warning, tint: Palette.warning)
                lines.append(Glass.note("Pick another model, or download one below.", warning: true, width: width - 260))
            default: accessory = Glass.done("In Use")
            }
            if apple, model.permissions.state(.speechRecognition) == .denied {
                lines.append(Glass.note("Speech Recognition is off for VeloDive. Turn it on in \(UI.systemSettingsName), or pick another model.",
                                        warning: true, width: width - 260))
            }
        } else {
            let use = GlassButton("Use", style: .secondary, small: true) { [weak self] in self?.model.useSpeechModel(m) }
            use.setAccessibilityLabel("Use \(m.name) instead")
            accessory = use
        }
        return Glass.row(symbol: apple ? "apple.logo" : "waveform", title: m.name, subtitle: sub, lines: lines,
                         accessory: accessory, width: width)
    }

    private func catalogRow(_ o: SpeechDownloadOption) -> NSView {
        let s = model.store
        var lines: [NSView] = []
        let accessory: NSView
        if let d = s.download, d.option.id == o.id {
            let (v, bar, cap) = Glass.progress(fraction: d.fraction, caption: "\(formatBytes(d.received)) of \(formatBytes(d.total))",
                                               name: o.name, width: 220)
            liveBar = bar; liveCaption = cap
            lines.append(v)
            let cancel = GlassButton("Cancel", style: .secondary, small: true) { [weak self] in self?.model.cancelDownload() }
            cancel.setAccessibilityLabel("Cancel downloading \(o.name)")
            accessory = cancel
        } else {
            let b = GlassButton(s.downloadError?.id == o.id ? "Try Again" : "Download", style: .secondary, small: true) { [weak self] in
                self?.model.startDownload(o)
            }
            b.isEnabled = s.download == nil
            b.setAccessibilityLabel("Download \(o.name), \(formatBytes(o.sizeBytes))")
            accessory = b
            if let err = s.downloadError, err.id == o.id {
                lines.append(Glass.note("Didn't finish: \(err.message)", warning: true, width: width - 260))
            }
        }
        return Glass.row(symbol: "arrow.down.circle", title: o.name, tag: o.recommended ? "Recommended" : nil,
                         subtitle: "\(o.blurb) · \(formatBytes(o.sizeBytes))", lines: lines, accessory: accessory, width: width)
    }
}

// MARK: - 5. How VeloDive talks (text to speech)

/// VeloDive's voice: Kokoro, one download with a female (the default) and a male voice. Not
/// here yet: Download. Here: Play each one (with live lines while it talks) and pick one.
final class OnboardingSpeakingPage: OnboardingPage {
    private var installBar: (bar: NSProgressIndicator, caption: NSTextField)?
    /// Kept across rebuilds so the lines don't restart when the store changes.
    private let wave = WaveformView(height: 28)
    private var lastSample: String?

    override init(model: AppModel, width: CGFloat) {
        super.init(model: model, width: width)
        wave.level = { [weak self] in self?.model.voiceLevel ?? 0 }
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var pageTitle: String { "Pick VeloDive's voice" }
    override var pageSubtitle: String {
        "VeloDive says its questions, answers and results out loud in a natural voice, made on this Mac."
    }

    /// Ready: a voice is picked, or the voice is downloading (it's picked when it's done). A Mac
    /// that can't run it moves on without.
    static func ready(_ model: AppModel) -> Bool {
        let s = model.store
        return s.replyVoice != nil || s.modelInstalls[.kokoro]?.active == true || !s.naturalVoicePossible
    }
    override var primaryEnabled: Bool { OnboardingSpeakingPage.ready(model) }
    override var blockedHint: String? {
        guard !primaryEnabled else { return nil }
        return model.store.talkBackAvailable ? "Pick a voice to continue." : "Download VeloDive's voice to continue."
    }

    override func signature() -> String {
        let s = model.store
        let i = s.modelInstalls[.kokoro].map { "\($0.step)\($0.error ?? "")\($0.fraction != nil)" } ?? "-"
        return "\(s.replyVoice ?? "-")#\(s.talkBackAvailable)#\(s.sampleVoice ?? "-")#\(s.talking)#\(i)#\(s.naturalVoicePossible)"
    }

    override func refresh(force: Bool = false) {
        super.refresh(force: force)
        let s = model.store
        if let i = s.modelInstalls[.kokoro], let live = installBar {
            if let f = i.fraction { live.bar.doubleValue = f }
            if live.caption.stringValue != i.caption { live.caption.stringValue = i.caption }
            live.bar.setAccessibilityValueDescription(i.caption)
        }
        wave.mode = s.sampleVoice == nil ? .idle : (s.talking ? .playing : .loading)
        if s.sampleVoice != lastSample {
            if let v = s.sampleVoice { A11y.announce("Playing the \(v == ReplyVoice.male ? "male" : "female") voice") }
            lastSample = s.sampleVoice
        }
    }

    override func build() -> [NSView] {
        let s = model.store
        guard s.naturalVoicePossible else {
            let lacking = LocalModel.lacking ?? "Apple silicon"
            let needs = lacking == "Apple silicon" ? "a Mac with Apple silicon" : lacking
            let panel = GlassPanel()
            panel.setRows([Glass.row(symbol: "info.circle", title: "Talking back needs \(needs)",
                                     subtitle: "On this Mac, VeloDive shows its replies on screen instead.",
                                     accessory: nil, width: width)])
            return [panel]
        }
        guard s.talkBackAvailable else {
            let panel = GlassPanel()
            panel.setRows([installRow()])
            return [panel]
        }
        let panel = GlassPanel()
        panel.setRows([voiceRow(ReplyVoice.female, name: "Female", tag: "Default"),
                       voiceRow(ReplyVoice.male, name: "Male", tag: nil)])
        return [panel]
    }

    private func voiceRow(_ id: String, name: String, tag: String?) -> NSView {
        let s = model.store
        let playing = s.sampleVoice == id
        let play = GlassButton(playing ? "Stop" : "Play", style: .secondary, small: true) { [weak self] in
            guard let self = self else { return }
            if self.model.store.sampleVoice == id { self.model.stopSpeaking() } else { self.model.playVoiceSample(id) }
        }
        play.setAccessibilityLabel(playing ? "Stop the \(name.lowercased()) voice" : "Play the \(name.lowercased()) voice")
        let accessory: NSView
        if s.replyVoice == id {
            accessory = UI.hstack([play, Glass.done("In Use")], spacing: Space.m)
        } else {
            let use = GlassButton("Use", style: .secondary, small: true) { [weak self] in self?.model.useReplyVoice(id) }
            use.setAccessibilityLabel("Use the \(name.lowercased()) voice")
            accessory = UI.hstack([play, use], spacing: Space.s)
        }
        var lines: [NSView] = []
        var sub = "Kokoro · starts talking in about half a second"
        if playing {
            wave.removeFromSuperview()
            lines.append(UI.hstack([wave, UI.spacer()]))
            if !s.talking { sub = "Getting ready to speak…" }
        }
        return Glass.row(symbol: id == ReplyVoice.male ? "person.wave.2" : "person.wave.2.fill", title: name, tag: tag,
                         subtitle: sub, lines: lines, accessory: accessory, width: width)
    }

    private func installRow() -> NSView {
        let s = model.store
        let textWidth = width - Space.l * 2 - 34 - Space.m - 150 - Space.m
        var lines: [NSView] = []
        let accessory: NSView
        if let i = s.modelInstalls[.kokoro], i.active {
            let (v, bar, cap) = Glass.progress(fraction: i.fraction ?? 0, caption: i.caption, name: "VeloDive's voice", width: min(textWidth, 260))
            bar.isIndeterminate = i.fraction == nil
            if i.fraction == nil { bar.startAnimation(nil) }
            installBar = (bar, cap)
            lines.append(v)
            lines.append(Glass.note("It keeps downloading while you continue.", width: textWidth))
            let cancel = GlassButton("Cancel", style: .secondary, small: true) { [weak self] in self?.model.cancelLocalModelInstall(.kokoro) }
            cancel.setAccessibilityLabel("Cancel downloading VeloDive's voice")
            accessory = cancel
        } else {
            let failed = s.modelInstalls[.kokoro]?.error
            let b = GlassButton(failed != nil ? "Try Again" : "Download", style: .primary, small: true) { [weak self] in
                self?.model.installLocalModel(.kokoro)
            }
            b.setAccessibilityLabel("Download VeloDive's voice, about 290 megabytes, with the female and male voices")
            accessory = b
            if let e = failed {
                var why = e
                while why.hasSuffix(".") { why.removeLast() }
                lines.append(Glass.note("Didn't finish: \(why).", warning: true, width: textWidth))
            }
        }
        return Glass.row(symbol: "arrow.down.circle", title: "VeloDive's Voice",
                         subtitle: "Kokoro · female and male voices · \(LocalModel.kokoro.sizeText)\nMade on this Mac. Nothing you hear is sent anywhere.",
                         lines: lines, accessory: accessory, width: width)
    }
}

// MARK: - 5. Try it

final class ReadyPage: OnboardingPage {
    override init(model: AppModel, width: CGFloat) {
        super.init(model: model, width: width)
        pollsPermissions = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var pageTitle: String { "Try it now" }
    override var pageSubtitle: String { "VeloDive works from any app, in the background. Keep this window open and give it a go." }
    override var primaryTitle: String { "Start Using VeloDive" }

    /// The steps checked once more before setup ends: a download that failed after Continue, or
    /// a relaunch that stopped one, must not finish setup without a model or a voice.
    private var missing: OnboardingWindowController.Page? {
        let s = model.store
        let brain = s.planner != nil || s.vision != nil || s.pullBusy
            || s.modelInstalls[.glimmer]?.active == true || s.startingGlimmer
            || LocalModelsPage.kingletServes(s, model.settings)
        if !brain { return .setup }
        if !OnboardingPermissionsPage.missing(model).isEmpty { return .permissions }
        if !OnboardingVoicePage.ready(model) { return .voice }
        if !OnboardingSpeakingPage.ready(model) { return .speaking }
        return nil
    }
    override var primaryEnabled: Bool { missing == nil }
    override var blockedHint: String? {
        switch missing {
        case .setup?: return "No AI model is set up yet (a download may have stopped)."
        case .permissions?: return OnboardingPermissionsPage.hint(OnboardingPermissionsPage.missing(model))
        case .voice?: return "No listening model is ready yet."
        case .speaking?: return "VeloDive's voice isn't set up yet."
        default: return nil
        }
    }

    override func signature() -> String {
        let s = model.store
        let p = model.permissions
        let perms = [Permission.microphone, .accessibility, .screenRecording, .speechRecognition].map { "\(p.state($0).rawValue)" }.joined()
        let pull = s.pull.map { "\($0.tag)\($0.finished)\($0.error ?? "")" } ?? "-"
        return "\(s.talkKeyName)#\(s.lastHeard ?? "")#\(s.activeSpeech?.id ?? "")#\(s.engineState)#\(s.planner?.id ?? "")#\(s.vision?.id ?? "")#\(pull)#\(s.download?.option.id ?? "")#\(s.downloadError?.id ?? "")#\(perms)#\(s.replyVoice ?? "")"
    }

    override func build() -> [NSView] {
        let s = model.store
        if let step = missing {
            // Say what's missing and go straight there (Back would walk through every page).
            let title: String, text: String, button: String
            switch step {
            case .setup:
                title = "Set up an AI model first"
                text = (s.pull?.error ?? s.modelInstalls[.glimmer]?.error).map { "The download didn't finish: \($0)" } ?? "VeloDive has no model to plan with."
                button = "Go to Model Step"
            case .permissions:
                title = "Turn on the permissions first"
                text = "VeloDive needs the Microphone to hear you, Screen Recording to see your screen and Accessibility to use your Mac."
                button = "Go to Permissions"
            case .speaking:
                title = "Pick a voice first"
                text = s.modelInstalls[.kokoro]?.error.map { "The voice didn't finish downloading: \($0)" } ?? "VeloDive needs its voice to talk back to you."
                button = "Go to Voice Step"
            default:
                title = "Set up a listening model first"
                text = s.downloadError.map { "The download didn't finish: \($0.message)" } ?? "VeloDive needs it to understand what you say."
                button = "Go to Listening Step"
            }
            let go = GlassButton(button, style: .secondary, small: true) { [weak self] in self?.onGoTo?(step) }
            let panel = GlassPanel()
            panel.setRows([Glass.row(symbol: "exclamationmark.triangle.fill", title: title, subtitle: text, accessory: go, width: width)])
            return [panel]
        }
        let hold = UI.label("Hold", .title)
        hold.font = .systemFont(ofSize: 18, weight: .medium)
        let say = UI.label("and say “open Safari”", .title)
        say.font = .systemFont(ofSize: 18, weight: .medium)
        let line = UI.hstack([hold, KeycapView(s.talkKeyName), say], spacing: Space.s)

        let heard: NSView
        if let h = s.lastHeard, !h.isEmpty {
            heard = Rows.status("Heard “\(h)”")
        } else if s.voiceReady {
            heard = UI.label("Waiting for you to try…", .secondary)
        } else {
            heard = UI.label("Voice isn't ready yet. You can type commands with \(KeyCombo.commandPanel.display).", .secondary)
        }
        let top = UI.vstack([line, heard], spacing: Space.m, alignment: .centerX)
        let hero = GlassPanel()
        hero.setRows([paddedRow(centred(top), vertical: Space.xl)])

        let examples = GlassPanel()
        let brain = s.planner.map { $0.isCloud ? model.cloudName($0) : ModelNames.display($0, catalog: s.modelCatalog) }
        examples.setRows([
            example("“open youtube.com”", "Opens a website"),
            example("“new tab”, “scroll down”, “undo”", "Presses the keys for you"),
            example("“reply to this email saying I'm in”", brain.map { "Plans it with \($0)" } ?? "Needs a model that sees your screen"),
            example("\(KeyCombo.commandPanel.display)  ·  Esc Esc", "Type a command  ·  Stop VeloDive"),
        ])
        return [hero, gap(Space.s), examples]
    }

    private func example(_ phrase: String, _ what: String) -> NSView {
        let p = UI.label(phrase, .body)
        p.font = .systemFont(ofSize: 13.5)
        let w = UI.label(what, .secondary)
        w.font = .systemFont(ofSize: 12)
        w.alignment = .right
        return paddedRow(UI.hstack([p, UI.spacer(), w], spacing: Space.m), vertical: Space.m)
    }
}
