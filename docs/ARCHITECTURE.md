# VeloDive — architecture and build brief

VeloDive is a small native macOS app: hold a key, say what you want, and it does it on your Mac.
It is our own rebuild of the ideas in Freefall (github.com/walidboulanouar/freefall, MIT),
written from scratch as ONE Swift process (no Python brain, no WebSocket).

Study of Freefall, per area, with file:line evidence and snippets worth porting:
`docs/study/{app-shell,seeing,acting,voice,brain,models,safety-protocol-bugs,live,research}.json`.
Read the ones for your module. Freefall is MIT: porting a snippet is fine, add
`// Adapted from Freefall (MIT): <file>` above it.

## Hard constraints

- **Mac versions:** macOS 10.15 → 27. Intel (x86_64) and Apple silicon (arm64) in one universal app.
  - arm64 slice: deployment target macOS 11.0. x86_64 slice: macOS 10.15, linked with
    `-runtime-compatibility-version none`. Because of that:
  - **No Swift concurrency at all**: no `async`/`await`, `actor`, `Task`, `@MainActor` annotations of
    our own, `AsyncStream`, `URLSession.data(for:)`. Use GCD + completion handlers.
  - **No SwiftUI, no Combine.** AppKit only.
  - Every API newer than 10.15 behind `if #available(macOS 11/12.3/14…, *)` with a 10.15 fallback
    (e.g. SF Symbols are macOS 11+: draw a fallback image; `UTType` is 11+: use `kUTTypeJPEG`;
    ScreenCaptureKit is weak-linked).
- **Build tools:** Swift 6.4 Command Line Tools, no Xcode. Swift 5 language mode (tools-version 5.9).
- **Fast:** every user-visible step has a time budget (below). Nothing on the main thread may block
  more than ~5 ms. Every cross-process accessibility (AX) call uses `AXUIElementSetMessagingTimeout`
  (≤ 0.25 s) and every walk has a total budget.
- **Local only:** speech and models run on this Mac. Nothing is sent anywhere except to local model
  servers on 127.0.0.1 / localhost, and model downloads the user clicked.
- **Never log** passwords, secure-field values, or audio. Use `Log.info/debug/error` from VeloDiveShared.

## Modules, owners, files

The package (`Package.swift`) has one target per module. Each module only depends on `VeloDiveShared`
(the contract in `Sources/VeloDiveShared/Contract.swift` + `Support.swift`). **Do not edit VeloDiveShared
or Package.swift** — if the contract truly blocks you, work around it inside your module and say so
in your report. Delete the `Placeholder.swift` in your target.

| Target | Owner | Public entry point (exact names) |
|---|---|---|
| `CTranscribe` + `VeloDiveSpeech` | Speech builder | `public enum SpeechModule` |
| `VeloDiveFiles` | Files builder | `FileFinder`, `FileReader`, `FileInside`, `FileRequest`, `FilePick` |
| `VeloDiveBrain` | Brain builder | `public enum BrainModule` |
| `VeloDiveControl` | Control builder | `public enum ControlModule` |
| `VeloDiveApp` + `Sources/VeloDive/main.swift` | App builder | `public final class VeloDiveAppController` |
| `velodive-cli`, `scripts/`, `Resources/`, README | Build builder | `scripts/build.sh` |

### Factories (exact signatures — the app's `main.swift` and the CLI call these)

```swift
// VeloDiveSpeech
public enum SpeechModule {
    public static func makeRecorder() -> AudioCapturing
    public static func makeScanner() -> SpeechModelScanning
    public static func makeEngine(for model: SpeechModelInfo) -> SpeechEngine   // transcribe.cpp or Apple
    public static func makeDownloader() -> ModelDownloading
    public static var catalog: [SpeechDownloadOption] { get }
    public static func appleBuiltInModel() -> SpeechModelInfo?                 // nil if not on-device capable
    public static var engineAvailable: Bool { get }                            // libtranscribe loads here
}
// VeloDiveBrain
public enum BrainModule {
    public static func makeLLMScanner() -> LLMScanning
    public static func makeClient(for model: LLMModelInfo) -> LLMClient
    public static func makePuller() -> ModelPulling
    public static func makeAgent(screen: ScreenReading, executor: ActionExecuting,
                                 settings: Settings) -> AgentRunning
    public static func parseInstant(_ text: String) -> [Action]?   // instant grammar, nil = needs planner
    public static func parseLine(_ line: String) -> Action?        // one planner line
}
// VeloDiveControl
public enum ControlModule {
    public static func makeScreenReader() -> ScreenReading
    public static func makeExecutor() -> ActionExecuting
    public static func makeInputGuard() -> InputGuarding
    public static func makePermissions() -> PermissionChecking
}
// VeloDiveApp
public final class VeloDiveAppController: NSObject {
    public init(deps: AppDependencies, settings: Settings)
    public func start(arguments: [String])   // call from applicationDidFinishLaunching
}
```

