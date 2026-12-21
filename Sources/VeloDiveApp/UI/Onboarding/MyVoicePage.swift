// Only Listen to My Voice, as a setup step (optional) and in Settings › Hands-Free (21 Dec 2026,
// the user: "train model on text, and show proper animation of text being read, and progress
// bar of training"). Off by default; Continue always works.
//
// Turned on: three sentences to read out. While the mic records, the listening model
// transcribes the reading so far about twice a second, and a sky highlight follows the words
// actually said (lined up with the sentences, so a skipped or repeated word doesn't lose it).
// Between those updates it eases ahead while the person is speaking, at reading pace, at most
// two words past what was heard. "Speaking" is judged against the room's own background noise,
// not a fixed loudness, so a quiet built-in mic works. A bar fills as the words are read. At
// the end (the last word, then a short quiet) it stops by itself; "Done Reading" stops it early.
// Then a second bar shows the voiceprint being learned, piece by piece, then "Learned".
// Reduce Motion: the words still change colour; nothing slides.
//
// The voice engine is a one-time download (VoicePackSetup.swift, 22 Dec 2026): until it is on this
// Mac the switch says how big it is, and once it is turned on a Voice Engine card shows the
// download (bar, "12 MB of 45 MB", Cancel), or why it stopped with Try Again. Teaching starts once
// the engine is in; everything else keeps working meanwhile.

import AppKit
import QuartzCore
import VeloDiveShared

final class OnboardingMyVoicePage: OnboardingPage {
    static let sentences = [
        "Open YouTube and play some calm music while I work on my project.",
        "Search for the weather in Dubai tomorrow and tell me if it will rain.",
        "Scroll down a little, then open the second link and read it to me.",
    ]
    private static let wordsPerSecond = 2.6

    private let reader: ReadAlongView
    private let wave = WaveformView(height: 24, count: 28)
    private let readBar = NSProgressIndicator()
    private var timer: Timer?
    private var voiced: Double = 0
    private var quiet: Double = 0
    /// The room's background level (it rises slowly, drops at once), and the highlight's place.
    private var floor: Float = 0.3
    private var shown: Double = 0

