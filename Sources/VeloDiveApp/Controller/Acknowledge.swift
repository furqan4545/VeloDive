// Saying "On it" when a request is taken (21 Dec 2026; the rules and the lines are in
// VeloDiveShared/Acknowledgement.swift).
//
// - A clear instruction or question: a short line at once (runRequest), made ahead of time so it
//   plays with no wait and never slows the brain that starts on the request at the same moment.
// - Words that aren't clear: nothing yet. When the brain understood them (its "Understood: …",
//   or the first sign of work when the understanding step is off), the line comes then. When it
//   answers or asks back instead, nothing: its answer or question is what is heard.
// - The line can't start right away (not made yet) or hands-free still hears the person: it is
//   dropped, never said late.
// - A reply that comes while the line plays waits for it to end (TalkBack.speakReply).

import AppKit
import VeloDiveShared

extension VeloDiveAppController {
    /// The lines are made for the reply voice in use (at launch, and when the voice or a setting changes).
    func prepareAcknowledgements() {
        guard talkBackOn, settings.talkBackAcknowledge else {
            deps.speaker?.cancelPreparing()
            return
        }
        deps.speaker?.prepare(Acknowledgement.allLines, voice: settings.talkBackVoice)
    }

    /// runRequest: a new request was taken.
    func acknowledgeRequest(_ text: String) {
        ackWaiting = nil
        guard mayTalkBack, settings.talkBackAcknowledge, !store.voiceTeaching else { return }
        guard let kind = Acknowledgement.kind(text) else {
            ackWaiting = .act
            Log.info("ack: the words aren't clear yet; waiting for the brain", "talk")
            return
        }
        if !sayAcknowledgement(kind) { ackWaiting = kind }
    }

    /// The run's events: say the waiting line once work starts, drop it when the run answers or asks.
    func acknowledgementSees(_ event: AgentEvent) {
        guard ackWaiting != nil else { return }
        switch event {
        case .thinking(let detail):
            // The brain's "Understood: …" is the moment it knows what to do. "Going on with: …"
            // means the words weren't for VeloDive (the request they cut off goes on): nothing.
            // Other lines ("Asking …", "Planning with …") are progress, not understanding.
            if detail.hasPrefix("Understood:") { sayWaitingAcknowledgement() }
            else if detail.hasPrefix("Going on with:") { ackWaiting = nil }
        case .step(let action, _):
            // Its first step (the understanding step is off): work starts, unless the step is a
            // question or answer for the person.
            if case .say = action { ackWaiting = nil } else { sayWaitingAcknowledgement() }
        case .instant:
            sayWaitingAcknowledgement()
        case .said, .asked, .answered, .files, .needsConfirmation, .finished:
            ackWaiting = nil
        case .started, .result, .timing, .aloud:
            break
        }
    }

    private func sayWaitingAcknowledgement() {
        guard let kind = ackWaiting else { return }
        ackWaiting = nil
        _ = sayAcknowledgement(kind)
    }

    /// Says one of the kind's lines (never the last one again). false when it can't start right now.
    @discardableResult
    private func sayAcknowledgement(_ kind: Acknowledgement) -> Bool {
        guard mayTalkBack, settings.talkBackAcknowledge, !store.voiceTeaching, let sp = deps.speaker else { return false }
        // Hands-free and the person is still talking: speaking would pause the mic over their words.
        if personMayStillBeTalking {
            Log.info("ack: you're still talking; nothing said", "talk")
            return false
        }
        // Only lines made ahead play at once; never the last one again.
        let voice = settings.talkBackVoice
        let ready = kind.lines.filter { sp.isPrepared($0, voice: voice) }
        var choices = ready.filter { $0 != lastAcknowledgement }
        if choices.isEmpty { choices = ready }
        guard let line = choices.randomElement() else {
            Log.info("ack: no line is made yet for \(voice); nothing said", "talk")
            return false
        }
        guard sp.speakNow(line, voice: voice) else {
            Log.info("ack: the voice isn't ready; nothing said", "talk")
            return false
        }
        lastAcknowledgement = line
        acknowledging = true
        Log.info("ack: “\(line)”", "talk")
        return true
    }

    /// Hands-free hears the person right now, or has their next words waiting.
    var personMayStillBeTalking: Bool {
        guard store.handsFreeListening else { return false }
        let now = nowMillis()
        return !handsFreeQueue.isEmpty || handsFreeBusy || now - handsFreeVoiceAt < 700
            || (handsFreeSpeechAt > handsFreeUtteranceAt && now - handsFreeSpeechAt < 10_000)
    }
}
