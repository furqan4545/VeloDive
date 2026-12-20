// The model list (Settings › Brain and the setup guide's Brain step). Settings starts with the
// two jobs — Planner (plans the steps, a big model) and Clicker (looks and clicks, a small fast
// model) — each with a pop-up of the installed models that can do it, so the user sees which
// model does what and switches either in one click (pop-up-buttons.md: one choice from a list).
// Then every model VeloDive offers, one row each — name and maker, "Good for: clicking/planning",
// what it's good at, its published scores, size and speed — and on the right what you can do:
// ✓ Clicking / Planning, Use for Clicking / Use for Planning (a small menu offers the other job),
// or Download & Use (which gives it the job it is good for). A download shows a
// determinate bar with "1.2 of 3.3 GB · 45%" and Cancel in its own row; a failed one says why,
// with Try Again. When a download finishes VeloDive switches to it and says "Now using …". Under
// each installed model: its runs on this Mac per job ("As clicker: 12 runs · 10 worked ·
// 1.4 s/step"), so models can be compared on real requests.
// Below: other models already on this Mac (any local server), which can be used the same way.
//
// Vision comes from the server's capability data, never from a name. Downloads go through
// Ollama; with Ollama stopped or missing, the one next step is shown above the list.

import AppKit
import VeloDiveShared

final class BrainModelsSection: SectionView {
    /// Settings shows the "look at the screen" switch; onboarding keeps it simple.
    var showVisionSwitch = false
    /// Settings shows the Planner / Clicker pop-ups at the top; onboarding keeps it simple.
    var showRoles = false
    /// Targets of the role buttons and pop-ups built last (AppKit holds targets weakly).
    private var targets: [ActionTarget] = []

    /// The download in progress, updated in place (smooth, and Cancel stays under the pointer).
    private weak var liveBar: NSProgressIndicator?
    private weak var liveCaption: NSTextField?

    override func signature() -> String {
        let s = model.store
        let models = s.llmReport?.models.map { $0.id + ($0.vision ? "v" : "") + "\($0.loaded ?? false)" }.joined(separator: "|") ?? ""
        let servers = s.llmReport?.servers.map { "\($0.kind)\($0.running)\($0.installedAppPath ?? "")" }.joined() ?? ""
        // Fraction and status text are updated in place (refresh below), not by a rebuild.
        let pull = s.pull.map { "\($0.tag)\($0.finished)\($0.error ?? "")\($0.fraction > 0)" } ?? "-"
        let stats = s.modelStats.keys.sorted().map { k in s.modelStats[k].map { "\(k)\($0.runs)\($0.worked)\($0.steps)" } ?? "" }.joined()
            + s.roleStats.keys.sorted().map { k in s.roleStats[k].map { "\(k)\($0.runs)\($0.worked)\($0.steps)" } ?? "" }.joined()
        let catalog = s.modelCatalog.map { $0.id }.joined(separator: ",")
        let cloud = CloudProvider.allCases.map { p -> String in
            guard let st = model.cloudStatus(p) else { return "-" }
            return "\(st.connected)\(st.account ?? "")\(st.remembered ?? "")\(st.models.map { $0.id }.joined(separator: ","))"
        }.joined(separator: "|") + "\(s.cloudBusy?.rawValue ?? "")\(s.cloudErrors.map { $0.key.rawValue + $0.value }.sorted().joined())"
        return "\(s.llmScan)#\(models)#\(servers)#\(s.planner?.id ?? "")#\(s.vision?.id ?? "")#\(pull)#\(s.startingOllama)"
            + "#\(model.settings.useVisionFallback)#\(catalog)#\(stats)#\(s.switchNote ?? "")#\(cloud)"
    }

    override func refresh(force: Bool = false) {
        super.refresh(force: force)
        updateLiveProgress()
    }

    private func updateLiveProgress() {
        guard let p = model.store.pull, p.active else { return }
        liveBar?.doubleValue = max(0, min(1, p.fraction))
        if liveCaption?.stringValue != p.caption { liveCaption?.stringValue = p.caption }
        liveBar?.setAccessibilityValueDescription(p.caption)
    }

