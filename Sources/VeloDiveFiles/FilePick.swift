// What the next words mean while files are on show: "the second one", "yeah, this file", "the pdf",
// "open the one from November and tell me how much is due", "none of these". The user, 23 Dec 2026:
// "I can write in the text box: yeah, this file, or open this file, or I can just say with the mouth,
// open this file. So it should know what I'm talking about."
//
// Only words that fit the files on show count; anything else is a new request and gives nil.

import Foundation
import VeloDiveShared

public enum FilePick: Equatable {
    case file(Int, FileRequest.Want?, question: String?, then: String?)     // index into the list on show; nil want = just "this one"
    case several([Int], FileRequest.Want?, question: String?, then: String?)       // the words fit more than one ("the PDF", three PDFs)
    case all([Int], FileRequest.Want?, question: String?, then: String?)           // more than one is meant ("both", "the first two", "send them to Sam")
    case more                                 // "show more", "any others?"
    case none                                 // "no", "none of these", "not those"

    /// shown: the files on show, in their order on screen; pointed: the one under the pointer; offered: VeloDive
    /// asked "Do you want me to open it?" about shown[0]; opened: the one opened or read last, which "it" means and
    /// "the other one" doesn't; near: a bare "it", "this" or "yes" can still be about them (the window shows them, or
    /// the opened one is in front). nil = the words are about something else. Any thread.
    public static func parse(_ text: String, shown: [FoundFile], pointed: Int?, offered: Bool, opened: Int? = nil, near: Bool = true, now: Date, calendar: Calendar = .current) -> FilePick? {
        guard !shown.isEmpty, text.utf8.count < 400 else { return nil }
        var w = Said.tidy(Said.split(text))
        // ⌘A; and "don't open the first one" picks nothing.
        if w.map(\.low) == ["select", "all"] { return nil }
        if !PickReader.isNo(w), w.indices.contains(where: { ["don't", "don’t", "dont", "never"].contains(w[$0].low) || w[$0].low == "do" && $0 + 1 < w.count && w[$0 + 1].low == "not" }) { return nil }
        // "what about the second one", "I meant the budget": the rest is what counts.
        while let n = PickReader.leads.match(w, 0)?.count, n < w.count { w.removeFirst(n) }
        guard !w.isEmpty, w.count <= 45 else { return nil }
        func there(_ i: Int?) -> Int? { i.flatMap { shown.indices.contains($0) ? $0 : nil } }
        return PickReader(w, shown, there(pointed), offered, TimeFrame(now, calendar), there(opened), near).read()
    }

    /// "No", "never mind", "forget it" and nothing more. Any thread.
    public static func isNo(_ text: String) -> Bool { PickReader.isNo(Said.tidy(Said.split(text))) }

    /// "This page", "that email": a thing of its own that is no file, so "this" isn't about a file on show. Any thread.
    public static func pointsElsewhere(_ text: String) -> Bool {
        let w = Said.tidy(Said.split(text))
        return w.indices.contains { PickReader.elsewhere(w, $0, w.count) }
    }
}

struct PickReader {
    let w: [SaidWord], shown: [FoundFile], pointed: Int?, offered: Bool, f: TimeFrame, opened: Int?, near: Bool

    init(_ w: [SaidWord], _ shown: [FoundFile], _ pointed: Int?, _ offered: Bool, _ f: TimeFrame, _ opened: Int?, _ near: Bool) {
        self.w = w; self.shown = shown; self.pointed = pointed; self.offered = offered; self.f = f; self.opened = opened; self.near = near
    }

    /// "it", "this one": the file under the pointer, the one asked about, the one just opened, the only one; otherwise which one has to be asked.
    private var meant: [Int] { (pointed ?? (offered ? 0 : opened ?? (shown.count == 1 ? 0 : nil))).map { [$0] } ?? Array(shown.indices) }

    private struct Choice {
        var files: [Int]
        var used: Range<Int>
        /// "it", "that": says nothing by itself, so the rest has to be about a file.
        var pronoun = false
        /// The question only asked which one it is.
        var names = false
        /// Every one of them is meant: "both", "the first two".
        var all = false
    }

