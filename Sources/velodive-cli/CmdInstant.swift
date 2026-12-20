// velodive-cli instant "<text>" [--line] [--understood]
// Shows what the instant grammar (no model) turns a request into, and how long parsing takes
// (first call and a warm call; budget: instant command -> action posted < 30 ms).
// --line parses one planner output line with BrainModule.parseLine instead.
// --understood also reads the text as the understanding step's output: an app name at the end
// ("… in Safari") is split off first, the way a live run does it.
// Exit code 0 when it matched, 1 when it would go to the planner (or the line was rejected).

import Foundation
import VeloDiveShared
import VeloDiveBrain

enum InstantCommand {
    static func run(_ raw: [String]) {
        let args = Args(raw, flags: ["--line", "--understood"])
        let text = args.text
        guard !text.isEmpty else {
            CLI.usageError("instant needs a request, e.g. velodive-cli instant \"open safari\"")
        }
        let lineMode = args.has("--line")
        if args.has("--understood"), !lineMode, !CLI.json {
            if let t = BrainModule.trailingApp(text) {
                CLI.out("Understood form ends with an app: \(t.app). The rest goes to the instant grammar: \(t.rest)")
                if let a = BrainModule.parseInstant(t.rest) {
                    for x in a { CLI.out("  " + Fmt.pad(Fmt.command(x), 34) + x.humanDescription) }
                } else {
                    CLI.out("  (not an instant command: the planner handles it)")
                }
            } else {
                CLI.out("Understood form: no app name at the end, so nothing is split off.")
            }
        }

        let t0 = nowMillis()
        let actions: [Action]? = lineMode ? BrainModule.parseLine(text).map { [$0] } : BrainModule.parseInstant(text)
        let firstMillis = nowMillis() - t0
        let t1 = nowMillis()
        _ = lineMode ? BrainModule.parseLine(text).map { [$0] } : BrainModule.parseInstant(text)
        let warmMillis = nowMillis() - t1

        if CLI.json {
            CLI.emit(dict([
                ("ok", actions != nil), ("text", text), ("mode", lineMode ? "line" : "instant"),
                ("matched", actions != nil), ("actions", actions.map { $0.map(Fmt.action) }),
                ("firstMillis", Fmt.ms(firstMillis)), ("warmMillis", Fmt.ms(warmMillis)),
            ]))
            CLI.finish(actions == nil ? 1 : 0)
        }

        if let actions = actions {
            CLI.out(lineMode ? "Planner line accepted:" : "Instant command (no model needed):")
            for a in actions {
                CLI.out("  " + Fmt.pad(Fmt.command(a), 34) + a.humanDescription)
            }
        } else if lineMode {
            CLI.out("Rejected: not a valid planner line. The planner would get it back as feedback.")
        } else {
            CLI.out("Not an instant command: the planner (local model) would handle this.")
        }
        CLI.out("Parse time: \(Fmt.msText(firstMillis)) first call, \(Fmt.msText(warmMillis)) warm")
        CLI.finish(actions == nil ? 1 : 0)
    }
}