    override func build() -> [NSView] {
        let s = model.store
        var views: [NSView] = []
        targets = []
        if showRoles, let report = s.llmReport, !report.models.isEmpty {
            views.append(Rows.heading("Who Does What"))
            let g = GroupBox()
            g.setRows([roleRow(.planner), roleRow(.clicker)])
            views.append(g)
            views.append(gap(Space.s))
        }
        if showRoles { views += onlineSection(); views.append(gap(Space.s)) }
        let rescan = ClosureButton(title: "Look Again") { [weak self] in self?.model.rescanLLMs() }
        rescan.isEnabled = s.llmScan != .scanning
        rescan.controlSize = .small
        rescan.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        rescan.toolTip = "Checks Ollama, LM Studio, llama.cpp and Jan again."
        views.append(UI.hstack([Rows.heading("Models"), UI.spacer(), rescan]))

        guard let report = s.llmReport else {
            let g = GroupBox()
            g.setRows([paddedRow(Rows.busy("Looking for Ollama, LM Studio, llama.cpp and Jan…"))])
            views.append(g)
            return views
        }

        if let note = s.switchNote { views.append(Rows.status(note)) }
        if let next = ollamaStep(report) { views.append(next); views.append(gap(Space.xs)) }

        let catalog = GroupBox()
        catalog.setRows(s.modelCatalog.map { catalogRow($0, report) })
        views.append(catalog)
        views.append(UI.wrapping("Clicks right: how often it hits the right spot on a screen (ScreenSpot-Pro). Finishes tasks: how often it completes a whole task (OSWorld-Verified). Both are published scores out of 100; your runs are counted on this Mac.",
                                 .secondary, width: width))

        let others = report.models.filter { m in !m.isCloud && !s.modelCatalog.contains { $0.matches(m) } }
        if !others.isEmpty {
            views.append(gap(Space.s))
            views.append(Rows.heading("Also on This Mac"))
            let g = GroupBox()
            g.setRows(others.map { installedRow($0) })
            views.append(g)
        }

        if showVisionSwitch {
            let box = NSButton(checkboxWithTitle: "Look at the screen when an app doesn't describe its buttons",
                               target: self, action: #selector(toggleVision(_:)))
            box.state = model.settings.useVisionFallback ? .on : .off
            views.append(gap(Space.s))
            views.append(UI.hstack([box, UI.spacer()]))
            views.append(UI.wrapping("Uses the model that can see the screen. Slower, and only when the accessibility list is nearly empty — in games, canvases and some web apps.",
                                     .secondary, width: width))
        }
        #if arch(x86_64)
        views.append(UI.wrapping("On Intel Macs, local models run on the CPU and are slow, and Ollama needs macOS 14 or later. VeloDive still works through accessibility and instant commands.",
                                 .secondary, width: width))
        #endif
        return views
    }

    @objc private func toggleVision(_ sender: NSButton) {
        model.settings.useVisionFallback = sender.state == .on
    }

    // MARK: - Rows

    /// Text column width inside a row: the row padding and the icon come off the section width.
    private var textWidth: CGFloat { width - Space.m * 2 - (20 + Space.m) }

    /// The jobs this model has right now, in words: "Planning & Clicking" / "Planning" / "Clicking".
    private func jobs(_ m: LLMModelInfo) -> String? {
        let plans = model.store.planner?.id == m.id
        let clicks = model.store.vision?.id == m.id
        if plans && clicks { return "Planning & Clicking" }
        if plans { return "Planning" }
        if clicks { return "Clicking" }
        return nil
    }

    /// ✓ the job(s) it has, when it has the job it's good for; else Use for <that job>, with a
    /// small menu for the other job (a model that can't see can only plan).
    private func accessory(for m: LLMModelInfo, name: String) -> NSView {
        let good = ModelRoles.goodFor(m)
        if model.store.model(for: good)?.id == m.id, let j = jobs(m) { return Rows.status(j) }
        if !m.vision {
            let b = ClosureButton(title: ModelRole.planner.useTitle) { [weak self] in self?.model.useModel(m, for: .planner) }
            b.setAccessibilityLabel("Use \(name) for planning")
            return b
        }
        return roleButton(primary: good, name: name, holdsOther: model.store.model(for: good.other)?.id == m.id) { [weak self] role in
            self?.model.useModel(m, for: role)
        }
    }

    /// "Use for Clicking" with a small menu holding "Use for Planning" (or the other way round).
    /// macOS 13+: a split combo button; earlier: a pull-down button with both choices.
    private func roleButton(primary: ModelRole, name: String, holdsOther: Bool, use: @escaping (ModelRole) -> Void) -> NSView {
        let target = ActionTarget()
        targets.append(target)
        target.run = { tag in use(tag == 1 ? primary.other : primary) }
        let otherItem = NSMenuItem(title: primary.other.useTitle, action: #selector(ActionTarget.menuChose(_:)), keyEquivalent: "")
        otherItem.target = target
        otherItem.tag = 1
        otherItem.state = holdsOther ? .on : .off
        if #available(macOS 13.0, *) {
            let menu = NSMenu()
            menu.addItem(otherItem)
            let b = NSComboButton(title: primary.useTitle, menu: menu, target: target, action: #selector(ActionTarget.pressed(_:)))
            b.style = .split
            b.translatesAutoresizingMaskIntoConstraints = false
            b.setAccessibilityLabel("Use \(name) for \(primary.gerund)")
            b.setAccessibilityHelp("The menu can make it the \(primary.other.title.lowercased()) instead.")
            return b
        }
        let b = NSPopUpButton(frame: .zero, pullsDown: true)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.addItem(withTitle: primary.useTitle)              // a pull-down's title item
        let mainItem = NSMenuItem(title: primary.useTitle, action: #selector(ActionTarget.menuChose(_:)), keyEquivalent: "")
        mainItem.target = target
        mainItem.tag = 0
        b.menu?.addItem(mainItem)
        b.menu?.addItem(otherItem)
        b.setAccessibilityLabel("Use \(name) for \(primary.gerund) or \(primary.other.gerund)")
        return b
    }

    /// Its runs on this Mac per job; before any job was counted, the old "Your runs" line.
    private func statLines(_ m: LLMModelInfo) -> [NSView] {
        let s = model.store
        let lines = ModelRole.allCases.compactMap { role -> NSView? in
            let st = s.roleStats(for: m, role: role)
            return st.runs > 0 ? line(st.roleLine(role), digits: true) : nil
        }
        return lines.isEmpty ? [line(s.stats(for: m).line, digits: true)] : lines
    }

    // MARK: - Who does what

    /// [icon] Planner / Plans the steps (big model) ……… [pop-up of the models that can]
    private func roleRow(_ role: ModelRole) -> NSView {
        let s = model.store
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.translatesAutoresizingMaskIntoConstraints = false
        let target = ActionTarget()
        targets.append(target)
        let candidates = s.candidates(for: role)
        let current = s.model(for: role)
        for (i, m) in candidates.enumerated() {
            var title = ModelNames.display(m, catalog: s.modelCatalog)
            if ModelRoles.goodFor(m) != role && !m.isCloud { title += role == .planner ? " (small)" : " (big, slower)" }
            popup.addItem(withTitle: title)
            popup.lastItem?.tag = i
            popup.lastItem?.representedObject = m.id
            if !m.vision { popup.lastItem?.toolTip = "Can't see the screen: plans from the app's accessibility list only." }
        }
        if candidates.isEmpty {
            popup.addItem(withTitle: role == .clicker ? "No model that can see" : "No models")
            popup.isEnabled = false
        } else if let c = current, let i = candidates.firstIndex(where: { $0.id == c.id }) {
            popup.selectItem(at: i)
        } else {
            popup.addItem(withTitle: "None")
            popup.selectItem(at: popup.numberOfItems - 1)
        }
        target.run = { [weak self, weak popup] _ in
            guard let self = self, let id = popup?.selectedItem?.representedObject as? String,
                  let m = self.model.store.llmReport?.models.first(where: { $0.id == id }) else { return }
            self.model.useModel(m, for: role)
        }
        popup.target = target
        popup.action = #selector(ActionTarget.pressed(_:))
        popup.setAccessibilityLabel("\(role.title): \(role.blurb)")
        // Both pop-ups the same width, so the two choices line up as one column.
        popup.widthAnchor.constraint(equalToConstant: BrainModelsSection.rolePopupWidth).isActive = true
        let icon = UI.symbol(role == .planner ? .brain : .eye, size: 16, tint: .secondaryLabelColor)
        return Rows.make(icon: icon, title: role.title, subtitle: role.blurb, accessory: popup,
                         textWidth: rowTextWidth(accessoryWidth: BrainModelsSection.rolePopupWidth))
    }

    static let rolePopupWidth: CGFloat = 220

    private func catalogRow(_ c: ModelChoice, _ report: LLMScanReport) -> NSView {
        let s = model.store
        let installed = s.installed(c)
        let pull = s.pull.flatMap { ModelNames.sameTag($0.tag, c.ollamaTag) ? $0 : nil }

        var lines: [NSView] = [line(c.maker + " · " + c.goodAt), line(c.statLine, digits: true)]
        let accessory: NSView
        if let p = pull, p.active {
            lines.append(progress(p, name: c.name))
            let cancel = ClosureButton(title: "Cancel") { [weak self] in self?.model.cancelPull() }
            cancel.setAccessibilityLabel("Cancel downloading \(c.name)")
            accessory = cancel
        } else if let p = pull, p.finished {
            accessory = Rows.busy("Switching…")
        } else if let m = installed {
            lines += statLines(m)
            accessory = self.accessory(for: m, name: c.name)
        } else {
            let ready = ollamaRunning(report)
            let title = pull?.error != nil ? "Try Again" : "Download & Use"
            let good = ModelRoles.goodFor(c)
            let b = ClosureButton(title: title) { [weak self] in self?.model.downloadAndUse(c, for: good) }
            b.isEnabled = ready && s.pull?.active != true
            b.setAccessibilityLabel("Download \(c.name), \(ModelNames.size(c.sizeBytes)), and use it for \(good.gerund)")
            if !ready { b.toolTip = "Downloads need Ollama running." }
            else if s.pull?.active == true { b.toolTip = "One download at a time — this one can start when the other finishes." }
            accessory = b
            if let err = pull?.error { lines.append(problem("Didn't download: \(err)")) }
        }
        let icon: Glyph = installed != nil ? .brain : .download
        let good = installed.map { ModelRoles.goodFor($0) } ?? ModelRoles.goodFor(c)
        return row(icon: icon, title: c.name, tag: Rows.tag(good.goodFor), lines: lines, accessory: accessory, label: c.name)
    }

    private func installedRow(_ m: LLMModelInfo) -> NSView {
        var details: [String] = [BrainModelsSection.serverName(m.server)]
        if let p = m.parameterSize, !p.isEmpty { details.append(p) }
        if let size = m.sizeBytes, size > 0 { details.append(ModelNames.size(size)) }
        if m.loaded == true { details.append("loaded") }
        details.append(m.vision ? "can see the screen" : "can't see the screen")
        let name = ModelNames.display(m, catalog: model.store.modelCatalog)
        return row(icon: .brain, title: name, tag: Rows.tag(ModelRoles.goodFor(m).goodFor),
                   lines: [line(details.joined(separator: " · "))] + statLines(m),
                   accessory: accessory(for: m, name: name), label: name)
    }

    /// [icon] [title  tag ………… accessory]
    ///        [line]
    ///        [line] …
    /// The action sits on the title line (like a table's last column), so the lines under it
    /// get the full width and the scores never wrap.
    private func row(icon: Glyph, title: String, tag: NSView?, lines: [NSView], accessory: NSView,
                     label: String) -> NSView {
        let t = UI.label(title, .body)
        t.font = .systemFont(ofSize: 13, weight: .semibold)
        var head: [NSView] = [t]
        if let tag = tag { head.append(tag) }
        head.append(UI.spacer())
        head.append(accessory)
        accessory.setContentHuggingPriority(.required, for: .horizontal)
        accessory.setContentCompressionResistancePriority(.required, for: .horizontal)
        let headLine = UI.hstack(head, spacing: Space.s, alignment: .centerY)
        // Every row's first line has the height of a button, whatever its accessory is.
        headLine.heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true

        let text = UI.vstack([], spacing: 2, alignment: .leading)
        text.addFullWidth(headLine)
        for l in lines { text.addArrangedSubview(l) }
        text.setCustomSpacing(Space.xs, after: headLine)
        text.widthAnchor.constraint(equalToConstant: textWidth).isActive = true

        let glyph = UI.symbol(icon, size: 16, tint: .secondaryLabelColor)
        // The icon lines up with the title, not the middle of a tall row.
        let iconBox = NSView()
        iconBox.translatesAutoresizingMaskIntoConstraints = false
        iconBox.addSubview(glyph)
        NSLayoutConstraint.activate([
            iconBox.widthAnchor.constraint(equalToConstant: 20),
            glyph.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
        ])
        let content = UI.hstack([iconBox, text], spacing: Space.m, alignment: .top)
        // Only now do the glyph and the title line share an ancestor (activating earlier throws).
        NSLayoutConstraint.activate([
            iconBox.heightAnchor.constraint(equalTo: content.heightAnchor),
            glyph.centerYAnchor.constraint(equalTo: headLine.centerYAnchor),
        ])
        let wrapped = paddedRow(content)
        wrapped.setAccessibilityElement(false)
        return wrapped
    }

    /// One secondary line (11 pt). `digits`: tabular figures, so numbers line up row to row.
    private func line(_ text: String, digits: Bool = false) -> NSTextField {
        let l = UI.wrapping(text, .secondary, width: textWidth)
        if digits { l.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular) }
        return l
    }

    /// A plain sentence with a warning symbol (shape and words, not colour alone).
    private func problem(_ text: String) -> NSView {
        let icon = UI.symbol(.warning, size: 12, tint: Palette.warning)
        let l = UI.wrapping(text, .secondary, width: textWidth - 20)
        l.textColor = .labelColor
        let s = UI.hstack([icon, l], spacing: Space.xs, alignment: .top)
        return s
    }

    /// Determinate bar + "1.2 of 3.3 GB · 45%", kept for in-place updates.
    private func progress(_ p: ModelStore.Pull, name: String) -> NSView {
        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.doubleValue = max(0, min(1, p.fraction))
        bar.controlSize = .small
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.widthAnchor.constraint(equalToConstant: min(textWidth, 320)).isActive = true
        bar.setAccessibilityLabel("Downloading \(name)")
        bar.setAccessibilityValueDescription(p.caption)
        let caption = UI.label(p.caption, .secondary)
        caption.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        caption.setAccessibilityElement(false)   // the bar reads it out
        liveBar = bar
        liveCaption = caption
        // The small bar's frame already carries air above and below its track.
        return UI.vstack([bar, caption], spacing: 0)
    }

    // MARK: - Ollama: the one next step above the list

    private func ollamaRunning(_ report: LLMScanReport) -> Bool {
        return report.servers.contains { $0.kind == .ollama && $0.running }
    }

    private func ollamaStep(_ report: LLMScanReport) -> NSView? {
        if ollamaRunning(report) { return nil }
        let s = model.store
        let ollama = report.servers.first { $0.kind == .ollama }
        let modern = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0))
        let textWidth = rowTextWidth(accessoryWidth: 130)
        let g = GroupBox()
        if !modern {
            g.setRows([Rows.make(icon: UI.symbol(.info, size: 16, tint: .secondaryLabelColor),
                                 title: "Downloads need macOS 14 or later",
                                 subtitle: "VeloDive downloads models with Ollama, which needs macOS 14. Models from LM Studio, llama.cpp or Jan still work.",
                                 textWidth: width - Space.m * 2 - 22 - Space.m)])
            return g
        }
        if let path = ollama?.installedAppPath, !path.isEmpty {
            let accessory: NSView = s.startingOllama
                ? Rows.busy("Starting…")
                : ClosureButton(title: "Start Ollama") { [weak self] in self?.model.startOllama() }
            g.setRows([Rows.make(icon: UI.symbol(.brain, size: 16, tint: .secondaryLabelColor),
                                 title: "Ollama is installed but not running",
                                 subtitle: "Start it to download and use the models below.",
                                 accessory: accessory, textWidth: textWidth)])
            return g
        }
        let link = LinkButton(title: "Get Ollama", url: URL(string: "https://ollama.com")!)
        g.setRows([Rows.make(icon: UI.symbol(.download, size: 16, tint: .secondaryLabelColor),
                             title: "Downloads need Ollama",
                             subtitle: "A free app that runs models on this Mac. Simple commands like “open Safari” work without it.",
                             accessory: link, textWidth: textWidth)])
        return g
    }