    func read() -> FilePick? {
        let words = PickReader.plain(w.map { $0.low })
        // One was opened, or the window is gone: a "yeah" or "no" isn't about choosing any more; "wrong one" still is.
        if words.isEmpty || PickReader.yes.contains(words) || PickReader.no.contains(words), opened != nil || !near {
            guard near, let o = opened, PickReader.no.contains(words), ["wrong", "not", "that's", "it's"].contains(w.first { !["no", "nope"].contains($0.low) }?.low ?? "") else { return nil }
            let rest = shown.indices.filter { $0 != o }
            return rest.isEmpty ? FilePick.none : answer(Choice(files: rest, used: 0..<w.count), nil, nil, nil)
        }
        if words.isEmpty, let last = w.last?.low, ["no", "nope"].contains(last) { return FilePick.none }
        if words.isEmpty || PickReader.yes.contains(words) {
            // "ok" may be about anything; "yes" is an answer.
            guard offered || w.contains(where: { ["yes", "yeah", "yep", "yup", "sure"].contains($0.low) }) || PickReader.yes.contains(words) && !words.isEmpty else { return nil }
            return answer(Choice(files: offered ? [0] : meant, used: 0..<w.count), offered ? .open : nil, nil, nil)
        }
        if PickReader.no.contains(words) { return FilePick.none }
        if PickReader.more.contains(words) { return .more }

        let clauses = Clauses(w, started: true)
        let all = clauses.all.filter { $0.start < $0.until && !($0.part == .search && (($0.from)..<$0.until).allSatisfy { PickReader.manners.contains(w[$0].low) }) }
        var choice: Choice?, want: FileRequest.Want?, asks: [String] = [], orders: [String] = []
        let helper = RequestReader(w, f, started: true)
        for c in all {
            if c.part == .question || c.part == .search || c.part == .read, helper.isAway(c, { _ in false }) { return nil }
            let first = c.command ?? (c.part == .search ? Clauses.command(w, c.start, fresh: true, begun: false)?.what : nil)
            let looks = first.map { [.find, .show, .search, .lookup, .place, .have, .need].contains($0) } ?? false
            // "is there a total in the supabase invoice"
            if first == .have, let k = (c.from..<c.until).first(where: { ["in", "on", "inside"].contains(w[$0].low) }), let r = RequestReader.pointing(w, k + 1, c.until, f), let h = pick(r.lowerBound, r.upperBound, plain: true) {
                choice = h
                asks.append(said(c.start..<c.until))
                if want == nil { want = .read }
                continue
            }
            // "find my lease": a new search, whatever is on show.
            if looks, [.find, .search, .lookup, .have].contains(first ?? .find), !(c.from..<c.until).contains(where: { ["one", "ones"].contains(w[$0].low) || number(at: $0, in: c) != nil }) { return nil }
            var here: Choice?
            if choice == nil || choice?.pronoun == true { here = choose(c, looks) }
            if let h = here, choice == nil || !h.pronoun { choice = h }
            switch c.part {
            case .search, .story:
                if here == nil, choice == nil { return nil }
                if let o = Clauses.command(w, c.start, fresh: true, begun: false) { want = o.what == .place ? .find : o.what == .show ? .open : want }
            case .open:
                if let k = (c.from..<c.until).first(where: { ["in", "with", "using"].contains(w[$0].low) && FileWordTables.viewers.match(w, $0 + 1) != nil }) { orders.append("open it " + said(k..<c.until)) }
                else { want = .open }
            case .read: if want == nil { want = .read }
            case .question:
                if here?.names == true { continue }
                if c.command == .read, let h = here, h.used.upperBound >= c.until || c.until - h.used.upperBound <= 2 { if want == nil { want = .read } }
                else {
                    let ask = helper.question(c)
                    if !ask.isEmpty { asks.append(ask) }
                    if want == nil { want = .read }
                }
            case .then:
                if looks { want = c.command == .place ? .find : c.command == .show ? .open : want; if here == nil, choice == nil { return nil }; continue }
                guard here != nil || choice != nil else { return nil }
                // In Mail by now, "delete the first one" is a mail.
                if !near, here != nil, ordinal(c.from, c.until) != nil { return nil }
                if let h = here, h.pronoun, choice?.pronoun == true, !handles(c) { return nil }
                orders.append(here.map { order(c, $0) } ?? said(c.start..<c.until))
            }
        }
        guard let one = choice, !one.files.isEmpty else { return nil }
        // "yes, and tell me how much is due"
        if offered, one.pronoun, want == nil || want == .read, let lead = w.first?.low, ["yes", "yeah", "yep", "sure"].contains(lead) { want = .open }
        return answer(one, want, asks.isEmpty ? nil : asks.joined(separator: " and "), orders.isEmpty ? nil : orders.joined(separator: " and "))
    }