Note: the instant grammar needs element lookup for "click <label>". `parseInstant` returns
`.press(-1)`-free actions only; label clicks are resolved inside the Agent (it has the screen).

## Threads

- Main queue: UI, state changes, completions (as documented per protocol).
- Speech: its own serial queue. Executor: its own serial queue. AX reads: their own serial queue.
- LLM streaming: URLSession delegate queue (background), deltas delivered in order.
- Cancellation: generation counters + `CancelToken`. Nothing queued may run after a cancel.

## Speed budgets (Apple silicon; Intel ~3–5× slower is acceptable)

| Step | Budget |
|---|---|
| Talk key down → mic recording | < 80 ms (engine prepared at launch) |
| Key up → text (Parakeet/Whisper base via transcribe.cpp, warm) | < 150 ms for a 5 s phrase |
| Instant command → action posted | < 30 ms |
| AX snapshot of the front app | < 150 ms typical, 400 ms hard cap |
| Planner first action (warm local model, text only) | ≈ model time-to-first-line |
| Vision step (screenshot + VLM) | only when AX can't do it |

Measured on this Mac (M5 Pro): transcribe.cpp Parakeet 0.6B Q8 = 36 ms for a 4.7 s clip (warm),
Whisper base.en 46 ms, small.en 100 ms; first run after load ~300–400 ms (Metal warm-up), so
**run one warm-up transcription on 0.5 s of silence right after loading**. Ollama `qwen4:35b-a3b`
(vision) warm: text-only answer 0.57 s; one 1280 px screenshot look 1.5 s; cold load ~6 s →
**warm the planner at launch and on talk-key-down**.

## The flow

1. Hold the talk key (Right ⌥ alone by default, or ⌃⌥Space) → `recorder.start()`; HUD "Listening".
2. Release → `recorder.stop()` → `engine.transcribe()` → text. Too short (<0.25 s) or silent → ignore.
3. `agent.run(text, mode: settings.actMode)`:
   a. **Instant grammar** (no model): open/switch/quit apps, websites, web searches, scroll, type,
      press keys, copy/paste/undo/new tab/…, volume/media, screenshot, "click <label>" via AX lookup.
      Compound "A and then B" only when every part is instant.
   b. Otherwise the **planner loop** (local LLM, text + accessibility element list), each streamed
      line executed the moment its newline arrives.
   c. **Vision fallback** when the planner writes `look`, or the element list is nearly empty
      (canvas apps), and a vision model exists: a screenshot of the target window goes to the VLM,
      clicks come back as 0–1000 grid points.
4. HUD shows each step; result stays ~2.5 s. Esc twice stops everything.

## Command language (planner output, one command per line, nothing else)

