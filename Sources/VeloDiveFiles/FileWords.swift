// What a person's words about files ask for, in plain code: "hey can you find me that invoice from last
// month, it's for the beauty client, and tell me how much is due" becomes a FileSearch, a question and
// what to do afterwards. No AI, well under 2 ms; when some words are left over, `understood` is false
// and the AI gets a say.
//
// How it reads: the words are split and tidied (Said), the times are marked (SpokenTime), the sentence is
// cut into clauses (Clauses: what was going on, the search, "it's a pdf", the question, "and email it to
// Sam"), and each clause gives up its folders, kinds, names and descriptions (RequestReader). A wrong
// search is worse than none, so everything it isn't sure of ends as nil, `maybe` or not understood.

import Foundation
import VeloDiveShared

public struct FileRequest: Equatable {
    public enum Want: String { case find, open, read }     // read = they want to know something that is inside
    public var want: Want
    public var search: FileSearch
    /// What they want to know from the file, in their words, as a full question ("how much is due"); nil when they only want the file.
    public var question: String?
    /// What is to be done with it afterwards, in their words ("send it to Sam", "move it to the Desktop"): not something reading answers.
    public var then: String?
    /// clear: certainly about a file on this Mac. false = maybe: only if a file of that name really exists.
    public var clear: Bool
    /// Every word is accounted for: the search says all they said, so no AI is needed to turn the words into a search.
    public var understood: Bool
    /// They asked for it ("find", "open", "how much …"), rather than only naming it ("the lease"), as an answer would.
    public var order = true
    /// It has a word for a kind of file or paper: "invoice", "pdf", "lease".
    public var paper = false
    /// Clear only by a word that is often about something else ("report", "latest", "docs"): when no file fits, it wasn't.
    public var weak = false
    /// More than one is meant: "all my invoices", "both", "the last two screenshots", "the invoices … email them to Sam".
    public var many = false

    public init(want: Want, search: FileSearch, question: String? = nil, then: String? = nil, clear: Bool, understood: Bool) {
        self.want = want; self.search = search; self.question = question; self.then = then
        self.clear = clear; self.understood = understood
    }

    /// These words tell VeloDive to do something ("scroll down", "scan the page"), rather than only naming a thing
    /// ("scan", "order"). Any thread.
    public static func isOrder(_ text: String) -> Bool {
        let w = Said.tidy(Said.split(text))
        guard let i = w.indices.first(where: { !["please", "ok", "okay", "now", "then", "just", "so", "hey", "and", "yes", "no"].contains(w[$0].low) }) else { return false }
        if let (_, n) = Clauses.polite.match(w, i), i + n < w.count { return true }
        guard let c = Clauses.command(w, i, fresh: true, begun: false) else { return Clauses(w).foreign }
        return i + c.count < w.count
    }

    /// "file", "pdf", "invoice": a word for a kind of file or paper. Any thread.
    public static func isKind(_ word: String) -> Bool {
        FileWordTables.files.contains(word) || FileWordTables.paper[word] != nil || FileWordTables.kinds.has(word)
    }

    /// nil = not about a file on this Mac. Any thread.
    public static func parse(_ text: String, now: Date, calendar: Calendar = .current, isApp: (String) -> Bool) -> FileRequest? {
        guard text.utf8.count < 1200 else { return nil }          // dictation, not a request
        var w = Said.tidy(Said.split(text))
        // "find the file find my lease": the second one is a whole request itself.
        if w.count > 4, w[0].low == "find", w[1].low == "the", w[2].low == "file", let o = Clauses.command(w, 3, fresh: true, begun: false),
           [.find, .open, .show, .read, .search].contains(o.what), 3 + o.count < w.count, Said.small.contains(w[3 + o.count].low) { w.removeFirst(3) }
        guard !w.isEmpty, w.count <= 120 else { return nil }
        // "my latest download", "the last 3 downloads": the newest files in Downloads.
        if let k = w.indices.dropFirst().first(where: { ["download", "downloads"].contains(w[$0].low) }),
           (max(0, k - 3)..<k).contains(where: { FileWordTables.latest.match(w, $0) != nil }), k + 1 == w.count || w[k].stop > 0 || Said.small.contains(w[k + 1].low), !["my", "the", "in", "from"].contains(w[k - 1].low) {
            var place = Said.split(w[k].low == "download" ? "file in downloads" : "files in downloads")
            place[2].stop = w[k].stop
            w.replaceSubrange(k...k, with: place)
        }
        var reader = RequestReader(w, TimeFrame(now, calendar))
        return reader.read(isApp)
    }
}

// MARK: - The words as said

struct SaidWord {
    var raw: String        // as said, without the marks around it
    var low: String        // for matching
    var stop: UInt8 = 0    // after it: 1 a comma, 2 the end of a sentence
}

/// Phrases of one or more words, looked up by their first.
struct PhraseTable<V> {
    private var table: [String: [(rest: [String], value: V)]] = [:]
    init(_ pairs: [(String, V)]) {
        for (phrase, value) in pairs {
            let p = phrase.split(separator: " ").map(String.init)
            table[p[0], default: []].append((Array(p.dropFirst()), value))
        }
        for k in table.keys { table[k]?.sort { $0.rest.count > $1.rest.count } }
    }
    func has(_ word: String) -> Bool { table[word] != nil }
    /// The longest phrase that starts at i, not across the end of a sentence.
    func match(_ w: [SaidWord], _ i: Int) -> (value: V, count: Int)? {
        guard i < w.count, let options = table[w[i].low] ?? table[Said.bare(w[i].low)] else { return nil }
        for o in options where i + o.rest.count < w.count {
            var ok = true
            for (n, r) in o.rest.enumerated() where ok {
                let x = w[i + 1 + n]
                ok = w[i + n].stop < 2 && (x.low == r || Said.bare(x.low) == r)
            }
            if ok { return (o.value, o.rest.count + 1) }
        }
        return nil
    }
}

func wordSet(_ s: String) -> Set<String> { Set(s.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)) }

enum Said {
    static func split(_ text: String) -> [SaidWord] {
        var out: [SaidWord] = []
        let plain = text.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
        for part in plain.split(whereSeparator: { $0.isWhitespace }) {
            var s = Substring(part)
            while let c = s.first, !c.isLetter, !c.isNumber, c != "#", c != "&" { s = s.dropFirst() }
            var stop: UInt8 = 0
            while let c = s.last, !c.isLetter, !c.isNumber, c != "&", s.count > 1 || c != "#" {
                stop = max(stop, ".!?".contains(c) ? 2 : ",;:…)".contains(c) ? 1 : 0)
                s = s.dropLast()
            }
            if stop == 2, part.last == ".", short.contains(s.lowercased()) { stop = 0 }          // "Nov. 5"
            if s.isEmpty {        // a dash on its own, a stray mark
                if !out.isEmpty { out[out.count - 1].stop = max(out[out.count - 1].stop, stop, part.contains("—") || part.contains("–") || part == "-" ? 1 : 0) }
                continue
            }
            var low = s.lowercased()
            // "p.d.f.", "p.m."
            if low.count > 2, low.contains("."), low.split(separator: ".").allSatisfy({ $0.count == 1 && $0.first?.isLetter == true }) { low = low.filter { $0 != "." }; stop = min(stop, 1) }
            if let known = contractions[low] { low = known }
            let folded = low.folding(options: .diacriticInsensitive, locale: nil)
            if folded != low, FileWordTables.paper[folded] != nil { low = folded }
            if low.hasPrefix("mid-"), low.count > 5 {
                out.append(SaidWord(raw: "mid", low: "mid"))
                out.append(SaidWord(raw: String(s.dropFirst(4)), low: String(low.dropFirst(4)), stop: stop))
            } else { out.append(SaidWord(raw: String(s), low: low, stop: stop)) }
        }
        return out
    }

    /// Without "uh", polite filler and doubled words; with "power point" and "p d f" as the one word they are.
    static func tidy(_ words: [SaidWord]) -> [SaidWord] {
        var w: [SaidWord] = []
        func drop(_ stop: UInt8) { if stop > 0, !w.isEmpty { w[w.count - 1].stop = max(w[w.count - 1].stop, stop) } }
        var i = 0
        while i < words.count {
            var x = words[i]
            if hesitations.contains(x.low) { drop(x.stop); i += 1; continue }
            if let n = filler.match(words, i)?.count, !naming.contains(w.last?.low ?? "") { drop(words[i + n - 1].stop); i += n; continue }
            // "thank you letter" is a name; at either end it is manners.
            if let n = thanks.match(words, i)?.count, w.isEmpty || i + n == words.count || words[i + n - 1].stop > 0 { drop(words[i + n - 1].stop); i += n; continue }
            if let (joined, n) = pairs.match(words, i) {
                x = SaidWord(raw: words[i..<(i + n)].map { $0.raw }.joined(separator: " "), low: joined, stop: words[i + n - 1].stop)
                i += n - 1
            } else if x.low.count == 1, x.low.first?.isLetter == true {
                var n = 1
                while i + n < words.count, words[i + n - 1].stop == 0, words[i + n].low.count == 1, words[i + n].low.first?.isLetter == true { n += 1 }
                let joined = words[i..<(i + n)].map { $0.low }.joined()
                if n >= 2, spelled.contains(joined) || n >= 4 {
                    x = SaidWord(raw: joined.uppercased(), low: joined, stop: words[i + n - 1].stop)
                    i += n - 1
                }
            }
            if x.low == "its", let next = i + 1 < words.count ? words[i + 1].low : nil, itsMeansItIs.contains(next) { x.low = "it's" }
            i += 1
            // "find find the lease", "the lease the lease": said twice, meant once.
            if let last = w.last, last.stop < 2, last.low == x.low, number(w, w.count - 1) == nil, x.low.count > 1, x.low.first?.isNumber != true {
                w[w.count - 1].stop = max(last.stop, x.stop)
                continue
            }
            w.append(x)
            let n = w.count
            if n >= 4, w[n - 1].low == w[n - 3].low, w[n - 2].low == w[n - 4].low, w[n - 3].stop < 2, w[n - 4].stop == 0, number(w, n - 1) == nil {
                w[n - 3].stop = max(w[n - 3].stop, w[n - 1].stop)
                w.removeLast(2)
            }
        }
        return w
    }

    static func text(_ w: [SaidWord]) -> String {
        w.enumerated().map { $1.raw + ($1.stop == 1 && $0 < w.count - 1 ? "," : $1.stop == 2 && $0 < w.count - 1 ? "." : "") }.joined(separator: " ")
    }

    /// Without the 's.
    static func bare(_ low: String) -> String {
        low.hasSuffix("'s") && low.count > 3 ? String(low.dropLast(2)) : low.hasSuffix("s'") ? String(low.dropLast()) : low
    }

    // MARK: Numbers

    private static let ones: [String: Int] = {
        var t: [String: Int] = [:]
        for (i, n) in "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split(separator: " ").enumerated() { t[String(n)] = i }
        return t
    }()
    private static let tens: [String: Int] = {
        var t: [String: Int] = [:]
        for (i, n) in "twenty thirty forty fifty sixty seventy eighty ninety".split(separator: " ").enumerated() { t[String(n)] = 20 + 10 * i }
        return t
    }()
    private static let ordinals: [String: Int] = {
        var t: [String: Int] = ["thirtieth": 30]
        for (i, n) in "first second third fourth fifth sixth seventh eighth ninth tenth eleventh twelfth thirteenth fourteenth fifteenth sixteenth seventeenth eighteenth nineteenth twentieth".split(separator: " ").enumerated() { t[String(n)] = i + 1 }
        for (tens, n) in ["twenty": 20, "thirty": 30] { for (i, o) in "first second third fourth fifth sixth seventh eighth ninth".split(separator: " ").enumerated() { t["\(tens)-\(o)"] = n + i + 1 } }
        return t
    }()

    static func ordinal(_ low: String) -> Int? {
        if let o = ordinals[low] { return o }
        guard low.count <= 4, low.first?.isNumber == true, ["st", "nd", "rd", "th"].contains(String(low.suffix(2))) else { return nil }
        return Int(low.dropLast(2))
    }

    /// 312 · twelve · twenty five · three hundred and twelve: the number and where it ends.
    static func number(_ w: [SaidWord], _ i: Int) -> (value: Int, end: Int)? {
        guard i >= 0, i < w.count else { return nil }
        if let n = Int(w[i].low), w[i].low.count < 10 { return (n, i + 1) }
        func small(_ i: Int) -> (Int, Int)? {
            guard i < w.count else { return nil }
            let parts = w[i].low.split(separator: "-").map(String.init)
            if parts.count == 2, let t = tens[parts[0]], let o = ones[parts[1]], (1...9).contains(o) { return (t + o, i + 1) }
            if let t = tens[w[i].low] {
                if w[i].stop == 0, i + 1 < w.count, let o = ones[w[i + 1].low], (1...9).contains(o) { return (t + o, i + 2) }
                return (t, i + 1)
            }
            return ones[w[i].low].map { ($0, i + 1) }
        }
        guard var (n, j) = small(i) else { return nil }
        if j < w.count, w[j].low == "hundred", n < 10 {
            n *= 100
            j += 1
            let k = j < w.count && w[j].low == "and" ? j + 1 : j
            if let (rest, e) = small(k) { n += rest; j = e }
        }
        return (n, j)
    }

    /// "three one two", "twenty twenty six", "3 1 2": how it is written in a file's name (312, 2026).
    static func digits(_ w: [SaidWord], _ i: Int) -> (text: String, end: Int)? {
        var j = i, s = ""
        while let n = number(w, j) { s += String(n.value); j = n.end; if w[j - 1].stop > 0 { break } }
        return s.isEmpty ? nil : (s, j)
    }

    // MARK: Tables