    private func answer(_ c: Choice, _ want: FileRequest.Want?, _ question: String?, _ then: String?) -> FilePick {
        if c.files.count == 1 { return .file(c.files[0], want, question: question, then: then) }
        return c.all ? .all(c.files, want, question: question, then: then) : .several(c.files, want, question: question, then: then)
    }

    private func said(_ r: Range<Int>) -> String { Said.text(Array(w[r])) }

    /// "send the second one to Sam" → "send it to Sam".
    private func order(_ c: Clause, _ h: Choice) -> String {
        let used = h.used
        guard used.lowerBound >= c.start, used.upperBound <= c.until, used.lowerBound > c.start else { return said(c.start..<c.until) }
        return [said(c.start..<used.lowerBound), h.all && h.files.count > 1 ? "them" : "it", used.upperBound < c.until ? said(used.upperBound..<c.until) : ""].filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: Which one

    private func choose(_ c: Clause, _ looks: Bool) -> Choice? {
        var from = c.part == .search || c.part == .story ? c.start : c.from, until = c.until
        // "where is it", "show it to me": Clauses takes these as no new order.
        if c.part == .search, let o = Clauses.command(w, from, fresh: true, begun: false), [.place, .show, .find].contains(o.what) { from += o.count }
        // "create a file called budget", "open a new one": not one of these.
        if c.part == .then || c.part == .open, from < until, ["a", "an", "new", "another"].contains(w[from].low) { return nil }
        while from < until, PickReader.manners.contains(w[from].low) || ["me", "and"].contains(w[from].low) { from += 1 }
        guard from < until else {
            // "open", "read" with nothing after it.
            guard near else { return nil }
            return c.part == .open || c.part == .read ? Choice(files: meant, used: c.start..<c.until, pronoun: true) : nil
        }
        if c.part == .then, !looks {
            // The file is named up to where it goes: "move the pdf | to the desktop".
            let put = ["put", "save", "drop", "keep"].contains(w[c.start].low)
            until = (from..<until).first { $0 > from && (["to", "into", "onto", "as"].contains(w[$0].low) || put && ["on", "in"].contains(w[$0].low)) } ?? until
        }
        // "All but the wedding one".
        let but = { (i: Int) in self.w[i].low == "but" && i > c.start && ["all", "everything", "them", "every", "any", "anything"].contains(self.w[i - 1].low) }
        if let k = (from..<until).first(where: { ["not", "except"].contains(w[$0].low) || but($0) }), k + 1 < until, let bad = pick(k + 1, until, plain: true), !bad.pronoun || pointed != nil {
            let rest = shown.indices.filter { !bad.files.contains($0) }
            return rest.isEmpty ? nil : Choice(files: rest, used: from..<until)
        }
        // "which one is the lease"
        if w[c.start].low == "which", let k = (c.start..<until).first(where: { ["is", "are"].contains(w[$0].low) }), k + 1 < until, k - c.start <= 4 { return pick(k + 1, until, plain: true).map { var h = $0; h.names = true; return h } }
        if c.part == .question, c.command != .read {
            if let o = ordinal(from, until) { return o }
            if let r = RequestReader.pointing(w, c.start, until, f) { return pick(r.lowerBound, r.upperBound, plain: true) }
            return near && asksInside(c) ? Choice(files: meant, used: from..<from, pronoun: true) : nil
        }
        // "open downloads", "show me my desktop": the folder, not what was found in it.
        if c.part == .open || c.command == .open || c.command == .show || Clauses.command(w, c.start, fresh: true, begun: false)?.what == .show,
           let k = (from..<until).first(where: { !["the", "my", "our", "up"].contains(w[$0].low) }), let (_, n) = FileWordTables.places.match(w, k), k + n >= until { return nil }
        return pick(from, until, plain: c.part != .then)
    }

    /// The words from..<until name one of the files, or some; plain: nothing else is among them.
    private func pick(_ from: Int, _ until: Int, plain: Bool) -> Choice? {
        if let o = ordinal(from, until) { return o }
        let low = (from..<until).map { w[$0].low }
        if low.contains("other") || low.contains("others") {
            // "the other supabase invoice": of those that fit, not the one just opened or asked about.
            let known = pointed ?? opened ?? (offered || shown.count == 1 ? 0 : nil), more = low.contains("others") || low.contains("ones")
            let said = Array(w[from..<until]).filter { !["other", "others"].contains($0.low) }
            let bare = said.allSatisfy { ["the", "one", "file", "ones", "files", "of", "them"].contains($0.low) }
            let rest = (bare ? Array(shown.indices) : fitting(said) ?? []).filter { $0 != known }
            return rest.isEmpty ? nil : Choice(files: rest, used: from..<until, all: more)
        }
        if low.allSatisfy({ PickReader.pronouns.contains($0) }), low.contains(where: { PickReader.points.contains($0) }) {
            guard near else { return nil }
            if low.contains(where: { ["both", "all", "them", "these", "those"].contains($0) }), shown.count > 1, pointed == nil || low.contains("both") || low.contains("all") {
                // One of them is open: "email them" is about the people it is from, "all of them" about the list.
                if opened != nil, !low.contains("both"), !low.contains("all") { return nil }
                return Choice(files: Array(shown.indices), used: from..<until, all: true)
            }
            return Choice(files: meant, used: from..<until, pronoun: true)
        }
        // "this page", "that email", among orders: "delete this photo".
        if (from..<until).contains(where: { PickReader.elsewhere(w, $0, until) }), fitting(Array(w[from..<until])) == nil { return nil }
        if let size = low.first(where: { PickReader.sizes[$0] != nil }), let big = PickReader.sizes[size], shown.allSatisfy({ $0.bytes >= 0 }) {
            var rest = Array(w[from..<until]); rest.removeAll { $0.low == size }
            let bare = rest.allSatisfy { Said.small.contains($0.low) || FileWordTables.files.contains($0.low) }
            guard !low.contains("it"), let among = bare ? Array(shown.indices) : fitting(rest) else { return nil }
            let i = among.max { (shown[$0].bytes < shown[$1].bytes) == big }
            return i.map { Choice(files: [$0], used: from..<until) }
        }
        // "open the downloads folder" is about the folder.
        if ["folder", "directory"].contains(low.last ?? ""), !low.contains(where: { ["in", "from", "on", "inside", "one", "ones"].contains($0) }), !shown.contains(where: { $0.isFolder }) { return nil }
        guard var fits = fitting(Array(w[from..<until])) else { return nil }
        if fits.count > 1, let p = pointed, fits.contains(p), low.contains("this") || low.contains("that") { fits = [p] }
        // "all the pdfs", "every invoice"
        return Choice(files: fits, used: from..<until, all: low.contains { ["all", "both", "every", "each"].contains($0) })
    }

    /// The files that are what the words say; nil when a word fits none of them.
    private func fitting(_ words: [SaidWord], among: [Int]? = nil) -> [Int]? {
        var words = words
        while let last = words.last?.low, words.count > 1, ["one", "ones"].contains(last) { words.removeLast() }
        let oldest = words.firstIndex { ["oldest", "earliest"].contains($0.low) }
        if let o = oldest { words.remove(at: o) }
        guard let (s, left) = RequestReader.describe(words, f), !left || !s.isEmpty else {
            guard oldest != nil else { return nil }
            return shown.indices.min { date($0) < date($1) }.map { [$0] }
        }
        let all = among ?? Array(shown.indices)
        var out = all.filter { fits(shown[$0], s) }
        // "The roof one": nobody says whether that is its name, its folder or what is in it.
        if out.isEmpty, !s.words.isEmpty {
            var near = s
            near.about += near.words; near.words = []; near.others = []
            out = all.filter { fits(shown[$0], near) }
        }
        if out.isEmpty { return nil }
        if s.newest, let top = out.max(by: { date($0) < date($1) }) { out = s.limit < 24 ? Array(out.sorted { date($0) > date($1) }.prefix(s.limit)) : [top] }
        if oldest != nil, let top = out.min(by: { date($0) < date($1) }) { out = [top] }
        return out
    }

    private func date(_ i: Int) -> Double { max(shown[i].changed, shown[i].made) }

    private func fits(_ file: FoundFile, _ s: FileSearch) -> Bool {
        if !s.endings.isEmpty { guard s.endings.contains((file.path as NSString).pathExtension.lowercased()) else { return false } }
        else if !s.kinds.isEmpty { guard s.kinds.contains(file.kind) else { return false } }
        if let a = s.from, let b = s.until { guard [file.changed, file.made].contains(where: { $0 > 0 && $0 >= a && $0 < b }) else { return false } }
        let above = file.folder.lowercased().split(separator: "/").map(String.init), name = PickReader.words(file.name)
        for folder in s.folders where !above.contains(where: { $0.contains(folder) || PickReader.has(PickReader.words($0), folder.split(separator: " ").map(String.init)) }) { return false }
        let ways = [s.words].filter { !$0.isEmpty } + s.others
        guard ways.isEmpty || ways.contains(where: { PickReader.has(name, $0) }) else { return false }
        // Said about it rather than as its name: in the name, the folder, or the words found inside.
        let near = name + above.suffix(3).flatMap(PickReader.words) + PickReader.words(file.inside ?? "")
        return s.about.isEmpty || PickReader.has(near, s.about)
    }

    static func words(_ s: String) -> [String] {
        var out: [String] = [], cur = "", last: Character = " "
        for ch in s {
            if !(ch.isLetter || ch.isNumber) || (ch.isUppercase && last.isLowercase) || (ch.isNumber != last.isNumber && last.isLetter != ch.isLetter) { if !cur.isEmpty { out.append(cur); cur = "" } }
            if ch.isLetter || ch.isNumber { cur += ch.lowercased() }
            last = ch
        }
        if !cur.isEmpty { out.append(cur) }
        return out.map { $0.folding(options: .diacriticInsensitive, locale: nil) }
    }

    /// Every word is there: whole, as the start of one, run together, or a letter or two off (it was heard, not typed).
    static func has(_ name: [String], _ said: [String]) -> Bool {
        let run = name.joined()
        return said.allSatisfy { x in
            let word = x.folding(options: .diacriticInsensitive, locale: nil)
            return name.contains { n in n == word || (word.count >= 3 && n.hasPrefix(word)) || (n.count >= 4 && word.hasPrefix(n) && word.count - n.count <= 2) || near(n, word) } || (word.count >= 5 && run.contains(word))
        }
    }
    private static func near(_ a: String, _ b: String) -> Bool {
        guard min(a.count, b.count) >= 5, abs(a.count - b.count) <= 1, a.first == b.first else { return false }
        let x = Array(a), y = Array(b), most = min(x.count, y.count) >= 8 ? 2 : 1
        var row = Array(0...y.count)
        for i in 1...x.count {
            var before = row[0]
            row[0] = i
            for j in 1...y.count { let up = row[j]; row[j] = min(up + 1, row[j - 1] + 1, before + (x[i - 1] == y[j - 1] ? 0 : 1)); before = up }
        }
        return row[y.count] <= most
    }

    // MARK: "the second one", "number three", "the last two"

    private func number(at i: Int, in c: Clause) -> Int? {
        guard i < c.until, ["number", "no", "#", "option"].contains(w[i].low), i + 1 < c.until else { return Said.ordinal(w[i].low) }
        return Said.number(w, i + 1)?.value
    }

    private func ordinal(_ from: Int, _ until: Int) -> Choice? {
        // One file and its window is gone: "the first result" is on the page in front.
        guard near || shown.count > 1 else { return nil }
        // "the first and the third" are places in the list, "from the third" is a day.
        let times = TimeReader(w, f).mentions().filter { m in
            m.used.overlaps(from..<until) && (m.prep || !w[m.used].allSatisfy { Said.ordinal($0.low) != nil || ["the", "and", "or"].contains($0.low) })
        }
        func timed(_ i: Int) -> Bool { times.contains { $0.used.contains(i) } }
        func low(_ i: Int) -> String { i >= from && i < until ? w[i].low : "" }
        var picks: [Int] = [], first = until, last = from, i = from, among: [Int]?, count = shown.count
        func use(_ a: Int, _ b: Int) {
            var a = a, b = b
            while ["the", "file", "files"].contains(low(a - 1)) { a -= 1 }
            while ["one", "ones", "file", "files", "result", "option", "item"].contains(low(b)) { b += 1 }
            first = min(first, a); last = max(last, b)
        }
        // "the second pdf": the second of the PDFs.
        func sort(_ b: Int) -> Int {
            var e = b
            while e < until, !timed(e), !Said.small.contains(w[e].low), !FileWordTables.files.contains(w[e].low), !["result", "option", "item"].contains(w[e].low) { e += 1 }
            guard e > b, picks.isEmpty, let some = fitting(Array(w[b..<e])) else { return b }
            among = some
            count = some.count
            return e
        }
        func other(_ i: Int, _ e: Int) -> Bool {
            e == i + 1 && i + 1 < until && w[i].stop == 0 && !Said.small.contains(low(i + 1)) && !FileWordTables.files.contains(low(i + 1)) && !["result", "option", "item"].contains(low(i + 1))
        }
        while i < until {
            let t = low(i)
            if timed(i) { i += 1; continue }
            if ["number", "numbers", "no", "num", "#", "option", "choice", "result", "item", "file"].contains(t) || t.hasPrefix("#") {
                let hash = t.count > 1 && t.hasPrefix("#") ? Int(t.dropFirst()) : nil
                let heard = ["to": 2, "too": 2, "for": 4, "won": 1, "tree": 3, "free": 3, "ate": 8][low(i + 1)]
                if let n = hash ?? Said.number(w, i + 1).flatMap({ $0.end <= until ? $0.value : nil }) ?? (t == "number" && i + 2 == until ? heard : nil), n > 0 {
                    picks.append(n)
                    use(i, hash != nil ? i + 1 : Said.number(w, i + 1)?.end ?? i + 2)
                    i = max(i + 1, last)
                    continue
                }
            }
            // "numbers one and three"
            if !picks.isEmpty, t == "and" || t == "or", let n = Said.number(w, i + 1), n.end <= until, n.value <= shown.count { picks.append(n.value); use(i, n.end); i = n.end; continue }
            if t == "second", low(i + 1) == "to", low(i + 2) == "last" { picks.append(shown.count - 1); use(i, i + 3); i += 3; continue }
            if t == "last" || t == "bottom" || t == "first" || t == "top", let n = Said.number(w, i + 1), n.end <= until, n.value > 1 {
                // "the first two"
                let some = t == "first" || t == "top" ? Array(1...max(1, min(n.value, shown.count))) : Array(max(1, shown.count - n.value + 1)...shown.count)
                picks += some
                use(i, n.end)
                i = n.end
                continue
            }
            // "the last one I downloaded" is about time, "the last one" about the list.
            let made = (i..<until).contains { FileWordTables.done.contains(w[$0].low) && $0 > i + 1 }
            // "scroll to the bottom", "go to the top": a place on the screen.
            if t == "top" || t == "bottom" || t == "end", (max(0, i - 2)..<i).contains(where: { w[$0].low == "to" }), !["one", "file", "result", "item"].contains(low(i + 1)) { return nil }
            if t == "last" || t == "bottom" || t == "top" || t == "middle", !made {
                let e = sort(i + 1)
                if other(i, e) { return nil }
                picks.append(t == "top" ? 1 : t == "middle" ? (count + 1) / 2 : count)
                use(i, e)
                i = max(e, i + 1)
                continue
            }
            if let n = Said.ordinal(t), n > 0 {
                let e = sort(i + 1)
                if other(i, e) { return nil }      // "the first page"
                picks.append(n)
                use(i, e)
                i = max(e, i + 1)
                continue
            }
            i += 1
        }
        if picks.isEmpty {
            // Nothing but a number: "2", "three", "open 2".
            let rest = (from..<until).filter { !["the", "file", "files"].contains(w[$0].low) && !PickReader.manners.contains(w[$0].low) }
            guard let a = rest.first, let n = Said.number(w, a), rest.allSatisfy({ $0 < n.end }), (1...shown.count).contains(n.value) else { return nil }
            return Choice(files: [n.value - 1], used: from..<until)
        }
        let list = among ?? Array(shown.indices)
        let files = picks.reduce(into: [Int]()) { if $1 >= 1, $1 <= list.count, !$0.contains(list[$1 - 1]) { $0.append(list[$1 - 1]) } }
        // "number nine" of five: which one has to be asked.
        return Choice(files: files.isEmpty ? list : files.sorted(), used: first..<max(last, first), all: files.count > 1)
    }

    // MARK: "how much is it": about a file, or about the world

    private func asksInside(_ c: Clause) -> Bool {
        let low = (c.start..<c.until).map { w[$0].low }
        // "How much is this laptop": about the laptop, unless it is a word of the name.
        if let k = (c.start..<c.until).first(where: { PickReader.elsewhere(w, $0, c.until) }), !shown.contains(where: { PickReader.has(PickReader.words($0.name), [w[k + 1].low]) }) { return false }
        guard !low.contains(where: { ["time", "weather", "raining", "outside", "today", "tomorrow", "going", "day", "you"].contains($0) }) else { return false }
        let points = low.contains { PickReader.points.contains($0) || $0 == "it's" }, about = low.contains { PickReader.content.contains($0) }
        if low.allSatisfy({ ["what", "is", "what's", "this", "that", "it"].contains($0) }) { return points && meant.count == 1 }
        if points { return about || [.sum, .read, .check].contains(c.command ?? .ask) }
        // "how much is due", but not "how much is a new laptop".
        return low.contains { ["due", "total", "owe", "owed", "amount"].contains($0) } && low.allSatisfy { Said.small.contains($0) || PickReader.content.contains($0) || ["tell", "due", "total"].contains($0) }
    }

    /// Orders that take a file: "send it to Sam", not "turn it up".
    private func handles(_ c: Clause) -> Bool {
        let t = w[c.start].low
        return PickReader.takes.contains(t) || ["copy", "save", "add"].contains(t) && (c.from..<c.until).contains { ["to", "into", "in", "on"].contains(w[$0].low) }
    }

    /// "this <noun>" at i, where the noun is no file, paper, kind or something a file says.
    static func elsewhere(_ w: [SaidWord], _ i: Int, _ until: Int) -> Bool {
        guard ["this", "that", "these", "those"].contains(w[i].low), w[i].stop == 0, i + 1 < until else { return false }
        let t = w[i + 1].low
        return !Said.small.contains(t) && !content.contains(t) && !pronouns.contains(t) && !FileWordTables.files.contains(t) && FileWordTables.paper[t] == nil && FileWordTables.kinds.match(w, i + 1) == nil
    }

    static func isNo(_ w: [SaidWord]) -> Bool {
        let words = plain(w.map { $0.low })
        return no.contains(words) || words.isEmpty && ["no", "nope"].contains(w.last?.low ?? "")
    }

    static let dueWords = wordSet("due total paid unpaid signed overdue")
    static let leads = PhraseTable<Bool>(["what about", "how about", "i meant", "i mean", "let's go with", "let's do", "let's take", "i'll take", "i'll go with", "go with", "pick", "choose", "select", "use", "it's", "that's", "it is", "it was", "maybe", "probably", "i'm talking about", "i am talking about", "i was talking about", "i said"].map { ($0, true) })
    private static let takes = wordSet("send email mail share move rename print attach put upload duplicate zip compress convert forward text message airdrop delete trash remove edit sign translate")
    private static let content = wordSet("say says said due total amount about from sign signed expire expires end ends much many long who when read mention mentions inside cost costs owe owed pay paid cover covers include includes mean date address name number pages words summary in what's")
    private static let manners = wordSet("yes yeah yep yup ok okay sure please and then so well um hey now just actually great perfect cool thanks alright oh right no nope can could you would i want")
    private static let points = wordSet("it this that these those them both all")
    private static let pronouns = wordSet("it this that these those them both all one ones file files of the me to document documents up out loud aloud again")
    private static let sizes = ["biggest": true, "largest": true, "bigger": true, "larger": true, "smallest": false, "smaller": false, "big": true, "small": false]
    /// Without "yes", "please", "now" …
    private static func plain(_ words: [String]) -> String { words.filter { !manners.contains($0) }.joined(separator: " ") }
    private static func answers(_ a: [String]) -> Set<String> { Set(a.map { plain($0.split(separator: " ").map(String.init)) }.filter { !$0.isEmpty }) }
    private static let yes = answers(["do it", "go ahead", "do that", "go for it", "of course", "absolutely", "correct", "that's right", "that's it", "that's the one", "that's correct", "exactly", "sounds good", "definitely", "go on", "that one", "this is it", "this is the one", "that is the one"])
    private static let no = answers(["none", "none of these", "none of them", "none of those", "not those", "not these", "not that", "not it", "not this", "not that one", "not this one", "not any of these", "not any of them", "neither", "neither of them", "neither of these",
                                          "never mind", "nevermind", "forget it", "cancel", "nah", "no", "wrong", "wrong file", "wrong files", "wrong one", "wrong ones", "that's not it", "that's not the one", "it's not that", "it's not there", "it's none of these", "it's none of them",
                                          "that's wrong", "those are wrong", "not what i'm looking for", "that's not what i'm looking for", "none of the above", "not here", "it's not here", "don't", "not now", "leave it"])
    private static let more = answers(["more", "show more", "show me more", "show me more files", "show all", "show them all", "show me all", "show me all of them", "see more", "see all", "any more", "any others", "any other", "any other ones", "any other files", "others", "other ones", "what else",
                                            "anything else", "are there more", "are there any more", "are there others", "are there any others", "are there any other ones", "is there more", "is there anything else", "more results", "more files", "the rest", "show the rest", "show me the rest",
                                            "show others", "show me others", "show the others", "show me the others", "show me other ones", "show everything", "keep going", "load more", "next ones", "list them all", "list all", "list more", "what are the others", "do have more", "do you have more", "have any more", "got any more", "what other ones are there"])
}

extension FilePick {
    /// The invented files of the "pick" cases in scripts/file-word-cases.tsv.
    static func example(_ calendar: Calendar) -> [FoundFile] {
        func file(_ path: String, _ y: Int, _ m: Int, _ d: Int, _ bytes: Int64) -> FoundFile {
            let t = calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 11))?.timeIntervalSince1970 ?? 0
            return FoundFile(path: NSHomeDirectory() + "/" + path, changed: t, made: t, bytes: bytes)
        }
        return [file("Downloads/Supabase Invoice 312.pdf", 2026, 12, 20, 81_000), file("Documents/Contracts/Rental Agreement.pdf", 2026, 11, 12, 420_000),
                file("Desktop/Budget 2026.xlsx", 2026, 12, 22, 36_000), file("Downloads/beach.png", 2026, 7, 4, 2_400_000),
                file("Documents/Client work/Spring pitch.pptx", 2026, 3, 15, 9_100_000)]
    }
}
