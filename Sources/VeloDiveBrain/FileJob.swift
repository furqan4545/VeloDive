// Requests about files, done in code before any model is asked (23 Dec 2026). "Open the lease" used to
// take the big model a picture and 11-34 s of thinking, and then it guessed with find. Now the words
// become a search (FileWords.swift), the search answers from the list of every file name in
// milliseconds (FileIndex.swift), and one clear match is opened at once. The AI comes in only for what
// needs judgement: words the code can't place ("the beauty client's invoice"), and what a file says.
//
//   one clear match         open it, or read it and answer
//   several                 all of them as buttons, "Which one?"
//   "both", "all of them"   every one: opened, or handed to the big model with what is to be done
//   none                    the closest names: "Did you mean one of these?"
//   "… and email it to Sam" the found file goes along to the big model, which does the rest

import Foundation
import VeloDiveShared
import VeloDiveFiles

enum FileJob {
    /// The list of files (velodive-cli talk puts a made-up one here).
    static var finder = FileFinder.shared
    static var looksEverywhere = true

    /// Documents that have what was asked for written inside, of the kind, time and place asked for.
    static func written(_ s: FileSearch, _ words: [String]) -> [FoundFile] {
        guard looksEverywhere, !words.isEmpty else { return [] }
        return FileContent.having(words, from: s.from, until: s.until).filter { f in
            if !s.endings.isEmpty { return s.endings.contains((f.path as NSString).pathExtension.lowercased()) }
            return s.kinds.isEmpty || s.kinds.contains(f.kind)
        }.filter { f in
            let steps = f.folders.joined(separator: "/").lowercased()
            return s.folders.allSatisfy { steps.contains($0) }
        }
    }

    /// Loads or makes the list of files. Desktop, Documents and Downloads are listed from the first
    /// request about a file on: macOS asks the person about each, and then they know why.
    static func startList(asked: Bool = true) {
        if asked { Settings.shared.filesListed = true }
        FileJob.finder.start(allFolders: Settings.shared.filesListed)
    }

    /// Settings › Forget Everything: the list of file names, and what was read of them, too.
    static func forget() {
        Settings.shared.filesListed = false
        FileInside.forget()
        let f = finder
        DispatchQueue.global(qos: .utility).async { f.forget(); f.start(allFolders: false) }
    }

    /// The first request about a file shouldn't be the one that waits for word tables and PDFKit to load.
    static func warmUp() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            let r = FileRequest.parse("find the invoice from last month and tell me how much is due", now: Date(), isApp: { _ in false })
            _ = r?.search.inWords()
            _ = FilePick.parse("the second one", shown: [FoundFile(path: "/a.pdf"), FoundFile(path: "/b.pdf")], pointed: nil, offered: false, now: Date())
            FileReader.warmUp()
        }
        // Reading scans: macOS needs half a minute to get ready, once for every new version of the app.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 90) { FileReader.warmUpPictures() }
    }

    /// Opening these runs something, or may. Asked about unless the person clicked it (while Ask Before Risky Actions is on).
    static func runs(_ f: FoundFile) -> Bool { RunsCode.mayRun(path: f.path) }

    /// The same search, once the question or the order that came with it is done: what comes next only opens.
    static func plain(_ r: FileRequest) -> FileRequest {
        var p = r
        p.want = .open; p.question = nil; p.then = nil
        return p
    }

    /// A close name this good is what was meant, misheard or misspelled.
    static let closeEnough = 0.7

    /// Words that may be about a file or about something else ("find happiness", "open budget"): it is a
    /// file when there is one called that, or nearly that.
    static func isThere(_ f: FileFindings, _ r: FileRequest) -> Bool {
        guard r.understood, let best = f.files.first else { return false }
        // "When does the movie start": no folder answers that, nor a name that only begins the same.
        if f.fits, !f.holds || r.want == .read && best.isFolder { return false }
        if r.want == .find || r.paper { return f.fits || best.fit >= (r.search.words.count > 1 ? 0.5 : closeEnough) }
        // "Open the rentel agreemant": two words that are both nearly there say as much as one that is closer.
        return f.fits ? f.clear || f.total <= 6 : best.fit >= (r.search.words.count > 1 ? 0.6 : closeEnough)
    }

    /// The files with every one of these words in the name, the folder or the text.
    static func having(_ words: [String], in files: [FoundFile]) -> [FoundFile] {
        guard !words.isEmpty else { return [] }
        return files.filter { f in
            let there = PlannerPrompt.words(f.path + " " + (f.inside ?? "")).joined(separator: " ")
            return words.allSatisfy { there.contains($0.lowercased()) }
        }
    }

    /// How many files one look inside takes at most, and for how long.
    static let lookInside = 400
    static let lookSeconds = 4.0

    /// "Open all of them": this many at once; more than that is asked about.
    static let openAtOnce = 6
    /// The paths the big model is told when a job is about many files.
    static let listed = 60
}

