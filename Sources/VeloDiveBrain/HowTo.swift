// VeloDive's how-to: what basic computer actions are and how VeloDive does them (scroll, double-click,
// right-click, typing, keys, volume, windows, Finder, dragging, drawing, watching, waiting). Loaded before every AI
// call: a short core list goes into every prompt, and the full entry for any action that the
// request, the current plan step or the last problem mentions ("scroll" -> what a scroll bar is,
// how VeloDive scrolls, what to do when nothing moved).
//
// The person can read and change it: ~/Library/Application Support/VeloDive/How To.md. VeloDive writes
// that file from the text below the first time. A file nobody changed is updated with VeloDive; an
// edited one is the person's and stays as it is (delete it to get the built-in text back).
// Format: "## Name", a "Words:" line (what makes the entry come along), then the lines to show.
// The entry named "Core" goes into every prompt.

import Foundation
import VeloDiveShared

enum HowTo {
    struct Entry: Equatable {
        let name: String
        let words: [String]
        let body: String
    }

    static let builtIn = """
    # VeloDive's how-to: basic computer actions
    VeloDive reads this file before every request. The Core entry goes to the AI every time; any other \
    entry goes along when its Words show up in the request, the current step or the last problem. \
    Change an entry or add your own ("## Name", a "Words:" line, then short lines). Delete this file \
    to get VeloDive's own version back.

    ## Core
    - Click: press #N (an element in the list) or click x y (a point on the picture). Double-click: doubleclick #N. Right-click (the context menu): rightclick #N.
    - Type: type #N text (replaces what that field holds), or type text into the focused field. Enter: key enter.
    - Keys: key cmd+t, key esc, key cmd+shift+4. Volume: key volumeup, key volumedown, key mute.
    - Scroll: scroll down 5 (15 is about a screen), scroll up 5; one list or panel only: scroll down 10 #N.
    - Command line: run <command> (files, folders, opening things; you read its output next turn). The fastest way for anything with files.
    - Apps: open Safari, switch Finder, quit TextEdit. Wait: wait 2, or waitfor Skip 30 (until a button with those words shows).

    ## Scroll
    Words: scroll, scrolling, page down, see more, further down, keep going, slider, scroll bar, scrollbar, bottom, top of the page, below, more results, nothing moved
    - Scrolling moves what is inside a window or a list to show more of it. The scroll bar is the thin bar at the right edge; macOS often hides it until the content moves.
    - scroll down 5 scrolls the part under the middle of the window. For a sidebar, a list or a panel, scroll that part: scroll down 10 #N (N = its number in the list).
    - VeloDive tries the ways itself and checks on the window that the content really moved: the scroll bar (like dragging the slider), a wheel that doesn't move the pointer, Page Down, then the real wheel. Its message says which way worked, or "Nothing moved".
    - "Nothing moved": it may already be at the end, or the middle isn't the scrolling part. Scroll the list itself with #N, or click an empty spot in it first, then scroll again. Never click a video or a link to "make it scroll".
    - To the very top or bottom: key home / key end (lists, documents, web pages with no text box in focus). key cmd+up / key cmd+down only inside a text: in Finder they leave the folder and open the selected files.

    ## Double-click and right-click
    Words: double click, double-click, doubleclick, open the file, open the folder, right click, right-click, rightclick, context menu, options for, menu for
    - doubleclick #N opens a file or folder in Finder and selects a word in text. Use it instead of two clicks.
    - rightclick #N opens the context menu (Copy, Rename, Move to Trash, Get Info, …); then press the menu item by its number. key esc closes a menu.

    ## Select, copy, paste, undo
    Words: select all, select, copy, paste, cut, undo, redo, duplicate, clipboard
    - key cmd+a selects everything in the focused field or window; key cmd+c copies; key cmd+v pastes; key cmd+x cuts; key cmd+z undoes; key cmd+shift+z redoes.
    - Finder: key cmd+c on a file, then key cmd+option+v in the other folder moves it there (key cmd+v makes a copy).

    ## Windows and tabs
    Words: close, minimize, full screen, fullscreen, exit full screen, new tab, new window, hide, zoom in, zoom out, reload, refresh, go back, back, forward, address bar
    - key cmd+w closes the window or tab in front; key cmd+m minimizes; key cmd+h hides the app; key ctrl+cmd+f turns full screen on and off (key esc also leaves full screen in most apps).
    - Browsers: key cmd+t new tab, key cmd+l the address bar, key cmd+r reload, key cmd+[ back, key cmd+] forward, key cmd+plus and key cmd+minus zoom.

    ## Email
    Words: email, e-mail, mail, gmail, inbox, outlook
    - If the Mail app asks to add an account or to sign in, email isn't set up in it. Cancel only closes it, and opening it again asks again. Unless they named the Mail app, write the email in the browser, all of it in one line: open https://mail.google.com/mail/?view=cm&to=ADDRESS&su=SUBJECT&body=TEXT opens it filled in. Write the subject and the text in plain words, \\n for a new line. Leave to= out when you don't know the address: the cursor is then in To; don't click it, type the name, then key tab. To change something afterwards, type #N into that field.
    - If the browser asks to sign in too, write say: email isn't signed in on this Mac.
    - Read who it is to and the text once more before pressing Send.

    ## Volume and media
    Words: volume, louder, quieter, turn it up, turn it down, mute, unmute, sound, pause, play, resume, next song, next video, skip, ad
    - key volumeup / key volumedown change the Mac's volume a step; key mute mutes or unmutes.
    - YouTube, with no text box focused: key k plays or pauses, key f full screen, key m mutes, key shift+n next video, key j / key l back or forward 10 seconds. An ad: waitfor Skip 30, then press the Skip button.

    ## Mac settings
    Words: system settings, mac settings, dark mode, light mode, wifi, wi-fi, bluetooth, brightness, night shift, true tone, do not disturb, focus mode, wallpaper, screen saver, trackpad, battery, displays, dock
    - Only for the Mac itself: a setting of an app, a website or a photo is changed in that app.
    - run can't change a setting (only defaults read works), so don't try defaults write: open System Settings, then press the page in its sidebar (dark mode and light mode are on Appearance), or type the setting's name in its search field and press the result.
    - Then press the choice or switch and check on the picture that it changed. Press a switch once: a second press turns it back.

    ## Finder
    Words: finder, folder, file, files, desktop, downloads, documents, rename, trash, new folder, view, icons, list view, gallery, preview, screenshot, screenshots
    - Views: key cmd+1 icons, key cmd+2 list, key cmd+3 columns, key cmd+4 gallery (each file large; key right for the next one). To judge pictures by how they look use gallery, never Quick Look.
    - Go to: key cmd+shift+d Desktop, key cmd+option+l Downloads, key cmd+shift+h your home folder.
    - Rename: select the file (press #N), key enter, type the new name, key enter. New folder: key cmd+shift+n.
    - Files and folders are fastest with run: run ls -1 "$HOME/Desktop" lists them exactly; run mkdir -p "$HOME/Desktop/Memes" makes a folder; run mv "$HOME/Desktop/a b.png" "$HOME/Desktop/Memes/" moves one (several: one mv with many names, or a pattern like "$HOME/Desktop/Screen Recording "*.mov; a pattern must not also match the folder you move into).
    - Delete: run trash "$HOME/Desktop/old.png" (to the Trash), or run rm (rm -r for a folder) when the person says permanently.

    ## Command line
    Words: terminal, command, shell, script, organize, organise, arrange, sort, tidy, clean up, rename, move, copy, find, zip, unzip, compress, convert, resize, folders, files, pdf, images, photos, downloads, desktop
    - run lists, makes, moves and finds things in one step, and its output is exact: names, sizes, errors. Use it before Finder clicks.
    - Look: ls -1 "$HOME/Desktop" (names), ls -lh (sizes), ls -lT (full dates; --time-style is not on a Mac), file x.png (what it is).
    - Where is it: find lease pdf (its own command, no run: every file and folder on this Mac by name, kind, folder or time, at once; it also gives the closest names). A folder too: find falcon folder. What a document says: read "$HOME/Documents/lease.pdf" (PDF, Word, Excel, scans, text).
    - A folder whose place wasn't said: search for one word of the name: "the Falcon Inbox" can be a folder Inbox inside a folder Falcon.
    - Narrow a long list with a pipe: ls -1 "$HOME/Desktop" | grep -i '^Screenshot' | head -40, or | wc -l to count. Put a pattern in single quotes.
    - Change: mkdir -p, mv and cp (they never overwrite; -f replaces the old file for good: only when they asked for that, else ask with say …?), rename with mv old new and keep the file's ending ("Report.txt" called Final is "Final.txt"), write a text file with echo "text" > file. Quote names with spaces; inside quotes write $HOME, not ~.
    - Pictures: resize: sips -Z 1200 in.png --out out.png; to JPEG: sips -s format jpeg in.heic --out out.jpg.
    - Zip: zip -r out.zip folder; unzip x.zip -d folder. Open: run open x.pdf, run open -a Preview x.png, run open "$HOME/Desktop/Memes".
    - Text files: cat, head -20, wc -l, grep -n words file. Settings: defaults read.
    - Delete: trash <files> (to the Trash), rm / rm -r (for good). Your home folder and its main folders (Desktop, Documents, Downloads …) can't be deleted themselves, only what is in them.
    - Only these programs work: ls, find, mdfind, mdls, file, du, cat, head, tail, grep, sort, wc, mkdir, mv, cp, rm, rmdir, trash, touch, zip, unzip, tar, sips, textutil, open, echo, defaults read. No sudo, $(…) or variables except $HOME.
    - Several run lines in one reply run one after another; when one needs the one before, join them with && in one line.
    - What picture files show (memes, faces …), only when the request asks for that: look "$HOME/Desktop/Screenshots" shows 26 at a time, lettered, with their names; move the ones that fit by full name in one mv, then look at the next 26 (look "$HOME/Desktop/Screenshots" 27).
    - Clean up / tidy a folder: sort the files by name and kind (Screenshots, Screen Recordings, Images, Videos, Audio, Documents, Archives, Installers …; make only the ones you need) and leave no file loose: what fits nowhere goes in Other. Do it in one or two run lines: mkdir -p the folders && mv by name patterns. Then list it once and write done. Don't look at pictures unless the request names what they show.
    - Don't list the same folder again when its output is still above and nothing moved since: act on it. If you can't tell some pictures apart, move the ones you can (the rest by name pattern into one folder), say which you couldn't sort, and write done.

    ## Dragging
    Words: drag, drop, move it to, slide, slider, resize, rearrange
    - drag x1 y1 x2 y2 presses at the first point, moves to the second and lets go: a slider's knob, a file onto a folder, a window's edge. Points come from the picture (0-1000 grid).
    - Keys are often surer: a file with key cmd+c, then key cmd+option+v in the target folder; a slider by pressing it (press #N), then key left / key right; a window from the Window menu (Fill, Center, Move & Resize).

    ## Drawing
    Words: draw, drawing, sketch, paint, painting, canvas, whiteboard, doodle, pen, pencil, brush, signature, sign, scribble, diagram
    - First pick a pen, pencil or brush (its button, or its key: P in many whiteboards, B in many paint apps). A select or arrow tool moves things instead of drawing.
    - Shapes: draw circle cx cy r, draw ellipse cx cy rx ry, draw rect x1 y1 x2 y2, draw line x1 y1 x2 y2 (more points: straight lines with sharp corners), draw curve x1 y1 x2 y2 x3 y3 … (one smooth line through the points). drag through 3 or more points is one smooth hand-drawn stroke.
    - A picture is many strokes: write them all in one reply, one per line (up to 12), outline first, then the details. Keep every point inside the canvas, away from toolbars.
    - Colour or width: press it in the toolbar before the strokes that use it. Wrong stroke: key cmd+z.

    ## Watching
    Words: video, animation, animated, game, moving, playing, keeps changing, progress, spinner, watch, live
    - watch 5 keeps a picture every half second for 5 seconds; next turn you see them in one picture, numbered in time order. Use it to see something move or finish instead of guessing from one picture.

    ## Waiting
    Words: wait, waiting, loading, until, appears, shows up, load
    - wait 2 waits two seconds. waitfor Skip 30 waits until a NEW button or text with those words appears (up to 30 seconds), so VeloDive doesn't look again and again.
    - A blank or half-loaded page: wait 1, then look again. Never open the page again.
    """

