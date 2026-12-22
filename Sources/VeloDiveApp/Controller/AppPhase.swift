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

/// The settings pages, in sidebar order: one topic each.
enum SettingsPane: String, CaseIterable {
    case general, handsFree, listening, voice, brain, screen, memory, permissions

    var title: String {
        switch self {
        case .general: return "General"
        case .handsFree: return "Hands-Free"
        case .listening: return "Listening"
        case .voice: return "Voice"
        case .brain: return "AI Model"
        case .screen: return "Screen & Actions"
        case .memory: return "Memory & Safety"
        case .permissions: return "Permissions"
        }
    }

    /// One line under the page title: what the page is for.
    var subtitle: String {
        switch self {
        case .general: return "How you talk to VeloDive, and the keys that control it."
        case .handsFree: return "Talk without holding a key. The mic stays on and VeloDive acts when you pause."
        case .listening: return "The model that turns what you say into text, right on this Mac. Nothing you say is sent anywhere."
        case .voice: return "VeloDive says its questions, answers and results out loud in a natural voice, made on this Mac."
        case .brain: return "What understands your request, looks at the screen and does every step."
        case .screen: return "What the AI sees, how often it looks, and how it clicks and types."
        case .memory: return "What VeloDive remembers between requests, and when it asks before acting."
        case .permissions: return "VeloDive needs all of these to hear you, see your screen and use your Mac."
        }
    }

    /// The SF Symbol in the sidebar.
    var symbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .handsFree: return "ear.fill"
        case .listening: return "waveform"
        case .voice: return "speaker.wave.2.fill"
        case .brain: return "brain.head.profile"
        case .screen: return "macwindow"
        case .memory: return "lock.shield.fill"
        case .permissions: return "hand.raised.fill"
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
    /// The result or the answer, whole, under what was heard and the steps it took.
    case done(summary: String, heard: String?, steps: PlanProgress? = nil)
    case problem(Problem)
    /// Quiet, short-lived note ("Didn't catch that"). The glyph says what kind (a crossed-out
    /// mic for "nothing heard", a mic for "hands-free listening is on").
    case notice(String, detail: String?, glyph: Glyph = .micSlash)
    /// VeloDive needs to know something before it acts. The person's next request is the answer
    /// (the memory keeps the question): said out loud, or typed in the box under the question.
    case question(String, heard: String? = nil, steps: PlanProgress? = nil)

    var isFinal: Bool {
        switch self {
        case .done, .problem, .notice, .question: return true
        default: return false
        }
    }
}