    private static let short = wordSet("jan feb mar apr jun jul aug sep sept oct nov dec mon tue tues wed thu thur thurs fri sat sun no dr mr mrs ms vs st")
    private static let hesitations = wordSet("uh um uhm umm uhh erm er hmm hm mm ah eh")
    private static let naming = wordSet("called named titled")
    private static let filler = PhraseTable<Bool>([
        "you know", "i think", "i guess", "i believe", "i suppose", "kind of", "sort of", "or something like that", "or something", "or whatever", "if you can",
        "if possible", "if you don't mind", "real quick", "really quick", "real quickly", "as soon as possible", "for me", "by the way", "to be honest", "for some reason",
        "right now", "at the moment", "literally", "honestly", "basically", "again", "right quick", "for a second", "i'm pretty sure", "i'm sure",
    ].map { ($0, true) })
    private static let thanks = PhraseTable<Bool>([("please", true), ("thanks", true), ("thank you", true), ("thanks a lot", true), ("thank you so much", true), ("cheers", true)])
    private static let itsMeansItIs = wordSet("a an the in on for called named from about somewhere saved probably my not like maybe under inside just some one either")
    private static let spelled = wordSet("cv pdf png jpg gif id nda usb csv xls xlsx docx doc txt mp mov ppt pptx psd svg zip")
    private static let pairs = PhraseTable<String>([
        ("power point", "powerpoint"), ("power points", "powerpoints"), ("spread sheet", "spreadsheet"), ("spread sheets", "spreadsheets"), ("screen shot", "screenshot"),
        ("screen shots", "screenshots"), ("desk top", "desktop"), ("down loads", "downloads"), ("down load", "download"), ("g mail", "gmail"), ("google mail", "gmail"),
        ("e mail", "email"), ("e-mail", "email"), ("e-mails", "emails"), ("e mails", "emails"), ("you tube", "youtube"), ("whats app", "whatsapp"), ("what's app", "whatsapp"), ("i cloud", "icloud"),
        ("drop box", "dropbox"), ("one drive", "onedrive"), ("mac book", "macbook"), ("lap top", "laptop"), ("see vee", "cv"), ("to do list", "todolist"), ("to do lists", "todolist"),
        ("to-do list", "todolist"), ("todo list", "todolist"), ("m p three", "mp3"), ("mp three", "mp3"), ("m p four", "mp4"), ("mp four", "mp4"), ("m p 3", "mp3"), ("m p 4", "mp4"), ("wi fi", "wifi"),
        ("pay slip", "payslip"), ("pay slips", "payslips"), ("pay stub", "paystub"), ("pay stubs", "paystubs"), ("resume's", "resume"), ("book mark", "bookmark"), ("excel sheet", "excel"), ("excel sheets", "excel"),
    ])
    private static let contractions = [
        "whats": "what's", "wheres": "where's", "hows": "how's", "whos": "who's", "whens": "when's", "im": "i'm", "ive": "i've", "dont": "don't", "cant": "can't", "didnt": "didn't",
        "doesnt": "doesn't", "isnt": "isn't", "wasnt": "wasn't", "thats": "that's", "theres": "there's", "lets": "let's", "couldnt": "couldn't", "id've": "i'd", "cannot": "can't",
    ]

    /// Words that carry a sentence and say nothing about which file.
    static let small = wordSet("""
        a an the my your our his her their its it's this that that's these those some any all every each both one ones other another thing things stuff it he she they them we i i'm i've i'd i'll we're we've
        you you're me us him who which what what's whose where where's when why how is are was were be been being am do does did done don't didn't doesn't isn't wasn't can't have has had having haven't hasn't
        will would can could should might must may shall to of for from in on at by with within without about into onto over under up down out off as and or but so if then than because since after before until till
        while also too just only really actually maybe probably quickly ok okay yeah yes yep hey hi hello here there there's somewhere anywhere someplace right well like got get gets let let's not no
        now still already even ever go went gone yo hiya dude bro anything everything something whatever inside against near around between through during per via myself mine yours ours same such much many more most lot lots bunch whole entire exactly simply
        """)
    /// The start of an order: what comes before it is over.
    static let verbs = wordSet("find open show read tell search look locate send email move put delete copy print rename summarize explain check give get pull bring")
}

// MARK: - What the words mean

struct KindWord {
    var kinds: Set<FileKind> = []
    var endings: Set<String> = []
    /// "pdf" says how it is saved wherever it stands; "photo" only at the end ("the photo release form" is no photo).
    var format = false
    /// Pictures, videos, sound: people look for those on the web too.
    var media = false
    /// "screenshot": the Mac's own name for them.
    var name: [String] = []
    var otherNames: [[String]] = []
}

enum FileWordTables {
    enum Command {
        case find, show, search, lookup, place, have, need, open, read, sum, check, ask, tell, play, other
    }

    static let kinds: PhraseTable<KindWord> = {
        var t: [(String, KindWord)] = []
        func format(_ words: String, _ endings: String) { words.split(separator: ",").forEach { t.append((String($0), KindWord(endings: wordSet(endings), format: true))) } }
        func kind(_ words: String, _ kinds: Set<FileKind>, format: Bool = false, media: Bool = false) {
            words.split(separator: ",").forEach { t.append((String($0), KindWord(kinds: kinds, format: format, media: media))) }
        }
        let file = [" file", " files", " document", " documents"]
        for e in ["pdf", "png", "gif", "svg", "psd", "heic", "webp", "docx", "xlsx", "xls", "csv", "txt", "rtf", "mp3", "mp4", "mov", "wav", "m4a", "json", "xml", "html", "epub", "pptx", "tiff"] {
            format(([e, e + "s"] + file.map { e + $0 }).joined(separator: ","), e)
        }
        format("jpg,jpeg,jpgs,jpegs,jpg file,jpeg file,jpg files", "jpg jpeg")
        format("ppt,ppts", "ppt pptx")
        format("zip,zips,zip file,zip files,zip folder,zipped folder,zipped file", "zip")
        format("dmg,dmg file,installer,installers,disk image", "dmg pkg")
        format("word document,word documents,word doc,word docs,word file,word files", "doc docx")
        format("pages document,pages file,pages documents", "pages")
        format("numbers file,numbers spreadsheet,numbers document,numbers sheet", "numbers")
        format("keynote,keynotes,keynote file,keynote presentation,keynote slides", "key")
        format("text file,text files,text document,text documents", "txt")
        format("markdown,markdown file,markdown files,md file", "md markdown")
        format("photoshop file,photoshop files", "psd")
        format("illustrator file,illustrator files", "ai")
        format("python file,python files,python script,python scripts", "py")
        format("javascript file,javascript files", "js")
        format("swift file,swift files", "swift")
        format("ebook,ebooks,e-book,e-books", "epub pdf")
        kind("excel,excel file,excel files,excel spreadsheet,excel spreadsheets,excel document,excel workbook", [.spreadsheet], format: true)
        kind("powerpoint,powerpoints,powerpoint presentation,powerpoint presentations,powerpoint file,powerpoint files,powerpoint slides,powerpoint deck", [.presentation], format: true)
        kind("spreadsheet,spreadsheets,workbook,sheet,sheets,spreadsheet file", [.spreadsheet])
        kind("presentation,presentations,slides,slideshow,slide show,presentation file", [.presentation])
        kind("deck,decks,slide deck,slide decks", [.presentation, .pdf])
        kind("archive file,archive files", [.archive], format: true)
        kind("code file,code files,source file,source files", [.code], format: true)
        kind("photo,photos,picture,pictures,image,images,pic,pics,photograph,photographs,selfie,selfies,image file,image files,picture file,photo file", [.image], media: true)
        kind("video,videos,movie,movies,clip,clips,film,films,footage,video file,video files,movie file,video clip,video clips", [.video], media: true)
        kind("song,songs,audio,podcast,podcasts,audio file,audio files,sound file,sound files,music file,music files,voice memo,voice memos,voice note,voice notes,voice recording,voice recordings,audio recording,audio recordings,sound", [.audio], media: true)
        kind("recording,recordings", [.audio, .video], media: true)
        kind("folder,folders,directory,directories,subfolder", [.folder])
        for s in ["screenshot", "screenshots", "screen grab", "screen grabs", "screengrab", "screengrabs"] {
            t.append((s, KindWord(kinds: [.image], name: ["screenshot"], otherNames: [["screen", "shot"]])))
        }
        for s in ["screen recording", "screen recordings", "screen capture", "screen captures"] { t.append((s, KindWord(kinds: [.video], name: ["screen", "recording"]))) }
        return PhraseTable(t)
    }()

    /// Papers people name: true = hardly ever anything but a file ("invoice"), false = could be something else ("notes", "list").
    /// Singular and plural, so that "invoices" looks for "invoice".
    static let paper: [String: (word: String, sure: Bool)] = {
        var t: [String: (word: String, sure: Bool)] = [:]
        func add(_ words: String, _ sure: Bool) {
            for s in words.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init) {
                t[s] = (s, sure)
                let many = s.hasSuffix("y") && !s.hasSuffix("ay") && !s.hasSuffix("ey") ? s.dropLast() + "ies" : s.hasSuffix("s") || s.hasSuffix("x") ? s + "es" : s + "s"
                if t[many] == nil { t[many] = (s, sure) }
            }
        }
        add("""
            invoice receipt contract lease agreement resume cv payslip paystub nda proposal transcript certificate diploma passport affidavit brochure manuscript thesis dissertation essay
            warranty deed permit portfolio questionnaire whitepaper timesheet paperwork prescription itinerary syllabus blueprint
            """, true)
        add("""
            bill statement report budget letter ticket tax quote estimate minutes agenda assignment homework license licence id form application manual flyer poster logo plan schedule policy
            insurance script lyrics memo newsletter mockup wireframe draft template checklist list todolist brief spec specification inventory roadmap survey scan pass outline summary guide handbook
            worksheet workbook slides analysis forecast design banner thumbnail diary journal log slip order visa w2 w-2 1099 k-1 booklet menu chart diagram return
            """, false)
        t["notes"] = ("notes", false); t["minutes"] = ("minutes", false); t["lyrics"] = ("lyrics", false); t["taxes"] = ("tax", false)
        t["note"] = ("note", false); t["terms"] = ("terms", false); t["results"] = ("results", false); t["paperwork"] = ("paperwork", true)
        return t
    }()

    /// Other names for the same paper. Few on purpose: each one brings in more files.
    static let same: [(said: [String], or: [[String]])] = [
        (["rental", "agreement"], [["lease"]]), (["tenancy", "agreement"], [["lease"]]),
        (["cv"], [["resume"], ["curriculum", "vitae"]]), (["resume"], [["cv"]]), (["invoice"], [["bill"]]), (["bill"], [["invoice"]]),
        (["lease"], [["rental", "agreement"], ["tenancy", "agreement"]]), (["contract"], [["agreement"]]), (["agreement"], [["contract"]]),
        (["payslip"], [["pay", "slip"], ["paystub"], ["pay", "stub"]]), (["paystub"], [["pay", "stub"], ["payslip"]]),
        (["todolist"], [["todo"], ["to", "do"]]), (["driving", "license"], [["driver", "license"]]), (["w2"], [["w", "2"]]), (["licence"], [["license"]]),
    ]

    static let files = wordSet("file files document documents doc docs paper papers paperwork")
    /// Say what sort of thing it is and nothing about which: "a copy of the lease", "the pdf version".
    static let sorts = wordSet("copy copies version versions format item items type kind filename title name names")

    static let places: PhraseTable<String> = PhraseTable([
        ("downloads", "downloads"), ("download", "downloads"), ("desktop", "desktop"), ("documents", "documents"), ("document folder", "documents"), ("my documents", "documents"), ("docs folder", "documents"),
        ("pictures", "pictures"), ("movies", "movies"), ("music folder", "music"), ("applications", "applications"), ("icloud", "icloud drive"), ("icloud drive", "icloud drive"),
        ("dropbox", "dropbox"), ("onedrive", "onedrive"), ("home folder", ""), ("public folder", "public"), ("shared folder", "shared"),
    ])
    /// Synced folders: maybe on this Mac, maybe only on the web.
    static let synced: Set<String> = ["dropbox", "onedrive"]
    static let computer = PhraseTable<Bool>(["mac", "macbook", "macbook pro", "macbook air", "laptop", "computer", "pc", "machine", "imac", "mac mini", "hard drive", "hard disk", "disk", "system", "finder", "spotlight", "device",
                                             "files", "my files", "storage"].map { ($0, true) })

    /// Places that are not a folder on this Mac: an app, a site, mail, chat, another device.
    static let away = PhraseTable<Bool>("""
        email,emails,mail,mails,inbox,gmail,outlook,messages,message,imessage,imessages,texts,text messages,whatsapp,slack,telegram,discord,teams,microsoft teams,signal,messenger,chat,chats,group chat,conversation,
        chrome,google chrome,safari,firefox,edge,browser,my browser,web,internet,online,google,google drive,drive,google docs,google doc,google sheets,google photos,docs,notion,evernote,onenote,trello,asana,jira,confluence,airtable,
        spotify,apple music,itunes,soundcloud,youtube,netflix,amazon,ebay,etsy,facebook,instagram,twitter,x,reddit,linkedin,tiktok,pinterest,github,chatgpt,claude,wikipedia,photos,photos app,notes app,apple notes,calendar,reminders,
        contacts,app store,figma,canva,maps,google maps,phone,iphone,ipad,android,watch,cloud,website,web site,site,page,web page,webpage,tab,screen,window,clipboard,trash,bin,recycle bin,trash can,terminal,settings,system settings,server,zoom,facetime,podcasts app,books app,voice memos app
        """.split(whereSeparator: { $0 == "," || $0 == "\n" }).map { ($0.trimmingCharacters(in: .whitespaces), true) }.filter { !$0.0.isEmpty })
    /// "from my email", "from Slack messages": there. "from Amazon": who it is from.
    static let mailish = wordSet("email emails mail mails inbox gmail messages message imessage texts whatsapp chat chats conversation web internet browser clipboard trash bin phone iphone ipad screen website site page webpage tab")
    /// Apps that open files: "open the budget in Excel" is a file and how to open it.
    static let viewers = PhraseTable<Bool>(["preview", "excel", "microsoft excel", "word", "microsoft word", "numbers", "pages", "keynote", "powerpoint", "textedit", "text edit", "photoshop", "illustrator", "acrobat", "adobe acrobat", "quicktime",
                                            "quicktime player", "vlc", "vs code", "visual studio code", "xcode", "sublime", "pixelmator", "affinity", "final cut", "premiere", "logic", "audacity"].map { ($0, true) })

    static let sites = PhraseTable<Bool>("""
        youtube,gmail,google,github,twitter,x,reddit,netflix,chatgpt,chat gpt,claude,gemini,google maps,maps,amazon,wikipedia,linkedin,instagram,facebook,whatsapp,spotify,slack,discord,zoom,telegram,notion,figma,canva,dropbox,ebay,etsy,tiktok,
        pinterest,twitch,hacker news,google docs,google drive,google calendar,google sheets,stack overflow,vercel,cloudflare,shopify,stripe,paypal,airbnb,uber,booking,skype,teams,outlook,trello,asana,jira,linear,medium,substack,apple music,app store,finder,siri,facetime
        """.split(whereSeparator: { $0 == "," || $0 == "\n" }).map { ($0.trimmingCharacters(in: .whitespaces), true) }.filter { !$0.0.isEmpty })

    /// What is looked for is not a file: a thing in an app, on the screen, on the web, in the world.
    static let elsewhere = wordSet("""
        email emails mail mails message messages text texts chat chats conversation conversations call calls voicemail voicemails contact contacts event events meeting meetings appointment appointments reminder reminders
        alarm alarms timer timers tab tabs window windows website websites site sites page pages link links url urls bookmark bookmarks playlist playlists album albums music track tracks artist weather forecast news headlines direction
        directions route restaurant restaurants hotel hotels flight flights price prices store stores shop shops app apps application setting settings preferences button buttons menu menus icon icons cursor mouse pointer password passwords wifi
        bluetooth volume brightness friend friends product products article articles post posts tweet tweets comment comments notification notifications screen paragraph sentence selection dialog popup iphone phone phones
        ipad airpods keys wallet car package packages parcel delivery cat cats dog dogs job jobs plumber electrician doctor dentist gym coffee pizza food showtimes station airport bathroom keyboard camera calculator microphone mic speaker speakers printer dock toolbar sidebar panel explorer bar time clock exit door lights light tv
        profile account chrome browser incognito search attachment attachments address location definition meaning synonym translation game score scores luck idea ideas way someone somebody nothing everyone person times
        """)
    /// Of these, what stays that whatever stands before it: "the invoice button", "the file menu".
    static let controls = wordSet("button buttons menu menus icon icons tab tabs window windows setting settings preferences toolbar sidebar panel dialog popup app apps cursor pointer")
    /// And what a paper can be the subject of, but a file isn't called: "the invoice email", "the contract page".
    static let messages = wordSet("email emails mail mails message messages text texts chat chats conversation conversations page pages link links url urls website websites site sites notification notifications reminder reminders")
    /// After "file" these are one word with it.
    static let aboutFiles = wordSet("format formats type types size sizes server servers sharing transfer system systems structure structures naming storage management upload uploads explorer manager menu extension extensions tab cabinet")
    /// What opens files is none itself.
    static let tools = wordSet("app apps application editor reader viewer converter player browser scanner printer explorer website site webpage")
    /// Parts of a file: "the total on the acme invoice" is a question about the invoice.
    static let inside = wordSet("""
        total subtotal amount balance date dates number numbers address price cost page paragraph section chapter clause clauses part line lines word words sentence signature deadline password phone rate fee fees sum
        definition heading title table figure figures terms term details detail column row formula cell difference average typo typos error errors mistake mistakes
        """)
    static let shopping = wordSet("cheap cheapest best good great nearest nearby top popular free affordable famous local delicious")
    /// People and firms by what they are: who is meant is for the AI to know.
    static let roles = wordSet("client clients customer customers company companies person people guy guys girl lady woman man friend friends colleague coworker team business firm agency brand vendor supplier")
    /// Before the noun they tell something about the file that its name may not hold.
    static let states = wordSet("signed unsigned scanned edited updated finished printed corrected revised approved old original official completed filled attached")
    /// Not in a name and not to be searched for: the AI can ask what was meant.
    static let loose = wordSet("big large huge small smaller long longer longest short shorter shortest important nice pretty ugly right wrong correct different similar random certain specific particular oldest earliest")
    /// Asking by size, or for doubles: a list of names can't answer that, the big model can.
    static let sizes = wordSet("bigger biggest larger largest smallest heaviest duplicate duplicates")

    static let latest = PhraseTable<Bool>(["latest", "newest", "most recent", "most recently", "recent", "newer", "new", "last"].map { ($0, true) })

    /// What was done with a file.
    static let done = wordSet("""
        made make making created create creating wrote write written writing saved save saving downloaded download downloading scanned scanning exported export edited edit editing changed change updated opened used worked work working got received
        took take taken recorded record printed sent send emailed mailed shared share gave uploaded finished started built designed drew filmed shot captured copied moved renamed viewed closed attached added drafted typed prepared submitted
        generated imported bought paid booked ordered looked looking modified airdropped forwarded messaged texted stored located kept keep keeping left put signed screenshotted produced published
        """)
    static let sending = wordSet("sent emailed mailed shared gave made wrote signed created messaged texted airdropped forwarded drafted designed prepared")
    static let story = wordSet("""
        talking talked speaking spoke discussing discussed meeting met called calling trying tried going went doing did remember remembered wanted want need needed thinking thought said saying told asked asking looking know knew forgot forget
        started came come coming time day week month year ago earlier later once back together something someone somebody anything
        """)

    static let named = wordSet("called named titled labeled labelled entitled")
    static let begins = wordSet("starts starting start begins beginning begin started")
    static let endsWith = wordSet("ends ending end")
    static let holds = wordSet("says say mentions mentioning mention contains containing contain includes including include has shows showing")
    static let corrections = PhraseTable<Bool>(["no wait", "wait no", "oh wait", "wait", "no i mean", "i mean", "i meant", "sorry i mean", "sorry i meant", "no sorry", "sorry no", "sorry", "scratch that", "no actually", "actually no", "or rather",
                                                "make that", "no no", "no"].map { ($0, true) })
    static let unknown = PhraseTable<Bool>(["i don't know", "i don't remember", "i do not remember", "i can't remember", "i can't recall", "i don't recall", "i forgot", "i forget", "i'm not sure", "not sure", "no idea", "i have no idea", "don't know", "don't remember"].map { ($0, true) })
}