    static var url: URL { Paths.appSupport.appendingPathComponent("How To.md") }
    private static let writtenKey = "howToWrittenHash"
    private static let lock = NSLock()
    private static var cache: (date: Date?, core: String, entries: [Entry])?

    /// The file's text: written from the built-in text when missing, and brought up to date
    /// when nobody changed it.
    static func text() -> String {
        let fm = FileManager.default
        let builtInHash = hash(builtIn)
        let written = Paths.sharedDefaults.string(forKey: writtenKey)   // the app's domain, also from velodive-cli
        if let t = try? String(contentsOf: url, encoding: .utf8) {
            if let w = written, hash(t) == w, w != builtInHash {
                write(builtIn, hash: builtInHash)       // unchanged by the person: VeloDive's new version
                Log.info("how-to: updated \(url.lastPathComponent) to VeloDive's new version", "brain")
                return builtIn
            }
            return t
        }
        _ = fm
        write(builtIn, hash: builtInHash)
        return builtIn
    }

    private static func write(_ t: String, hash h: String) {
        do {
            try t.write(to: url, atomically: true, encoding: .utf8)
            Paths.sharedDefaults.set(h, forKey: writtenKey)
        } catch {
            Log.info("how-to: couldn't write \(url.lastPathComponent) (\(error.localizedDescription)); using the built-in text", "brain")
        }
    }

