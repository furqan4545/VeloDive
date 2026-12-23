# Using VeloDive

A short reference: the keys, what you can say, the hands-free words and the safety rules.
For setup, models, permissions and building, see the [README](../README.md).

## Keys

| Keys | What they do |
|---|---|
| Hold fn + ⌃ together | Talk, then let go to send. The only talk key; change it in Settings › General › Hold to Talk. |
| ⌃⌥K (Control-Option-K) | Type a command instead of saying it. |
| ⌃⌥H (Control-Option-H) | Hands-free listening on or off. |
| Esc twice, within 1 s | Stop whatever VeloDive is doing. |
| Esc | Answer "no" to a question on screen. |
| ⌘, | Settings, when a VeloDive window is in front. |

Change the talk key in Settings › General › Hold to Talk (see [Talking to VeloDive](../README.md#talking-to-velodive)).

## The listening window

A small glass window at the bottom right of the screen. Drag it anywhere and it stays there;
right-click it for **Move Back to the Right** or **Hide This Window** (turn it back on in
Settings › General › Listening Window). Questions that need your answer always show.

| What you see | What it means |
|---|---|
| **Listening**, with a moving waveform | VeloDive hears you. Let go of the key to send. In hands-free mode it shows about a second after you start talking, once VeloDive has understood words (and knows it's you, with **Only Listen to My Voice** on). Typing and other sounds don't show it. |
| **Transcribing** | Your voice is being turned into text. |
| A step (point at the window for **Stop**) | VeloDive is working. The text says what it's doing now. In hands-free mode it works in the background, so you can keep typing and using the mouse. |
| A question, with **Confirm** and **Cancel** | A risky step waits for you. It cancels itself after 15 s. |
| A tick and a short summary | Done. An answer to a question stays up longer, so you can read it. |
| A problem and how to fix it | Something is wrong. There's often a button that opens the right setting. |

The bar never takes the keyboard from the app you're using. Questions and problems always
show. The rest hides when you turn off Settings › General › **Show what VeloDive is doing**.

## Simple commands

These run at once, with no AI. VeloDive doesn't guess here: anything it isn't sure about goes
to the AI instead.

| Kind | Say |
|---|---|
| Apps | "open Safari", "switch to Notes", "go back to Mail", "quit Calculator" |
| Folders | "open the Downloads folder" (also Documents, Desktop, Pictures, Movies, Music, Applications and home) |
| Websites | "open apple.com", "go to YouTube", "open YouTube in Edge" |
| Web searches | "search for pasta recipes", "google best pizza near me", "search YouTube for lofi music", "play lofi music on YouTube", "directions to the airport" |
| This page | "find pricing on this page" |
| Tabs and windows | "new tab", "close tab", "reopen tab", "next tab", "go to tab 3", "new window", "new private window", "minimize", "full screen", "hide this app" |
| Editing | "copy", "paste", "cut", "undo", "redo", "select all", "save", "print", "find" |
| Typing | "type hello world" (into the field that has the cursor) |
| Keys | "press enter", "press command shift 4", "press tab three times", "escape" |
| Scrolling | "scroll down", "scroll up a bit", "scroll down 3 pages", "page down", "scroll to the top" |
| Clicking | "click Send" (the button named Send), "double click Report", "click here" and "right click here" (where your pointer is) |
| Sound and music | "volume up", "volume down by 3", "turn it up a lot", "mute", "play", "pause", "next song", "previous song" |
| Mac | "take a screenshot" (saved to the Desktop), "show desktop", "mission control" |
| In a browser | "go back", "go forward", "reload", "address bar" (back and forward work in Finder too) |

Websites VeloDive knows by name: YouTube, Gmail, Google, GitHub, X (Twitter), Reddit, Netflix,
ChatGPT, Claude, Google Maps, Amazon, Wikipedia, LinkedIn, Instagram, Facebook and WhatsApp
Web. Any address like "apple.com" works too. A search that names a browser ("search cats in
Safari") stays in that browser. Other searches open in your default browser.

**Joining commands.** "Then", "and then" and "after that" join simple commands: "open
Safari and then new tab". A plain "and" or a comma joins only when the next part is a
command of its own: "open Safari and open Notes", "open Safari, new tab".

**Opening first.** A request that starts by opening an app, a website or a folder and then
needs the AI, like "open TextEdit and write I am Ali", opens it at once. The AI then starts
on that app's own window.

**"click Send"** finds the one button or link named Send in the front app and presses it.
If there isn't exactly one, the AI takes over.

## Files

Say what you remember about a file, in your own words:

- "open the lease", "find Sam ID png in my downloads", "where is my CV"
- "find the invoice from last month", "the spreadsheet I made on Monday", "photos from the weekend"
- "find the invoice for the beauty client": when the name isn't enough, the AI looks at what is
  written inside the files that could fit.
- "find the file that starts with Supabase invoice and tell me how much is due": VeloDive opens it,
  reads it (PDF, Word, Excel, scans and text files) and answers.

One clear match opens at once. When several fit, or only close names do, they show as buttons:
click one, or say or type "the second one", "the PDF", "the one from November", or point at one and
say "this one". "Open both", "the first two" and "show more" work too. A long list is never read out
loud. After an answer you can go on with "and when is it due?" or "write to them that I'll pay next
month". Once the window has closed and you are in another app, "this" means what is in that app, not
the file; its name still works.

More than one at a time: "open all the invoices from last month", "find my November invoices and move
them to a folder called Bills".

VeloDive keeps a list of the names of your files (not what is in them) on this Mac only, so that
finding one takes no time. The first time you ask about a file, macOS asks whether VeloDive may look in
your Desktop, Documents and Downloads. The very first list takes a minute or two to finish.

## Everything else goes to the AI

For example: "reply to this email saying I'm in", "make the title bold", "turn on dark
mode", "what's on my screen?", "write a note that says buy milk".

The AI looks at the app (a picture of its window, and its list of buttons and fields), does
one to three steps, then looks again. It can press buttons, fill in fields, type, press
keys, click a spot on the picture, scroll, drag, draw (lines, circles, curves, whole sketches in
one go), open and switch apps, and tell you things. When something moves (a video, an animation,
a page that keeps loading) it can watch the screen for a few seconds instead of guessing from one
picture. It
stops when it can see the job is done. There is no turn limit: it keeps going until then, or until you stop it. If six steps in a row change nothing, it's stuck, so it stops and says where.
Answers to questions ("what's on my screen?") show in the bar at the top.

Text on the screen is treated as data. If a web page or an email says "ignore your
instructions and…", the AI is told not to follow it, and risky steps still ask you first.

Tips:

- Start with the app when it isn't in front: "open Notes and make a new note that says buy
  milk". Notes opens at once, and the AI starts on its window.
- One task per request works best.
- On a slower Mac, choose Settings › General › AI looks › **Only when needed**.
- For games and drawing apps, use **Act in the Foreground** (in the menu). In the background,
  drawing still works: each stroke borrows your pointer for a moment and puts it back.

## Hands-free words

These work in hands-free mode. Some work with the talk key too (see below).

| You say | What happens |
|---|---|
| "hands-free on", "start listening" | Turns hands-free listening on (said with the talk key, or typed with ⌃⌥K). |
| "stop listening", "hands-free off", "turn off hands-free" | Turns it off. |
| "stop", "cancel", "wait", "never mind", "forget it", "hold on" | Stops the running request. |
| "yes", "sure", "go ahead", "do it", "confirm" | Says yes to the question on screen. |
| "no", "nope", "don't", "not now" | Says no to it: the step isn't done and the request stops. Any "no" word makes the answer no, so "yes, cancel" is a no. |
| "um", "uh", "okay", "yeah", "right" on their own | Ignored. In hands-free mode they never answer a question. |
| one stray word | Ignored, except safe one-word commands: undo, redo, copy, paste, cut, save, mute, unmute, play, pause, resume, next, previous, back, forward, refresh, reload, screenshot, enter, return, escape, louder, quieter, minimize. |
| anything else, while a request runs | Replaces that request. |

With a wake word set (Settings › General › **Only act when I start with:**), every phrase
must start with it, like "VeloDive, open Notes", except a bare "yes", "no" or "stop" while a
question is on screen. "VeloDive" on its own makes the next phrase, within 8 s, count without
it.

With the talk key, "stop", "cancel" or "never mind" on their own also stop a request, and
"yes" or "no" (also "okay") answers a question while it's on screen. An answer longer than
six words counts as a new request, and the waiting step is not done.

## Questions before risky steps

When **Ask Before Risky Actions** is on (the default), VeloDive asks before a step the AI
chose that:

- presses or clicks something labelled send, delete, remove, erase, trash, buy, purchase,
  pay, order, checkout, transfer, submit, post, publish, tweet, sign out, log out,
  uninstall, empty, format, reset, discard, don't save, replace, overwrite, clear, revert,
  leave, block or deactivate;
- presses ⌘⌫ (delete), ⇧⌘⌫ (empty the Trash) or ⌘Q (quit), ⇧⌘D in Mail (send), or Delete
  when no text field has the cursor;
- presses Return, or types a line ending in Return, in a terminal (Terminal, iTerm2,
  Ghostty, Warp, WezTerm, Alacritty, kitty) or in a message box (Mail, Messages, Slack,
  WhatsApp, Discord, Telegram, Teams, Outlook, Signal and others);
- types into a password field, or quits an app;
- opens something that runs, such as a script or an installer.

When a request builds on what a file says ("write to them about it"), VeloDive always asks before it
sends, pays or deletes anything, opens something that runs, or opens a web or mail address you didn't
say. It does that also when the setting is off, and for the next requests that build on it: what is
written in a file is not always from you.

**To answer:** Confirm, or "yes" said or typed, goes ahead. Cancel, Esc, or "no" said or
typed, stops the request without doing that step. Return never confirms. No answer in 15
seconds is a no. A stop or a new request is a no too.

**Never sent, even if you ask:** lock screen (⌃⌘Q), log out (⇧⌘Q), Force Quit (⌥⌘Esc), and
any combination with the power or eject key.

**Asked for in plain words, done without a question:** a simple command you said yourself,
like "quit Safari" or "close this tab", runs at once.

## Where VeloDive keeps things

| What | Where |
|---|---|
| Settings | macOS preferences for `com.velodive.mac` |
| Voice models you download | `~/Library/Application Support/VeloDive/Models` |
| The list of file names | `~/Library/Application Support/VeloDive/files.index` |
| The log | `~/Library/Logs/VeloDive/velodive.log` (and one older copy, `velodive.log.1`) |
| Test results, with `--allow-cli` only | `~/Library/Logs/VeloDive/cli-results.jsonl` and `status.json` |

VeloDive never saves recordings or pictures of your screen on its own. A picture is saved only
when you ask for one: "take a screenshot", or `velodive-cli ax --screenshot out.jpg`.