// MARK: - Cutting a sentence into clauses

struct Clause {
    enum Part { case story, search, question, open, read, then }
    var part: Part
    var command: FileWordTables.Command?
    var start: Int       // with its verb
    var from: Int        // after it
    var until: Int = 0
}

struct Clauses {
    var all: [Clause] = []
    /// "can you please", "help me": no part of anything.
    var dropped: Set<Int> = []
    /// The first order is for something else ("create a file called notes").
    var foreign = false

    typealias T = FileWordTables

    /// started: the search is already behind us, as in an answer about files on show.
    init(_ w: [SaidWord], started: Bool = false) {
        var cur = Clause(part: started ? .search : .story, start: 0, from: 0), begun = started, fresh = true, i = 0
        func close(_ end: Int, _ next: Clause) {
            cur.until = end
            while cur.until > cur.from, Clauses.joins.contains(w[cur.until - 1].low) || dropped.contains(cur.until - 1) { cur.until -= 1 }
            if cur.part != .story || cur.from < cur.until { all.append(cur) }
            cur = next
        }
        while i < w.count {
            let order = Clauses.command(w, i, fresh: fresh, begun: begun)
            // "I need to know when …" is more than "I need to".
            if let (always, n) = Clauses.polite.match(w, i), fresh || always, n >= order?.count ?? 0 {
                for k in i..<(i + n) { dropped.insert(k) }
                i += n
                fresh = true
                continue
            }
            if fresh, Clauses.soft.contains(w[i].low), i + 1 < w.count, order == nil { i += 1; continue }
            if let c = order {
                if !begun {
                    if c.what == .other { foreign = true; return }
                    let part: Clause.Part = [.ask, .tell].contains(c.what) ? .question : .search
                    close(i, Clause(part: part, command: c.what, start: i, from: i + c.count))
                    begun = true
                } else if cur.part == .then, !fresh, c.what == .ask {
                    // "count how many questions it has" is one order.
                } else if let part = Clauses.next(w, i, c, cur.part) {
                    close(i, Clause(part: part, command: c.what, start: i, from: i + c.count))
                } else if cur.part == .search, [.find, .show, .search, .lookup, .place].contains(c.what) {
                    // "I lost my resume, can you find it": the same search, not a part of the name.
                    for k in i..<(i + c.count) { dropped.insert(k) }
                }
                fresh = w[i + c.count - 1].stop > 0
                i += c.count
                continue
            }
            // "…, it's a pdf": about the file again, after a question or an order.
            if fresh, i > 0, w[i - 1].stop > 0, cur.part != .story, cur.part != .search, Clauses.tells(w, i) { close(i, Clause(part: .story, start: i, from: i)) }
            fresh = w[i].stop > 0 || Clauses.joins.contains(w[i].low)
            i += 1
        }
        close(w.count, cur)
    }

    /// What a second order is: more to do with the same file, or nothing new ("find it", "show me").
    private static func next(_ w: [SaidWord], _ i: Int, _ c: (what: T.Command, count: Int), _ now: Clause.Part) -> Clause.Part? {
        let after = i + c.count < w.count && w[i + c.count - 1].stop == 0 ? w[i + c.count].low : ""
        let same = ["", "it", "that", "them", "this", "me", "to"].contains(after)
        switch c.what {
        case .open: return .open
        case .read, .check: return c.what == .read && same ? .read : .question
        case .sum, .ask, .tell: return .question
        case .find, .show, .search, .lookup, .place, .have, .need:
            // "show it to me", "where is it": the search itself. Another thing to find is work for afterwards.
            return same || now == .story || c.what == .have || c.what == .need ? (now == .story ? .search : nil) : .then
        case .play, .other: return .then
        }
    }

    static func command(_ w: [SaidWord], _ i: Int, fresh: Bool, begun: Bool) -> (what: T.Command, count: Int)? {
        // "… for a skincare brand find the invoice": a new order in a sentence without a stop.
        if !fresh, !begun, ["find", "open"].contains(w[i].low), i + 1 < w.count, ["the", "my", "that", "me", "it", "all", "those"].contains(w[i + 1].low), i > 0,
           !["to", "i", "we", "you", "they", "can't", "couldn't", "didn't", "did", "had", "have", "was", "is", "will", "don't", "not", "please"].contains(w[i - 1].low) { return (w[i].low == "find" ? .find : .open, 1) }
        guard let (c, n) = commands.match(w, i) else {
            guard fresh, acts.contains(w[i].low) else { return nil }
            // "draft contract from last month", "email list": a thing, not an order.
            if acting.contains(w[i].low), i + 1 < w.count, !begun {
                let next = w[i + 1].low
                if T.paper[next] != nil || T.files.contains(next) || T.kinds.match(w, i + 1) != nil || ["from", "in", "about", "of"].contains(next) { return nil }
            }
            return (.other, 1)
        }
        let before = i > 0 ? w[i - 1].low : ""
        if !fresh {
            guard c.anywhere, !["know", "remember", "forgot", "sure", "of", "about", "called", "that", "to", "from", "for", "idea", "recall", "forget", "is", "named", "or", "with"].contains(before) else { return nil }
            // "the photos when I was in Dubai", "what I called": no question.
            if c.what == .ask, i + 1 < w.count, ["i", "we"].contains(w[i + 1].low) { return nil }
        }
        // "check" the noun, "list" the noun.
        if ["list", "check"].contains(w[i].low), n == 1, i + 1 < w.count, T.paper[w[i + 1].low] == nil, !["all", "the", "my", "every", "me", "our", "any", "it", "that", "what", "when", "how", "who", "if", "whether", "in", "for", "this", "a"].contains(w[i + 1].low), T.kinds.match(w, i + 1) == nil, !T.files.contains(w[i + 1].low) { return nil }
        return (c.what, n)
    }

    static func tells(_ w: [SaidWord], _ i: Int) -> Bool {
        guard i + 1 < w.count else { return false }
        return w[i].low == "it's" || (w[i].low == "it" && ["is", "was", "should", "might", "has", "starts", "begins", "ends", "says", "had"].contains(w[i + 1].low))
            || (["the", "its"].contains(w[i].low) && ["file", "name", "title", "filename"].contains(w[i + 1].low))
    }

    /// What a paper does in a question: the end of a name that began before it.
    static let asking = wordSet("say says said cover covers end ends start starts expire expires include includes cost costs mean means mention mentions run last allow allows require requires total be go charge renew renews come add look")
    static let joins = wordSet("and then so but also plus & because")
    /// Openers that leave the next word the first of the sentence.
    private static let soft = wordSet("yo hiya dude bro hey hi hello ok okay alright so yeah yes well now first just quickly quick also then and but actually great cool perfect no nope oh")
    /// true = also in the middle of a run-on sentence ("… some invoice can you find me that invoice").
    fileprivate static let polite = PhraseTable<Bool>([
        ("can you", true), ("could you", true), ("would you", true), ("will you", true), ("can you please", true), ("can u", true), ("could you please", true), ("would you mind", true), ("would you please", true),
        ("i want you to", true), ("i need you to", true), ("i would like you to", true), ("i'd like you to", true), ("i was wondering if you could", true), ("i was wondering if you can", true), ("do you think you can", true),
        ("do you think you could", true), ("are you able to", true), ("is it possible to", true), ("any chance you can", true), ("any chance you could", true), ("do me a favor and", true), ("can you help me", true),
        ("can you help me to", true), ("could you help me", true), ("can you just", true), ("can you quickly", true), ("can you maybe", true), ("can you go ahead and", true), ("can you try to", true), ("can we", false),
        ("i want to", false), ("i need to", false), ("i would like to", false), ("i'd like to", false), ("i wanna", false), ("i gotta", false), ("i have to", false), ("we need to", false), ("i'm trying to", false), ("trying to", false),
        ("help me", false), ("help me to", false), ("let's", false), ("try to", false), ("try and", false), ("go and", false), ("go ahead and", false), ("please", true), ("velodive", false), ("velo dive", false),
        ("hey velodive", false), ("hey velo dive", false), ("listen", false), ("just", false),
    ])

    private static let commands: PhraseTable<(what: T.Command, anywhere: Bool)> = {
        var t: [(String, (what: T.Command, anywhere: Bool))] = []
        func add(_ c: T.Command, _ anywhere: Bool, _ phrases: String) {
            phrases.split(whereSeparator: { $0 == "," || $0 == "\n" }).forEach { t.append(($0.trimmingCharacters(in: .whitespaces), (c, anywhere))) }
        }
        add(.find, false, "find,locate,fetch,grab,get,get me,give me,bring me,hand me,hunt down,track down,dig up,dig out,dig for,finding,locating,pull out,looking for,searching for,hunting for,find it,recover,retrieve,where's my")
        add(.find, true, "find me,look for,i'm looking for,i am looking for,we're looking for,help me find,i can't find,i can't seem to find,can't find,i couldn't find,couldn't find,i lost,i've lost,i misplaced,trying to find,need to find")
        add(.show, false, "show,show me,display,list,list out,let me see,can i see,may i see,could i see,see,i want to see,show me a list of,give me a list of,list all")
        add(.search, false, "search,search for,do a search for,run a search for,do a search,searching")
        add(.lookup, false, "look up,lookup")
        add(.place, true, "where did,where is,where's,where are,where was,where were,where did i put,where did i save,where did i leave,where did i store,where did i keep,where did we put,where did we save,where can i find,where do i have,where do i keep,where have i put,where have i saved,where did my,where did i download,have you seen")
        add(.have, false, "is there,are there,have i got,have we got,any")
        add(.have, true, "see if i have,check if i have,see if we have,check if we have,see if there's,see if there is,check if there's,check if there is,check whether i have,do i have,do we have,do i still have,do i already have,did i save,did we save,did i download,did i make,did i create,did i write,did i ever save,did i ever make,do you have,do you see")
        add(.need, false, "i need,i want,i'd like,i would like,i'm after,can i have,can i get,could i have,could i get,we need")
        add(.open, false, "open,open up,pull up,bring up,load,load up,view,launch,reopen,opening,open me")
        add(.read, false, "read,read me,read out,read aloud,read through,reading,read to me,read out loud")
        add(.sum, false, "summarize,summarise,sum up,give me a summary of,give me the summary of,give me a quick summary of,give me an overview of,a summary of,give me the gist of,explain,describe,tell me about,recap,translate")
        add(.check, false, "check,look in,look inside,look at,look into,look through,go through,scan through,go over,check in,see if,see what,see how,see when,see who")
        add(.tell, true, "tell me,let me know,can you tell me")
        add(.tell, false, "find out,tell us,say me,answer me,i want to know,i need to know,i'd like to know,i wanna know,do you know")
        add(.ask, false, "what,when,who,which,why,how,whose,does,do,did,is,are,was,were,has,have,according to,am,should,can i,may i,must i,does it,is it,whether")
        add(.ask, true, "how much,how many,how long is,how long does,what does,what did,what is,what's,what are,what was,what were,what do,when is,when does,when do,when did,when's,when was,who is,who are,who signed,who sent,who wrote,who made,who's,which one")
        add(.play, false, "play,watch,listen to")
        add(.other, false, "go to,how do i,how do we,how to,how can i,how can we,how do you,how should i,show me how,show me how to,find a way,find a way to,search the web,search the web for,search online,search online for,search the internet,search the internet for,"
            + "find attached,find enclosed,show me the way,show me around,how big is,how large is,how old is,search google,search google for,search on google for,search youtube for,find someone,find somebody,find people,what if,why don't you,where am i,take me to,get rid of,get out,get back,find and replace,look out,look away,look left,look right,read more")
        return PhraseTable(t)
    }()

