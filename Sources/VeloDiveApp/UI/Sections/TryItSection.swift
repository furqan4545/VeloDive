// "Try it": teach by doing (onboarding.md › "Teach through interactivity"). The talk key
// works while this step is open, and what VeloDive heard shows up here live.

import AppKit
import VeloDiveShared

final class TryItSection: SectionView {

    override func signature() -> String {
        let s = model.store
        return "\(s.talkKeyName)#\(s.lastHeard ?? "")#\(s.activeSpeech?.id ?? "")#\(s.engineState)#\(s.planner?.id ?? "")#\(s.hotKeyProblems.joined())"
    }

    override func build() -> [NSView] {
        let s = model.store
        var views: [NSView] = []

        // Hold [fn + ⌃] and say “open Safari”.
        let hold = UI.label("Hold", .title)
        hold.font = .systemFont(ofSize: 17)
        let key = KeycapView(s.talkKeyName)
        let say = UI.label("and say “open Safari”", .title)
        say.font = .systemFont(ofSize: 17)
        views.append(UI.hstack([hold, key, say, UI.spacer()], spacing: Space.s))

        // Live result of the last try.
        let heard: NSView
        if let h = s.lastHeard, !h.isEmpty {
            heard = UI.hstack([Rows.status("Heard “\(h)”", glyph: .check, tint: Palette.success), UI.spacer()])
        } else if s.voiceReady {
            heard = UI.label("Waiting for you to try…", .secondary)
        } else {
            heard = UI.label("Voice isn't set up yet — you can still type with \(KeyCombo.commandPanel.display).", .secondary)
        }
        views.append(heard)
        views.append(gap(Space.s))

        let examples = GroupBox()
        examples.setRows([
            example("“open youtube.com”", "Opens a website"),
            example("“new tab”, “scroll down”, “undo”", "Presses the keys for you"),
            example("“search the web for pasta recipes”", "Searches in your browser"),
            example("“reply to this email saying I'm in”", s.planner == nil ? "Needs a model that can see your screen (step 3)" : "Plans the steps with \(s.planner!.name)"),
        ])
        views.append(examples)
        views.append(gap(Space.xs))

        let tips = UI.vstack([
            tip(KeyCombo.commandPanel.display, "Type a command instead of saying it"),
            tip("Esc Esc", "Stop VeloDive at any time"),
        ], spacing: Space.s)
        views.append(tips)
        for p in s.hotKeyProblems {
            let l = UI.wrapping(p, .secondary, width: width - 24)
            views.append(UI.hstack([UI.symbol(.warning, size: 12, tint: Palette.warning), l], spacing: Space.xs, alignment: .top))
        }
        return views
    }

    private func example(_ phrase: String, _ what: String) -> NSView {
        let p = UI.label(phrase, .body)
        let w = UI.label(what, .secondary)
        w.alignment = .right
        return paddedRow(UI.hstack([p, UI.spacer(), w], spacing: Space.m), vertical: Space.s + 2)
    }

    private func tip(_ keys: String, _ what: String) -> NSView {
        let k = UI.label(keys, .body)
        k.font = .systemFont(ofSize: 13, weight: .semibold)
        k.alignment = .right
        UI.fixedSize(k, width: 64)
        let w = UI.label(what, .body)
        w.textColor = .secondaryLabelColor
        return UI.hstack([k, w, UI.spacer()], spacing: Space.m)
    }
}