```
open <app name | website | URL>        open Safari / open youtube.com
switch <app name>                      bring an app to the front
quit <app name>
press #N                               press element N from the list (no mouse needed)
type #N <text>                         put text into element N
type <text>                            type into whatever has keyboard focus
key <combo>                            key cmd+t / key enter / key cmd+shift+4 / key esc
click <x> <y>                          0–1000 grid point on the screenshot (only after look)
rightclick <x> <y> | doubleclick <x> <y>
scroll <up|down|left|right> [amount] [#N]
drag <x1> <y1> <x2> <y2> [<x3> <y3> …]  press, move through the points, let go (3+ points: a smooth curve)
draw circle <cx> <cy> <r>              one stroke with the button held; also ellipse cx cy rx ry,
draw rect|line|curve <points…>          rect x1 y1 x2 y2, line (sharp corners), curve (smooth)
mousedown|mousemove|mouseup <x> <y>    a stroke by hand; the button stays down until mouseup or Stop
find <words>                           any file on this Mac by name, kind, folder or time; paths next turn
read <file path>                       the text inside a PDF, Word, Excel, scanned or text file; next turn
watch [seconds]                        1-8 (default 5): next turn also gets a grid of pictures, 2 a second
wait <seconds>                         max 5
look                                   I need a screenshot next turn
say <text>                             tell the user (answers, questions)
done [short summary]
```
Parser rules: case-insensitive verbs; strip ``` fences, list bullets ("- ", "1. ") and trailing
punctuation; reject anything else (report the rejected line back to the model as feedback and stop
the rest of that turn). A half line cut at the token limit is dropped.

Files (23 Dec 2026): a request about a file never waits for the big model. `AgentRun.startWithFiles`
(FileJob.swift) runs before anything else: `FileRequest.parse` turns the words into a search (name,
kind, folder, any time phrase), `FileFinder` answers from its list of every file name on the Mac
(kept up to date by file events), and `FileReader` reads the text from the file itself. One clear match
opens at once; several, or only close names, go to the window as `AgentEvent.files` with a question,
and `FilePick.parse` understands the answer ("the second one"). The AI gets short text-only questions
(FileBrain.swift): which of these files are meant, when words are left that code can't place, and what
a file says. `FileTalk` keeps the files talked about for ten minutes; a bare "it" or "this" counts only
while the window shows them (`AgentRunning.filesOnShow`) or the app that opened the file is in front. An
answer with an offer ("Should I write to them?") is `AgentEvent.answered`, so the window can show the two
apart. A request that builds on a file's words asks before anything risky, whatever the setting. Tests without a model: `velodive-cli
file-words scripts/file-word-cases.tsv`, `scripts/check-finder.py`.

Drawing and watching (21 Dec 2026): one click-then-look per turn can't draw, so strokes are real
mouse-down / drag / mouse-up events along a path (Executor+Draw.swift, EventPoster strokes): shapes
become smooth paths (circle 72 points, Catmull-Rom curves), every point at most 3 pt apart. Strokes
always use the real pointer (canvases ignore events posted to a process); in background mode the
app comes forward for the stroke and the pointer and your app go back. Up to 12 strokes run in one
turn with no look between them, then one picture. The 5-second watch (FrameRecorder.swift) keeps a
picture every half second after each action (from the live stream, else a quick window capture);
the next turn gets them as one numbered grid (5 across) as a second image when the model wrote
`watch`, when the screen was still changing as the turn began, or when two actions in a row changed
nothing (at most every third turn; an app that moves in every picture, like a video, is skipped).

### Planner prompt (stable prefix, so the local server reuses its prompt cache)

System prompt = role + the command language + rules, identical every turn:
- Write only commands, one per line. Start with the single most useful command.
- Prefer `press #N` / `type #N` (works in the background, never misses). Use `click x y` only on a
  screenshot. Never invent element numbers.
- At most 6 commands per turn; stop after a command that will change the screen a lot
  (opening an app, submitting, navigating) — you will get a fresh screen next turn.
- `done` when the request is satisfied; `say` to answer a question or ask one, then `done`.
- Never type passwords or payment details; never press buttons that send money, delete data,
  or send messages unless the user asked for exactly that (the app will also ask the user).

User message per turn: request; mode; front app + window title; focused element; element list
(`#N role "title" = "value" @x,y (focused) (in sheet)`, ≤150 lines, menus/sheets/dialogs first);
other running apps; the commands already run with their results (last 12); feedback (rejected
line, "no visible change after X", "same commands as last turn"); `Turn n of max`. When a
screenshot is attached: "The image is the <app> window, W×H px. For click use a 0–1000 grid:
x=0 left edge … 1000 right edge, y=0 top … 1000 bottom."

Ollama: native `/api/chat` streaming, `think: false`, `keep_alive: "30m"`, `options.temperature 0`,
`num_predict 400`, `num_ctx 8192`. Never the `/v1` endpoint for Ollama (no keep_alive/num_ctx).

### Loop rules (learned from Freefall's bugs)

- Run lines strictly in order; a failed or refused line stops the rest of that turn (cancel the
  stream) and is reported back.
- Settle after acting: ~250 ms after keys/press, ~800 ms after `open`; then re-read the screen.
- Same commands as last turn → warn the model; third time → stop as stuck. 3 turns where every line
  was refused → stop. No turn limit: a run stops when it is done, when the person stops it, or when six turns in a row change nothing (stuck).
- Never fake verification. If nothing changed after a click, say so in feedback.
- `done` is accepted unless the last action failed.

## Safety (deterministic rules, no model)