    /// Orders that do something to a thing, or have nothing to do with files.
    private static let acts = wordSet("""
        create make write draft compose type generate build design take record capture delete remove erase trash throw move put copy duplicate rename sort clean organize organise tidy arrange group merge combine
        split compress zip unzip extract convert export import upload install uninstall update upgrade download save print scan sign fill edit change replace fix add insert append attach send email mail message text call reply
        forward share post publish tweet comment schedule book remind set turn switch toggle enable disable mute unmute pause stop resume skip start restart shut close quit exit hide minimize maximize click double-click press
        tap hit select highlight scroll swipe drag drop go navigate visit browse google buy order pay subscribe count compare calculate log cancel undo redo paste cut crop resize rotate draw paint sing say speak
        repeat wait ask answer increase decrease raise lower dim connect disconnect eject lock sleep wake dictate transcribe run use mark note back finish submit prepare plan rewrite proofread correct shorten hold
        """)
    private static let acting = wordSet("draft list note book order design plan record call text email mail message post schedule scan log mark update order copy group back sort set")
}

// MARK: - Reading the clauses

struct RequestReader {
    typealias T = FileWordTables

    let w: [SaidWord], f: TimeFrame
    private var times: [Int: TimeReader.Mention] = [:]
    private var clauses: Clauses
    /// Where an order begins: "… for a skincare brand | find the invoice".
    private let orders: Set<Int>

    /// A word and where it was said: a correction drops what came before it.
    private struct Item { var text: String; var at: Int }
    private struct Gathered {
        var names: [Item] = [], spare: [Item] = []          // spare: papers named outside the search itself
        var alternatives: [[Item]] = []                      // "invoice or receipt"
        var about: [Item] = [], folders: [Item] = []
        var kinds: [(k: KindWord, at: Int)] = [], spareKinds: [(k: KindWord, at: Int)] = []
        var digits: [(from: Int, until: Int, text: String)] = []
        var times: [(m: TimeReader.Mention, at: Int)] = []
        var fixes: [Int] = []
        var starts = false, exact = false, newest = false, just = false, things = false,
            told = false, fromStory = false, top = 0, either = false
        // What speaks for a file on this Mac.
        var file = false, sure = false, paper = false, place = false, done = false, onMac = false, synced = false
        var definite = false, indefinite = false, shopping = false
        /// Something was said that the search does not hold.
        var unsure = false
        var isEmpty: Bool { names.isEmpty && spare.isEmpty && kinds.isEmpty && folders.isEmpty && about.isEmpty && !file && !newest }
    }
    private enum Zone { case object, about, relative, story, tell }
    private var g = Gathered()

    init(_ words: [SaidWord], _ frame: TimeFrame, started: Bool = false) {
        w = words
        f = frame
        let cut = Clauses(words, started: started)
        clauses = cut
        orders = Set(cut.all.filter { $0.command != nil && $0.start > 0 }.map { $0.start })
        for m in TimeReader(words, frame).mentions() { times[m.used.lowerBound] = m }
    }

    // MARK: The whole request

    mutating func read(_ isApp: (String) -> Bool) -> FileRequest? {
        guard !clauses.foreign, !clauses.all.isEmpty else { return nil }
        let all = clauses.all
        guard !all.contains(where: { [.story, .search].contains($0.part) && isAway($0, isApp) }) else { return nil }
        guard let main = all.first(where: { $0.part != .story }) else { return bare(all, isApp) }
        if main.part == .question {
            // "I got a contract from acme yesterday, what does it say about pets": the story names the file.
            let story = all.prefix { $0.part == .story }
            if let story = story.last, pointsBack(main) { return finish(story, all, isApp) }
            return asked(main, all, isApp)
        }
        // "show me what I downloaded yesterday"
        if main.from + 2 < main.until, w[main.from].low == "what", ["i", "we"].contains(w[main.from + 1].low) {
            let q = Clause(part: .question, command: .ask, start: main.from, from: main.from + 1, until: main.until)
            guard var list = listing(q) else { return nil }
            list.start = main.start
            listed = true
            return finish(list, all, isApp)
        }
        // "find where I saved the floor plan"
        if main.from + 2 < main.until, w[main.from].low == "where", ["i", "we"].contains(w[main.from + 1].low), let k = (main.from + 2..<min(main.until, main.from + 5)).first(where: { T.done.contains(w[$0].low) }) {
            var there = main
            there.command = .place
            there.from = k + 1
            return finish(there, all, isApp)
        }
        // "find where it says pets in the lease"
        if main.from < main.until, ["where", "when", "who", "how", "why", "what", "if", "whether"].contains(w[main.from].low) { return asked(main, all, isApp) }
        if [.read, .open, .find, .show, .search, .check, .need, .place, .sum].contains(main.command ?? .ask), let q = partOf(main) {
            guard main.command == .open else { return asked(q, all, isApp) }
            // "open the first page of the lease": the lease, at least.
            var whole = main
            whole.from = q.from + 1
            guard var r = finish(whole, all, isApp) else { return nil }
            r.understood = false
            return r
        }
        if onScreen(main) || partOfOther(main) { return nil }
        return finish(main, all, isApp)
    }

    /// No order at all: "the pdf I downloaded yesterday", "latest screenshot". Only when it is plainly a thing and nothing is left over.
    private mutating func bare(_ all: [Clause], _ isApp: (String) -> Bool) -> FileRequest? {
        guard let first = all.first, all.count == 1, first.from < first.until else { return nil }
        let lead = w[first.from].low
        guard !["new", "blank", "empty", "i", "we", "you", "he", "she", "they", "it", "it's", "i'm", "we're", "this", "there", "there's", "that's", "if"].contains(lead) else { return nil }
        var clause = first
        clause.part = .search
        let verbs = (first.from..<first.until).filter { ["is", "was", "are", "were", "will", "isn't", "has", "should", "can", "could"].contains(w[$0].low) }
        guard !(first.from..<first.until).contains(where: { ["find", "send", "tell", "give", "put", "bring", "let", "open"].contains(w[$0].low) }) else { return nil }
        guard verbs.allSatisfy({ i in w[first.from..<i].contains { ["i", "we", "that", "which"].contains($0.low) } }), !onScreen(clause) else { return nil }
        guard var r = finish(clause, [clause], isApp), r.understood else { return nil }
        let known = g.file || g.newest || g.place || g.done || !g.times.isEmpty || g.exact
        guard g.sure || g.paper || known || !g.kinds.isEmpty else { return nil }
        r.clear = r.clear && known && !(g.kinds.isEmpty && !g.sure && !g.file && !g.paper)
        r.order = false
        return r
    }

    private mutating func finish(_ asked: Clause, _ all: [Clause], _ isApp: (String) -> Bool) -> FileRequest? {
        g = Gathered()
        var main = asked
        if tongue(main) != nil { main.until -= 2 }
        for c in all where c.part == .story || c.start == main.start {
            if c.start == main.start { take(main, .object) } else { take(c, c.start > main.start ? .tell : .story) }
            if refused { return nil }
        }
        let after = afterwards(all, main)
        // "look in my taxes folder for the w2" looks for a file, "look in the lease for pets" inside one.
        let command = sought && main.command == .check ? .find : main.command
        var question = after.question, then = after.then
        var want: FileRequest.Want = command == .open || command == .play || after.open ? .open : after.read || question != nil || [.read, .check, .sum].contains(command ?? .find) ? .read : .find
        if command == .sum { question = sumQuestion(asked) + (question.map { " and " + $0 } ?? "") }
        if let app = viewer { then = "open it in \(app)" + (then.map { " and " + $0 } ?? ""); if want == .open { want = question == nil ? .find : .read } }
        guard var s = search(), judge(command, main, isApp) else { return nil }
        // "The file I just downloaded".
        if s.isEmpty, s.newest, w.contains(where: { $0.low == "downloaded" }) { s.folders = ["downloads"] }
        var r = FileRequest(want: want, search: s, question: question, then: then, clear: certain(command, s), understood: !g.unsure)
        r.paper = g.paper || g.sure || g.file || !g.kinds.isEmpty
        r.many = g.top > 1 || (main.start..<main.until).contains { i in
            ["all", "every", "each", "both"].contains(w[i].low) || (question != nil || then != nil) && plural(i)
        }
        let named = g.file && (main.start..<main.until).contains { ["file", "files", "document", "documents", "paperwork"].contains(w[$0].low) }
        // "Watch the latest Casey video", "play the last episode": on the web, unless it is on this Mac.
        let onWeb = command == .play && !(g.file || g.exact || g.place || g.onMac || g.done)
        r.weak = r.clear && (onWeb || !(named || g.sure || g.exact || g.starts || g.place || g.onMac || g.done || !g.times.isEmpty || !g.kinds.isEmpty || g.things))
        return r
    }

    /// "invoices", "pdfs", "files".
    private func plural(_ i: Int) -> Bool {
        let t = w[i].low
        guard t.hasSuffix("s"), t.count > 3 else { return false }
        if let p = T.paper[t] { return p.word != t }
        return ["files", "documents"].contains(t) || T.kinds.has(t) && T.kinds.has(String(t.dropLast()))
    }

    // MARK: Is it a file at all

    /// "in my email", "on Spotify", "in this document", "online".
    func isAway(_ c: Clause, _ isApp: (String) -> Bool) -> Bool {
        var i = c.from
        // "search Gmail for …", "search the web".
        if c.part == .search, [.search, .check].contains(c.command ?? .find), let (_, n) = T.away.match(w, skipDets(i)), skipDets(i) + n == c.until || !noun(skipDets(i) + n) { return true }
        // "the pdf I downloaded from my email" is on this Mac by now.
        let brought = (c.from..<c.until).contains { ["downloaded", "saved", "exported"].contains(w[$0].low) }
        while i < c.until {
            let t = w[i].low
            if t == "from", brought { i += 1; continue }
            if T.named.contains(t) { while i < c.until, w[i].stop == 0 { i += 1 } ; i += 1; continue }
            if t == "online" { return true }
            // "the tutorial for this app", "the comments on this page"
            if t == "this" || t == "these", i + 1 < c.until, RequestReader.sitelike.contains(w[i + 1].low) || ["screen", "window", "tab", "message", "video", "article"].contains(w[i + 1].low), !noun(i + 2) { return true }
            if ["in", "on", "at", "inside", "through", "via", "into", "using", "from"].contains(t), times[i] == nil {
                let j = skipDets(i + 1)
                // "last year I was working on a website for a bakery": what it was about, not where the file is.
                if c.part == .story, clauses.all.count > 1, i + 1 < j, ["a", "an"].contains(w[i + 1].low) { i = j; continue }
                if j < c.until, w[i].stop == 0 {
                    let screen = j > i + 1 && w[(i + 1)..<j].contains { $0.low == "this" || $0.low == "these" }
                    if screen, T.files.contains(w[j].low) || T.kinds.match(w, j) != nil || T.paper[w[j].low] != nil { return true }
                    if let (_, n) = T.away.match(w, j), !noun(j + n), t != "from" || T.mailish.contains(w[j].low) {
                        // "open the budget in Excel" opens it there; "find the budget in Excel" says what kind it is.
                        if !(c.command == .open && T.viewers.match(w, j) != nil) { return true }
                    }
                    // "on the acme website", "in the team channel".
                    if let last = (j..<c.until).prefix(while: { noun($0) }).last, RequestReader.sitelike.contains(w[last].low) { return true }
                    if t != "from", T.places.match(w, j) == nil, T.computer.match(w, j) == nil, T.viewers.match(w, j) == nil, T.kinds.match(w, j) == nil {
                        var e = j
                        while e < c.until, e < j + 3, noun(e) { e += 1 }
                        if e > j, !(e < w.count && ["folder", "directory"].contains(w[e].low)), !["folder", "directory"].contains(w[e - 1].low), isApp(Said.text(Array(w[j..<e]))) { return true }
                    }
                }
            }
            i += 1
        }
        return false
    }

    private static let sitelike = wordSet("website site page webpage app channel chat inbox account portal server thread browser email")
    private var refused = false
    /// "search my downloads for …"
    private var sought = false
    /// They asked what there is, not for one of them: "what's in my downloads".
    private var listed = false
    /// "open the budget in Excel": opened with that.
    private var viewer: String?

    /// "this document", "that file", "the pdf" with nothing more: what is on the screen, not one to be found.
    private func onScreen(_ c: Clause) -> Bool {
        var i = c.from
        while i < c.until, ["me", "us", "all", "of", "for", "out", "up", "at", "in", "through"].contains(w[i].low), times[i] == nil { i += 1 }
        guard i < c.until, times[i] == nil else { return false }
        let det = w[i].low
        guard ["this", "these", "that", "those", "the", "it", "them", "current"].contains(det) else { return false }
        if det == "it" || det == "them" { return i + 1 >= c.until && !clauses.all.contains { $0.part == .story } }
        if T.computer.match(w, i + 1) != nil, c.command == .search || c.command == .check, !T.files.contains(i + 1 < w.count ? w[i + 1].low : "") { return false }
        let named = (i..<c.until).contains { T.named.contains(w[$0].low) || T.begins.contains(w[$0].low) }
        if det == "this" || det == "these" { return !named }
        // "open the file", "read that pdf".
        guard c.command != .find || w[i].low == "the", !named else { return false }
        for k in (i + 1)..<max(c.until, i + 1) {
            if k > i + 1, Clauses.tells(w, k) { return false }        // "the file, it's a spreadsheet"
            // "The first video", "the next picture" are those on the page.
            if Said.ordinal(w[k].low) != nil || w[k].low == "next" || k > i + 1 && Said.number(w, k) != nil { continue }
            if T.files.contains(w[k].low) || T.sorts.contains(w[k].low) || Said.small.contains(w[k].low) && !["i", "we", "for", "from", "in", "on", "with", "about"].contains(w[k].low) { continue }
            let after = T.kinds.match(w, k).map { k + $0.count } ?? k
            // "open the spreadsheet in Excel" names no other one either.
            let viewed = after > k && after < c.until && ["in", "with"].contains(w[after].low) && T.viewers.match(w, skipDets(after + 1)) != nil
            if after > k, after >= c.until || viewed { break }
            return false
        }
        return clauses.all.allSatisfy { $0.part != .story }
    }