extension AgentRun {
    /// true: this request is about files and is being done here. `otherwise` goes on with it the usual
    /// way when it turns out not to be.
    func startWithFiles(_ usually: @escaping () -> Void) -> Bool {
        guard config.again == nil else { return false }
        let otherwise = { [weak self] in
            self?.wasAboutFiles = false
            usually()
        }
        wasAboutFiles = true
        if decideAboutShown(otherwise) || aboutTheList({ [weak self] in if self?.decideNew(otherwise) == false { otherwise() } }) || decideNew(otherwise) { return true }
        wasAboutFiles = false
        return false
    }

    /// The files on show: a click, "the second one", "it's from November".
    private func decideAboutShown(_ otherwise: @escaping () -> Void) -> Bool {
        let talk = FileTalk.shared, now = Date()
        // A row was clicked. While its list is what is on show, that answers "Which one?"; otherwise it only opens.
        if let f = talk.takeChosen() {
            let r = talk.choosing(f) ? talk.onShow?.request : nil
            settleAsNew()
            use(f, want: r?.want == .read ? .read : .open, question: r?.question, then: r?.then, clicked: true, otherwise)
            return true
        }
        if let s = talk.onShow, config.cutOff == nil {
            // "The second one", "the PDF", "yes"; right after one was opened or read, "it" is that one.
            let opened = talk.one.flatMap { c in s.files.firstIndex { $0.path == c.file.path } }
            if !s.refused, talk.fresh || talk.pointedIndex(in: s.files) != nil,
               let p = FilePick.parse(config.text, shown: s.files, pointed: talk.pointedIndex(in: s.files), offered: s.offered, opened: opened, near: talk.near, now: now),
               !takesOffer(p) {
                settleAsNew()
                take(p, from: s, opened: opened, otherwise)
                return true
            }
            if talk.asked, s.refused, FilePick.isNo(config.text) {
                talk.movedOn()
                emit(.said("OK."))
                finish(true, "OK.")
                return true
            }
            // "It's a PDF from November", after "Did you mean one of these?"; another word of its name after VeloDive
            // asked for one. "Open Safari" and "volume up" are requests of their own, whatever was asked.
            if talk.asked, !PlanGate.isQuestion(config.text), PlannerPrompt.words(config.text).count <= 12,
               !FileRequest.isOrder(config.text), InstantCommands.parse(config.text, context: .live()) == nil,
               FileRequest.parse(config.text, now: now, isApp: AgentRun.isAppOrSite)?.clear != true,
               let r = FileRequest.parse("find the file " + config.text, now: now, isApp: { _ in false }),
               r.understood, !r.search.isEmpty, r.search.words.isEmpty || s.refused {
                var next = s.request
                next.search = AgentRun.narrowed(s.request.search, by: r.search)
                next.weak = false
                settleAsNew()
                find(next, answering: true, otherwise)
                return true
            }
        }
        return false
    }

    /// A request about files by itself.
    private func decideNew(_ otherwise: @escaping () -> Void) -> Bool {
        let talk = FileTalk.shared
        guard let r = FileRequest.parse(config.text, now: Date(), isApp: AgentRun.isAppOrSite) else { return false }
        // Right after a cut-off request or VeloDive's own question, only words that are a whole
        // request about a file by themselves; the rest is for the understanding step.
        if config.cutOff != nil, !(r.clear && r.understood && r.order) { return false }
        if config.answersQuestion, !talk.asked, !(r.clear && r.order) { return false }
        settleAsNew()
        find(r, otherwise)
        return true
    }

    /// VeloDive offered to do something about the file ("Should I write to them?"): a yes, or an order for it, is about
    /// that and for the big model. A question about the file still isn't.
    private func takesOffer(_ p: FilePick) -> Bool {
        guard FileTalk.shared.offers else { return false }
        switch p {
        case .file(_, _, let question, let then), .several(_, _, let question, let then), .all(_, _, let question, let then):
            let first = PlannerPrompt.words(config.text).first ?? ""
            return then != nil || question == nil && ["yes", "yeah", "yep", "sure", "ok", "okay", "please", "no", "nope", "not", "do", "go"].contains(first)
        case .more, .none: return true
        }
    }

    static func isAppOrSite(_ name: String) -> Bool {
        return AppIndex.shared.appName(for: name) != nil || KnownSites.site(named: name) != nil
    }

    /// More said about the same file: what is new wins, the rest stays.
    static func narrowed(_ old: FileSearch, by new: FileSearch) -> FileSearch {
        var s = old
        if !new.words.isEmpty { s.words = new.words; s.others = new.others; s.startsWith = new.startsWith }
        if !new.kinds.isEmpty || !new.endings.isEmpty { s.kinds = new.kinds; s.endings = new.endings }
        if !new.folders.isEmpty { s.folders = new.folders }
        if new.from != nil || new.until != nil { s.from = new.from; s.until = new.until }
        s.about += new.about.filter { !s.about.contains($0) }
        s.newest = s.newest || new.newest
        return s
    }