    /// FNV-1a: the same value on every launch (Swift's hashValue changes per process).
    static func hash(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    /// The core lines and the entries, read again only when the file changed.
    static func load() -> (core: String, entries: [Entry]) {
        let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        lock.lock()
        if let c = cache, c.date == date, date != nil { lock.unlock(); return (c.core, c.entries) }
        lock.unlock()
        let parsed = parse(text())
        let newDate = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        lock.lock()
        cache = (newDate, parsed.core, parsed.entries)
        lock.unlock()
        return parsed
    }

    static func parse(_ text: String) -> (core: String, entries: [Entry]) {
        var core = ""
        var entries: [Entry] = []
        let chunks = text.components(separatedBy: "\n## ").dropFirst()
        for chunk in chunks {
            var lines = chunk.components(separatedBy: .newlines)
            let name = lines.removeFirst().trimmingCharacters(in: .whitespaces)
            var words: [String] = []
            var body: [String] = []
            for l in lines {
                let t = l.trimmingCharacters(in: .whitespaces)
                if t.lowercased().hasPrefix("words:") {
                    words = t.dropFirst(6).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
                } else if !t.isEmpty {
                    body.append(t)
                }
            }
            guard !name.isEmpty, !body.isEmpty else { continue }
            if name.lowercased() == "core" {
                core = body.joined(separator: "\n")
            } else {
                entries.append(Entry(name: name, words: words, body: body.joined(separator: "\n")))
            }
        }
        return (core, entries)
    }

    /// The entries whose words appear in `texts` (whole words), best first, at most `limit`.
    static func matching(_ texts: [String], limit: Int = 3) -> [Entry] {
        let hay = " " + PlannerPrompt.words(texts.joined(separator: " ")).joined(separator: " ") + " "
        let scored = load().entries.compactMap { e -> (Entry, Int)? in
            let hits = e.words.filter { w in
                let needle = " " + PlannerPrompt.words(w).joined(separator: " ") + " "
                return needle.count > 2 && hay.contains(needle)
            }.count
            return hits > 0 ? (e, hits) : nil
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(limit).map { $0.0 }
    }

    /// The block for a prompt: the core list, then the matching entries.
    static func block(for texts: [String], limit: Int = 3) -> String? { block(matching(texts, limit: limit)) }

    /// The same block for a model that keeps what it read (Muse Glimmer): `seen` grows during the
    /// run and never changes order, so a later turn only reads what was added.
    static func block(for texts: [String], keeping seen: inout [String]) -> String? {
        for e in matching(texts) where !seen.contains(e.name) && seen.count < 6 { seen.append(e.name) }
        let entries = load().entries
        return block(seen.compactMap { n in entries.first { $0.name == n } })
    }

    private static func block(_ entries: [Entry]) -> String? {
        let all = load()
        var l: [String] = []
        if !all.core.isEmpty {
            l.append("Basic actions (VeloDive's how-to file):")
            l.append(all.core)
        }
        for e in entries {
            l.append("How to — \(e.name):")
            l.append(e.body)
        }
        return l.isEmpty ? nil : l.joined(separator: "\n")
    }
}