    /// The first thing named after the verb.
    private func thing(_ c: Clause) -> (words: [Int], det: String, end: Int) {
        var i = c.from, det = "", words: [Int] = []
        while i < c.until {
            if let m = times[i] { if words.isEmpty { i = m.used.upperBound; if det.isEmpty { det = "the" }; continue }; break }
            let t = w[i].low
            if words.isEmpty, Said.small.contains(t) || T.latest.has(t) {
                if ["in", "from", "with", "on"].contains(t) { break }
                if ["the", "my", "our", "a", "an", "that", "this", "those", "these", "some", "any", "your", "his", "her", "their"].contains(t) { det = t }
                if T.latest.has(t), det.isEmpty { det = "the" }
                i += 1
                continue
            }
            guard noun(i, first: words.isEmpty), words.isEmpty || people(i) == nil else { break }
            words.append(i)
            i += 1
            if w[i - 1].stop > 0 { break }
        }
        return (words, det, i)
    }

    /// The object is a thing of the web, an app, the screen or the world.
    private func judge(_ command: T.Command?, _ main: Clause, _ isApp: (String) -> Bool) -> Bool {
        let o = thing(main)
        let strong = g.file || g.things && !g.times.isEmpty || g.sure || g.exact || g.kinds.contains { !$0.k.media }
        // "tab two" is a tab.
        if let last = o.words.last(where: { Said.number(w, $0) == nil }), T.elsewhere.contains(w[last].low), !g.exact {
            // "the file garage door", "the lease apartment": a name of a file, unless the last word is no name at all.
            let named = strong && o.words.contains { isFileWord($0) } || g.file
            if !named || T.controls.contains(w[last].low) || !g.file && T.messages.contains(w[last].low) { return false }
        }
        // "a pdf reader app", "the video editor".
        if let last = o.words.last, T.tools.contains(w[last].low), !g.exact { return false }
        if o.words.isEmpty, g.isEmpty, g.times.isEmpty { return false }
        // "open a new document", "open a blank spreadsheet": to be made, not found.
        if command == .open, let k = (main.from..<main.until).first(where: { !["a", "an", "up"].contains(w[$0].low) }), ["new", "blank", "empty", "another"].contains(w[k].low) { return false }
        // "open downloads", "show me my desktop": a place Finder shows, and nothing is looked for in it.
        if !listed, g.names.isEmpty, g.kinds.isEmpty, g.about.isEmpty, g.times.isEmpty, !g.file, !g.newest, !g.done { return false }
        if !o.words.isEmpty, let (_, n) = T.places.match(w, o.words[0]), o.words[0] + n >= main.until || o.words[0] + n + 1 >= main.until && ["folder", "folders", "directory"].contains(w[o.words[0] + n].low) { return false }
        if g.shopping, !g.file, !g.sure, !g.place, !g.done, !g.onMac, !g.definite { return false }
        // Songs are in an app or on the web, unless something says otherwise.
        if !g.kinds.isEmpty, g.kinds.allSatisfy({ $0.k.kinds == [.audio] }), g.times.isEmpty, !g.file, !g.place, !g.done, !g.onMac, !g.exact, ["song", "songs", "audio", "sound"].contains(w[g.kinds[0].at].low) { return false }
        let plain = !o.words.isEmpty && g.times.isEmpty && g.folders.isEmpty && !g.newest && !g.exact && !g.done && !g.onMac
        if plain {
            // "open Safari", "open the notes app", "find my calendar".
            let all = Array(w[o.words.first!..<(o.words.last! + 1)]), name = Said.text(all)
            let rest = (o.end..<main.until).contains { !Said.small.contains(w[$0].low) }
            // "open my calendar for next week"
            if [.open, .show].contains(command ?? .find), !strong, g.kinds.isEmpty, isApp(name) { return false }
            if !rest, isApp(name) || T.sites.match(all, 0)?.count == all.count { return false }
            if command == .open, T.sites.match(all, 0)?.count == all.count { return false }
            // "open budget.com"
            if let host = all.first?.low, host.contains("."), !host.hasPrefix("."), FileKind.of(ending: String(host.split(separator: ".").last ?? "")) == .other || isApp(host) { return false }
            if all.count >= 3, all[all.count - 2].low == "dot", FileKind.of(ending: all[all.count - 1].low) == .other { return false }
        }
        switch command {
        case .search?, .lookup?:
            // "search for cats", "search for invoice templates": the web, unless something points at the Mac.
            return g.file || g.place || g.onMac || g.done || g.exact || g.starts || g.newest || ((g.sure || g.paper || !g.kinds.isEmpty) && (g.definite || !g.times.isEmpty)) || g.kinds.contains { $0.k.format && !g.indefinite }
        case .place?, .have?, .need?, .show?:
            if command == .have, !strong, g.kinds.isEmpty, !g.definite, !g.indefinite, g.times.isEmpty, g.about.isEmpty, !g.done { return false }       // "do I have insurance"
            let known = strong || g.paper || !g.kinds.isEmpty || g.place || g.done && (g.file || !g.times.isEmpty)
            if command == .need || command == .show { return known || (g.definite && !g.names.isEmpty && g.names.count <= 4) }
            return known || g.onMac || (command == .place && g.definite && !g.names.isEmpty && g.names.count <= 4)
        case .play?:
            return g.kinds.contains { $0.k.media } && (!g.times.isEmpty || g.place || g.done || g.newest || g.exact) || g.exact
        case .sum?: return strong || g.paper || g.place || !g.kinds.isEmpty        // not "tell me about Rome"
        case .read?, .check?:
            return strong || g.paper || g.place || !g.kinds.isEmpty || (g.definite && !g.names.isEmpty && g.names.count <= 4)
        default:
            if strong || g.paper || g.place || !g.kinds.isEmpty || g.done || g.newest || g.onMac { return true }
            // "find a plumber", "find cheap flights to Dubai".
            return !g.indefinite && !g.names.isEmpty && g.names.count <= (g.definite ? 5 : 3) && (g.about.isEmpty || g.definite)
        }
    }

    /// Certainly a file, rather than something that only might be one.
    private func certain(_ command: T.Command?, _ s: FileSearch) -> Bool {
        if g.synced { return false }
        let points = !g.times.isEmpty || g.done || g.place || g.onMac || g.exact || g.starts || g.newest
        if g.file || points && (g.sure || g.paper || !g.kinds.isEmpty || g.exact || g.starts || g.place || g.newest) { return true }
        if g.things, !g.times.isEmpty { return true }          // "everything from November"
        if g.kinds.contains(where: { !$0.k.media }) || g.onMac || g.done && !g.times.isEmpty { return true }
        let open = command == .open || command == .read || command == .check || command == .sum
        if !g.kinds.isEmpty { return g.definite && !(s.words.isEmpty && s.about.isEmpty) || points }
        if g.sure { return g.definite || (!open && !g.indefinite) }
        return g.paper && g.definite && !open
    }

    // MARK: Afterwards: a question, opening it, an order

    private func afterwards(_ all: [Clause], _ main: Clause) -> (question: String?, open: Bool, read: Bool, then: String?) {
        var asks: [String] = [], orders: [String] = [], open = false, read = false
        for c in all where c.start > main.start || (c.part == .question && c.start != main.start) {
            switch c.part {
            case .question: asks.append(question(c))
            case .open:
                // "and open it in Excel"
                if let k = (c.from..<c.until).first(where: { ["in", "with", "using"].contains(w[$0].low) }), k + 1 < c.until { orders.append(said(c.start, c.until)) } else { open = true }
            case .read: read = true
            case .then: orders.append(said(c.start, c.until))
            default: break
            }
        }
        asks = asks.filter { !$0.isEmpty }
        return (asks.isEmpty ? nil : asks.joined(separator: " and "), open, read, orders.isEmpty ? nil : orders.joined(separator: " and "))
    }

    private func said(_ from: Int, _ until: Int) -> String {
        Said.text((from..<max(from, until)).filter { !clauses.dropped.contains($0) }.map { w[$0] })
    }

    /// "tell me how much is due" → "how much is due"; "read the total" stays.
    func question(_ c: Clause) -> String {
        var from = c.command == .tell ? c.from : c.start
        if c.command == .check, c.from < c.until, ["what", "how", "if", "when", "who", "whether", "which", "why", "where"].contains(w[c.from].low) { from = c.from }
        else if c.command == .check, c.from == c.start + 2, ["if", "what", "how", "when", "who"].contains(w[c.start + 1].low) { from = c.start + 1 }
        while from < c.until, ["me", "and", "then"].contains(w[from].low) { from += 1 }
        return said(from, c.until)
    }

    /// "summarize the lease" → "summarize it"; "translate the letter to Spanish" → "translate it to Spanish".
    private func sumQuestion(_ c: Clause) -> String {
        said(c.start, c.from) + " it" + (tongue(c).map { " " + said($0, c.until) } ?? "")
    }
    /// Where "to Spanish" begins.
    private func tongue(_ c: Clause) -> Int? {
        c.command == .sum && w[c.start].low == "translate" && c.until - c.from >= 3 && ["to", "into", "in"].contains(w[c.until - 2].low) ? c.until - 2 : nil
    }

    /// "what does it say", "how much is that".
    private func pointsBack(_ c: Clause) -> Bool {
        (c.start..<c.until).contains { ["it", "that", "it's", "them"].contains(w[$0].low) } && papers(c).isEmpty
    }

    // MARK: Questions that name the file: "what does the rental agreement say about pets"

    private func isFileWord(_ i: Int) -> Bool { T.files.contains(w[i].low) || T.paper[w[i].low] != nil || T.kinds.match(w, i) != nil }

    /// Where a paper or file is named, best first: the surest, then the last.
    private func papers(_ c: Clause) -> [Int] {
        let at = (c.from..<c.until).filter { i in
            guard !timed(i), isFileWord(i) else { return false }
            // The head of its phrase: "rental agreement", not "agreement date".
            return !(noun(i + 1) && w[i].stop == 0 && (T.paper[w[i + 1].low] != nil || T.kinds.match(w, i + 1) != nil || T.files.contains(w[i + 1].low)))
        }
        func rank(_ i: Int) -> Int { T.paper[w[i].low]?.sure == true || T.files.contains(w[i].low) || T.kinds.match(w, i).map { !$0.value.media } == true ? 1 : 0 }
        return at.sorted { (rank($0), $0) > (rank($1), $1) }
    }

    private func timed(_ i: Int) -> Bool { times.values.contains { $0.used.contains(i) } }

    private mutating func asked(_ c: Clause, _ all: [Clause], _ isApp: (String) -> Bool) -> FileRequest? {
        if isAway(c, isApp) { return nil }
        // "what files did I make on Monday", "which invoice is for acme", "how many pdfs do I have".
        if let list = listing(c) { listed = true; return finish(list, all, isApp) }
        guard let head = papers(c).first else { return nil }
        var from = head
        while from > c.from, noun(from - 1), w[from - 1].stop == 0, !T.holds.contains(w[from - 1].low), !timed(from - 1) { from -= 1 }
        // A thing that isn't a file comes first: "what does the email about the invoice say".
        if (c.from..<from).contains(where: { i in T.elsewhere.contains(w[i].low) && !T.inside.contains(w[i].low) && i > c.from && ["the", "my", "this", "that", "your"].contains(w[i - 1].low) }) { return nil }
        let det = from > c.start ? w[from - 1].low : ""
        guard !["this", "these", "a", "an", "any", "some"].contains(det) else { return nil }
        var until = head + 1
        if let (_, n) = T.kinds.match(w, head) { until = head + n }
        while until < c.until, noun(until), isFileWord(until) || Said.digits(w, until) != nil || ["number", "no"].contains(w[until].low) { until = max(until + 1, Said.digits(w, until)?.end ?? 0) }
        g = Gathered()
        let object = Clause(part: .search, command: .ask, start: from, from: from, until: min(until, c.until))
        take(object, .object)
        // Straight after it: when it is from, who it is from, where it is.
        var i = object.until
        while i < c.until {
            if let m = times[i], m.prep || m.point == nil { g.times.append((m, i)); i = m.used.upperBound; continue }
            if let e = place(i, c.until) { i = e; continue }
            if ["from", "for"].contains(w[i].low), noun(i + 1) || ["the", "my"].contains(i + 1 < c.until ? w[i + 1].low : "") {
                var j = skipDets(i + 1)
                while j < c.until, noun(j), !Clauses.asking.contains(w[j].low) { add(Said.bare(w[j].low), j, about: true); j += 1; if w[j - 1].stop > 0 { break } }
                if j > skipDets(i + 1) { i = j; continue }
            }
            break
        }
        for s in all where s.part == .story { take(s, s.start < c.start ? .story : .tell) }
        guard !g.names.isEmpty || !g.folders.isEmpty || !g.times.isEmpty || !g.about.isEmpty || g.newest, let s = search() else { return nil }
        let bare = det == "" || !Said.small.contains(det) || ["is", "are", "does", "did", "was"].contains(det)
        if bare, g.names.count < 2 && !g.sure || (c.from..<c.until).contains(where: { ["mean", "means"].contains(w[$0].low) }) { return nil }
        let before = from > c.start + 1 ? w[from - 2].low : ""
        let says = (c.from..<c.until).contains { ["say", "says", "said", "mention", "mentions", "written"].contains(w[$0].low) } || ["in", "on", "inside", "to", "of"].contains(before) || ["in", "on"].contains(det)
        let after = afterwards(all, c)
        // "is the lease in my downloads": where it is, not what is in it.
        if ["is", "are"].contains(w[c.start].low), g.place, i >= c.until { return FileRequest(want: .find, search: s, question: after.question, then: after.then, clear: !g.synced, understood: !g.unsure) }
        if g.names.count == 1, ["schedule", "agenda", "plan", "log", "order", "menu", "list"].contains(g.names[0].text), !g.file, g.kinds.isEmpty, g.folders.isEmpty { return nil }      // "what's my schedule today"
        let own = question(c) + (after.question.map { " and " + $0 } ?? "")
        let sure = g.paper && says && s.words.count > 1 || g.sure && (says || s.words.count > 1 || !s.about.isEmpty) || g.file || g.kinds.contains { !$0.k.media } || !g.times.isEmpty && g.sure || g.place
        return FileRequest(want: after.open ? .open : .read, search: s, question: own, then: after.then, clear: sure && !bare || g.place, understood: !g.unsure)
    }

