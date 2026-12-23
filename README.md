# VeloDive

**Talk to your Mac. It does the work.** Hold a key, say what you want, let go.

> "Open Safari and search for the weather in Tokyo." · "Reply to this email saying I'm in." ·
> "Find the Supabase invoice and tell me how much is due." · "Draw an apple in the whiteboard." · "Undo."

One native Swift app for macOS. Free, open source (MIT), and private by default: your voice,
your screen and your files stay on your Mac. If you choose an online model, your words,
screenshots, and the names and text of files VeloDive looks at go to that company.

**[⬇ Download VeloDive for Mac](https://github.com/furqan4545/VeloDive/releases/latest/download/VeloDive.dmg)**
(macOS 10.15 or later, Apple silicon and Intel; signed and notarized by Apple). It updates itself.

**Website:** [velodive.com](https://velodive.com) · **Guides:** [all guides](https://velodive.com/blog) ·
[VeloDive vs Skydive](https://velodive.com/blog/velodive-vs-openai-skydive) ·
[free Skydive alternatives](https://velodive.com/blog/openai-skydive-alternatives) ·
[control a Mac by voice](https://velodive.com/blog/control-mac-with-voice)

<p align="center">
  <img src="docs/media/onboarding.gif" width="560" alt="VeloDive's setup window, step by step">
</p>
<p align="center">
  <img src="docs/media/hud.gif" width="640" alt="The VeloDive bar: listening, planning, working, done">
</p>

## Features

| Feature | How it works |
|---|---|
| **Voice in, on your Mac** | Hold **fn + ⌃** and talk. Speech becomes text on the device with [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) (Parakeet, Whisper, Moonshine): about 40 ms for a 5 s sentence. It reuses models other apps already downloaded. |
| **Hands-free** | **⌃⌥H**: the mic stays on and VeloDive acts when you pause. Optional wake word ("Velo"). **Only listen to my voice**: a voiceprint made on your Mac ignores the TV and other people. |
| **Uses apps like a person** | Each step it gets a fresh picture of the screen plus the app's list of buttons and fields (`#12 button "Send"`). The model writes one short command per line (`press #12`, `type …`, `key cmd+t`); each runs the moment it is written, and VeloDive reads back what happened. It clears pop-ups first and only says done when it sees the job is done. |
| **Fastest way first** | Before acting it picks the fastest sure way: a terminal command (`run mkdir -p …`, `run mv -n …`, whose output it reads back exactly), then a keyboard shortcut, then a button, clicking last. Files and folders take seconds instead of minutes of clicking. It makes, moves and deletes files (rm, or the Trash) inside your home folder; it never uses sudo, never touches macOS or your main folders themselves, and can't read your keys or send files off the Mac. |
| **Finds and reads your files** | "Find last month's invoice for the beauty client", "open the lease", "how much is due?" Any file on the Mac by part of its name, kind, folder, time or what is written in it: 2 to 25 ms over 284,000 names, with no AI for a plain name. Close names come as buttons; click one or say "the second one". Reads PDF, Word, Excel, text files and scans. |
| **Works in the background** | Acts through macOS accessibility, so your pointer and keyboard stay yours while it works. A glowing AI cursor shows where it acts. Pick **Act in the Foreground** in the menu to watch it use the real mouse. |
| **Drawing and moving things** | Real held-mouse strokes: `drag` paths and `draw circle / ellipse / rect / line / curve`, up to 12 strokes in one reply. `watch 5` shows the model 10 numbered pictures from 5 seconds, for videos, animations and games. |
| **Talks back** | Kokoro voice (female or male), made on your Mac; a reply starts in about half a second. Says "On it" the moment it takes a clear request, then the answer or result. |
| **Asks when unsure** | Unclear words get a question ("Did you mean Stronger by Kanye West?"), never a guess. **Ask Before Risky Actions** confirms sends, deletes, buys and Terminal commands; switch it off to let it work alone. |
| **Your choice of brain** | Default: **Muse Glimmer 1.5** (30B, sees pictures) in llama.cpp on your Mac. Also Ollama, LM Studio and Jan models, or online: your ChatGPT plan, or an OpenAI, Claude, OpenRouter or DeepSeek key; then your words, screenshots, and the names and text of files it looks at go to that company. |
| **Remembers** | Recent requests word for word, plus a summary that keeps people, names and facts. All on your Mac. |
| **Updates itself** | Checks GitHub for a new version after launch and every hour, tells you once, and installs it with one click. Every update is signed and checked before it replaces the app. |
| **Always stoppable** | **Esc twice**, say "stop", or press Stop on the bar. A held mouse button is always let go. |

<table>
  <tr>
    <td><img src="docs/media/onboarding-brain.png" alt="Choose the brain"></td>
    <td><img src="docs/media/onboarding-permissions.png" alt="Permissions"></td>
    <td><img src="docs/media/onboarding-my-voice.png" alt="Only listen to my voice"></td>
  </tr>
  <tr>
    <td><img src="docs/media/settings-ai-model.png" alt="Settings: AI model"></td>
    <td><img src="docs/media/settings-hands-free.png" alt="Settings: hands-free"></td>
    <td><img src="docs/media/settings-voice.png" alt="Settings: voice"></td>
  </tr>
  <tr>
    <td><img src="docs/media/hud-working.png" alt="Working, with what the AI sees"></td>
    <td><img src="docs/media/hud-plan.png" alt="A planned task"></td>
    <td><img src="docs/media/command-panel.png" alt="Type a command"></td>
  </tr>
</table>

More screens: [docs/media/settings.gif](docs/media/settings.gif).

## Why VeloDive

Other open-source computer-use agents are research code, frameworks, abandoned, or several
programs glued together. VeloDive is one app you talk to.

| | **VeloDive** | [Freefall](https://github.com/walidboulanouar/freefall) | [cua](https://github.com/trycua/cua) | [UI-TARS desktop](https://github.com/bytedance/UI-TARS-desktop) | [Agent S](https://github.com/simular-ai/Agent-S) | [Self-Operating Computer](https://github.com/OthersideAI/self-operating-computer) | [Open Interface](https://github.com/AmberSahdev/Open-Interface) | [macOS-use](https://github.com/browser-use/macOS-use) |
|---|---|---|---|---|---|---|---|---|
| Talk to it | ✅ key or hands-free | ✅ key | ❌ | ❌ | ❌ | ✅ `--voice` | ❌ | ❌ |
| Talks back | ✅ on by default | ✅ off by default | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| Leaves your pointer alone | ✅ | ✅ Background mode | ✅ | ❌ real cursor | — | ❌ real cursor | ❌ real cursor | — |
| Runs fully on your Mac | ✅ | ✅ | — | — | ✅ Ollama | ✅ Ollama | ❌ OpenAI | ❌ cloud (local planned) |
| One native app | ✅ Swift | ❌ Swift + Python + Rust | ❌ SDK | ❌ Electron | ❌ Python | ❌ Python | ❌ Python | ❌ Python |
| Macs it runs on | 10.15+, Apple silicon and Intel | 14+, Apple silicon only | 14+ (driver) | — | 14+, Apple silicon (app) | — | — | — |
| Status (21 Dec 2026) | active | active | active | **archived** | active | last push Oct 2026 | active | **archived** |
| Open issues | 0 | 399 | 791 (194 bugs) | 353 (173 bugs) | 35 | 81 (30 bugs) | 24 | 13 |

✅ yes · ❌ no · — not stated in that project's README. Issue counts from GitHub on 21 Dec 2026.

**What goes wrong in the others** (from their issues, READMEs and code; Freefall in detail in
[docs/FREEFALL-STUDY.md](docs/FREEFALL-STUDY.md)):

- **Freefall:** the Swift app and the Python brain lose each other (tasks fail after 1–2 s; a
  settings change stops the brain). It reports "done" when nothing was typed. Its AI safety gate
  once pressed Delete without asking. Background typing and scrolling often do nothing. Speech
  model downloads break. No Intel Macs, nothing before macOS 14.
- **UI-TARS desktop** and **macOS-use** are archived: no more fixes.
- **Self-Operating Computer** and **Open Interface** move your real mouse (pyautogui), so you
  can't use the Mac while they work.
- **cua** and **Agent S** are frameworks and benchmarks for developers, not an app you talk to.

What VeloDive does differently: one Swift program with speech inside it, fixed safety rules
instead of an AI guessing, a read-back check after every action, events aimed at the right
window, and an honest note whenever it had to borrow your pointer (drawing does, for a few
seconds).

## How a request runs

1. **Hear:** fn + ⌃ (or hands-free) → text on your Mac in ~40 ms.
2. **Understand:** the brain works out what you meant from your words, its memory and the
   screen. Unclear → it asks you. Clear → "On it."
3. **Act, check, repeat:** picture + button list → the fastest way (a terminal command, a shortcut,
   a button, a click) → each line runs at once → VeloDive reads back the result → next step.
4. **Finish:** only when the screen shows the job is done, then it says what it did.

Speed on an M5 Pro with Muse Glimmer 1.5: voice to text 40 ms, "On it" 0.1 s, understanding
13–20 s, each AI step 20–40 s. The brain is the slow part; a smaller model is faster.

## Recreate the project

**You need:** a Mac with macOS 10.15+ (Apple silicon with 32 GB+ memory for the local brain),
Apple's Command Line Tools (no Xcode) and Git.

```sh
# 1. Get and build the app (about a minute)
xcode-select --install                      # once
git clone https://github.com/furqan4545/VeloDive && cd VeloDive
scripts/build.sh                            # → build/VeloDive.app and build/velodive-cli

# 2. The local brain: Muse Glimmer 1.5 in llama.cpp (skip if you use Ollama or an online model)
scripts/glimmer/build-llama.sh              # builds llama.cpp into ~/models/llama.cpp (3–6 min)
scripts/glimmer/download.sh                 # 19.3 GB into ~/models/Muse-Glimmer-1.5-30B-GGUF
mkdir -p ~/models/glimmer-tools && cp Resources/LocalModels/glimmer-server.sh ~/models/glimmer-tools/
                                            # VeloDive starts it on 127.0.0.1:9931 when needed

# 3. Run
open build/VeloDive.app
```

The setup window walks you through the rest, one step per screen:

1. **Brain:** this Mac, your ChatGPT plan, or an API key.
2. **Permissions:** Microphone, Accessibility and Screen Recording (all three are needed).
3. **Hearing:** it finds a speech model you already have, or downloads one (Parakeet Small, 90 MB).
4. **Only my voice** (optional): read three sentences to make your voiceprint. Its voice engine is a one-time download (about 48 MB), fetched when you turn it on.
5. **Speaking:** downloads the Kokoro voice (290 MB with its engine, into `~/models`).
6. **Try it:** hold fn + ⌃ and say "open Safari".

**Keys:** fn + ⌃ talk · ⌃⌥K type a command · ⌃⌥H hands-free · Esc Esc stop.

## Build and test

| Command | What it does |
|---|---|
| `scripts/build.sh` | Release build: Apple silicon and Intel in one signed app |
| `scripts/build.sh --dev` | Quick build for this Mac only |
| `VELODIVE_VOICE_PACK=1 scripts/build.sh --dev` | The same with the Only-my-voice engine inside (from `~/models/velodive-voiceprint`), so it needs no download |
| `scripts/make-voice-pack.sh --dry-run` | Makes and checks the voice pack locally (`--publish` makes the real one and puts it on GitHub) |
| `open build/VeloDive.app --args --allow-cli` | Lets `velodive-cli` drive the running app |
| `build/velodive-cli status` | Talk key, permissions, models, live stream |
| `build/velodive-cli send "scroll down"` | Runs a request as a dry run (`--run` to act, `--speak` to hear it) |
| `build/velodive-cli plan "open Downloads"` | Shows the AI's steps without pressing anything |
| `build/velodive-cli parse "draw circle 500 500 100"` | How VeloDive reads a model's command |
| `build/velodive-cli ack "call her"` | Whether it says "On it" at once or waits for the brain |
| `build/velodive-cli shell "rm -rf ~/x"` | Whether a model's terminal command would run (add `--run` to run an allowed one) |
| `scripts/check-files.py build/velodive-cli` | 57 file jobs on throwaway folders: is every file kept, and is what VeloDive says about them true? |
| `build/VeloDive.app/Contents/MacOS/VeloDive --render-ui /tmp/ui` | Draws every screen to PNG with fake data |

Code rules: Swift 5 mode, AppKit only, no async/await, so the same code runs on macOS 10.15.
Logs: `~/Library/Logs/VeloDive/velodive.log`.

## Project layout

```
Sources/VeloDiveShared    types, settings, the "On it" rules
Sources/VeloDiveSpeech    mic, hands-free, speech models, the Kokoro voice
Sources/VeloDiveBrain     understanding, planning, the step loop, safety rules, memory
Sources/VeloDiveControl   reading apps, screen pictures, clicking, typing, drawing
Sources/VeloDiveApp       menu, the bar, AI cursor, setup window, Settings
Sources/velodive-cli      the test tool
scripts/                  build.sh, glimmer/ (llama.cpp, download, server)
docs/                     USING.md, ARCHITECTURE.md, FREEFALL-STUDY.md, media/
```

More detail: [docs/USING.md](docs/USING.md) (what you can say, safety rules) ·
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) (how it is built).

## Credits and licence

[transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) and
[ggml](https://github.com/ggml-org/ggml) run the speech models,
[llama.cpp](https://github.com/ggml-org/llama.cpp) runs Muse Glimmer and the voice, and
[Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M) by hexgrad (Apache 2.0) is that voice.
[Freefall](https://github.com/walidboulanouar/freefall) showed the way; VeloDive is a
from-scratch rebuild of its ideas as one native app (adapted snippets are marked in the code).
Licence texts: [NOTICE](NOTICE). VeloDive is [MIT](LICENSE).