    override init(model: AppModel, width: CGFloat) {
        reader = ReadAlongView(sentences: OnboardingMyVoicePage.sentences, width: width - Space.xl * 2)
        super.init(model: model, width: width)
        // The waveform shows the voice above the room's noise, a little lifted, so a quiet mic
        // still moves it.
        wave.level = { [weak self] in
            guard let self = self else { return 0 }
            return min(1, max(0, (self.model.teachLevel - self.floor) * 2.4))
        }
        readBar.style = .bar
        readBar.isIndeterminate = false
        readBar.minValue = 0; readBar.maxValue = 1
        readBar.translatesAutoresizingMaskIntoConstraints = false
        readBar.setAccessibilityLabel("How much of your voice VeloDive has heard")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    deinit { timer?.invalidate() }

    override var pageTitle: String { "Only listen to your voice?" }
    override var pageSubtitle: String {
        "Optional. In hands-free mode VeloDive then ignores other voices: YouTube, the TV, people nearby."
    }

    override func signature() -> String {
        let st = model.settings, s = model.store
        return "\(st.voiceOnlyMine)#\(st.voicePrint != nil)#\(st.voicePrintCount)#\(s.voiceTeaching)#\(s.voiceNote ?? "")#\(s.voiceTrainProgress != nil)#\(s.voicePack.key)"
    }

    override func refresh(force: Bool = false) {
        super.refresh(force: force)
        if let p = model.store.voiceTrainProgress { trainBar?.doubleValue = p }
        let pack = model.store.voicePack
        if pack.phase == .downloading {
            packBar?.doubleValue = pack.fraction
            let cap = OnboardingMyVoicePage.packCaption(pack)
            if packCaption?.stringValue != cap { packCaption?.stringValue = cap }
            packBar?.setAccessibilityValueDescription(cap)
        }
        if model.store.voiceTeaching, timer == nil { reader.setSpoken(0) }
        updateTimer()
    }

    private weak var trainBar: NSProgressIndicator?
    private weak var packBar: NSProgressIndicator?
    private weak var packCaption: NSTextField?

    /// "12 MB of 45 MB" while the voice engine downloads.
    static func packCaption(_ p: ModelStore.VoicePackState) -> String {
        "\(formatBytes(p.received)) of \(formatBytes(p.total))"
    }

    override func build() -> [NSView] {
        let st = model.settings, s = model.store
        var subtitle = "Your voiceprint stays on this Mac."
        // Off: the size of the download turning it on brings (on, the Voice Engine card says it).
        switch s.voicePack.phase {
        case .ready, .unavailable: break
        default: if s.voicePack.total > 0 && !st.voiceOnlyMine { subtitle += " Needs a \(formatBytes(s.voicePack.total)) download." }
        }
        if !showsPrimaryInline { subtitle += " You can change this anytime in Settings › Hands-Free." }
        var unavailable = false
        if case .unavailable = s.voicePack.phase { unavailable = true }
        let toggle = SettingsUI.switchRow(
            symbol: "person.wave.2.fill", title: "Only Listen to My Voice", subtitle: subtitle,
            isOn: st.voiceOnlyMine, enabled: !(unavailable && !st.voiceOnlyMine), width: width) { [weak self] on in
                guard let self = self else { return }
                self.model.settings.voiceOnlyMine = on   // on: the controller fetches the voice engine if needed
                if !on, self.model.store.voiceTeaching { self.model.finishTeachingVoice() }
                self.refresh(force: true)
            }
        var views: [NSView] = [GlassPanel.with([toggle])]
        if unavailable && !st.voiceOnlyMine, case .unavailable(let why) = s.voicePack.phase {
            views.append(gap(Space.s))
            views.append(Glass.note(why, width: width))
        }
        guard st.voiceOnlyMine else { return views }
        views.append(gap(Space.m))

        if !s.voicePack.isReady {
            views.append(engineCard())
        } else if s.voiceTeaching {
            views.append(SettingsUI.heading("Read This Out Loud"))
            views.append(readingCard())
        } else if let p = s.voiceTrainProgress {
            views.append(SettingsUI.heading("Learning Your Voice"))
            views.append(learningCard(p))
        } else if st.voicePrint != nil {
            views.append(SettingsUI.heading("Your Voice"))
            views.append(learnedCard())
        } else {
            views.append(SettingsUI.heading("Teach VeloDive Your Voice"))
            views.append(startCard())
        }
        return views
    }

    // MARK: - Cards

    /// The one-time download of the voice engine: Download, the bar and Cancel, or Try Again.
    private func engineCard() -> NSView {
        let p = model.store.voicePack
        let textWidth = width - Space.l * 2 - 34 - Space.m - 150 - Space.m
        let size = formatBytes(p.total)
        var subtitle = "A one-time \(size) download that lets VeloDive tell your voice from others. VeloDive keeps working while it downloads."
        var lines: [NSView] = []
        var accessory: NSView?
        switch p.phase {
        case .downloading, .installing:
            let installing = p.phase == .installing
            let caption = installing ? "Checking the download…" : OnboardingMyVoicePage.packCaption(p)
            let (v, bar, cap) = Glass.progress(fraction: installing ? 1 : p.fraction, caption: caption,
                                               name: "the voice engine", width: min(textWidth, 260))
            packBar = bar
            packCaption = cap
            lines.append(v)
            let cancel = GlassButton("Cancel", style: .secondary, small: true) { [weak self] in self?.model.cancelVoicePackDownload() }
            cancel.isEnabled = !installing
            cancel.setAccessibilityLabel("Cancel downloading the voice engine")
            accessory = cancel
        case .failed(let why):
            lines.append(Glass.note("Didn't finish: \(why)", warning: true, width: textWidth))
            let again = GlassButton("Try Again", style: .primary, small: true) { [weak self] in self?.model.downloadVoicePack() }
            again.setAccessibilityLabel("Try downloading the voice engine again, \(size)")
            accessory = again
        case .unavailable(let why):
            subtitle = why
        case .needed, .ready:
            let download = GlassButton("Download", style: .primary, small: true) { [weak self] in self?.model.downloadVoicePack() }
            download.setAccessibilityLabel("Download the voice engine, \(size)")
            accessory = download
        }
        return GlassPanel.with([Glass.row(symbol: "arrow.down.circle", title: "Voice Engine", subtitle: subtitle,
                                          lines: lines, accessory: accessory, width: width)])
    }

    private func startCard() -> NSView {
        reader.reset()
        reader.removeFromSuperview()
        let start = GlassButton("Start Reading", style: .primary) { [weak self] in self?.startReading() }
        start.setAccessibilityHelp("Starts the microphone. Read the three sentences out loud.")
        var lines: [NSView] = [reader, gap(Space.s)]
        if let note = model.store.voiceNote { lines.append(Glass.note(note, warning: true, width: width - Space.xl)) }
        lines.append(UI.hstack([note("Read at your normal pace, in your normal voice. About 15 seconds."), UI.spacer(), start],
                               spacing: Space.m, alignment: .centerY))
        return card(lines)
    }

    private func readingCard() -> NSView {
        reader.removeFromSuperview()
        wave.removeFromSuperview()
        readBar.removeFromSuperview()
        readBar.doubleValue = min(1, shown / Double(reader.wordCount))
        let done = GlassButton("Done Reading", style: .secondary, small: true) { [weak self] in self?.model.finishTeachingVoice() }
        let row = UI.hstack([wave, UI.spacer(), done], spacing: Space.m, alignment: .centerY)
        let bar = UI.vstack([readBar, note("Listening… the highlight follows your voice.")], spacing: Space.xs, alignment: .leading)
        readBar.widthAnchor.constraint(equalToConstant: width - Space.xl * 2).isActive = true
        return card([reader, gap(Space.s), row, bar])
    }

    private func learningCard(_ p: Double) -> NSView {
        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0; bar.maxValue = 1
        bar.doubleValue = p
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.widthAnchor.constraint(equalToConstant: width - Space.xl * 2).isActive = true
        bar.setAccessibilityLabel("Learning your voice")
        trainBar = bar
        let head = Glass.row(symbol: "waveform.badge.mic", title: "Learning your voice…",
                             subtitle: "Making your voiceprint from what you read. It stays on this Mac.", accessory: nil, width: width)
        let wrap = UI.vstack([head, padded(bar)], spacing: 0, alignment: .leading)
        return GlassPanel.with([wrap])
    }

    private func learnedCard() -> NSView {
        let st = model.settings
        let n = st.voicePrintCount
        let when = st.voicePrintDate.map { " on " + DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .none) } ?? ""
        let again = SettingsUI.button("Teach Again") { [weak self] in self?.startReading() }
        let forget = SettingsUI.button("Forget") { [weak self] in self?.model.forgetVoice() }
        let row = Glass.row(symbol: "checkmark.seal.fill", title: "Learned",
                            subtitle: "From \(n) \(n == 1 ? "piece" : "pieces") of your voice\(when). Hands-free now acts only when it's you.",
                            accessory: UI.hstack([again, forget], spacing: Space.s), width: width)
        return GlassPanel.with([row])
    }