    /// A question whose answer is a list of files: the words after "what", "which", "how many" as a search.
    private func listing(_ c: Clause) -> Clause? {
        var i = c.from
        let ask = w[c.start].low
        if (c.from..<c.until).contains(where: { ["need", "required", "should"].contains(w[$0].low) }) { return nil }       // "what files do I need for a visa"
        func search(_ from: Int) -> Clause { Clause(part: .search, command: .find, start: c.start, from: from, until: c.until) }
        if ["what", "which"].contains(ask) && c.from == c.start + 1 || ask == "how" && w[c.from - 1].low == "many" || c.command == .tell {
            if c.command == .tell { guard i < c.until, ["what", "which"].contains(w[i].low) else { return nil }; i += 1 }
            // "what's the name of the pdf I downloaded" is handled below; "which one", "how many of the"
            while i < c.until, ["other", "of", "my", "the", "kind", "new", "recent", "old", "are", "were"].contains(w[i].low) { i += 1 }
            var j = i
            while j < c.until, noun(j), j < i + 4 { if isFileWord(j), !noun(j + 1) || isFileWord(j + 1) { return search(i) }; j += 1 }
        }
        if ["what", "what's"].contains(ask), let k = (c.from..<c.until).first(where: { w[$0].low == "name" || w[$0].low == "filename" }), k - c.from <= 1, k + 1 < c.until, w[k + 1].low == "of" { return search(k + 2) }
        // "what was that pdf I had open this morning"
        if ["what", "what's"].contains(ask), let k = (c.from..<c.until).first(where: { isFileWord($0) }), k - c.from <= 3, k > c.from || ask == "what's", ["the", "that", "my"].contains(w[k - 1].low),
           k + 2 < c.until, ["i", "we", "that", "from"].contains(w[k + 1].low), !w[k..<c.until].contains(where: { ["about", "say", "says"].contains($0.low) }) { return search(c.from) }
        // "what's the latest pdf in my downloads", "what was the last file I downloaded".
        if ["what", "what's", "which"].contains(ask), let k = (c.from..<c.until).first(where: { T.latest.has(w[$0].low) }), k - c.from <= 2,
           (k..<c.until).contains(where: { isFileWord($0) && !timed($0) }) { return search(c.from) }
        // "what's in my downloads folder", "what do I have on my desktop".
        if ["what", "what's"].contains(ask) {
            var j = c.from
            while j < c.until, ["do", "i", "have", "we", "is", "saved", "stored", "there", "are"].contains(w[j].low) { j += 1 }
            if j < c.until, ["in", "on", "inside"].contains(w[j].low), let e = placeEnd(j, c.until), e >= c.until { return search(j) }
        }
        // "what did I download today", "what was I working on yesterday".
        if ask == "what", let k = (c.from..<c.until).first(where: { T.done.contains(w[$0].low) }), k > c.from, k - c.from <= 4,
           (c.from..<k).allSatisfy({ Said.small.contains(w[$0].low) }), (c.from..<k).contains(where: { ["i", "we"].contains(w[$0].low) }),
           (k + 1..<max(k + 1, c.until)).allSatisfy({ timed($0) || Said.small.contains(w[$0].low) }), (k..<c.until).contains(where: { timed($0) }) { return search(c.from) }
        return nil
    }

    /// "read the title of this page", "find the address of the bank".
    private func partOfOther(_ c: Clause) -> Bool {
        let o = thing(c)
        if o.words.count == 1, ["typo", "typos", "error", "errors", "mistake", "mistakes"].contains(w[o.words[0]].low) { return true }
        guard let last = o.words.last, T.inside.contains(w[last].low), !o.words.contains(where: { isFileWord($0) }), o.end < c.until else { return false }
        return ["of", "in", "on", "between"].contains(w[o.end].low) && placeEnd(o.end, c.until) == nil
    }

    /// "find the total on the acme invoice", "read the first page of the lease": a question about the file named after it.
    private func partOf(_ c: Clause) -> Clause? {
        // "is there anything about pets in the lease"
        if c.from < c.until, ["anything", "something", "mention", "mentions"].contains(w[c.from].low) || c.from + 1 < c.until && ["mention", "mentions"].contains(w[c.from + 1].low),
           let k = (c.from..<c.until).last(where: { ["in", "inside"].contains(w[$0].low) }), placeEnd(k, c.until) == nil, k + 1 < c.until, ["the", "my", "our", "that"].contains(w[k + 1].low) {
            var q = c
            q.from = k + 1
            q.part = .question
            if !papers(q).isEmpty { return q }
        }
        let o = thing(c)
        guard let last = o.words.last, T.inside.contains(w[last].low), o.end < c.until, ["of", "in", "on", "from", "inside", "for", "about", "where", "that"].contains(w[o.end].low) else { return nil }
        var q = c
        q.from = o.end
        q.part = .question
        guard papers(q).contains(where: { $0 > o.end }) else { return nil }
        return q
    }
}

// MARK: - Taking folders, kinds, names and descriptions out of a clause

extension RequestReader {
    /// A word that names something: not a time, not one of the small words that carry the sentence.
    private func noun(_ i: Int, first: Bool = false) -> Bool {
        guard i >= 0, i < w.count, !clauses.dropped.contains(i), !orders.contains(i), first || i == 0 || w[i - 1].stop == 0, times[i] == nil else { return false }
        let t = w[i].low
        if Said.small.contains(t) || T.named.contains(t) || t == "says" || t == "say" { return false }
        if T.corrections.match(w, i) != nil || ["dot", "underscore", "regarding", "concerning", "containing", "mentioning", "except", "located", "saved", "stored"].contains(t) { return false }
        // "the invoice created last week", "files downloaded today" — but "the used car invoice".
        if T.done.contains(t), i > 0, t.hasSuffix("ed") || ["made", "sent", "got"].contains(t), i + 1 >= w.count || w[i].stop > 0 || times[i + 1] != nil || Said.small.contains(w[i + 1].low) { return false }
        return t.first?.isLetter == true || t.first?.isNumber == true || t.first == "#"
    }

    private func skipDets(_ i: Int) -> Int {
        var j = i
        while j < w.count, j - i < 3, ["the", "my", "our", "a", "an", "this", "that", "your", "his", "her", "their", "one", "of", "these", "those"].contains(w[j].low), w[j].stop == 0 { j += 1 }
        return j
    }