    static func serverName(_ k: LLMServerKind) -> String {
        switch k {
        case .ollama: return "Ollama"
        case .lmStudio: return "LM Studio"
        case .llamaCpp: return "llama.cpp"
        case .jan: return "Jan"
        case .mlx: return "MLX"
        case .openAICompatible: return "Local server"
        case .anthropic: return "Claude"
        case .openAI: return "OpenAI"
        case .chatGPT: return "ChatGPT"
        }
    }

    // MARK: - Online models (Claude, OpenAI, ChatGPT plan)

    /// One row per way in: ChatGPT (your plan), OpenAI (an API key), Claude (an API key). The main
    /// action sits on the title line; Sign Out / Remove under it once connected.
    private func onlineSection() -> [NSView] {
        var views: [NSView] = [Rows.heading("Online Models")]
        let g = GroupBox()
        g.setRows(CloudProvider.allCases.compactMap { onlineRow($0) })
        views.append(g)
        views.append(UI.wrapping("With an online model, each step's screenshot and your words go to OpenAI or Anthropic. Local models keep everything on this Mac.",
                                 .secondary, width: width))
        return views
    }

    private func onlineRow(_ p: CloudProvider) -> NSView? {
        guard let status = model.cloudStatus(p) else { return nil }
        let s = model.store
        var lines: [NSView] = []
        let accessory: NSView
        let inUse = status.models.contains { $0.id == s.planner?.id || $0.id == s.vision?.id }

        switch p {
        case .chatGPT:
            lines.append(line(status.connected
                ? "Signed in\(status.account.map { " as \($0)" } ?? "") · uses your ChatGPT plan"
                : "Uses your own ChatGPT plan, no API key."
                  + (status.remembered.map { " Last used with \($0)." } ?? "")))
        case .openAI:
            lines.append(line(status.connected
                ? "API \(status.account ?? "key") · billed to your OpenAI account"
                : "Billed to your OpenAI account. Get a key at platform.openai.com."))
        case .claude:
            lines.append(line(status.connected
                ? "API \(status.account ?? "key") · billed to your Claude Console account"
                : "Billed to your Claude Console account. Get a key at platform.claude.com."))
            if !status.connected {
                lines.append(line("Claude Pro and Max sign-in only works in Anthropic's own apps. Max, Ultra and Team plans include monthly API credits you can claim on claude.ai."))
            }
        }
        if status.connected, let m = status.models.first(where: { $0.id == s.planner?.id }) ?? status.defaultModel {
            lines.append(line("Model: " + model.cloudName(m)))
        }
        if let err = s.cloudErrors[p] { lines.append(problem(err)) }

        if s.cloudBusy == p {
            let waiting = status.connected ? "Listing models…" : (p == .chatGPT ? "Waiting for your browser…" : "Checking the key…")
            let cancel = ClosureButton(title: "Cancel") { [weak self] in self?.model.cancelCloudConnect() }
            cancel.setAccessibilityLabel("Stop connecting \(p.title)")
            accessory = UI.hstack([Rows.busy(waiting), cancel], spacing: Space.s, alignment: .centerY)
        } else if status.connected {
            let main: NSView
            if inUse {
                main = Rows.status("In Use")
            } else {
                let use = ClosureButton(title: "Use \(p.title)") { [weak self] in self?.model.useCloud(p) }
                use.isEnabled = s.cloudBusy == nil
                use.setAccessibilityLabel("Use \(p.title) for planning and clicking")
                main = use
            }
            let remove = ClosureButton(title: p == .chatGPT ? "Sign Out" : "Remove Key") { [weak self] in self?.model.disconnectCloud(p) }
            remove.controlSize = .small
            remove.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            remove.isEnabled = s.cloudBusy == nil
            remove.setAccessibilityLabel(p == .chatGPT ? "Sign out of ChatGPT" : "Remove the \(p.title) API key")
            accessory = UI.hstack([remove, main], spacing: Space.s, alignment: .centerY)
        } else {
            let title = p == .chatGPT ? "Sign in with ChatGPT" : "Add API Key…"
            let b = ClosureButton(title: title) { [weak self] in
                guard let self = self else { return }
                if p == .chatGPT { self.model.connectChatGPT(differentAccount: false) } else { self.model.askForCloudKey(p) }
            }
            b.isEnabled = s.cloudBusy == nil
            b.setAccessibilityLabel(p == .chatGPT ? "Sign in with ChatGPT in your browser" : "Add a \(p.title) API key")
            if p == .chatGPT, let who = status.remembered {
                // The last account is offered first; this one sets VeloDive up for another.
                let other = ClosureButton(title: "Use Another Account") { [weak self] in
                    self?.model.connectChatGPT(differentAccount: true)
                }
                other.controlSize = .small
                other.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                other.isEnabled = s.cloudBusy == nil
                other.setAccessibilityLabel("Sign in with a different ChatGPT account than \(who)")
                accessory = UI.hstack([other, b], spacing: Space.s, alignment: .centerY)
            } else {
                accessory = b
            }
        }
        let title = p == .openAI ? "OpenAI API" : p.title
        return row(icon: status.connected ? .check : .brain, title: title, tag: nil, lines: lines,
                   accessory: accessory, label: title)
    }
}

/// Target for the role buttons, menus and pop-ups (closures; AppKit holds targets weakly, so
/// the section keeps these). `run` gets the sender's tag (0 = the main choice, 1 = the other).
final class ActionTarget: NSObject {
    var run: ((Int) -> Void)?
    @objc func pressed(_ sender: Any?) { run?(0) }
    @objc func menuChose(_ sender: NSMenuItem) { run?(sender.tag) }
}