    private func card(_ lines: [NSView]) -> NSView {
        let stack = UI.vstack([], spacing: Space.s, alignment: .leading)
        for l in lines { stack.addFullWidth(l) }
        let panel = GlassPanel()
        panel.setRows([padded(stack)])
        return panel
    }

    private func padded(_ v: NSView) -> NSView {
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        UI.pin(v, in: wrap, insets: NSEdgeInsets(top: Space.l, left: Space.xl, bottom: Space.l, right: Space.xl))
        return wrap
    }

    private func note(_ text: String) -> NSTextField {
        let l = UI.wrapping(text, .secondary, width: width - Space.xl * 2 - 160)
        l.font = .systemFont(ofSize: 12)
        return l
    }

    // MARK: - Reading

    private var readTarget: Double { Double(reader.wordCount) / OnboardingMyVoicePage.wordsPerSecond }

    private func startReading() {
        voiced = 0
        quiet = 0
        floor = 0.3
        shown = 0
        reader.reset()
        model.startTeachingVoice()
        refresh(force: true)
        A11y.announce("Recording. Read the three sentences out loud.")
    }

    private func updateTimer() {
        let teaching = model.store.voiceTeaching
        if teaching && timer == nil {
            wave.mode = .playing
            let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if !teaching, let t = timer {
            t.invalidate()
            timer = nil
            wave.mode = .idle
        }
    }

    /// 30 times a second while recording.
    private func tick() {
        let dt = 1.0 / 30
        let level = model.teachLevel
        // The room's noise: follows the level down at once, creeps up slowly.
        floor = level < floor ? level : floor + Float(dt) * 0.02
        let speaking = level > max(0.12, floor + 0.12)
        if speaking { voiced += dt; quiet = 0 } else { quiet += dt }

        let total = reader.wordCount
        let heard = reader.wordsRead(in: model.teachHeard)
        if heard > 0 {
            // What was really said, plus a little pace while speech goes on.
            if speaking { shown += dt * OnboardingMyVoicePage.wordsPerSecond }
            shown = min(max(shown, Double(heard)), Double(min(total, heard + 2)))
        } else {
            // No words back yet (the model is still loading, or none is in use): follow speech.
            shown = min(Double(total), voiced * OnboardingMyVoicePage.wordsPerSecond)
        }
        let word = min(total, Int(shown))
        reader.setSpoken(word)
        readBar.doubleValue = min(1, shown / Double(total))
        // The end: the last words heard (or, without words back, enough speech), then a short quiet.
        let finished = heard >= total - 1 || (heard == 0 && voiced >= readTarget)
        if finished, quiet >= 0.8 {
            reader.setSpoken(total)
            model.finishTeachingVoice()
        }
    }
}

/// The sentences to read, as one paragraph: words already read in the label colour, the word
/// being read on a soft sky pill, the rest faint. Redrawn when the word changes.
final class ReadAlongView: NSView {
    private let words: [String]
    private let field = NSTextField(wrappingLabelWithString: "")
    private var spoken = -1
    var wordCount: Int { words.count }