    private mutating func add(_ low: String, _ i: Int, about: Bool) {
        for part in low.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init) {
            if about { if !g.about.contains(where: { $0.text == part }) { g.about.append(Item(text: part, at: i)) } }
            else if g.either, !g.alternatives.isEmpty { g.alternatives[g.alternatives.count - 1].append(Item(text: part, at: i)) }
            else { g.names.append(Item(text: part, at: i)) }
        }
    }

    private mutating func take(_ c: Clause, _ home: Zone) {
        var zone = home, i = c.from, phrase = 0        // phrase: how many descriptions there were when "for", "with" began
        func low(_ k: Int) -> String { k < c.until && k >= c.from ? w[k].low : "" }
        func isObject() -> Bool { zone == .object }
        let known = g.about.count
        defer { if home == .story, g.about.count > known { g.told = true } }
        while i < c.until {
            if clauses.dropped.contains(i) { i += 1; continue }
            let t = w[i].low, at = i
            // "report underscore final": nobody says that of anything but a file.
            // "the report due next Friday": the time is not when it was made.
            if ["due", "next", "upcoming"].contains(t), zone == .object, !g.isEmpty, i + 1 < c.until {
                zone = .about
                g.unsure = true
                add(t, i, about: true)
                i += 1
                continue
            }
            if t == "slash", zone == .object, noun(i - 1, first: true), noun(i + 1) { i += 1; continue }
            if t == "underscore" || (["dash", "hyphen"].contains(t) && zone == .object && noun(i - 1, first: true) && noun(i + 1)) { g.file = true; i += 1; continue }
            defer { if at < i, i > 0, i <= c.until, w[i - 1].stop > 0, zone != .story { zone = home == .story ? .story : .tell } }
            if let m = times[i] {
                g.times.append((m, i))
                for a in m.about { add(a, i, about: true) }
                i = max(i + 1, m.used.upperBound)
                continue
            }
            if !g.isEmpty || !g.times.isEmpty, let (_, n) = T.corrections.match(w, i), !(t == "no" && low(i - 1) == "with"), T.unknown.match(w, i) == nil {
                g.fixes.append(i)
                i += n
                zone = home
                continue
            }
            if let (_, n) = T.unknown.match(w, i) {        // "I don't remember what it's called": nothing to go on
                i += n
                while i < c.until, w[i - 1].stop == 0, low(i) != "but", !(Clauses.tells(w, i) && low(i + 1) != "is" && !["what", "where", "how"].contains(low(i - 1))) { i += 1 }
                continue
            }
            if ["in", "with", "using"].contains(t), c.command == .open, let (_, n) = T.viewers.match(w, skipDets(i + 1)), !noun(skipDets(i + 1) + n) {
                let j = skipDets(i + 1)
                viewer = said(j, j + n)
                i = j + n
                continue
            }
            // "the pdf I saved from the browser": that is over, it is here now.
            if t == "from", g.done, let (_, n) = T.away.match(w, skipDets(i + 1)), !noun(skipDets(i + 1) + n) { i = skipDets(i + 1) + n; continue }
            if ["everything", "anything", "something", "whatever", "stuff", "things"].contains(t), zone == .object { g.things = true; i += 1; continue }
            if let e = ending(i, zone) { i = e; continue }
            if T.begins.contains(t), ["with", "by"].contains(low(i + 1)) {
                g.starts = true
                i = name(i + 2, c.until)
                continue
            }
            if T.endsWith.contains(t), ["with", "in"].contains(low(i + 1)) {
                if let (k, n) = T.kinds.match(w, skipDets(i + 2)), k.format { g.kinds.append((k, i)); i = skipDets(i + 2) + n } else { i = name(i + 2, c.until); g.exact = false }
                continue
            }
            if let e = naming(i, c.until) { i = name(e, c.until); continue }
            if let e = place(i, c.until, bare: c.command == .search || c.command == .check || c.command == .show || c.command == .find) {
                i = e
                // "search my downloads for a zip": what comes after "for" is looked for.
                if [.search, .check, .find].contains(c.command ?? .ask), low(i) == "for", g.names.isEmpty, g.kinds.isEmpty { i += 1; zone = .object; sought = true }
                continue
            }
            if zone != .about || T.kinds.match(w, i)?.value.format == true, let n = kind(i, zone) { i += n; continue }
            if T.sizes.contains(t) || t == "hidden" && T.files.contains(low(i + 1)) || ["gb", "mb", "gigabyte", "gigabytes", "megabytes"].contains(t) && Said.number(w, i - 1) != nil { refused = true; return }
            // "find the file supabase invoice": the name comes after it. But "the file format guide".
            if t == "file" || t == "files", zone == .object, g.isEmpty, noun(i + 1), !T.aboutFiles.contains(low(i + 1)) { g.file = true; i += 1; continue }
            if T.files.contains(t), !(noun(i + 1) && w[i].stop == 0 && zone == .object && people(i + 1) == nil) || Said.number(w, i + 1) != nil || ["number", "no"].contains(low(i + 1)) || T.sizes.contains(low(i + 1)) {
                g.file = true
                i += 1
                continue
            }
            if T.sorts.contains(t), !noun(i + 1) || w[i].stop > 0 { i += 1; if zone == .about, low(i) == "of" { zone = .object }; continue }
            if zone != .about, let (_, n) = T.latest.match(w, i), !(t == "new" && ["york", "zealand", "jersey", "orleans", "delhi", "hampshire", "mexico"].contains(low(i + 1))) {
                g.newest = true
                if case .object = zone { g.definite = true }
                i += n
                if let c = Said.number(w, i), (2...200).contains(c.value) { g.top = c.value; i = c.end }
                else if low(i) == "couple" || low(i) == "few" { g.top = low(i) == "few" ? 5 : 3; i += low(i + 1) == "of" ? 2 : 1 }
                continue
            }
            if ["number", "no", "num", "#"].contains(t), let d = Said.digits(w, i + 1), w[i].stop == 0 { i = numbers(i + 1, d, about: zone == .about); continue }
            if let n = Said.number(w, i), zone != .about, t != "one" || Said.digits(w, i).map({ $0.end > i + 1 }) == true {
                // "my 3 latest screenshots", "two pdfs".
                if n.value <= 20, isObject(), g.names.isEmpty, T.latest.match(w, n.end) != nil || n.end < c.until && w[n.end].low.hasSuffix("s") && isFileWordAt(n.end) { g.top = n.value; i = n.end; continue }
                if let d = Said.digits(w, i) { i = numbers(i, d, about: zone == .story || zone == .relative); continue }
            }
            if let n = sender(i, c.until, home) { i += n; zone = .relative; continue }
            if didIt(i, zone) {
                g.done = true
                if low(i - 1) == "just" { g.just = true }
                // "I got this contract from acme": what was got is still to come.
                if zone == .about || zone == .object && !g.isEmpty { zone = .relative }
                i += 1
                continue
            }
            if T.holds.contains(t), zone != .story || low(i - 1) == "it", !g.isEmpty || home == .tell, t != "has" || ["that", "which", "it"].contains(low(i - 1)), !(zone == .object && noun(i + 1) && T.paper[low(i + 1)] != nil) {
                zone = .about
                phrase = g.about.count
                i += 1
                continue
            }
            if t == "with", let n = inTheName(i + 1, c.until) { i = name(i + 1, n); g.exact = true; i = skipName(n, c.until); continue }
            if ["not", "without", "except", "excluding"].contains(t) {
                g.unsure = true
                i += 1
                while i < c.until, w[i - 1].stop == 0, noun(i) || ["the", "a", "an", "my"].contains(low(i)) { i += 1 }
                continue
            }
            switch t {
            case "of":
                if zone == .relative { zone = g.names.isEmpty && home == .object ? .object : .about }      // "the picture I took of the receipt"
                i += 1; continue
            case "for", "about", "with", "from", "by", "regarding", "concerning", "on", "to", "at", "in", "into", "through", "against", "near", "during", "between", "around", "over", "behind", "under", "inside":
                let next = low(i + 1)
                // "a picture for the spring pitch": with nothing better, what it is for is its name.
                if t == "for", zone == .object, g.names.isEmpty, noun(skipDets(i + 1)) { i += 1; phrase = g.about.count; continue }
                if !["", "it", "there", "here", "me", "us", "them", "that"].contains(next) || w[i].stop > 0 {
                    if noun(skipDets(i + 1)), !(zone == .relative && ["to", "with"].contains(t) && ["me", "us"].contains(next)) {
                        if ["in", "at", "during", "near", "between", "through", "under", "behind", "inside"].contains(t) || zone == .relative { g.unsure = g.unsure || !["about", "for", "with", "from", "by", "to"].contains(t) }
                        zone = home == .story ? .about : .about
                        phrase = g.about.count
                    }
                }
                i += 1; continue
            case "or", "and", "plus", "&":
                let next = skipDets(i + 1), det = next > i + 1
                if T.kinds.match(w, next) != nil || T.files.contains(low(next)), !g.kinds.isEmpty || !g.names.isEmpty || g.file, zone == .object {
                    g.either = g.either || !g.kinds.isEmpty
                    if g.kinds.isEmpty { g.unsure = true }
                    i = next; continue
                }
                let papers = i > c.from && T.paper[low(i - 1)]?.sure == true && T.paper[low(next)]?.sure == true
                if zone != .story, zone != .about, !g.names.isEmpty, noun(next), t == "or" || det || papers || t == "plus" {
                    g.either = true
                    g.alternatives.append([])
                    if t != "or" { g.unsure = true }
                    zone = .object
                    i = next; continue
                }
                if home == .story { zone = .story }
                i += 1; continue
            case "that", "which", "who", "where", "when", "while", "i", "we", "he", "she", "they", "you", "i'm", "i've", "we've", "because", "after", "before", "since":
                if zone == .object || zone == .about, !g.isEmpty || !g.times.isEmpty, t != "that" || !noun(i + 1) || g.names.isEmpty == false || !g.kinds.isEmpty || g.file { zone = home == .story ? .story : .relative }
                if zone == .object, t == "that" { g.definite = true }
                i += 1; continue
            case "the", "my", "our", "your", "their", "his", "her", "all", "every", "those", "these", "this", "a", "an", "some", "any":
                if zone == .object, g.names.isEmpty, g.kinds.isEmpty, !g.definite, !g.indefinite {
                    if ["a", "an", "some", "any"].contains(t), !(t == "any" && c.command == .have) { g.indefinite = true } else { g.definite = true }
                }
                if ["my", "our"].contains(t), zone == .object || zone == .about { g.definite = true }        // "a photo of my passport"
                // "it's the lease for acme": the thing itself, named after the search.
                if zone == .tell, g.names.isEmpty, noun(i + 1), !["with", "for", "from", "to", "in", "on"].contains(low(i - 1)) { zone = .object }
                i += 1; continue
            default: break
            }
            if Said.small.contains(t) { i += 1; continue }
            if refused { return }
            word(i, zone, phrase)
            i += 1
        }
    }

    private func isFileWordAt(_ i: Int) -> Bool { i < w.count && (T.files.contains(w[i].low) || T.paper[w[i].low] != nil || T.kinds.match(w, i) != nil) }

    /// One word that names or describes.
    private mutating func word(_ i: Int, _ zone: Zone, _ phrase: Int) {
        let t = w[i].low, low = Said.bare(t), follows = noun(i + 1) && w[i].stop == 0
        if T.loose.contains(t), zone != .about || follows { g.unsure = true; return }
        if T.shopping.contains(t) { g.shopping = true; g.unsure = true; if zone == .object { return } }
        let paper = T.paper[low]
        switch zone {
        case .object:
            if low != t, follows { g.definite = true; add(low, i, about: true); return }       // "Sam's contract": Sam may be only inside
            if T.states.contains(t), follows || !g.names.isEmpty { add(low, i, about: true); return }
            if let p = paper {
                if p.sure { g.sure = true } else { g.paper = true }
                add(p.word, i, about: false)
            } else { add(low, i, about: false) }
        case .about:
            if ["word", "words", "phrase", "text"].contains(t), follows { return }      // "with the word confidential in it"
            if t == "next" || T.latest.has(t) { g.unsure = true }                // "from last term"
            if T.roles.contains(low), !follows {
                g.unsure = true
                if g.about.count > phrase { return }          // "the beauty client": beauty tells more
            }
            add(paper?.word ?? low, i, about: true)
        case .story, .tell:
            if let p = paper {
                if p.sure { g.sure = true } else { g.paper = true }
                g.spare.append(Item(text: p.word, at: i))
                return
            }
            if zone == .story { g.unsure = true }
            if T.story.contains(t) || t.hasSuffix("ing") || t.hasSuffix("ly") || T.roles.contains(low) { g.unsure = true; return }
            if zone == .tell { g.unsure = true }
            add(low, i, about: true)
        case .relative:
            g.unsure = true
            if T.story.contains(t) || t.hasSuffix("ing") || t.hasSuffix("ed") || t.hasSuffix("ly") { return }
            add(paper?.word ?? low, i, about: true)
        }
    }

    // MARK: Pieces

    /// "budget.xlsx", "budget dot xlsx".
    private mutating func ending(_ i: Int, _ zone: Zone) -> Int? {
        func take(_ e: String, _ at: Int) -> Bool {
            guard FileKind.of(ending: e) != .other, FileKind.of(ending: e) != .app else { return false }
            g.kinds.append((KindWord(endings: e == "jpg" || e == "jpeg" ? ["jpg", "jpeg"] : [e], format: true), at))
            g.file = true
            return true
        }
        let t = w[i].low
        if t == "dot" || t == "period" || t == "point", i + 1 < w.count, take(w[i + 1].low, i) { return i + 2 }
        guard let dot = t.lastIndex(of: "."), dot > t.startIndex, take(String(t[t.index(after: dot)...]), i) else { return nil }
        add(String(t[..<dot]), i, about: false)
        return i + 1
    }

    /// "called …", "the name is …", "by the name of …", "name it as": where the name begins.
    private func naming(_ i: Int, _ until: Int) -> Int? {
        let t = w[i].low, a = i + 1 < until ? w[i + 1].low : "", b = i + 2 < until ? w[i + 2].low : ""
        if T.named.contains(t), i + 1 < until { return i + 1 }
        if ["name", "filename", "title"].contains(t) {
            if ["is", "was"].contains(a), !b.isEmpty { return T.begins.contains(b) || T.endsWith.contains(b) ? nil : i + 2 }
            if a == "of", b != "the", !b.isEmpty, i > 0, ["the", "a"].contains(w[i - 1].low), i > 1, ["by", "with", "under"].contains(w[i - 2].low) { return i + 2 }
            if ["contains", "has", "includes", "containing"].contains(a), !b.isEmpty { return i + 2 }
        }
        if t == "goes", a == "by", !b.isEmpty { return i + 2 }
        return nil
    }

    /// "with budget in the name": where "in the name" begins.
    private func inTheName(_ i: Int, _ until: Int) -> Int? {
        for k in i..<min(until, i + 7) where w[k].low == "in" && k > i {
            let j = skipDets(k + 1)
            if j < until, ["name", "title", "filename"].contains(w[j].low) || (w[j].low == "file" && j + 1 < until && w[j + 1].low == "name") { return k }
        }
        return nil
    }
    private func skipName(_ i: Int, _ until: Int) -> Int {
        var j = skipDets(i + 1)
        while j < until, ["file", "name", "title", "filename"].contains(w[j].low) { j += 1 }
        return j
    }

    /// The name itself, as said, up to the end of the phrase. Gives back where it ends.
    private mutating func name(_ from: Int, _ until: Int) -> Int {
        var i = from
        while i < until, ["something", "like", "a", "an", "the", "maybe", "just", "simply", "word", "words", "name"].contains(w[i].low), i + 1 < until, w[i].stop == 0 { i += 1 }
        let start = i
        var said: [Int] = [], small: [Int] = [], first = true
        g.exact = true
        // What it is called beats what it was said to be: "the contract called acme final".
        let sorts = g.names
        g.names = []
        while i < until {
            let t = w[i].low
            if i > start, w[i - 1].stop > 0 { break }
            if clauses.dropped.contains(i) || t == "it's" || i > start && T.corrections.match(w, i) != nil { break }
            if i > start, let m = times[i], m.prep || m.point == nil { break }
            if i > start, ["in", "on", "from", "inside", "under"].contains(t), placeEnd(i, until) != nil || skipDets(i + 1) > i + 1 { break }
            if i > start, ["that", "which", "i", "we", "it", "with", "for"].contains(t), t != "for" || g.starts { break }
            if t == "or", i > start { g.either = true; g.alternatives.append([]); first = false; i += 1; if i < until, w[i].low == "maybe" { i += 1 }; continue }
            if ["underscore", "dash", "hyphen", "space", "slash"].contains(t) { i += 1; continue }
            if t == "in", i + 1 < until, ["it", "there"].contains(w[i + 1].low) { i += 2; continue }
            if let e = ending(i, .object) { i = e; continue }
            if let n = Said.number(w, i), n.end > i, let d = Said.digits(w, i) { i = numbers(i, d, about: false); said.append(i - 1); continue }
            if let (k, n) = T.kinds.match(w, i), i > start, i + n >= until || w[i + n - 1].stop > 0 || !noun(i + n), k.format || T.files.contains(w[i + n - 1].low) || k.kinds == [.folder] {
                g.kinds.append((k, i)); i += n; continue
            }
            if T.files.contains(t), i > start, !noun(i + 1) { g.file = true; i += 1; continue }
            if Said.small.contains(t) { small.append(i) } else { add(Said.bare(t), i, about: false); said.append(i) }
            i += 1
        }
        if said.isEmpty { for k in small { add(w[k].low, k, about: false) } }        // a file called "why not"
        if first == false { g.either = false }
        for s in sorts where !g.names.contains(where: { $0.text == s.text }) { add(s.text, s.at, about: true) }
        return max(i, from + 1)
    }

    private mutating func numbers(_ i: Int, _ d: (text: String, end: Int), about: Bool) -> Int {
        let spoken = (i..<d.end).contains { w[$0].low.first?.isNumber != true } || d.end - i > 1
        for k in i..<d.end { add(w[k].low, k, about: about) }
        if spoken, !about { g.digits.append((i, d.end, d.text)) }
        return d.end
    }

    /// "Sam sent", "Sam and Maya made": how many words name who did it.
    private func people(_ i: Int) -> Int? {
        func person(_ k: Int) -> Bool { noun(k, first: true) && !isFileWordAt(k) && !T.done.contains(w[k].low) && !T.states.contains(w[k].low) }
        for n in 1...3 where i + n < w.count && T.sending.contains(w[i + n].low) {
            guard person(i), w[i..<(i + n)].allSatisfy({ $0.stop == 0 }), n < 2 || person(i + n - 1), n < 3 || w[i + 1].low == "and" || person(i + 1) else { return nil }
            // "the invoice signed copy": a thing after it means it was no verb.
            return i + n + 1 < w.count && w[i + n].stop == 0 && noun(i + n + 1) && isFileWordAt(i + n + 1) ? nil : n
        }
        return nil
    }

    /// "Sam sent me", "that acme made": who it is from, likely inside it.
    private mutating func sender(_ i: Int, _ until: Int, _ home: Zone) -> Int? {
        guard !g.isEmpty || home == .story || home == .tell, let n = people(i), i + n < until else { return nil }
        for k in i..<(i + n) where w[k].low != "and" {
            if T.roles.contains(w[k].low) { g.unsure = true }
            add(Said.bare(w[k].low), k, about: true)
        }
        g.done = true
        return n + 1
    }

    /// Something was done with the file: "I downloaded", "we signed", "created last week".
    private func didIt(_ i: Int, _ zone: Zone) -> Bool {
        let t = w[i].low
        if t == "open", i > 0, ["had", "have", "left"].contains(w[i - 1].low) { return true }
        guard T.done.contains(t) else { return false }
        if zone != .object && zone != .about { return true }
        var k = i - 1
        while k >= 0, ["just", "recently", "already", "last", "also", "had", "have", "was", "were", "been", "ever", "only", "even"].contains(w[k].low) { k -= 1 }
        if k >= 0, ["i", "we", "you", "he", "she", "they", "i've", "we've", "did", "i'm"].contains(w[k].low) { return true }
        if T.states.contains(t) { return false }
        if ["downloaded", "saved", "exported"].contains(t) { return true }
        return !g.isEmpty && (t.hasSuffix("ed") || ["made", "sent", "got", "written", "taken"].contains(t)) && !(noun(i + 1) && w[i].stop == 0)
    }

    /// How many words say what kind of file it is; nil when they are part of a name ("video script").
    private mutating func kind(_ i: Int, _ zone: Zone) -> Int? {
        guard let (k, n) = T.kinds.match(w, i) else { return nil }
        let end = i + n, follows = noun(end) && w[end - 1].stop == 0 && people(end) == nil
        if !k.format, follows, !T.files.contains(w[end].low), !T.sorts.contains(w[end].low) { return nil }
        if ["sheet", "sheets"].contains(w[i].low), i > 0, noun(i - 1), RequestReader.sheets.contains(w[i - 1].low) { return nil }
        if k.format, zone == .about, follows || (i > 0 && w[i - 1].low == "about") { return nil }
        if w[i].low == "sound" || w[i].low == "film", follows { return nil }
        if zone == .story || zone == .tell && !g.kinds.isEmpty && !k.format { g.spareKinds.append((k, i)); return n }
        g.kinds.append((k, i))
        return n
    }
    private static let sheets = wordSet("balance cheat fact data term time call spec rate sign score style info tip work price run cue answer")

    /// Where a folder, or "on my laptop", ends when it begins at i.
    private func placeEnd(_ i: Int, _ until: Int) -> Int? { var copy = self; return copy.place(i, until) }

    /// "in my downloads folder", "in a folder called client work", "somewhere on my laptop"; bare: also without "in" ("search my downloads").
    private mutating func place(_ i: Int, _ until: Int, bare: Bool = false) -> Int? {
        let t = w[i].low, prep = ["in", "on", "from", "inside", "under", "within", "at", "into", "to"].contains(t)
        let early = bare && g.names.isEmpty && g.kinds.isEmpty && !g.newest
        guard prep || early || ["downloads", "documents", "desktop", "pictures"].contains(t) else { return nil }
        let j = skipDets(prep ? i + 1 : i)
        guard j < until, !prep || w[i].stop == 0 else { return nil }
        func folderWord(_ k: Int) -> Bool { k < until && ["folder", "folders", "directory", "subfolder"].contains(w[k].low) }
        if let (_, n) = T.computer.match(w, j), !noun(j + n) || w[j + n - 1].stop > 0, prep || !g.indefinite && ["mac", "macbook", "laptop", "computer", "files", "finder", "spotlight", "my"].contains(w[j].low) {
            // "find my files": nothing yet; "search my files for": here.
            if !prep, w[j].low == "files", !(j + n < until && w[j + n].low == "for") { return nil }
            g.onMac = true
            return j + n
        }
        if let (name, n) = T.places.match(w, j) {
            let e = folderWord(j + n) ? j + n + 1 : j + n
            // "the desktop background", "my last download".
            let whole = !noun(j + n) || w[j + n - 1].stop > 0 || folderWord(j + n)
            if whole, prep && (n > 1 || w[j].low != "download" || folderWord(j + 1)) || folderWord(j + n) && !named(j + n + 1) || (early && e < until && w[e].low == "for") {
                if !name.isEmpty { g.folders.append(Item(text: name, at: i)) }
                g.place = true
                if T.synced.contains(name) { g.synced = true }
                return e
            }
        }
        guard prep || early else { return nil }
        // "in a folder called client work", "in the folder client work".
        if folderWord(j), prep, j + 1 < until, w[j].stop == 0, named(j + 1) || noun(j + 1) {
            var k = named(j + 1) ? j + 2 : j + 1
            let from = k
            while k < until, k == from || w[k - 1].stop == 0, !(k > from && (Said.small.contains(w[k].low) || times[k] != nil)) { k += 1 }
            guard k > from else { return nil }
            g.folders.append(Item(text: folder(from, k), at: i))
            g.place = true
            return k
        }
        // "in the client work folder".
        var k = j
        while k < until, k - j < 6, noun(k, first: k == j) || (k > j && ["and", "of", "&"].contains(w[k].low)), !folderWord(k) { if w[k].stop > 0 { return nil }; k += 1 }
        if k > j, folderWord(k), prep || (k + 1 < until && w[k + 1].low == "for"), !named(k + 1) {
            g.folders.append(Item(text: folder(j, k), at: i))
            g.place = true
            return k + 1
        }
        return nil
    }
    private func named(_ i: Int) -> Bool { i < w.count && T.named.contains(w[i].low) }
    private func folder(_ from: Int, _ until: Int) -> String {
        w[from..<until].map { $0.low }.filter { !["underscore", "dash"].contains($0) }.joined(separator: " ")
    }

    // MARK: For FilePick

    /// What a few words say about the files on show ("the pdf Sam sent", "the one in downloads"); nil = nothing.
    /// left: some of them say something a list of files can't answer.
    static func describe(_ words: [SaidWord], _ frame: TimeFrame) -> (search: FileSearch, left: Bool)? {
        var r = RequestReader(words, frame, started: true)
        r.take(Clause(part: .search, command: nil, start: 0, from: 0, until: words.count), .object)
        guard !r.refused, let s = r.search() else { return nil }
        return (s, r.g.unsure)
    }

    /// The words that point at a file inside a question or an order: "does the supabase one", "the rental agreement".
    static func pointing(_ w: [SaidWord], _ from: Int, _ until: Int, _ frame: TimeFrame) -> Range<Int>? {
        let r = RequestReader(w, frame, started: true)
        let c = Clause(part: .question, command: .ask, start: from, from: from, until: until)
        guard let head = (from..<until).last(where: { ["one", "ones"].contains(w[$0].low) }) ?? r.papers(c).first else { return nil }
        var a = head, b = head + 1
        if let (_, n) = T.kinds.match(w, head) { b = head + n }
        while a > from, r.noun(a - 1), !r.timed(a - 1) { a -= 1 }
        while a > from, ["the", "my", "that", "this", "last", "latest", "newest", "first"].contains(w[a - 1].low) { a -= 1 }
        while b < until {
            if let m = r.times[b], m.prep || m.point == nil { b = m.used.upperBound; continue }
            if let e = r.placeEnd(b, until) { b = e; continue }
            // "the invoice from Acme": whose it is has to fit too.
            guard ["from", "for", "with", "by"].contains(w[b].low) else { break }
            var j = r.skipDets(b + 1); let k = j
            while j < until, r.noun(j), !Clauses.asking.contains(w[j].low), !PickReader.dueWords.contains(w[j].low) { j += 1; if w[j - 1].stop > 0 { break } }
            guard j > k else { break }
            b = j
        }
        return a..<min(b, until)
    }

    // MARK: Putting it together

    /// nil when nothing was asked for.
    private mutating func search() -> FileSearch? {
        // "the invoice, no wait, the receipt": of each sort, what was said after it counts.
        for p in g.fixes {
            func late(_ a: [Item]) -> [Item] { a.contains { $0.at > p } ? a.filter { $0.at > p } : a }
            if g.names.contains(where: { $0.at > p }) || g.spare.contains(where: { $0.at > p }) { g.names = g.names.filter { $0.at > p }; g.spare = g.spare.filter { $0.at > p } }
            g.folders = late(g.folders)
            if g.kinds.contains(where: { $0.at > p }) { g.kinds = g.kinds.filter { $0.at > p } }
            if g.times.contains(where: { $0.at > p }) { g.times = g.times.filter { $0.at > p } }
        }
        var s = FileSearch()
        g.fromStory = g.names.isEmpty && g.kinds.isEmpty
        if g.kinds.isEmpty { g.kinds = g.spareKinds }
        if g.names.isEmpty { g.names = g.spare }
        else { for x in g.spare where !g.names.contains(where: { $0.text == x.text }) && !g.alternatives.contains(where: { $0.contains { $0.text == x.text } }) { add(x.text, x.at, about: true) } }
        // What was going on besides, and a file named on its own: whether the one tells about the other is for the AI.
        if g.told, !g.names.isEmpty || !g.kinds.isEmpty, !g.fromStory { g.unsure = true }
        g.names = g.names.reduce(into: []) { all, x in if all.last?.text != x.text || x.text.first?.isNumber == true { all.append(x) } }
        s.words = g.names.map { $0.text }
        s.about = g.about.map { $0.text }.filter { !s.words.contains($0) }
        s.startsWith = g.starts && !s.words.isEmpty
        for (k, _) in g.kinds { s.kinds.formUnion(k.kinds); s.endings.formUnion(k.endings) }
        // "photos or pdfs": endings alone would leave the photos out.
        if g.either, !s.kinds.isEmpty, !s.endings.isEmpty { s.kinds.formUnion(s.endings.map { FileKind.of(ending: $0) }); s.endings = [] }
        for x in g.folders where !s.folders.contains(x.text) { s.folders.append(x.text) }
        if let k = g.kinds.first(where: { !$0.k.name.isEmpty })?.k {
            // The Mac names screenshots itself: other words are what is on them.
            for x in s.words where !s.about.contains(x) { s.about.append(x) }
            s.words = k.name
            s.others = k.otherNames
            s.startsWith = true
        } else {
            if let i = s.words.firstIndex(of: "todolist") { s.words.replaceSubrange(i...i, with: ["to", "do", "list"]); s.others.append(Array(s.words[..<i]) + ["todo"] + Array(s.words[(i + 3)...])) }
            for d in g.digits where !g.names.isEmpty {
                let a = g.names.filter { $0.at < d.from }.map { $0.text }, b = g.names.filter { $0.at >= d.until }.map { $0.text }
                if g.names.contains(where: { $0.at >= d.from && $0.at < d.until }) { s.others.append(a + [d.text] + b) }
            }
            s.others += g.alternatives.map { $0.map { $0.text } }.filter { !$0.isEmpty }
            if !g.exact, !s.startsWith { s.others += RequestReader.otherNames(s.words) }
        }
        s.others = s.others.reduce(into: []) { if !$0.contains($1), $1 != s.words { $0.append($1) } }
        if let found = TimeReader.merge(g.times.map { $0.m }, w, f) {
            s.from = found.range.from
            s.until = found.range.until
            if found.clash, g.fixes.isEmpty { g.unsure = true }
            // "the tax return from 2024" may well be made in 2025, with 2024 in its name.
            if g.sure || g.paper, found.range.said.count == 4, Int(found.range.said) != nil, !s.about.contains(found.range.said) { s.about.append(found.range.said) }
        }
        s.newest = g.newest
        if g.top > 0 { s.limit = min(g.top, 200) }
        // "the file I was just working on".
        if g.just, s.from == nil { s.newest = true }
        if s.isEmpty, g.file || !g.kinds.isEmpty, g.done { s.newest = true }
        if s.words.count > 7 { g.unsure = true }
        return s.isEmpty && !s.newest ? nil : s
    }

    /// The same paper by its other name: "lease" for "rental agreement".
    static func otherNames(_ words: [String]) -> [[String]] {
        for (said, or) in T.same where said.count <= words.count {
            guard let i = (0...(words.count - said.count)).first(where: { Array(words[$0..<($0 + said.count)]) == said }) else { continue }
            return or.map { Array(words[..<i]) + $0 + Array(words[(i + said.count)...]) }
        }
        return []
    }
}

