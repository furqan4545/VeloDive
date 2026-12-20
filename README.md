# VeloDive

[velodive.com](https://velodive.com) · open source (MIT) · called Sayso while it was being built

Use your Mac by talking. Hold a key, say what you want, let go. VeloDive does it.

> "Open Safari and search for the weather in Tokyo."
> "Open TextEdit and write I am Ali."
> "Scroll down." "Undo." "Turn the volume up."
> "Reply to this email saying I'm in."

Your voice becomes text on your Mac in about 40 ms. Every request goes to an AI model on
your Mac (since 20 Dec 2026, Muse Glimmer 1.5; simple commands run without AI only when no
model is running). The model uses the app for you, the way ChatGPT's computer use
does: at every step it gets a fresh picture of the app's window and the app's list of
buttons and fields, does the next step, then looks again. It deals with pop-ups first, and
it only says it's done when it can see the job is done.

With a local model, everything stays on your Mac: VeloDive only talks to AI apps on this
computer (Ollama, LM Studio, llama.cpp or Jan). If you'd rather not run a model yourself,
connect an online one in Settings › Brain: your own ChatGPT plan (Sign in with ChatGPT), an
OpenAI API key, or a Claude API key ([Online models](#online-models)). It is one small native app, a 4.8 MB program plus a 14 MB
speech engine, for macOS 10.15 to 27 on Apple silicon and Intel.

**Contents:** [Quick start](#quick-start) · [Talking to VeloDive](#talking-to-velodive) ·
[What happens when you ask](#what-happens-when-you-ask) · [Models](#models) · [Online models](#online-models) ·
[Permissions](#permissions-and-why) · [Privacy](#privacy) · [Speed](#speed) ·
[velodive-cli](#testing-with-velodive-cli) · [Building](#building) ·
[Intel and macOS 10.15](#intel-macs-and-macos-1015) · [Troubleshooting](#troubleshooting)

More: [docs/USING.md](docs/USING.md) lists what you can say, the hands-free words and the
safety rules. [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) explains how VeloDive is built.

## Quick start

You need Apple's Command Line Tools (no Xcode). VeloDive is built with Swift 6.4.

```sh
xcode-select --install     # once, if you don't have the tools yet
scripts/build.sh           # makes build/VeloDive.app and build/velodive-cli
open build/VeloDive.app
```

The first time, a short setup guide ("Welcome to VeloDive") takes you through four steps:
permissions, a voice model, a brain model, and a first try. **Set Up Later** skips it, and
**Setup Guide…** in the VeloDive menu opens it again.

VeloDive has a Dock icon and a menu bar icon (a small sound wave). The menu bar icon opens the
VeloDive menu:

- what VeloDive is doing now, and which key to hold
- **Hands-Free Listening** (⌃⌥H) and **Type a Command…** (⌃⌥K)
- **Stop**
- **Act in the Background** / **Act in the Foreground**, and **Ask Before Risky Actions**
- **Setup Guide…**, **Settings…** (⌘,) and **Quit VeloDive**

Clicking the Dock icon, or opening VeloDive again from Finder, opens Settings (or the setup
guide, until you finish it). That helps when the menu bar icon is hidden behind the camera
notch.

## Talking to VeloDive

### Hold the talk key

1. Hold the talk key. **Listening** shows at the top of the screen.
2. Say what you want, then let go.
3. VeloDive shows each step at the top of the screen, then a short result.

The talk key is **Right Option (⌥) on its own** unless you change it. A shortcut always
works too: **⌃⌥Space** (Control-Option-Space) by default. If macOS already uses ⌃⌥Space to
switch keyboard languages on your Mac, VeloDive picks a free shortcut once (such as ⌃⇧Space)
and says so in Settings › General.

- Talking while VeloDive works stops the old request, and the brain reads your new words
  together with it: the rest of your sentence after a pause joins it, a correction ("no,
  wait, write … instead") undoes what it already did and does the new thing, something
  different replaces it, and talk that wasn't meant for VeloDive (the TV, someone in the room)
  lets it go on. Your memory keeps the joined request as one.
- A quick tap of Right Option, or Right Option inside a shortcut like ⌥E, does nothing.
- Right Option needs the Accessibility permission to work in other apps. The shortcut
  needs no permission.

**To change the talk key**, open Settings › General:

- **Talk:** choose **Hold Right Option (⌥) alone**, or **Hold** *your shortcut* **only**.
- **Shortcut:** click the button, then press the new keys. A shortcut must use ⌃ or ⌘.
  Keys that macOS or most apps need (⌘Q, ⌘C, ⌘V, ⌘Space, ⌃⌥K, ⌃⌥H and others) are
  refused. **Use Default** puts ⌃⌥Space back.

VeloDive takes the shortcut before any app sees it. If you pick ⌘F, for example, other apps no
longer get ⌘F for Find.

**On the Mac VeloDive was made on, the talk key is ⌘F** ("Hold ⌘F only"), because Right Option
also starts the Hex dictation app there. If another app already listens to Right Option, do
the same: record a shortcut, then choose **Hold** *shortcut* **only**.

### Type instead: ⌃⌥K

Press **⌃⌥K** (Control-Option-K), or choose **Type a Command…** in the menu. A box like
Spotlight opens. Type what you want and press Return. Esc closes the box, and ↑ and ↓ bring
back recent commands. The app you were using stays in front, so VeloDive works on that app.
Typing works even before you have a voice model.

### Hands-free mode: ⌃⌥H

With hands-free listening on, the mic stays on and there is no key to hold. Say what you
want, and VeloDive acts when you pause (after about 0.7 s of quiet).

- **Turn it on:** ⌃⌥H, **Hands-Free Listening** in the menu, **Listen all the time** in
  Settings › General, or say or type "hands-free on" or "start listening".
- **Turn it off:** ⌃⌥H again, the menu, or say "stop listening" or "hands-free off".
- While it's on, the menu bar icon has a ring around it.
- **Wake word (optional):** fill in **Only act when I start with:** in Settings › General,
  for example `VeloDive`. Then only phrases that start with it count: "VeloDive, open Notes".
  "Hey VeloDive…" and "Say so…" work too. Say just "VeloDive", and the next phrase (within 8 s)
  counts without it. Leave the box empty to act on everything you say.
- **While a request runs:** "stop", "cancel", "wait" or "never mind" stops it. "Yes" or
  "no" answers its question, even without the wake word. Anything else goes to the brain
  with the running request, which decides whether it continues, corrects or replaces it.
  A phrase ends after 1 s of quiet, so a short thinking pause doesn't cut you off.
- **Ignored:** fillers ("um", "okay", "yeah"), noise that the voice model turns into
  "Thank you.", one stray word, and a "yes" or "no" when nothing was asked. "Okay" or
  "yeah" on its own never confirms a risky step. Safe one-word commands still work, like
  "undo", "copy", "paste", "save", "mute" and "next".
- Holding the talk key pauses hands-free listening until you let go.
- If it was on when you quit, it comes back on at the next launch (once the mic is allowed).
- If the mic stops working, hands-free turns itself off and tells you what to check.

In a noisy room or a meeting, set a wake word, so talk around you doesn't start requests.

### Stop: Esc twice

Press **Esc twice** (within 1 second) to stop everything: listening, the request, a question.
You can also click **Stop** on the bar at the top of the screen, choose **Stop** in the
menu, or say "stop" in hands-free mode. In foreground mode, touching the mouse or keyboard
stops VeloDive too.

### When VeloDive asks first

Before a risky step the AI chose (sending, deleting, buying, posting, quitting an app,
pressing Return in Terminal or in a message box), VeloDive stops and asks:

- **Confirm**, or say or type "yes", to go ahead.
- **Cancel**, Esc, or say or type "no", to stop there without doing that step.

Return never confirms, so a Return typed in another app can't approve anything. No answer
in 15 seconds means no. The keys for lock screen, log out and Force Quit are never sent.
Things you asked for yourself ("quit Safari", "close this tab") run without a question.
Turn the questions off with **Ask Before Risky Actions** in the menu or Settings › General.
[The full rules.](docs/USING.md#questions-before-risky-steps)

## What happens when you ask

1. **Voice to text, on your Mac.** About 40 ms for a 5-second phrase.
2. **The AI works out what you meant, before anything opens** (Settings › General ›
   Understanding › Think before acting, on by default). With thinking on, the brain reads the
   words speech recognition wrote down, together with your last few requests and the app in
   front, and rewrites them as one clear request:
   - misheard names are fixed: "search Kani West Music" becomes a search for "Kanye West music",
     and "open text it and write I am Ali and make it bolt" becomes TextEdit and bold;
   - repeats and restarts are dropped: "open open browser, open Safari" means "Open Safari";
   - "it", "that" and "there" come from your earlier requests: "search it on YouTube", said
     after the Kanye West search, searches YouTube for "Kanye West music" in Safari.
   - requests build on each other: "open browser and search Kanye west song", then "search it on
     YouTube", then "play the first one" plays the first YouTube result for Kanye West songs, all
     in Safari.
   - it sees your screen: a picture of the whole screen goes with your words, so "whatever you
     see on my screen, remove the screenshots that have means" means the meme pictures in front
     of you ("means" fixed to "memes"), not a search for files named "means". Things you pick by
     what they show (memes, the cat one, the budget one) are picked from the picture ("the 1st,
     3rd and 5th"), and the plan turns them into full file names before anything moves.
   It takes 1-7 s with `qwen4:35b-a3b`. If it hasn't begun its reply 7 s after it starts
   answering, VeloDive asks again without thinking (about 2 s), so an unclear sentence never stalls
   it. A question like "did that work?" is answered, and never sends, deletes or buys anything
   again: if the AI reads it that way, VeloDive asks you first. The log
   shows each one: `understood in … heard “…” -> means “…” (fixed: …)`. The exact words qwen gets:
   [docs/what-qwen-is-told.md](docs/what-qwen-is-told.md). Everything after this step works on the rewritten request. Turn the
   option off to go back to running simple commands on your exact words, with no AI.

   **It asks when it can't tell.** "open my brother's website", with nothing in memory about a
   brother, shows a question at the top of the screen: *What's your brother's name or website
   address?* Your next words are the answer: "it's apple.com" opens apple.com.

   **It remembers, like a chat with Claude.** Every request is saved with what VeloDive understood
   and what it did, and it stays after you quit:
   - ask about it: "what was my last request?", "what did I search for on YouTube at the start?";
   - tell it things to keep: "remember that my sister's name is Aisha" saves the fact and changes
     nothing on your Mac; later, "play a song by my favorite artist" uses the fact you gave it.
     "forget that my sister is Aisha" removes it. It never keeps passwords, PINs, codes or card
     numbers ("I don't keep passwords…"), and hides any it hears in the requests it saves;
   - it never runs out of room: once there are 24 requests, they get long, or the oldest is 2
     hours old, the brain summarizes the older ones while VeloDive is idle (about 3 s) and keeps the
     8 newest word for word. Facts you asked it to keep are never summarized away.
   Settings › General › Memory shows what it remembers and forgets it all.
3. **Simple commands, only when no AI model is running** (since 20 Dec 2026 the model
   understands, plans and does every request itself, these included: the shortcut once cut
   "and play the first video" off a request): open, switch to or quit apps; open
   websites and folders; web searches; new tab, close tab, copy, paste, undo, save;
   scrolling; keys ("press command shift 4"); typing ("type hello world"); volume and
   music; screenshots; and clicking a button by its name ("click Send"). Join them with
   "then": "open Safari and then new tab". [All simple commands.](docs/USING.md#simple-commands)
4. **Everything else goes to the AI, one step at a time (computer use).** No plan is written up
   front (since 20 Dec 2026). Every turn the model looks at the screen and asks: is what the person
   wants already done here? Then it stops. Is what I'm looking for on this screen? Then it acts on
   it. If not, it does only the one next step, then asks again on the new screen. Its own "done"
   on a fresh picture ends the run (no second checker with Muse Glimmer). At each step:
   - VeloDive takes a fresh picture of the app's window, even when the window is behind other
     windows. At the same time it reads the app's list of buttons and fields (what macOS
     Accessibility reports), numbered #1, #2, #3…
   - For a task with several parts, the AI first writes a short plan (1-8 steps), thinking
     lightly before it writes (about 4 s; full thinking took 33 s for the same plan).
   - Then it writes ONE action per turn: press #4, type #19 I am Ali, key cmd+s, click a spot
     on the picture (it can add the name of what is there, "click 412 603 Pause button", and
     VeloDive clicks that exact control), scroll, open an app, or say something to you. Two lines
     are allowed together: typing then Enter (VeloDive checks the text is in the field before
     pressing Enter), and an action then "waitfor <words>".
   - VeloDive does the action, then tells the AI what it really did ("clicked on a group in
     Claude's window"), what changed on screen, and its own check: ✓ it worked, ✗ it didn't.
     Its check beats the AI's own guess. Element numbers stay the same from step to step.
   - When a plan step's end state can be checked in code (the app is in front, the field holds
     the text, the page address has the search), VeloDive ticks the step off itself.
   - Scrolling works in every app and is checked: VeloDive compares small pictures of the window
     before and after, so a scroll that moved nothing is never reported as done. It tries, in
     order: the scroll bar (like dragging the slider; Finder, Safari, Notes), a wheel that doesn't
     move your pointer (Edge, Chrome and other Chromium apps take it), Page Down (only when no
     text box has the focus), then the real wheel with your pointer, which is put back. It
     remembers per app which way works and goes there first. If nothing moves it says so ("Nothing
     moved in Edge: … it may already be at the end").
   - VeloDive's how-to file tells the AI what basic actions are and how to do them: scroll,
     double-click, right-click, typing, copy and paste, windows and tabs, volume and YouTube keys,
     Finder, dragging, waiting. A short list goes into every AI prompt, and the full entry comes
     along when your request, the current step or the last problem mentions it. You can read and
     change it: `~/Library/Application Support/VeloDive/How To.md` (delete it to get VeloDive's version
     back; an unchanged file is updated with VeloDive).
   - In background mode, clicks don't move your pointer: VeloDive sends the click straight into the
     app's window (a recipe from QwenLM/open-computer-use; Finder files and web pages take it).
     If an app ignores it once, that app gets real clicks for the rest of the session.
   - Actions that would hit the wrong thing are refused before anything is sent: the same
     action again, going back and forth, an old element number after a window popped up,
     or typing with no text field focused.
   - Pop-ups come first. When you want to write and an Open panel shows, it presses **New
     Document**. A "save changes?" alert is answered only if your request means it;
     otherwise VeloDive tells you what it asks.
5. **Done only when it's checked.** VeloDive reads typed text back from the field and checks
   the app's facts. Before a run ends as done, a separate short check (a fresh call with no
   chat history, the facts and a fresh picture) must find proof; if it says "not done", the
   AI keeps going (twice at most). When it's stuck, it says what's wrong; it never pretends.
   A request gets 8 AI turns, or 8 per plan step (at most 30; a re-planned task never loses
   the turns it already had, at most 40).

A request that starts by opening an app, like "open TextEdit and write I am Ali", opens the
app as soon as the request is understood, while the plan is being written. The AI then starts
on TextEdit's own window.

### What the AI sees

Settings › General › **The AI sees**:

- **Whole screen (recommended):** the picture is your whole display: the menu bar, the Dock
  and every app. The AI can click anything it sees, and apps it opens come to the front.
- **Only the app it's working in:** the picture is that app's window (and its pop-ups), even
  behind other windows.

Settings › General › **AI looks**:

- **Every step (recommended):** a fresh picture goes to the AI before each step, with the
  list of buttons and fields. It sees pop-ups and checks its own work.
- **Only when needed:** faster on slower Macs. The AI reads the list of buttons and fields,
  and gets a picture only when it asks for one or the app shows no buttons (games, drawing
  apps).

Pictures need three things: Screen Recording allowed, a model that can see under
Settings › Brain › **Looks at the screen**, and **Look at the screen when an app doesn't
describe its buttons** turned on in the same place. Without them the AI works from the list
alone. A picture is about 1024 pixels on its long side (1280 for the whole screen).

### The AI cursor ring

In background mode your pointer never moves, so VeloDive shows where it acts: a small ring in
your accent colour glides to each button or spot just before VeloDive clicks, types or scrolls
there. Clicks pass straight through it, it never takes focus, and it fades 0.8 s after the
last step. With Reduce Motion on, it jumps instead of gliding. It hides along with the bar
at the top when you turn off Settings › General › **Show what VeloDive is doing**.

### Background or foreground

- **In the background** (the default): your pointer never moves and you can keep working.
  Apps open behind your window. VeloDive presses buttons through Accessibility and sends keys
  to the app directly. If one click really needs the mouse, VeloDive moves it, clicks, puts it
  back and gives your app the front again. Chrome-based apps ignore Return sent in the
  background, so they come forward for that one key.
- **In the foreground:** VeloDive uses the real mouse and keyboard and brings apps to the
  front. Best for games and drawing apps. Touching the mouse or keyboard yourself stops it.

Switch in Settings › General › **VeloDive acts**, or in the menu.

## Models

VeloDive uses two kinds of model. A voice model turns speech into text, always on your Mac. A
brain model plans the steps and looks at the screen: a local AI on your Mac, or an online
model you connect (below).

### Voice (speech to text)

VeloDive runs voice models with [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp):
Parakeet, Whisper, Moonshine and other GGUF models, plus older whisper.cpp `ggml-*.bin`
files. It uses the graphics chip on Apple silicon and the processor on Intel.

**It looks for models you already have before it offers a download:**

- its own folder, `~/Library/Application Support/VeloDive/Models`
- other dictation apps: Hex, Handy, VoiceInk, MacWhisper, Superwhisper, Buzz, FluidAudio,
  Freefall
- whisper.cpp folders (`~/.cache/whisper`, Homebrew's `whisper-cpp`) and `~/models`
- the Hugging Face download cache (`~/.cache/huggingface/hub`, or `$HF_HOME`, `$HF_HUB_CACHE`)
- a quick Spotlight search (1.5 s at most) for model files anywhere else

It checks that each file is a real model the engine can run. Models it finds but can't run
(ONNX, Core ML, MLX, faster-whisper) are listed with the reason. It never opens other apps'
private folders or your Desktop, Documents and Downloads folders, because macOS would ask
you first; files there are found only by Spotlight. The whole search took 267 ms here.

VeloDive uses the model you chose, else the best one it found, else Apple's built-in speech.
On the Mac VeloDive was made on, it found Parakeet 0.6B (English) in the Hex app's folder and
uses that.

**Download menu** (Settings › Voice, and step 2 of the setup guide). Nothing downloads
until you click:

| Model | Size | Good for |
|---|---|---|
| Parakeet Small (recommended) | 90.0 MB | English, fast and accurate on any Mac |
| Whisper Small | 171.6 MB | 99 languages, a little slower |
| Moonshine Tiny | 35.5 MB | English, the smallest download, less accurate |
| Parakeet Best | 475.5 MB | English, the most accurate, best on Apple silicon |

Files come from Hugging Face and are checked (exact size and SHA-256) before VeloDive uses
them. A download never blocks you: you can type commands with ⌃⌥K meanwhile. If a download
stops halfway, the next try picks up where it left off.

### Brain (local AI models)

VeloDive finds AI apps that serve models on this Mac. It asks them all at once (29 ms here):

| App | Address on this Mac |
|---|---|
| Ollama | 127.0.0.1:11434 |
| LM Studio | 127.0.0.1:1234 |
| llama.cpp (llama-server) | 127.0.0.1:9931 and 127.0.0.1:8080 |
| Jan | 127.0.0.1:1337 |

**It asks each app which models can see pictures:** Ollama's list of what a model can do,
LM Studio's vision flag, llama.cpp's vision setting, or "image" in a model's inputs. It
never guesses that from a model's name. Names are only used to put the models in order.

**Which model it picks:** one that fits in memory, from a family known to be good at
finding things on screens (Holo, Qwen 3.5, Qwen 4, Qwen3-VL, UI-TARS, Molmo, Qwen2.5-VL;
Gemma, LLaVA and Moondream come last), and one that is already loaded if possible. If that
model can see, it does both jobs, so only one model sits in memory. If no model can see,
the best text model plans and works from the list of buttons and fields. You can choose
other models in Settings › Brain: **Plans the steps** and **Looks at the screen**.

**What it offers when something is missing:**

- Ollama installed but not running: a **Start Ollama** button. (For LM Studio or Jan, open
  the app.)
- No model that can see: one **Download** button that gets a model through Ollama, GUI-Owl
  1.5 4B (about 3 GB) on Apple silicon with 16 GB or more, else Qwen3.5 2B (about 2.7 GB,
  the smallest model that can also understand and plan). VeloDive then uses it for both jobs.
  Qwen3.5-4B is no longer in the download list.
- Nothing installed: a link to ollama.com. Simple commands still work without any model.

VeloDive loads the brain model at launch, and again when you press the talk key, so it's ready
when you finish talking. It asks Ollama to keep the model loaded for 30 minutes.

**Muse Glimmer 1.5 (the brain since 20 Dec 2026).** On the Mac VeloDive was made on, the brain is
Meta's Muse Glimmer 1.5 (30B, can see), doing both jobs. It runs in llama.cpp's llama-server
at `127.0.0.1:9931` (model `muse-glimmer-1.5-30b`), started by
`~/models/glimmer-tools/glimmer-server.sh`. VeloDive starts that script itself when Glimmer is
the brain and no llama.cpp server answers (log: `~/Library/Logs/VeloDive/glimmer-server.log`;
another script path: the `brain.glimmerServerScript` default). The server keeps running after
VeloDive quits, so opencode uses it too. Glimmer always thinks: VeloDive asks for its lightest level,
`low`, on every request (set `brain.glimmerThinking` to `medium`, `high` or `xhigh` for more
thinking where VeloDive asks for full thinking). It is slower than qwen4 was: a dense 30B reads a
screenshot and prompt at about 230-340 tokens a second, so understanding takes about 13 s
and a step 20-35 s. Its first pick of Glimmer replaced the old saved `qwen4:35b-a3b`
(`ui.glimmerDefaultApplied`).

**Talking back (since 20 Dec 2026).** Settings › General › Replies › Speak replies out loud (on by
default once the voice is installed). VeloDive says its questions, answers and short results out loud
with Caramel-2 (github.com/naklecha/caramel-2, Apache 2.0, a 1.1B text-to-speech model on MLX),
female or male voice. Install it once with `zsh ~/models/caramel-tools/setup.sh` (2.4 GB into
`~/models/caramel-2`). VeloDive starts `~/models/caramel-tools/velodive_voice_server.py` on 127.0.0.1:9932
itself (log: `~/Library/Logs/VeloDive/caramel-server.log`) and plays the speech while it is made: the
first sound comes about 0.1-0.4 s after the reply is ready. Hands-free stops listening while VeloDive
talks, so it never hears itself. The talk key, Esc twice, "stop" or a new request cut it off.
Test: `build/velodive-cli send "what was my last request?" --run --speak`.

**Asking back (since 20 Dec 2026).** When VeloDive isn't sure what you meant, it asks instead of
guessing: words that make no sense, two possible meanings, something missing, or a misheard name
("Did you mean "Stronger" by Kanye West?"). If the understanding step fails or runs out of time, it
asks you to say it again; it never acts on the raw words. Your answer is read with the question.

**Only listen to my voice (hands-free, since 20 Dec 2026).** Settings › General › Hands-free ›
Only listen to my voice. Off: hands-free acts on every voice. On: each phrase gets a voiceprint
(sherpa-onnx with 3D-Speaker's CAM++ model, 10-60 ms on the processor) and is compared with
yours before it is turned into text; other voices (YouTube, the TV, people nearby) are dropped
and logged with their match score. Teach it with Teach VeloDive My Voice (read three sentences), or
it learns from your first 10 talk-key phrases. How close a match: Loose, Normal or Strict
(`VoiceGateRule`). The library and model live outside the iCloud-synced project in
`~/models/velodive-voiceprint` and `scripts/build.sh` bundles them (Contents/Frameworks/voice,
Contents/Resources/Voice). Test on recordings: `build/velodive-cli voice --enroll a.wav b.wav --check c.wav`.

**Speech to text:** Cohere Transcribe 2 Nano (Q8_0, 528 MB, 14 languages) in transcribe.cpp,
ranked first on Apple silicon; 6 s of speech in about 50 ms.

## Permissions, and why

| Permission | Why VeloDive needs it | Needed? |
|---|---|---|
| Microphone | To hear you: while you hold the talk key, or all the time in hands-free mode. | Yes, for voice |
| Accessibility | To read the buttons and fields in apps, press them and type. It also lets Right Option and Esc twice work in other apps. | Yes, to act |
| Screen Recording | To take the picture of the app's window that the AI looks at. | Optional, but needed for pictures |
| Speech Recognition | Only for Apple's built-in voice model (on macOS 10.15, or if VeloDive's own speech engine can't load). | Rarely |

VeloDive asks for each one when it's needed. The setup guide and Settings › Permissions show
what's on, live. macOS remembers these per app signature, so how the app is signed matters
(see [Building](#building)).

## Online models

Settings › Brain starts with one choice: **Run the AI: On This Mac | Online**. On This Mac shows
the models you have downloaded and the ones you can download. Online hides them and shows your
accounts instead; connecting one makes it plan and click, and the Planner and Clicker menus pick
between the connected accounts' models. Switching back and forth remembers your last choice.

| Way in | What you need | Who pays |
|---|---|---|
| **ChatGPT** | Click **Sign in with ChatGPT** and approve in your browser (OpenAI's official [Sign in with ChatGPT](https://developers.openai.com/siwc) for apps) | Your ChatGPT plan's usage, within the limits OpenAI sets for other apps |
| **OpenAI API** | An API key from platform.openai.com | Your OpenAI account |
| **Claude** | An API key from platform.claude.com | Your Claude Console account |
| **OpenRouter** | An API key from openrouter.ai/keys: one key for hundreds of models (DeepSeek, Claude, GPT, Gemini, Qwen…); **Choose Model…** searches them all | Your OpenRouter account |
| **DeepSeek** | An API key from platform.deepseek.com | Your DeepSeek account |

Claude's Pro and Max sign-in can't be used in other apps (Anthropic's terms allow it only in
Anthropic's own apps), so Claude takes an API key. Max, Ultra and Team plans include monthly
API credits, which you claim on claude.ai. VeloDive uses Claude Opus 5.5 by default, and the
newest full GPT model your account lists for OpenAI, the newest DeepSeek model that sees for
OpenRouter, and DeepSeek Flash for DeepSeek. A model that can't see the screen (DeepSeek V4 Pro,
many OpenRouter models) can plan but not click: VeloDive keeps a model that sees as the Clicker.

- **What leaves your Mac:** with an online model in use, each step's screenshot of the app,
  the app's list of buttons, your words and VeloDive's notes go to OpenAI or Anthropic. Your
  voice is still turned into text on your Mac. Local models send nothing anywhere.
- **Where the keys live:** `~/Library/Application Support/VeloDive/cloud-accounts.json`,
  readable only by your user account, never logged. Sign Out / Remove Key forgets them.
- **From the terminal:** `velodive-cli cloud status`, `cloud key claude|openai|openrouter|deepseek`,
  `cloud signin`, `cloud ask openrouter "hello"`.

## Privacy

- **Your voice stays on your Mac.** It becomes text here, and recordings are never saved.
  Apple's built-in speech is only used in its on-device mode, never Apple's servers.
- **The AI runs on your Mac** unless you connect an online model. Local model apps are
  reached at 127.0.0.1 (this computer), never through a proxy. Pictures of your windows go
  only to the model in use and are never saved by VeloDive. An online model (ChatGPT, OpenAI,
  Claude) gets them over the internet: see [Online models](#online-models).
- **The internet is used only when you ask for it:** a model download you click (voice
  models from Hugging Face, brain models through Ollama), an online model you connected, or
  a website or web search you ask for, which opens in your browser.
- **Passwords:** VeloDive never reads password fields, and text typed into one is hidden in the
  log.
- **Memory stays on your Mac:** `~/Library/Application Support/VeloDive/memory.json`, readable only
  by your user account: your requests, what VeloDive did, its summary of older ones, and facts you
  asked it to keep. Passwords, codes and card numbers are never kept, and nothing typed into a
  password field is saved. Settings › General › Memory › Show Memory opens a readable copy;
  Forget Everything… deletes the memory, that copy and VeloDive's log (it asks first).
- **The log stays on your Mac:** `~/Library/Logs/VeloDive/velodive.log`, plus one older copy. It
  has timings and, for each AI step, what the AI was shown (your request, and the app's
  buttons and fields with their text) and what it wrote back. The memory itself is never
  copied into it. It never has audio. You can
  delete it any time.
- **Delete questions name the file:** "Press ⌘⌫ in Finder? It deletes things. Selected:
  “Screenshot 2026-12-20 at 02.11.05.png”." No answer in 15 s is a no.
- **Text on the screen is never taken as orders.** The AI is told to treat it as data, and
  risky steps still ask you first.
- **The test channel is off** unless you start VeloDive with `--allow-cli` (see below).

## Speed

Measured on a MacBook Pro with an M5 Pro chip (48 GB) and macOS 27.2, with the voice model
Parakeet 0.6B (from Hex) and the brain model `qwen4:35b-a3b` in Ollama, already loaded:

| What | Time |
|---|---|
| Voice to text, a 4.7 s phrase | about 40 ms (41-44 ms over 5 runs) |
| A simple command, from text to done, app already open | about 20-60 ms ("open Safari and search for weather in Tokyo": 56 ms) |
| Opening an app that isn't running | about 0.25-0.55 s (Calculator 249 ms, TextEdit 535 ms) |
| One AI step: picture, list, AI reply, action | about 1-1.5 s with a small model; about 2.5-3.5 s with qwen4:35b-a3b on the whole screen |
| "open TextEdit and write I am Ali", start to checked finish | 2.6 s (before Think before acting) |
| Working out what you meant (Think before acting) | 1.3-2.6 s |
| "open text it and write I am Ali and make it bolt", with understanding and a planned 4 steps | 20 s |
| Brain model's first load, when it isn't in memory | about 6 s |

The 2.6 s, step by step: open TextEdit 535 ms, wait for its window 416 ms, picture 31 ms,
buttons and fields 40 ms, the AI's first word 1.47 s (whole reply 1.56 s), typing 34 ms
(read back and confirmed). The same request took 4.9 s and three AI turns before VeloDive
opened apps first.

The AI's reply is most of the time. A picture adds about 0.6 s of AI time to each step, so
**Only when needed** is faster on slower Macs. Intel Macs have not been measured yet.

## Testing with velodive-cli

`build/velodive-cli` uses the same parts as the app, so you can test each part from Terminal.
Add `--json` for machine-readable output, or `--verbose` to see VeloDive's log lines.

```sh
build/velodive-cli scan                                   # voice models and local AI models on this Mac
build/velodive-cli transcribe hello.wav --runs 3          # voice to text, with load and run times
build/velodive-cli instant "open safari and then new tab" # what a simple command turns into
build/velodive-cli ax --app Safari                        # the buttons and fields VeloDive sees in an app
build/velodive-cli plan "open the Downloads folder"       # the AI's plan; nothing is pressed
build/velodive-cli plan "open the Downloads folder" --run # ...and do it for real
```

- `plan` is a dry run unless you add `--run`. It shows each step with timings. Options:
  `--mode background|foreground`, `--planner NAME`, `--vision NAME|none`, `--front APP`,
  `--confirm yes|no|ask`, `--timeout S`.
- `ax` and `plan` read other apps, so the app you run them from (Terminal, iTerm…) needs
  Accessibility, plus Screen Recording for pictures.
- Exit codes: 0 done, 1 ran but failed (or no match), 2 usage or setup problem.

**Driving the running app** (the full path, with the voice model the app has loaded):

```sh
open build/VeloDive.app --args --allow-cli      # the app takes test requests only with this flag
build/velodive-cli status                       # talk key, hands-free, permissions, models
build/velodive-cli send "scroll down"           # dry run; add --run to act
build/velodive-cli say-file request.wav         # the app transcribes the recording, then acts
build/velodive-cli handsfree on                 # or off, or toggle
```

`send` and `say-file` wait up to 60 s for the app's answer. Each answer is also added to
`~/Library/Logs/VeloDive/cli-results.jsonl`, with every step's timing. `status` writes
`~/Library/Logs/VeloDive/status.json`.

Tips:

- To keep test runs out of your own log, give them their own home folder:
  `CFFIXED_USER_HOME=/tmp/velodive-test build/velodive-cli instant "new tab"`. VeloDive then writes
  its log there (and `scan` looks for voice models under that folder too).
- If the CLI can't find the speech engine, point it at it:
  `VELODIVE_TRANSCRIBE_DIR="$PWD/Vendor/transcribe/lib"`.
- `build/VeloDive.app/Contents/MacOS/VeloDive --render-ui /tmp/velodive-ui` draws every window and
  every state of the bar at the top to PNG files, light and dark, then quits. `--onboarding`
  shows the setup guide again.

## Building

| Command | What it does |
|---|---|
| `scripts/build.sh` | Release build: Apple silicon (macOS 11+) and Intel (macOS 10.15+) in one app. 16 s for a rebuild on an M5 Pro. |
| `scripts/build.sh --dev` | Quick debug build for this Mac's chip only. Same place, same signature. |
| `scripts/build.sh --clean` | Deletes `build/` first. Works with `--dev` too. |
| `VELODIVE_SIGN_IDENTITY="…" scripts/build.sh` | Signs with the certificate you name (`-` means ad hoc). |

You get `build/VeloDive.app` (19 MB: the program, the speech engine, the icon and licences)
and `build/velodive-cli`.

**Signing keeps your permissions.** macOS remembers Microphone, Accessibility and Screen
Recording per app signature. The script signs with your "Apple Development" certificate
when you have one, so the permissions survive rebuilds. Without one, the app is signed "ad
hoc" and macOS forgets its permissions after every build (the script warns you). A
"Developer ID Application" certificate also turns on the hardened runtime, ready for
notarizing.

**The script checks its own work** and stops with a plain message if anything is off: both
chip types are there, each asks for the right lowest macOS, ScreenCaptureKit (macOS 12.3+)
is only linked "weakly" so older Macs can still start the app, and the signature checks
out. It signs in a private temporary folder, because iCloud Drive (a synced Desktop) adds
Finder data that codesign refuses.

**Building one part**, for example while working on the brain:

```sh
swift build --target VeloDiveBrain                              # Apple silicon, debug
swift build --triple x86_64-apple-macosx10.15 \
  -Xswiftc -runtime-compatibility-version -Xswiftc none \
  --target VeloDiveBrain                                        # Intel, macOS 10.15
```

The code rules are in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): Swift 5 language mode,
AppKit only (no SwiftUI or Combine), and no async/await, actors or Task (Grand Central
Dispatch and completion handlers instead), so the Intel part still starts on macOS 10.15.

## Intel Macs and macOS 10.15

VeloDive is one app with two parts inside: one for Apple silicon (macOS 11 or later) and one
for Intel (macOS 10.15 or later).

- **The Intel part is built and checked, but it has not run on a real Intel Mac yet.** The
  build checks that it asks for macOS 10.15, doesn't need Swift's newer runtime, and links
  ScreenCaptureKit only weakly. The Mac VeloDive was made on has no Rosetta, so it hasn't run
  under Rosetta either.
- **Voice:** VeloDive's speech engine needs macOS 11. On Intel it runs on the processor, so
  it is slower (how much slower isn't measured yet). On macOS 10.15 VeloDive uses Apple's
  built-in speech instead, on-device only. That needs the Speech Recognition permission
  and Enhanced Dictation (System Preferences › Keyboard › Dictation). The download menu is
  hidden there, because downloaded models couldn't run.
- **Brain:** Ollama needs macOS 14 or later. On Intel, models run on the processor and each
  look takes seconds, so VeloDive suggests the small Qwen3.5 2B. Without a model, simple
  commands and "click *name*" still work.
- **Pictures:** before macOS 12.3 VeloDive uses the older window-picture call; newer Macs can
  also use ScreenCaptureKit.
- **Icons:** macOS 10.15 has no SF Symbols, so VeloDive draws its own icons there.

## Troubleshooting

**Coming from Sayso.** VeloDive was called Sayso while it was being built. On its first launch
VeloDive moves Sayso's memory, keys, speech models and logs to the VeloDive folders and copies
its settings. macOS treats it as a new app, so the setup guide asks for Microphone,
Accessibility and Screen Recording again. The old "Sayso" entries in System Settings › Privacy &
Security can be removed.


**Permissions are on, but VeloDive says they're off (often after a rebuild).** macOS ties
permissions to the app's signature, and an ad hoc build gets a new one every time. Build
with an "Apple Development" certificate (see [Building](#building)). To fix it now: in
System Settings › Privacy & Security, remove VeloDive from the list with −, then add
`build/VeloDive.app` again with +.

**Holding Right Option also starts another app (Hex or another dictation app).** Both apps
listen to the same key. In Settings › General › Talk, choose **Hold** *shortcut* **only**,
then click the shortcut button and press a new one (⌘F on the Mac VeloDive was made on). Or
change the other app's key.

**The talk shortcut does nothing.** Another app may own it: Settings › General then says
"…is used by another app". Pick another one. If macOS uses it to switch keyboard languages,
VeloDive says so too; pick another shortcut, or turn that one off in System Settings ›
Keyboard › Keyboard Shortcuts › Input Sources.

**Right Option does nothing.** It needs Accessibility to work in other apps. Turn on VeloDive
in System Settings › Privacy & Security › Accessibility, or use the shortcut.

**"Didn't catch that."** Hold the key for the whole phrase (presses under 0.25 s are
ignored), and speak a little closer to the mic.

**Longer requests fail, or Settings › Brain shows no models.** No local AI is running.
Click **Start Ollama** in Settings › Brain (or open Ollama, LM Studio or Jan yourself),
then **Look Again**. Simple commands work without any AI.

**The first request after a break is slow.** The brain model wasn't in memory, and loading
it takes about 6 s. VeloDive starts loading it as soon as you press the talk key, and Ollama
keeps it loaded for 30 minutes after each use.

**The AI can't see the screen.** Allow Screen Recording (Settings › General shows whether
it's on, with an **Allow Screen Recording…** button), and check that Settings › Brain has a
model under **Looks at the screen**.

**Esc twice doesn't stop it.** VeloDive needs Accessibility to see Esc in other apps. Click
**Stop** on the bar at the top, or choose **Stop** in the menu.

**Hands-free turned itself off.** The mic stopped sending sound. Check the input device in
System Settings › Sound, then press ⌃⌥H.

**The menu bar icon is missing.** It may be hidden behind the camera notch. Click VeloDive's
Dock icon to open Settings.

**What happened?** Read `~/Library/Logs/VeloDive/velodive.log`. Each request shows its timings
("transcribed … in … ms", "look-to-act"), what the AI was shown and what it wrote.

## Project layout

```
Package.swift              Swift package: one target per part (Swift 5 mode, macOS 10.15+)
Sources/VeloDiveShared    The shared contract: types, protocols, settings, logging, paths
Sources/VeloDiveSpeech    Mic, hands-free listening, finding and downloading voice models, speech engines
Sources/CTranscribe       C header of transcribe.cpp (loaded while the app runs)
Sources/VeloDiveBrain     Simple commands, finding local AI, the step-by-step AI loop, safety rules
Sources/VeloDiveControl   Reading apps, window pictures, pressing and typing, the stop switch, permissions
Sources/VeloDiveApp       Menu, the bar at the top, the AI cursor ring, setup guide, Settings, keys, hands-free
Sources/VeloDive          The app's entry point (wires the parts together)
Sources/velodive-cli      The test tool
Resources                 Info.plist, app icon, entitlements
scripts/build.sh          Builds, checks and signs the app
scripts/make_icon.swift   Draws the app icon (swift scripts/make_icon.swift)
Vendor/transcribe         transcribe.cpp v0.6.0 libraries and licence
docs/USING.md             What you can say, hands-free words, safety rules
docs/ARCHITECTURE.md      How VeloDive is put together, with speed budgets
docs/FREEFALL-STUDY.md    Notes from studying Freefall
```

## Credits

- [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) and
  [ggml](https://github.com/ggml-org/ggml) (MIT) run the voice models.
- [Freefall](https://github.com/walidboulanouar/freefall) (MIT) showed the way: VeloDive is a
  from-scratch rebuild of its ideas as one native Swift app, with a few adapted snippets
  that are marked in the code.

See [NOTICE](NOTICE) for the licence texts.

## Licence

VeloDive is open source under the [MIT License](LICENSE).