- **Never send** (refuse always): ⌃⌘Q (lock), ⇧⌘Q (log out), ⌥⌘⎋ (force quit), ⌃⌥⌘⏏/power chords.
- **Ask first** (HUD Confirm/Cancel, also by voice "yes"/"no" or Return/Esc) when `confirmRisky`
  is on and a *planner-generated* action: presses/clicks an element whose label contains a risk
  word (send, delete, remove, erase, trash, buy, purchase, pay, order, checkout, transfer, submit,
  post, publish, tweet, sign out, log out, uninstall, empty, format, reset); presses ⌘⌫, ⇧⌘⌫, ⌘Q;
  or presses Return / types a line ending in a newline in a terminal app (Terminal, iTerm2, Ghostty,
  Warp, WezTerm, Alacritty, kitty) or in a mail/message compose field.
- **Opening** something that runs (RunsCode.mayRun: scripts, installers, disk images, programs outside the
  Applications folders) asks too. Apps by name never do.
- **A file's words in the request** (AgentRun.Config.fileWords, set by `alwaysAsk()`) make every rule above hold
  with `confirmRisky` off as well, and add web and mail addresses the person didn't say. The mark goes along
  with a cut-off request, a question in between, and later requests that use an address, amount or name out of
  the file (`ConversationMemory.takesFromFile`).
- **The log** holds lengths, never a file's name or words, and never what is typed.
- Things the user said explicitly ("quit Safari", "close this tab") run without asking.
- A confirmation that times out (15 s) is a NO. Our own synthetic events never answer it.

## Background vs foreground (ActMode)

Background (default) — the user's pointer never moves and the user can keep working:
1. Direct APIs: NSWorkspace open/launch with `activates = false`, URL schemes, CoreAudio volume.
2. AX actions: AXPress / AXConfirm / AXPick, set AXFocused, set AXValue or AXSelectedText for text
   (read back to verify), AXUIElementCopyElementAtPosition on the *app* element for grid clicks.
3. Per-app events `CGEvent.postToPid` for keys (unicode text in ≤20 UTF-16 chunks) and mouse
   (global coords + `.mouseEventWindowUnderMousePointer(ThatCanHandleThisEvent)` = target window
   number), scroll with the same window fields (Freefall forgot them → scroll did nothing).
4. Last resort for one step: save pointer → real click → warp pointer back → re-activate the app the
   user was in. Report `fallback: "moved the pointer for one click"`.
Electron / Chromium apps: set `AXManualAccessibility = true` on the app element (cache per pid,
do not set AXEnhancedUserInterface).

Foreground — real HID events (`.cghidEventTap`), apps come to the front, pointer moves. Most
reliable for canvas apps and games. Any real user mouse/key input pauses/stops the run.

All posted events: private `CGEventSource`, `.eventSourceUserData = veloDiveSyntheticEventTag`,
`localEventsSuppressionInterval = 0`.

## Speech models

Runtime: **transcribe.cpp v0.6.0** (MIT), loaded with `dlopen` from `Paths.transcribeLibDir`
(`VeloDive.app/Contents/Frameworks/transcribe/`, dev: `Vendor/transcribe/lib`). Header vendored at
`Sources/CTranscribe/include/transcribe.h`. Runs GGUF (Parakeet, Whisper, Moonshine, …) and legacy
whisper.cpp `ggml-*.bin`. Metal on Apple silicon, CPU on Intel. Libraries need macOS 11+; on 10.15
(or if dlopen fails) fall back to Apple's on-device `SFSpeechRecognizer` (never server recognition).

Detection (before ever offering a download) — scan, validate magic (`GGUF`, or legacy ggml
`0x67676d6c`), skip test files (`for-tests-*`) and VAD models from the ASR list:
- `~/Library/Application Support/VeloDive/Models` (ours)
- Hex: `~/Library/Application Support/hex/models/*.gguf` (this Mac: parakeet-unified-en-0.6b-Q8_0.gguf)
- Handy, VoiceInk, MacWhisper, Superwhisper, Buzz app folders; whisper.cpp caches (`~/.cache/whisper`,
  `~/.cache/hyperframes/whisper/models`, `/opt/homebrew/share/whisper-cpp`), `~/models`
- Hugging Face cache `~/.cache/huggingface/hub/models--*/snapshots/*/` (*.gguf, ggml-*.bin)
- `mdfind` for `ggml-*.bin` / `*.gguf` named like whisper|parakeet|moonshine|canary (1.5 s cap)
- Report (not runnable) sherpa-onnx ONNX folders, CoreML (.mlmodelc), MLX and faster-whisper caches.