// MARK: - A search in plain words

public extension FileSearch {
    /// "invoice PDFs from November in Downloads": for "I found …" and "I couldn't find …".
    func inWords() -> String { inWords(now: Date(), calendar: .current) }

    internal func inWords(now: Date, calendar: Calendar) -> String {
        var what = kindWords(), name = words
        if startsWith, kinds == [.image], words == ["screenshot"] { what = "screenshots"; name = [] }
        if startsWith, kinds == [.video], words == ["screen", "recording"] { what = "screen recordings"; name = [] }
        var out: String
        if name.isEmpty { out = what ?? (about.isEmpty && folders.isEmpty && from == nil && !newest ? "anything" : "files") }
        else if startsWith { out = (what ?? "files") + " starting with \u{201C}" + name.joined(separator: " ") + "\u{201D}" }
        else if let last = name.last, let p = FileWordTables.paper[last], p.word == last, last != "id" {
            // "supabase invoices", "invoice PDFs"
            out = what.map { name.joined(separator: " ") + " " + $0 } ?? (name.dropLast() + [FileSearch.many(last)]).joined(separator: " ")
        } else { out = (what ?? "files") + " named \u{201C}" + name.joined(separator: " ") + "\u{201D}" }
        if newest { out = "the latest " + out }
        let when = whenWords(now, calendar), told = about.filter { !(when ?? "").lowercased().contains($0) }
        if !told.isEmpty { out += " about " + FileSearch.list(told, "and") }
        if let when = when { out += " " + when }
        if !folders.isEmpty { out += " in " + FileSearch.list(folders.map { ["downloads", "desktop", "documents", "pictures", "movies", "music", "applications", "dropbox"].contains($0) ? $0.capitalized : $0 == "icloud drive" ? "iCloud Drive" : $0 == "onedrive" ? "OneDrive" : "the folder \u{201C}\($0)\u{201D}" }, "and") }
        return out
    }

    private func kindWords() -> String? {
        if !endings.isEmpty {
            if endings == ["doc", "docx"] { return "Word documents" }
            if endings == ["jpg", "jpeg"] { return "JPGs" }
            if endings == ["dmg", "pkg"] { return "installers" }
            if endings == ["key"] { return "Keynote files" }
            if endings == ["txt"] { return "text files" }
            if endings.isSuperset(of: ["doc", "docx"]) { return FileSearch.list(["Word documents"] + endings.subtracting(["doc", "docx"]).sorted().map { $0.uppercased() + "s" }, "or") }
            return FileSearch.list(endings.sorted().map { $0 == "zip" ? "zip files" : $0.uppercased() + "s" }, "or")
        }
        guard !kinds.isEmpty else { return nil }
        if kinds == [.presentation, .pdf] { return "presentations" }
        return FileSearch.list(FileKind.allCases.filter { kinds.contains($0) }.map { FileSearch.many($0.word) }, "or")
    }

    private static func many(_ s: String) -> String {
        if s.hasSuffix("s") { return s }
        return s.hasSuffix("y") && !s.hasSuffix("ay") && !s.hasSuffix("ey") ? s.dropLast() + "ies" : s + "s"
    }
    private static func list(_ a: [String], _ join: String) -> String {
        a.count < 2 ? a.first ?? "" : a.dropLast().joined(separator: ", ") + " \(join) " + a[a.count - 1]
    }

    /// from/until as a person would say it: "from yesterday", "from November", "from March to May", "since October".
    private func whenWords(_ now: Date, _ calendar: Calendar) -> String? {
        guard let a = from, let b = until else { return nil }
        let f = TimeFrame(now, calendar), start = Date(timeIntervalSince1970: a), end = Date(timeIntervalSince1970: b)
        let span = TimeSpan(from: start, until: end), last = end.addingTimeInterval(-1)
        for (s, words) in [(f.whole(.day, 0), "today"), (f.whole(.day, 1), "yesterday"), (f.whole(.week, 0), "this week"), (f.whole(.week, 1), "last week"), (f.whole(.month, 0), "this month"), (f.whole(.year, 0), "this year")] where s == span { return "from " + words }
        func day(_ d: Date) -> String { "\(f.cal.component(.day, from: d)) " + month(d) }
        func month(_ d: Date) -> String {
            let name = FileSearch.monthNames[f.cal.component(.month, from: d) - 1], y = f.year(d)
            // The year only when it isn't the latest one of that name.
            return y == f.year(now) || (f.year(now) - y == 1 && f.cal.component(.month, from: d) > f.cal.component(.month, from: now)) ? name : "\(name) \(y)"
        }
        let monthly = f.begin(.month, start) == start && f.begin(.month, end) == end, yearly = monthly && f.begin(.year, start) == start && f.begin(.year, end) == end
        if a <= 0 { return "from before " + (yearly ? "\(f.year(end))" : monthly ? month(end) : day(end)) }
        if end > f.now {
            if start >= f.today { return "from today" }
            return "since " + (yearly || f.begin(.year, start) == start ? "\(f.year(start))" : f.begin(.month, start) == start ? month(start) : day(start))
        }
        if yearly { return f.year(start) == f.year(last) ? "from \(f.year(start))" : "from \(f.year(start)) to \(f.year(last))" }
        if monthly { return month(start) == month(last) ? "from " + month(start) : "from \(month(start)) to \(month(last))" }
        if f.cal.isDate(start, inSameDayAs: last) { return "from " + (f.cal.isDate(start, inSameDayAs: f.today) ? "today" : f.cal.isDate(start, inSameDayAs: f.add(-1, .day, f.today)) ? "yesterday" : day(start)) }
        return "from \(day(start)) to \(day(last))"
    }
    private static let monthNames = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
}

// MARK: - For scripts/file-word-cases.tsv

public extension FileRequest {
    /// What the words give, in the form the cases are written in (see the head of that file).
    static func caseLine(_ kind: String, _ words: String, now: Date, calendar: Calendar) -> String {
        func date(_ t: Double) -> String {
            if t <= 0 { return "ever" }
            let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: Date(timeIntervalSince1970: t))
            let day = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
            return c.hour == 0 && c.minute == 0 ? day : day + String(format: "T%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        }
        func more(_ question: String?, _ then: String?) -> [String] { (question.map { ["ask=\"\($0)\""] } ?? []) + (then.map { ["then=\"\($0)\""] } ?? []) }
        if kind == "time" {
            guard let t = SpokenTime.find(words, now: now, calendar: calendar) else { return "nil" }
            return "\(date(t.range.from))..\(date(t.range.until)) said=\"\(t.range.said)\" rest=\"\(t.rest)\""
        }
        if kind.hasPrefix("pick") {
            let shown = Array(FilePick.example(calendar).prefix(kind == "pick.one" ? 1 : 5))
            guard let p = FilePick.parse(words, shown: shown, pointed: kind == "pick.pointed" ? 2 : nil, offered: kind == "pick.offered",
                                          opened: ["pick.opened", "pick.away"].contains(kind) ? 0 : nil, near: kind != "pick.away", now: now, calendar: calendar) else { return "nil" }
            switch p {
            case .none: return "none"
            case .more: return "more"
            case .several(let i, let want, let question, let then), .all(let i, let want, let question, let then):
                var name = "several "
                if case .all = p { name = "all " }
                return ([name + i.map(String.init).joined(separator: ",")] + (want.map { [$0.rawValue] } ?? []) + more(question, then)).joined(separator: " ")
            case .file(let i, let want, let question, let then): return (["file \(i)"] + (want.map { [$0.rawValue] } ?? []) + more(question, then)).joined(separator: " ")
            }
        }
        let apps: Set<String> = ["safari", "notes", "mail", "calendar", "photos", "music", "messages", "slack", "spotify", "google chrome", "chrome", "word", "excel", "pages", "numbers", "keynote", "preview", "terminal", "obsidian", "budget buddy"]
        guard let r = parse(words, now: now, calendar: calendar, isApp: { apps.contains($0.lowercased()) }) else { return "nil" }
        let s = r.search
        if kind == "words" { return s.inWords(now: now, calendar: calendar) }
        var out = [r.want.rawValue]
        func add(_ key: String, _ a: [String]) { if !a.isEmpty { out.append(key + "=" + a.joined(separator: ",")) } }
        add("words", s.words)
        add("or", s.others.map { $0.joined(separator: "+") })
        if s.startsWith { out.append("starts") }
        add("kinds", s.kinds.map { $0.rawValue }.sorted())
        add("ends", s.endings.sorted())
        add("in", s.folders)
        if let a = s.from, let b = s.until { out.append("time=\(date(a))..\(date(b))") }
        add("about", s.about)
        if s.newest { out.append("newest") }
        if s.limit != FileSearch().limit { out.append("top=\(s.limit)") }
        out.append(r.clear ? "clear" : "maybe")
        if !r.understood { out.append("ai") }
        return (out + more(r.question, r.then)).joined(separator: " ")
    }
}
