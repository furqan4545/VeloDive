// velodive-cli: test and drive VeloDive from the terminal.
//
// Works on its own (scan, transcribe, instant, ax, plan use the same modules as the app)
// or with the running app (send, say-file, status; the app must be started with --allow-cli).
// See `velodive-cli --help`. GCD + completion handlers only: commands schedule their work,
// then the main queue runs until a command calls CLI.finish.

import Foundation
import VeloDiveShared

let usage = """
velodive-cli \(CLI.version): test and drive VeloDive from the terminal.

Usage: velodive-cli <command> [options]

On its own (uses VeloDive's modules directly):
  scan [--speech | --llm]
        Speech models and local AI models found on this Mac.
  transcribe <audio file> [--model <file.gguf> | --model apple] [--runs N]
        Turn a recording into text; prints load and run times.
  voice --enroll <audio>... [--check <audio>...] [--saved]
        The "Only listen to my voice" check on recordings: match score per file and per strictness.
  instant "<text>" [--line]
        What an instant command turns into, no model needed. --line parses one planner line.
  ax [--app NAME | --pid N] [--limit N] [--repeat N] [--screenshot out.jpg]
        The accessibility elements VeloDive sees in an app (frontmost app by default).
  find "<words>" [--top N]    The files these words mean, from the list of every file name, with times.
  read <file> ["question"]    The text inside a file; with a question, only the parts that matter.
  cloud status | key claude|openai|openrouter|deepseek | signin [--new-account] | signout <which> | models
  cloud ask chatgpt|openai|claude|openrouter|deepseek|<model id> "<text>" [--image pic.jpg] [--think]
        Online models: an API key (Claude, OpenAI, OpenRouter, DeepSeek) or Sign in with ChatGPT
        (your ChatGPT plan), and one question. Saved for the app too.
  plan "<text>" [--run] [--mode background|foreground] [--planner NAME] [--vision NAME|none]
       [--front APP] [--confirm yes|no|ask] [--timeout S]
        Run the agent with the real screen reader. Dry run (nothing pressed) unless --run.

With the running app (start it with: open build/VeloDive.app --args --allow-cli):
  send "<text>" [--run] [--timeout S]       Ask the app to do something (dry run unless --run).
  say-file <audio file> [--run] [--timeout S]
                                            Full voice path: the app transcribes, then acts.
  status [--timeout S]                      The app's current status (talk key, hands-free,
                                            what the AI sees, permissions, models).
  handsfree on|off|toggle [--timeout S]     Hands-free listening: the mic stays on and every
                                            phrase becomes a request.
  model use <name> | model cancel [--timeout S]
                                            Switch models as Settings › AI Model does: an installed
                                            one at once, a listed one after its download
                                            (progress in status). cancel stops the download.

Options for every command:
  --json        One JSON document on stdout (notes and prompts go to stderr)
  --verbose     Also show VeloDive's log lines on stderr
  -h, --help    This help        --version    Print the version

Exit codes: 0 done, 1 ran but failed or no match, 2 usage or setup problem.
Accessibility and Screen Recording are granted to the app you run velodive-cli from (Terminal, iTerm…).
"""

// MARK: - Global options

var rest: [String] = []
var verbose = false
var askedForHelp = false
var afterDoubleDash = false
for arg in CommandLine.arguments.dropFirst() {
    if afterDoubleDash { rest.append(arg); continue }
    switch arg {
    case "--json": CLI.json = true
    case "--verbose", "-v": verbose = true
    case "-h", "--help", "help": askedForHelp = true
    case "--version":
        print("velodive-cli \(CLI.version)")
        exit(0)
    case "--":
        afterDoubleDash = true
        rest.append(arg)
    default: rest.append(arg)
    }
}

// VeloDive's own log lines are noise in a terminal unless asked for (they still go to
// ~/Library/Logs/VeloDive/velodive.log).
Log.echoToStderr = verbose

if askedForHelp || rest.isEmpty {
    print(usage)
    exit(rest.isEmpty && !askedForHelp ? 2 : 0)
}

// MARK: - Dispatch

let command = rest.removeFirst()
switch command {
case "scan": ScanCommand.run(rest)
case "transcribe": TranscribeCommand.run(rest)
case "instant": InstantCommand.run(rest)
case "voice": VoiceCommand.run(rest)
case "ax": AxCommand.run(rest)
case "plan": PlanCommand.run(rest)
case "quick": QuickCommand.run(rest)
case "send": RemoteCommand.send(rest)
case "say-file", "sayfile": RemoteCommand.sayFile(rest)
case "status": RemoteCommand.status(rest)
case "handsfree", "hands-free": RemoteCommand.handsFree(rest)
case "model": RemoteCommand.model(rest)
case "cloud": CloudCommand.run(rest)
case "parse": CheckCommand.parse(rest)
case "ack": CheckCommand.ack(rest)
case "shell": CheckCommand.shell(rest)
case "watch": CheckCommand.watch(rest)
case "sheet": CheckCommand.sheet(rest)
case "typed": CheckCommand.typed(rest)
case "mail": CheckCommand.mail(rest)
case "answer": CheckCommand.answer(rest)
case "aloud": for r in rest { let t = r.replacingOccurrences(of: "\\n", with: "\n"); print("\(r)\n  -> \(SpokenReply.isPlain(t) ? "as it is" : SpokenReply.lead(t))") }; exit(0)
case "spoken": for r in rest { print("\(r)\n  -> \(CheckCommand.spoken(r))") }; exit(0)
case "speak": CheckCommand.speak(rest)
case "shot": CheckCommand.shot(rest)
case "find": FilesCommand.find(rest)
case "read": FilesCommand.read(rest)
case "file-words": FilesCommand.words(rest)
case "talk": FilesCommand.talk(rest)
case "risky": FilesCommand.risky(rest)
case "strokes": CheckCommand.strokes(rest)
default: CLI.usageError("unknown command \"\(command)\"")
}

// Commands finish asynchronously (completions arrive on the main queue) and exit themselves.
// Run the real main run loop, not dispatchMain(): dispatchMain() ends the main thread and
// main-queue blocks then run on a worker thread, so Thread.isMainThread is false and modules
// that check it (the agent does) keep re-dispatching and never start. The run loop drains the
// main queue on the main thread and also serves RunLoop/AppKit timers. The long timer only
// keeps the loop from returning early.
let keepAlive = Timer(timeInterval: 86_400, repeats: true) { _ in }
RunLoop.main.add(keepAlive, forMode: .default)
RunLoop.main.run()