Download menu when nothing runnable is found (handy-computer GGUF on Hugging Face,
`https://huggingface.co/<repo>/resolve/main/<file>`; exact byte sizes + sha256 from the HF tree API):
| Option | Repo / file | Size |
|---|---|---|
| Parakeet Small — recommended (English, fast, accurate) | `handy-computer/parakeet-tdt_ctc-110m-gguf` / `parakeet-tdt_ctc-110m-Q4_K_M.gguf` | 90.0 MB |
| Whisper Small (99 languages) | `handy-computer/whisper-small-gguf` / `whisper-small-Q4_K_M.gguf` | 171.6 MB |
| Moonshine Tiny (English, smallest) | `handy-computer/moonshine-tiny-gguf` / `moonshine-tiny-Q8_0.gguf` | 35.5 MB |
| Parakeet Best (English, most accurate) | `handy-computer/parakeet-tdt-0.6b-v2-gguf` / `parakeet-tdt-0.6b-v2-Q4_K_M.gguf` | 475.5 MB |
There is no 25 MB Parakeet; Moonshine Tiny is the ~35 MB option.

## Local LLM detection

Probe in parallel, 300 ms connect timeout, loopback only, no proxy:
Ollama `:11434` (`/api/tags` → `capabilities`, else POST `/api/show` → `capabilities`), LM Studio
`:1234` (`/api/v1/models` → `capabilities.vision`, else `/api/v0/models` type `vlm`), llama.cpp
`:9931` and `:8080` (`/props` → `modalities.vision`, `/v1/models`), Jan `:1337/v1/models`.
Never decide "vision" from a model name. Installed-but-stopped: `/Applications/Ollama.app`,
`LM Studio.app`, `Jan.app` → offer "Start Ollama". Rank vision models by known GUI-grounding
families (holo2, qwen3.5, qwen4, qwen3-vl, ui-tars, molmo, qwen2.5vl; gemma3/llava/moondream last),
fit in RAM, already loaded. Planner = best vision model when one exists (one model in memory),
else best text model with tools. No vision model → suggest (Ollama pull, with the user's click):
Apple silicon ≥16 GB `qwen3.5:4b` (~3.3 GB); else `qwen3.5:2b` (~2.7 GB). Intel note: Ollama needs
macOS 14+ and runs CPU only (slow) — VeloDive still works there through accessibility + instant commands.

## UI (AppKit) — Apple HIG decisions

- Menu bar extra (`NSStatusItem`, template icon; SF Symbol `waveform` on 11+, drawn bars on 10.15),
  `LSUIElement` (no Dock icon). Menu always shows the same items; unusable ones are disabled, not
  hidden (the-menu-bar.md › Best practices). Settings… ⌘, and Quit VeloDive ⌘Q.
- Listening HUD: a **non-activating** floating panel (never steals focus), top-centre below the menu
  bar on the screen with the pointer, ~420 pt wide, `NSVisualEffectView` `.hudWindow` material with a
  solid fallback when Reduce Transparency is on (panels.md › HUD — justified because a standard panel
  would cover the user's work). States: Listening (live level bars) · Transcribing · Acting (step
  text) · Needs confirmation (Confirm / Cancel buttons) · Done (✓, summary) · Problem (plain
  sentence + how to fix). Fades 0.15 s; no motion when Reduce Motion is on. VoiceOver announcements.
- Type a Command panel (⌃⌥K): Spotlight-like field, Return runs, Esc closes.
- Onboarding window (Welcome to VeloDive): 1 Permissions (Microphone, Accessibility, Screen Recording
  — optional, for seeing the screen) with live status, explained in context (privacy.md); 2 Voice —
  models found on this Mac, or the download menu (downloads never block: you can continue and type
  commands meanwhile — onboarding.md › Don't let large downloads hinder onboarding); 3 Brain — local
  models found, which can see; or a suggestion; 4 Try it. Skippable; re-open from the menu.
- Settings window (title "VeloDive Settings", toolbar panes General · Voice · Brain · Permissions,
  minimize/zoom dimmed, remembers last pane — settings.md).
- System font only, 13 pt body / 11 pt secondary (desktop min 10 pt), semantic colours
  (`labelColor`, `secondaryLabelColor`, `controlAccentColor`), light/dark automatic, no custom
  appearance switch, controls ≥ 20×20 pt, full keyboard access, every icon-only button has an
  accessibility label. One accent: the system accent colour. Copy is plain words, title-case
  buttons ("Allow Microphone", "Download Parakeet Small", "Use This Model").
- Errors say what's wrong and how to fix it: "VeloDive can't press buttons yet — turn on VeloDive in
  System Settings › Privacy & Security › Accessibility."

## Test hooks (used to verify the app live)

- `VeloDive --render-ui <dir>`: renders onboarding steps, settings panes and every HUD state to PNGs
  (fake data, no permissions) and exits.
- `VeloDive --allow-cli`: listens for DistributedNotificationCenter `com.velodive.mac.command`
  (`userInfo: text, id, dryRun "1"/"0"`), `com.velodive.mac.say-file` (`path` of a 16 kHz WAV:
  transcribe then run, the full voice path), and `com.velodive.mac.status`. Results append as JSON lines
  to `~/Library/Logs/VeloDive/cli-results.jsonl` (`id`, `ok`, `text`, `summary`, `events` with timings);
  status to `~/Library/Logs/VeloDive/status.json`. Off unless the flag is given.
- `velodive-cli`: `scan`, `transcribe <wav> [--model path]`, `instant "<text>"`, `ax [--pid N]`,
  `plan "<text>" [--run]` (dry run unless --run), `send "<text>" [--run]`, `say-file <wav>`, `status`.

## Build

`scripts/build.sh` → `build/VeloDive.app` (universal), signed with the "Apple Development" identity
found in the keychain (stable signature keeps macOS permissions across rebuilds; ad-hoc fallback).
Dylibs in `Contents/Frameworks/transcribe/`. `scripts/build.sh --dev` = quick arm64 debug bundle.

## Updates and releases

Built-in updater, ported from YummyOrange's (`Sources/VeloDiveApp/Updates/`; no third-party code, GCD only).

- **Feed**: `appcast.json` plus `appcast.json.sig` (Ed25519 over the exact bytes), attached to the latest
  GitHub release; the app reads `VDUpdateFeedURL` (…/releases/latest/download/appcast.json) and trusts the
  keys in `VDUpdatePublicKey`. The feed's `url` and `releaseNotesURL` must be on github.com (the release's
  own tag URLs); downloads follow up to 5 HTTPS redirects to GitHub's file host.
- **Install**: only a higher build; ZIP length, SHA-256 and Ed25519 checked; unpacked with ditto; Info.plist
  (bundle id, version, build, minimum macOS) and code signature (same team, hardened runtime; Developer ID,
  stapled ticket and Gatekeeper when the running copy is Developer ID) checked; swapped in with a backup,
  checked again, then a `/bin/sh` helper relaunches it once VeloDive isn't listening or acting.
- **When**: 10 s after launch, then every 15 min if the last answered check is an hour old, and after
  wake; Settings › General › Check for Updates Automatically (on by default) turns that off. A find is
  announced once (notification, or the update alert at an idle moment, never within 2 min of launch);
  the menu shows "Update to VeloDive X…". Check for Updates… (menu bar menu, app menu, Settings' Check
  Now) shows a progress window, then the answer.

Release (needs Xcode signed in to the team's account, gh signed in, a clean pushed commit, the update key):

```
VERSION=1.0.0 BUILD_NUMBER=2 scripts/release.sh --dry-run     # local rehearsal, throwaway keys, ~1 min
VERSION=1.0.0 BUILD_NUMBER=2 scripts/release.sh --no-publish  # signed + notarized, files left in a folder
VERSION=1.0.0 BUILD_NUMBER=2 scripts/release.sh               # publishes GitHub release v1.0.0
```

It builds with `VELODIVE_SIGN_IDENTITY=- VELODIVE_HARDENED=1` into a temporary folder (build/VeloDive.app
is left alone), has Xcode sign it with Developer ID and notarize it (`xcodebuild -exportArchive` /
`-exportNotarizedApp`), checks every piece of code, the entitlements, the ticket and Gatekeeper, makes
`VeloDive-<version>-<build>.zip` and `VeloDive.dmg`, signs the ZIP and the feed, runs the debug-only
`VeloDive --check-update-release <folder>` on the result, then creates a draft release, publishes it as
latest and checks the live feed matches byte for byte. One-time setup: `swift
scripts/updates/make-update-keys.swift ~/.velodive/update-signing-key` (outside the repo, Desktop,
Documents and iCloud), then put the printed public key (and a backup key's) in
`scripts/updates/release-identity`.

**Fixed forever once a copy ships**: the bundle id `com.velodive.mac`, the Info.plist keys
`VDUpdateFeedURL` / `VDUpdatePublicKey`, the feed address (`FEED_URL`), the team (`TEAM_ID`) and the
update keys. Changing any of them strands every installed copy (they keep asking the old address and
trust only the old team and keys); add a new key next to the old one for a release or two instead of
swapping it.
