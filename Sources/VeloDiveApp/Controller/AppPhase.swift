// The talk/act state machine's states and what the HUD shows for each.
//
//   idle → listening → transcribing → acting (→ confirming) → done | problem → idle
//
// Listening can also start from acting (barge-in: the run is cancelled) or from
// confirming (the next utterance answers the question).

import VeloDiveShared

enum Phase: Equatable {
    case idle
    case listening
    case transcribing
    case acting
    case confirming
    case finished      // done/problem/notice showing; behaves like idle for input
}

/// Something that went wrong, said in plain words, with how to fix it.
struct Problem: Equatable {
    enum Action: Equatable {
        case openPermission(Permission)
        case openSettings(SettingsPane)
    }
    var message: String
    var fix: String?
    var actionTitle: String?
    var action: Action?

    init(_ message: String, fix: String? = nil, actionTitle: String? = nil, action: Action? = nil) {
        self.message = message; self.fix = fix; self.actionTitle = actionTitle; self.action = action
    }
}

/// The settings panes, in toolbar order.
enum SettingsPane: String, CaseIterable {
    case general, voice, brain, permissions

    var title: String {
        switch self {
        case .general: return "General"
        case .voice: return "Voice"
        case .brain: return "Brain"
        case .permissions: return "Permissions"
        }
    }
}

/// What the listening HUD shows.
enum HUDState: Equatable {
    /// Live level bars. `hint` is the secondary line ("Release to send").
    case listening(hint: String)
    case transcribing(detail: String?)
    /// A step of the run. `heard` is the request, shown quoted underneath.
    case acting(step: String, heard: String?)
    /// Needs a yes/no. Confirm/Cancel buttons; Esc cancels; "yes"/"no" by voice or typed.
    case confirming(prompt: String, secondsLeft: Int)
    case done(summary: String, heard: String?)
    case problem(Problem)
    /// Quiet, short-lived note ("Didn't catch that"). The glyph says what kind (a crossed-out
    /// mic for "nothing heard", a mic for "hands-free listening is on").
    case notice(String, detail: String?, glyph: Glyph = .micSlash)
    /// VeloDive needs to know something before it acts. The person's next request is the answer
    /// (the memory keeps the question), so there are no buttons: `hint` says to just answer.
    case question(String, hint: String)

    var isFinal: Bool {
        switch self {
        case .done, .problem, .notice, .question: return true
        default: return false
        }
    }
}