    // MARK: - Finding

    /// answering: these words answer VeloDive's "Tell me another word from its name".
    private func find(_ r: FileRequest, answering: Bool = false, _ otherwise: @escaping () -> Void) {
        let t0 = nowMillis()
        if r.want == .read { FileReader.warmUp() }
        let what = r.search.inWords()
        // "open budget" may be an app or a page: nothing shows until a file of that name is there.
        if r.clear { step(.findFiles(what)) }
        FileJob.startList(asked: r.clear || Settings.shared.filesListed)
        // "The other Supabase invoice": not the one they just had.
        let words = PlannerPrompt.words(config.text)
        let not = words.contains("other") || words.contains("another") ? FileTalk.shared.one?.file.path : nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let wanted = r.clear || r.want == .find
            let ready = FileJob.finder.waitUntilUsable(seconds: wanted ? 8 : 0.2)
            var f = ready ? FileJob.finder.search(r.search) : FileFindings()
            // The very first time the list is still being made (about 10 s for 300,000 files): what isn't
            // there yet may be there in a moment, and three of forty invoices are no answer.
            var told = false
            while f.unfinished, wanted, !f.clear || (f.files.first?.fit ?? 0) < 0.93, nowMillis() - t0 < 15_000 {
                if !told { told = true; DispatchQueue.main.async { if let self = self, !self.finished { self.emit(.thinking("Going through your files for the first time")) } } }
                usleep(250_000)
                if self?.finished != false { return }
                f = FileJob.finder.search(r.search)
            }
            // No file is called that: some may have it written inside.
            var say: String?
            if r.clear, !r.weak, r.understood, r.search.about.isEmpty, !f.fits, (f.files.first?.fit ?? 0) < FileJob.closeEnough {
                let inside = FileJob.written(r.search, r.search.words)
                if let best = inside.first, inside.count <= 40 {
                    f.files = Array(inside.prefix(r.many ? 40 : 12)); f.rest = Array(inside.dropFirst(f.files.count)); f.total = inside.count; f.fits = true; f.clear = inside.count == 1
                    say = inside.count == 1 ? "No file is called that, but “\(best.name)” in \(best.place) has it written inside."
                        : "No file is called that, but \(inside.count) have it written inside."
                }
            }
            if let not = not, let i = f.files.firstIndex(where: { $0.path == not }) {
                f.files.remove(at: i)
                f.total -= 1
                f.clear = f.fits && f.total == 1 && f.whole
            }
            let g = f, why = say
            DispatchQueue.main.async {
                guard let self = self, !self.finished else { return }
                let f = g
                self.emit(.timing("file search", nowMillis() - t0))
                Log.info("files: \(f.fits ? "\(f.total) fit" : "\(f.files.count) close") in \(String(format: "%.1f", f.millis)) ms\(f.clear ? ", one clear" : "")"
                         + "\(r.understood ? "" : ", not all words placed")\(f.unfinished ? ", list unfinished" : "")", "files")
                // Another word that no name has: maybe it wasn't one ("the one for the beauty client", "thanks").
                if answering, !f.fits, (f.files.first?.fit ?? 0) < FileJob.closeEnough, words.count > 3 { otherwise(); return }
                self.found(f, r, say: why, otherwise)
            }
        }
    }

    private func found(_ f: FileFindings, _ r: FileRequest, say: String?, _ otherwise: @escaping () -> Void) {
        if !r.clear {
            guard FileJob.isThere(f, r) else { otherwise(); return }
            step(.findFiles(r.search.inWords()))
        }
        if !r.understood || !r.search.about.isEmpty {
            sortOut(r, f, otherwise)
            return
        }
        stepDone(.findFiles(r.search.inWords()), "Found \(f.total)")
        settle(f, r, say: say, otherwise)
    }

    /// The search is done: one file, several, only close ones, or nothing.
    private func settle(_ f: FileFindings, _ r: FileRequest, say: String?, _ otherwise: @escaping () -> Void) {
        // "I need a new laptop", "show me the lyrics": no file is called that, so it wasn't about one.
        if r.weak, !f.unfinished, !FileJob.isThere(f, r) { otherwise(); return }
        let later = f.unfinished ? " I'm still going through your files for the first time, so it may turn up in a few minutes." : ""
        guard let best = f.files.first else {
            FileTalk.shared.show([], for: r)
            FileTalk.shared.refuse()
            ask("I couldn't find \(r.search.inWords()).\(later) Tell me another word from its name, or when you last had it open.", [], more: 0)
            return
        }
        if f.fits, f.total == 1 || f.clear && !r.many {
            if !f.clear || r.want == .find && r.question == nil && r.then == nil {
                FileTalk.shared.show([best], for: r, offered: true)
                doneParts.append("found \(best.path)")
                let q = (r.question ?? r.then) != nil ? "Is that the one?" : best.isFolder ? "Open it?" : "Should I open it?"
                ask("\(say ?? "I found “\(best.name)” in \(whereabouts(best, f)).") \(q)", [best], more: 0,
                    aloud: "\(say == nil ? "I found it." : "No file is called that, but one has it written inside.") \(q)")
            } else {
                FileTalk.shared.show([best], for: FileJob.plain(r))
                use(best, want: r.want, question: r.question, then: r.then, clicked: false, otherwise)
            }
            return
        }
        // "My last two screenshots" are the first two. "The two invoices from May" with three of them there: which?
        var meant = f
        let counted = r.search.limit != FileSearch().limit && f.total > r.search.limit
        if counted, r.search.newest { meant.files = Array(f.files.prefix(r.search.limit)); meant.total = meant.files.count }
        if f.fits, r.many, !f.unfinished, !counted || r.search.newest,
           r.then != nil || r.question != nil || r.want == .open && meant.total <= FileJob.openAtOnce {
            all(meant, r, otherwise)
            return
        }
        FileTalk.shared.show(f.files, for: r, offered: f.files.count == 1, total: f.total, rest: f.rest)
        doneParts.append("found \(f.total) files, like \(best.path)")
        let line: String
        var aloud: String?
        if f.fits {
            line = "\(say ?? "I found \(f.total) \(plural(r.search.inWords())).")\(f.unfinished ? " I'm still going through your files for the first time, so there may be more." : "") Which one\(r.want == .read ? " should I read" : r.want == .open || r.many ? " should I open" : " do you mean")?"
        } else {
            let missing = f.letGo.isEmpty ? "I couldn't find \(r.search.inWords())." : "Nothing fits with \(f.letGo.joined(separator: " and "))."
            if f.files.count == 1 { aloud = "\(say ?? missing)\(later) Did you mean this one?" }
            line = "\(say ?? missing)\(later) " + (f.files.count == 1 ? "Did you mean “\(best.name)” in \(whereabouts(best, f))?" : "Did you mean one of these?")
        }
        ask(line, f.files, more: max(0, f.total - f.files.count), aloud: aloud)
    }

    // MARK: - With the AI's help

    /// Words the code couldn't place: it gathers what could be meant (by time, kind, folder, name and
    /// what is written inside), and the AI says which ones are.
    private func sortOut(_ r: FileRequest, _ f: FileFindings, again: Bool = false, _ otherwise: @escaping () -> Void) {
        let words = r.search.words + r.search.about
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Those with the right name first, then everything of that time, kind and place.
            var list = f.files
            let named = Set(list.map(\.path))
            var known = named
            let narrow = r.search.from != nil || r.search.until != nil || !r.search.folders.isEmpty || !r.search.kinds.isEmpty || !r.search.endings.isEmpty
            if narrow {
                var wide = r.search
                if wide.kinds.isEmpty && wide.endings.isEmpty { wide.kinds = [.pdf, .document, .spreadsheet, .presentation] }
                list += FileJob.finder.candidates(wide, max: FileJob.lookInside).filter { known.insert($0.path).inserted }
            }
            if !r.search.about.isEmpty {
                let inside = FileJob.written(r.search, words)
                list += (inside.isEmpty && !r.search.words.isEmpty ? FileJob.written(r.search, r.search.about) : inside).prefix(60).filter { known.insert($0.path).inserted }
            }
            let looked = list.count
            if !words.isEmpty, !list.isEmpty {
                let documents = list.filter { $0.kind.hasWords }
                let others = list.filter { !$0.kind.hasWords }
                list = FileInside.look(documents, for: words, seconds: FileJob.lookSeconds).files + others
                list.sort { ($0.inside != nil ? $0.fit + 0.3 : $0.fit) > ($1.inside != nil ? $1.fit + 0.3 : $1.fit) }
            }
            // "The invoice for Acme": the ones that have Acme in the name, the folder or the text need no AI.
            // The same for "the beauty client", when one invoice alone has "beauty" in it and it is only shown, not opened.
            let right = f.fits && !r.search.words.isEmpty
            let sure = FileJob.having(r.search.about, in: right ? list.filter { named.contains($0.path) } : list)
            if r.understood ? !sure.isEmpty && sure.count <= 8 : right && sure.count == 1 && r.want == .find && r.then == nil {
                DispatchQueue.main.async {
                    guard let self = self, !self.finished else { return }
                    self.stepDone(.findFiles(r.search.inWords()), "Found \(sure.count)")
                    var g = f
                    g.files = sure; g.total = sure.count; g.clear = sure.count == 1
                    self.settle(g, r, say: nil, otherwise)
                }
                return
            }
            let short = Array(list.prefix(18))
            let openings = FileInside.openings(short, letters: 140, seconds: 1.5)
            DispatchQueue.main.async {
                guard let self = self, !self.finished else { return }
                self.stepDone(.findFiles(r.search.inWords()), "Looked through \(looked)")
                self.pick(from: short, openings: openings, looked: looked, r, f, again: again, otherwise)
            }
        }
    }

    private func pick(from files: [FoundFile], openings: [String], looked: Int, _ r: FileRequest, _ f: FileFindings, again: Bool, _ otherwise: @escaping () -> Void) {
        // Without an AI, what the code found is still worth showing.
        func alone() {
            var g = f
            let named = Set(f.files.map(\.path)), right = f.fits && !r.search.words.isEmpty ? files.filter { named.contains($0.path) } : files
            g.files = right.isEmpty ? f.files : Array(right.prefix(8))
            g.total = g.files.count
            g.fits = false
            settle(g, r, say: g.files.isEmpty ? nil : "These come closest.", otherwise)
        }
        guard let client = config.planner, PlanGate.canPlan(client.model) else { alone(); return }
        emit(.thinking(files.isEmpty ? "Thinking about where it could be" : "Choosing from \(files.count) files"))
        let t0 = nowMillis()
        fileCall = FileBrain.ask(client, system: FileBrain.pickSystem,
                                 user: FileBrain.pickPrompt(said: config.text, search: r.search, files: files, openings: openings, looked: looked, again: again),
                                 maxTokens: 300) { [weak self] reply, error in
            guard let self = self, !self.finished else { return }
            self.fileCall = nil
            self.emit(.timing("choosing files", nowMillis() - t0))
            guard let text = reply, let p = FileBrain.parsePick(text, count: files.count) else {
                Log.info("files: the AI gave no list (\(error ?? "unreadable reply"))", "files")
                alone()
                return
            }
            Log.info("files: the AI chose \(p.files.count) of \(files.count)\(p.search != nil ? ", wants another search" : "")\(p.other ? ", says it isn't about a file" : "")", "files")
            if p.other, !again { otherwise(); return }
            if p.files.isEmpty, let s = p.search, !again {
                var next = r
                next.search = s
                next.search.newest = r.search.newest
                self.step(.findFiles(s.inWords()))
                DispatchQueue.global(qos: .userInitiated).async {
                    let g = FileJob.finder.search(s)
                    DispatchQueue.main.async { if !self.finished { self.sortOut(next, g, again: true, otherwise) } }
                }
                return
            }
            guard !p.files.isEmpty else { alone(); return }
            var g = FileFindings()
            g.files = p.files.map { files[$0] }
            g.total = g.files.count
            g.fits = true
            g.clear = g.files.count == 1
            g.unfinished = f.unfinished
            self.settle(g, r, say: p.say.map { $0.hasSuffix("?") ? nil : $0 } ?? nil, otherwise)
        }
    }

    // MARK: - The one meant

    /// opened: the one of them that was opened or read last.
    private func take(_ p: FilePick, from s: FileTalk.Shown, opened: Int?, _ otherwise: @escaping () -> Void) {
        switch p {
        case .file(let i, let want, let question, let then):
            guard s.files.indices.contains(i) else { otherwise(); return }
            // What the list was for goes for the one picked from it, and for "the other one" after that; not for
            // more about the one that is open, nor for a plain "open the other one".
            var r = s.request
            // "Find the invoice and delete it", "open the second one": to look at it. A plain yes still means all of it.
            if opened != nil || want == .open && !s.offered { r.then = nil }
            if i == opened || opened != nil && want == .open { r.question = nil; r.want = .open }
            let ask = question ?? r.question
            use(s.files[i], want: want ?? (r.want == .read || ask != nil ? .read : .open), question: ask, then: then ?? r.then, clicked: false, otherwise)
        case .several(let some, let want, let question, let then), .all(let some, let want, let question, let then):
            let files = some.filter(s.files.indices.contains).map { s.files[$0] }
            var r = s.request
            if let q = question { r.question = q; r.want = .read } else if let v = want { r.want = v }
            if let t = then { r.then = t }
            if case .all = p {
                var f = FileFindings()
                f.files = files; f.total = files.count; f.fits = true
                if r.then != nil || r.question != nil || files.count <= FileJob.openAtOnce { all(f, r, otherwise); return }
                FileTalk.shared.show(files, for: r, seen: s.seen)
                ask("That's \(files.count) files at once. Which ones should I open? You can say their numbers.", files, more: 0)
                return
            }
            FileTalk.shared.show(files, for: r, seen: s.seen)
            ask("\(files.count) of them fit. Which one do you mean? You can say its number.", files, more: 0)
        case .more:
            // "Show me all of them" is every one of them, not the next few.
            showMore(s, all: !Set(PlannerPrompt.words(config.text)).isDisjoint(with: ["all", "everything", "every"]))
        case .none:
            FileTalk.shared.refuse()
            ask("OK, none of those. Tell me another word from its name, what kind of file it is, or when you last had it open.", [], more: 0)
        }
    }

    /// The next ones of a list, or all of them at once ("show me all the files you found").
    private func showMore(_ s: FileTalk.Shown, all: Bool) {
        var next = s.request
        next.search.limit = all ? max(s.total, s.seen.count + 24) : s.seen.count + 24
        step(.findFiles(next.search.inWords()))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Those found by what is written in them don't come back by name.
            let f = s.rest.isEmpty ? FileJob.finder.search(next.search) : FileFindings()
            let found = s.rest.isEmpty ? f.files : s.rest, total = s.rest.isEmpty ? f.total : s.total
            DispatchQueue.main.async {
                guard let self = self, !self.finished else { return }
                let unseen = found.filter { !s.seen.contains($0.path) }
                if all {
                    // After "show more" the list has only the last ones: all of them means the first ones too.
                    let list = s.rest.isEmpty && f.fits ? found : s.files + unseen
                    FileTalk.shared.show(list, for: s.request, seen: s.seen, total: total)
                    self.ask(unseen.isEmpty && list.count >= total ? "I've already listed all \(list.count) files I found. Which one do you mean?"
                             : "Here are \(list.count < total ? "\(list.count) of the \(total)" : "all \(list.count)") files I found. Which one do you mean?", list, more: max(0, total - list.count))
                    return
                }
                let new = Array(unseen.prefix(24))
                guard !new.isEmpty else { self.ask("That's all of them. Which one do you mean?", s.files, more: 0); return }
                let left = max(0, total - s.seen.count - new.count)
                FileTalk.shared.show(new, for: s.request, seen: s.seen, total: total, rest: s.rest)
                self.ask("Here are \(new.count) more. Which one do you mean?", new, more: left)
            }
        }
    }

    /// Words right after a list that the code can't place ("show me all the files you found"): the AI says in about a
    /// second whether they are about that list. Until 23 Dec 2026 they went to the big model, which
    /// took 47 s and wrote out the 8 names it had been told of 33. false: nothing to ask, go on.
    private func aboutTheList(_ goOn: @escaping () -> Void) -> Bool {
        guard let s = FileTalk.shared.onShow, FileTalk.shared.fresh, FileTalk.shared.one == nil, !s.refused, s.files.count > 1, config.cutOff == nil,
              let client = config.planner, PlanGate.canPlan(client.model), PlannerPrompt.words(config.text).count <= 16,
              InstantCommands.parse(config.text, context: .live()) == nil else { return false }
        if let r = FileRequest.parse(config.text, now: Date(), isApp: AgentRun.isAppOrSite), r.clear, r.understood, r.order { return false }
        emit(.thinking("Thinking"))
        let t0 = nowMillis()
        fileCall = FileBrain.answer(client, system: FileBrain.listSystem,
                                    user: FileBrain.listPrompt(said: config.text, looked: s.request.search.inWords(), total: s.total, shown: s.seen.count),
                                    maxTokens: 6) { [weak self] reply, _ in
            guard let self = self, !self.finished else { return }
            self.fileCall = nil
            let list = reply?.uppercased().contains("LIST") == true
            Log.info("files: words after a list are \(list ? "about the list" : "something else") (\(Int(nowMillis() - t0)) ms)", "files")
            if list { self.settleAsNew(); self.showMore(s, all: true) } else { goOn() }
        }
        return true
    }

    /// More than one is meant: each is opened, or all of them go to the big model with what is to be done.
    private func all(_ f: FileFindings, _ r: FileRequest, _ otherwise: @escaping () -> Void) {
        if f.total > f.files.count {
            var s = r.search
            s.limit = f.total
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var g = FileJob.finder.search(s)
                // Those it had were chosen by what is written in them, not by name: they stay.
                if !g.fits || !Set(f.files.map(\.path)).isSubset(of: g.files.map(\.path)) { g = f }
                g.total = g.files.count
                DispatchQueue.main.async { if let self = self, !self.finished { self.all(g, r, otherwise) } }
            }
            return
        }
        let files = f.files
        FileTalk.shared.show(Array(files.prefix(24)), for: FileJob.plain(r), seen: Set(files.map(\.path)))
        guard r.then == nil, r.question == nil else {
            let paths = files.prefix(FileJob.listed).map { FileBrain.line($0.path) }
            let rest = files.count - paths.count
            var note = "The files they mean, already found, \(files.count) in all\(rest > 0 ? ", the first \(paths.count) of them" : ""): \(paths.joined(separator: "; "))."
            if rest > 0 { note += " Do these, then tell the person \(rest) are left." }
            let job = wanted(r.question, r.then, many: true)
            notes += [note, job]
            fileBlock = "VeloDive already found the files they mean, \(files.count) in all. Use these exact paths; don't search for them again.\n"
                + paths.joined(separator: "\n") + (rest > 0 ? "\n(and \(rest) more)" : "") + "\n" + job
            Log.info("files: found all \(files.count); the rest is for the big model", "files")
            otherwise()
            return
        }
        var left = files[...], done: [FoundFile] = []
        func next() {
            guard let one = left.popFirst() else {
                let names = done.map { "“\($0.name)”" }
                let line = "Opened " + (names.count > 1 ? names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1] : names.first ?? "nothing") + "."
                emit(.aloud(done.count == 1 ? "Opened it." : "Opened \(done.count) files."))
                emit(.said(line))
                finish(!done.isEmpty, line)
                return
            }
            open(one, clicked: false) { [weak self] r in
                guard let self = self, !self.finished else { return }
                guard r.ok else { self.finish(false, self.declinedSummary() ?? r.message); return }
                done.append(one)
                next()
            }
        }
        next()
    }

    /// "What they want done with it: email it to Sam."
    private func wanted(_ question: String?, _ then: String?, many: Bool = false) -> String {
        let it = many ? "them" : "it"
        return [question.map { "What they want to know from \(it): \($0). `read <path>` gives the text of one." }, then.map { "What they want done with \(it): \($0)." }]
            .compactMap { $0 }.map(PlannerPrompt.oneLine).joined(separator: " ")
    }

    private func use(_ f: FoundFile, want: FileRequest.Want, question: String?, then: String?, clicked: Bool, _ otherwise: @escaping () -> Void) {
        guard FileManager.default.fileExists(atPath: f.path) else {
            gone(f, want: want, question: question, then: then)
            return
        }
        // Something is to be done with it: the big model does that, and is told which file.
        if let t = then, !t.isEmpty {
            FileTalk.shared.use(f)
            let known = FileTalk.shared.block(for: "this file", answering: true)
            let job = wanted(question, t)
            fileBlock = "VeloDive already found the file they mean: \(FileBrain.line(f.path))\nUse this exact path; don't search for it again.\n\(job)"
                + (known?.reads == true ? "\n" + (known?.text ?? "") : "")
            if known?.reads == true { alwaysAsk() }
            notes += ["The file they mean, already found: \(FileBrain.line(f.path))", job]
            Log.info("files: found it; the rest is for the big model", "files")
            otherwise()
            return
        }
        if want == .read || question != nil, !f.isFolder, FileReader.canRead(path: f.path) {
            read(f, question: question ?? "What does it say?", clicked: clicked)
            return
        }
        open(f, clicked: clicked) { [weak self] r in
            guard let self = self, !self.finished else { return }
            guard r.ok else { self.finish(false, self.declinedSummary() ?? r.message); return }
            FileTalk.shared.use(f, opened: true)
            // Asked something no text can answer: at least the file is on the screen.
            let line = question != nil ? "I opened “\(f.name)”, but it has no text I can read." : "Opened “\(f.name)”, in \(FileTalk.shared.place(of: f))."
            self.emit(.aloud(question != nil ? "I opened it, but it has no text I can read." : "Opened it."))
            self.emit(.said(line))
            self.finish(true, self.config.dryRun ? "Dry run: would open \(f.path)" : line)
        }
    }

    /// Moved, renamed or deleted since it was found: where it is now, or the others again.
    private func gone(_ f: FoundFile, want: FileRequest.Want, question: String?, then: String?) {
        var s = FileSearch()
        s.words = PlannerPrompt.words((f.name as NSString).deletingPathExtension)
        let others = FileTalk.shared.onShow
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let new = FileJob.finder.search(s).files.first { $0.name == f.name && $0.path != f.path && FileManager.default.fileExists(atPath: $0.path) }
            DispatchQueue.main.async {
                guard let self = self, !self.finished else { return }
                var r = others?.request ?? FileRequest(want: want, search: s, clear: true, understood: true)
                r.want = want; r.question = question; r.then = then
                if let n = new {
                    FileTalk.shared.show([n], for: r, offered: true)
                    self.ask("“\(f.name)” isn't where it was. It's in \(n.place) now. Is that the one?", [n], more: 0, aloud: "It isn't where it was, but I found it again. Is that the one?")
                    return
                }
                let left = (others?.files ?? []).filter { $0.path != f.path && FileManager.default.fileExists(atPath: $0.path) }
                guard !left.isEmpty else { self.finish(false, "“\(f.name)” isn't there any more. It was moved or deleted."); return }
                FileTalk.shared.show(left, for: r, offered: left.count == 1, seen: others?.seen ?? [])
                self.ask("“\(f.name)” isn't there any more. " + (left.count == 1 ? "Did you mean “\(left[0].name)” in \(left[0].place)?" : "Which of the others do you mean?"), left, more: 0,
                         aloud: "That file isn't there any more. " + (left.count == 1 ? "Did you mean this one?" : "Which of the others do you mean?"))
            }
        }
    }

    private func open(_ f: FoundFile, clicked: Bool, done: @escaping (ActionResult) -> Void) {
        perform(.open(f.path), line: "open \(f.path)", fromUser: true,
                askFirst: !clicked && FileJob.runs(f) ? "“\(f.name)” runs something when it is opened. Open it?" : nil,
                snapshot: nil, screenshot: nil, done: done)
    }

    /// Opens it for the person, reads it itself (from the file, not off the screen), and answers.
    private func read(_ f: FoundFile, question: String, clicked: Bool) {
        var text: FileText?
        var opened: ActionResult?
        let t0 = nowMillis()
        func go() {
            guard let t = text, let o = opened else { return }
            emit(.timing("file read", t.millis))
            Log.info("files: read \(t.text.count) letters (\(t.how.rawValue), \(t.pages) pages) in \(Int(t.millis)) ms", "files")
            answer(f, t, opened: o.ok, question: question, t0: t0)
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let t = FileReader.read(path: f.path, limit: 60_000, seconds: 25, progress: { note in
                DispatchQueue.main.async { if let self = self, !self.finished { self.emit(.thinking(note)) } }
            })
            DispatchQueue.main.async {
                guard let self = self, !self.finished else { return }
                self.stepDone(.readFile(f.path), "Read it")
                text = t
                go()
            }
        }
        // Already on the screen, or something that would run: only read.
        let there = !clicked && FileTalk.shared.one?.file.path == f.path
        if there || FileJob.runs(f) { opened = ActionResult(ok: there, message: ""); step(.readFile(f.path)); return }
        open(f, clicked: false) { [weak self] r in
            guard let self = self, !self.finished else { return }
            opened = r
            if text == nil { self.step(.readFile(f.path)) }
            go()
        }
    }

    private func answer(_ f: FoundFile, _ t: FileText, opened: Bool, question: String, t0: Double) {
        let here = opened ? "I opened “\(f.name)”" : "I found “\(f.name)” in \(FileTalk.shared.place(of: f))"
        let aloud = opened ? "I opened it" : "I found it"
        func end(_ line: String, ok: Bool = true, aloud: String? = nil) {
            emit(.files([f], more: 0))
            if let a = aloud { emit(.aloud(a)) }
            emit(.said(line))
            finish(ok, line)
        }
        guard !t.text.isEmpty else {
            FileTalk.shared.use(f, opened: opened)
            let why = t.problem ?? "There is no text in it."
            end("\(here), but I couldn't read it. \(why)", aloud: "\(aloud), but I couldn't read it. \(why)")
            return
        }
        guard let client = config.planner, PlanGate.canPlan(client.model) else {
            FileTalk.shared.use(f, opened: opened)
            end("\(here). To answer questions about it I need an AI model: open Settings › AI Model to pick one.",
                aloud: "\(aloud). To answer questions about it I need an AI model. You can pick one in Settings.")
            return
        }
        let limit = 6000
        let part = t.text.count > limit ? FileReader.excerpt(t.text, for: question, limit: limit) : t.text
        emit(.thinking("Reading “\(f.name)”"))
        let t1 = nowMillis()
        fileCall = FileBrain.answer(client, system: FileBrain.answerSystem,
                                 user: FileBrain.answerPrompt(question: question, file: f, text: part, part: part.count < t.text.count || t.cut),
                                 maxTokens: 700) { [weak self] reply, error in
            guard let self = self, !self.finished else { return }
            self.fileCall = nil
            self.emit(.timing("answer from the file", nowMillis() - t1))
            let start = PlannerPrompt.clip(part, 1800)
            guard let a = reply.flatMap(FileBrain.parseAnswer) else {
                Log.info("files: no answer from the AI (\(error ?? "empty reply"))", "files")
                FileTalk.shared.use(f, text: start, opened: opened)
                end("\(here) and read it, but the AI model didn't answer. Ask me again in a moment.",
                    aloud: "\(aloud) and read it, but the AI model didn't answer. Ask me again in a moment.")
                return
            }
            self.doneParts.append("read \(f.path): \(PlannerPrompt.clip(PlannerPrompt.oneLine(a.text), 160))")
            // Offered once: after "and when is it due?" it isn't asked again.
            let offer = a.offer.flatMap { FileTalk.shared.mayOffer(about: f) ? $0 : nil }
            FileTalk.shared.use(f, text: start, told: a.text, asked: offer != nil, opened: opened)
            guard let offer = offer else { end(a.text); return }
            self.emit(.files([f], more: 0))
            self.askUser(offer, after: a.text)
        }
    }

    // MARK: - Small parts

    /// "the latest invoices" and "anything", after a number: "I found 3 invoices."
    private func plural(_ what: String) -> String {
        what == "anything" ? "files" : what.hasPrefix("anything ") ? "files " + what.dropFirst(9) : what.hasPrefix("the latest ") ? String(what.dropFirst(11)) : what
    }

    /// The place of the best one, told apart from another found file of the same name.
    private func whereabouts(_ best: FoundFile, _ all: FileFindings) -> String { FilePlaces.apart(all.files).first ?? best.place }

    /// aloud: what the voice says, when the question names a file.
    private func ask(_ q: String, _ files: [FoundFile], more: Int, aloud: String? = nil) {
        if !files.isEmpty { emit(.files(files, more: more)) }
        if let a = aloud { emit(.aloud(a)) }
        askUser(q)
    }

    private func step(_ a: Action) { emit(.step(a, StepLabel.of(a, nil))) }
    private func stepDone(_ a: Action, _ message: String) { emit(.result(a, ActionResult(ok: true, message: message, verified: true))) }
}