    init(sentences: [String], width: CGFloat) {
        words = sentences.joined(separator: " ").split(separator: " ").map(String.init)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        field.isSelectable = false
        field.preferredMaxLayoutWidth = width
        widthAnchor.constraint(equalToConstant: width).isActive = true
        field.translatesAutoresizingMaskIntoConstraints = false
        UI.pin(field, in: self)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(sentences.joined(separator: " "))
        reset()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// How many of the sentences' words `heard` has read, in order: each heard word moves the
    /// place to the next matching word a little ahead (a skipped, repeated or misheard word
    /// doesn't lose it).
    func wordsRead(in heard: String) -> Int {
        guard !heard.isEmpty else { return 0 }
        func norm(_ w: Substring) -> String { w.lowercased().filter { $0.isLetter || $0.isNumber } }
        let script = words.map { norm(Substring($0)) }
        var place = 0
        for h in heard.split(whereSeparator: { $0.isWhitespace }).map(norm) where !h.isEmpty {
            let end = min(script.count, place + 4)
            guard place < end else { break }
            if let j = (place..<end).first(where: { script[$0] == h || (h.count >= 4 && script[$0].hasPrefix(String(h.prefix(4)))) }) {
                place = j + 1
            }
        }
        return place
    }

    /// Before reading: every word plain, nothing highlighted.
    func reset() { spoken = -2; setSpoken(-1) }

    /// `n` words have been read.
    func setSpoken(_ n: Int) {
        guard n != spoken else { return }
        spoken = n
        let text = NSMutableAttributedString()
        let p = NSMutableParagraphStyle()
        p.lineSpacing = 5
        let font = NSFont.systemFont(ofSize: 17, weight: .semibold)
        for (i, w) in words.enumerated() {
            let color: NSColor
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: p]
            if n < 0 {
                color = .secondaryLabelColor
            } else if i < n {
                color = .labelColor
            } else if i == n {
                color = Brand.isDark(effectiveAppearance) ? Brand.ice : Brand.ink
                attrs[.backgroundColor] = Brand.sky.withAlphaComponent(0.32)
            } else {
                color = .tertiaryLabelColor
            }
            attrs[.foregroundColor] = color
            text.append(NSAttributedString(string: w, attributes: attrs))
            if i < words.count - 1 { text.append(NSAttributedString(string: " ", attributes: [.font: font, .paragraphStyle: p])) }
        }
        field.attributedStringValue = text
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let n = spoken
        spoken = -2
        setSpoken(n)
    }
}

extension GlassPanel {
    /// A panel holding these rows.
    static func with(_ rows: [NSView]) -> GlassPanel {
        let p = GlassPanel()
        p.setRows(rows)
        return p
    }
}
