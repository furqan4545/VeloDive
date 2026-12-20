# How Freefall works, and what we took from it

Studied 18 Dec 2026 from github.com/walidboulanouar/freefall (version 0.3.0, MIT licence,
about 104,000 lines). Nine readers went through the code area by area, one ran it on this Mac,
and one checked the speech and vision options. Every claim below has a file and line in
`docs/study/*.json`.

## The short version

You hold a key and talk. Freefall turns your words into text, looks at your screen, asks an AI
model what to do, and then moves the mouse and types for you.

It is built as **three programs talking to each other**:

1. A **Swift Mac app**: the menu bar icon, the microphone, screenshots, and the mouse and keyboard.
2. A **Python "brain"**: the speech model, the AI planner, and the safety checks.
3. **Rust apps** for Windows and Linux (preview).

The Mac app and the Python brain talk over a local network connection, with 34 kinds of message.

## How one request flows

1. **Voice.** Hold ⌃Space. The app records the microphone and sends the sound to the Python brain in
   small pieces. The brain turns it into text: with a cloud model, or offline with Parakeet or Whisper.
2. **Instant commands.** Short, exact phrases like "scroll down", "open Safari" or "new tab" skip the AI
   completely. On their own test, a scroll lands **6 ms** after you stop talking.
3. **Seeing.** For everything else, the app streams the screen (at most 1280 px wide, only when
   something changed). In one mode it also reads the list of buttons and fields from macOS
   accessibility, numbered #1, #2, …
4. **Planning.** The AI model writes tiny commands, one per line: `click 640 360`, `press #12`,
   `type hello`, `key cmd+t`, `done`. The big trick: **each line runs the moment it is written**, while
   the model is still writing the next one.
5. **Safety.** Every line goes through a "gate" first: fixed rules plus, by default, a second AI model
   that scores how risky it is. Risky steps ask you first.
6. **Acting.** The Mac app moves the mouse and types. In "background" mode it tries to act on an app
   without moving your pointer.
7. **Checking.** It waits for the screen to change, sends a fresh picture, and loops until the model
   says `done`.

You can stop it by pressing Esc twice. Touching the mouse or keyboard pauses it.

## What we measured on this Mac (M5 Pro, macOS 27.2)

| Test | Result |
|---|---|
| Freefall's Swift app builds with Command Line Tools only | yes, 23 s, Apple chips only, macOS 14+ |
| Offline dry run (`make demo`) | works; first run 4.9 s, then 0.5 s |
| Fast part of their test suite | 599 passed, 0 failed |
| Parakeet 0.6B speech-to-text on the CPU (their way) | 70–110 ms per command after a 0.65 s load |
| Your Ollama `qwen4:35b-a3b` looking at one screenshot | 1.5 s warm, 12 s the first time (model load) |
| Same model, text-only question | 0.57 s |

## Why it is buggy

From their open issues and git history, the main themes:

1. **The two programs lose each other.** Tasks fail after 1–2 seconds and the brain never hears about
   them. Switching modes disconnects. The brain stops after a settings change, or a port is already
   in use. This is the biggest source of bugs, and it comes straight from the split design.
   Their own numbers show the split doesn't even buy speed (it adds only 7–26 ms).
2. **It says "done" when nothing happened.** Typing in background mode reports success while no
   text appears. It fires input and never reads back what actually happened.
3. **The safety gate is unpredictable.** The AI risk score gives different answers for the same click.
   Once it pressed Delete without asking. It also asks too often (every Return key), so unattended
   tasks time out. A typo in the settings file can switch confirmations off.
4. **It doesn't see what's on your Mac.** It finds vision models by matching names, so it missed your
   `qwen4`, which can see. It ignores speech models other apps already downloaded and would
   download 670 MB again.
5. **Background mode is half done.** Scroll events go out without saying which window they're for, so
   they do nothing. Key presses to an app in the background are often ignored. It has no time limit
   when an app is frozen, so one frozen app can stall it for 6 seconds.
6. **Speech model downloads break** because the pinned file versions on Hugging Face moved (filed
   four times).
7. **No Intel, no older macOS.** It needs macOS 14 and Apple chips. Its offline speech needs Python
   3.12 and a pinned ONNX Runtime. The default Parakeet file "invents text" on Intel CPUs.

## What VeloDive keeps

- Instant commands that skip the AI.
- Running each AI line the moment it is written.
- Numbered accessibility elements (`press #12`) instead of guessing pixel positions.
- Keeping the model loaded and warm.
- One small system prompt that never changes, so the model can reuse it.
- Fixed safety rules: keys it never sends, risky words, terminals ask first.
- Esc twice to stop, and tagging its own events so it can never approve itself.
- The Carbon press-and-release hot key (needs no permission, works on every macOS).
- Freefall's fixes for the microphone and for keyboard layouts.

## What VeloDive changes

- **One Swift program**, no Python and no network link inside the app.
- **Speech runs in the app** through transcribe.cpp. It's 14 MB, uses the graphics chip on Apple
  Macs and the CPU on Intel. It reads Parakeet, Whisper and Moonshine files, including the ones
  other apps already downloaded. On this Mac: **36 ms** for a 4.7 s sentence with Parakeet.
- **It finds models properly**: it asks Ollama and LM Studio what each model can do, and scans the
  folders of other voice apps before ever offering a download.
- **Background mode done right**: accessibility actions first, events aimed at the right window,
  read-back checks, and an honest note when it had to move the pointer.
- **No AI in the safety check.** Fixed rules only: they're instant and give the same answer every time.
- **Runs on macOS 10.15 to 27, on Intel and Apple chips**, in one universal app.
