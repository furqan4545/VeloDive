// The executor `velodive-cli plan` uses unless --run is given: it never posts an event, presses
// anything, or opens anything. Every action "succeeds" with a description of what would
// have happened, so the agent's whole first turn can be read safely.
// (Later turns re-read a screen that didn't change, so a dry run shows the plan's start,
// not a full task.)

import Foundation
import VeloDiveShared

final class DryRunExecutor: ActionExecuting {
    private let queue = DispatchQueue(label: "velodive-cli.dry-run-executor")
    private let lock = NSLock()
    private var generation = 0

    func execute(_ action: Action, context: ActionContext, completion: @escaping (ActionResult) -> Void) {
        let start = nowMillis()
        lock.lock()
        let gen = generation
        lock.unlock()
        queue.async { [weak self] in
            let message = "dry run: would " + DryRunExecutor.describe(action, context)
            let result = ActionResult(ok: true, message: message, verified: nil, fallback: nil,
                                      newTargetPID: nil, millis: nowMillis() - start)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.lock.lock()
                let current = self.generation
                self.lock.unlock()
                if current == gen { completion(result) }   // nothing queued runs after a cancel
            }
        }
    }

    func cancelAll() {
        lock.lock()
        generation += 1
        lock.unlock()
    }

    /// "press #12 button “Send”", using the element table the agent passed.
    static func describe(_ action: Action, _ context: ActionContext) -> String {
        var text = Fmt.command(action)
        switch action {
        case .press(let n), .typeInto(let n, _), .scroll(_, _, .some(let n)):
            if let e = context.snapshot?.element(n) {
                text += "  [\(e.role)" + (e.title.isEmpty ? "" : " " + Fmt.quote(e.title, max: 40)) + "]"
            } else {
                text += "  [no element #\(n) on the current screen]"
            }
        default:
            break
        }
        return text
    }
}
