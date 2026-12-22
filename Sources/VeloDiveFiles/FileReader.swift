// The text inside one file, read directly: no other app, nothing on screen, no network
// (23 Dec 2026, the user: "read pdf text directly or any file directly within milliseconds").
//
// What a file is comes from its first bytes, not its name: a PDF called .txt is read as a PDF.
// Office files (Word, Excel, PowerPoint, OpenDocument, Pages …) are in FileOffice.swift.
//
// The caller never waits past its deadline: each reading runs on a thread of its own and leaves what
// it has in a ReadingJob. A PDF, a network disk or Vision that hangs is left behind, not waited for.

import Foundation
import ImageIO
import PDFKit
import Vision
import VeloDiveShared

public enum FileReader {
    /// Loads PDFKit (and nothing slow) ahead of time on a background thread. Safe to call often.
    public static func warmUp() {
        DispatchQueue.global(qos: .utility).async { _ = pdfReady }
    }

    /// Gets the Mac's careful picture reading ready. macOS does this once per version of an app and takes
    /// 25 s or more for it (measured 23 Dec 2026), on top of the first scan somebody asks about. For a
    /// quiet moment after an update; about 4 s of processor time. Background thread, safe to call often.
    public static func warmUpPictures() {
        DispatchQueue.global(qos: .utility).async { _ = picturesReady }
    }

    /// Any background thread; returns by the deadline with what it has. limit: letters of text at most.
    public static func read(path: String, limit: Int = 12_000, seconds: Double = 20, progress: ((String) -> Void)? = nil) -> FileText {
        let start = nowMillis()
        let job = ReadingJob(limit: limit, seconds: seconds, looking: false, progress: progress)
        let done = DispatchSemaphore(value: 0)
        ReaderThread.run {
            FileOpener.read(path, job)
            done.signal()
        }
        let late = done.wait(timeout: .now() + max(0.01, seconds)) == .timedOut
        var out = job.finish(late: late)
        out.millis = nowMillis() - start
        Log.debug("read a \(FileKind.of(ending: (path as NSString).pathExtension).rawValue): \(out.text.utf8.count) bytes of text (\(out.how.rawValue)), "
                  + "\(out.pages) pages, \(Int(out.millis)) ms\(late ? ", out of time" : "")\(out.problem == nil ? "" : ", nothing to read")", "files")
        return out
    }

    /// Can this kind of file have text that read() gets? By the name's ending; only an ending nobody
    /// knows costs a look at the file's first bytes.
    public static func canRead(path: String) -> Bool {
        let ending = (path as NSString).pathExtension.lowercased()
        if FileOpener.neverText.contains(ending) { return false }
        switch FileKind.of(ending: ending) {
        case .pdf, .document, .spreadsheet, .presentation, .code, .image: return true
        case .video, .audio, .archive, .app, .folder: return false
        case .other:
            if FileOpener.otherText.contains(ending) { return true }
            guard let file = ReaderFile.open(path).file else { return false }
            return file.size > 0 && ReaderText.decode(file.bytes(0, 4096), whole: file.size <= 4096) != nil
        }
    }

    private static func write(_ words: String, on page: CGContext, size: CGFloat) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: words, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, size, nil)]))
        page.textPosition = CGPoint(x: size, y: size * 2)
        CTLineDraw(line, page)
    }

    private static let pdfReady: Bool = {
        // A tiny page drawn and read back: PDFKit, its fonts and its text reading are all loaded after it.
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        guard let sink = CGDataConsumer(data: data), let page = CGContext(consumer: sink, mediaBox: &box, nil) else { return false }
        page.beginPDFPage(nil)
        write("ready", on: page, size: 12)
        page.endPDFPage()
        page.closePDF()
        return PDFDocument(data: data as Data)?.page(at: 0)?.string != nil
    }()

    private static let picturesReady: Bool = {
        // With words on it: on an empty picture the part that reads letters isn't even loaded.
        guard let page = PageEyes.canvas(width: 800, height: 200) else { return false }
        write("Getting ready to read, page 1 of 2", on: page, size: 36)
        return page.makeImage().map(PageEyes.warm) ?? false
    }()
}

// MARK: - The parts that matter

extension FileReader {
    /// What an answer looks like, and the words that usually stand next to it in a document. Asked "how much",
    /// a line "Balance  $45.80" matters though it has none of the question's words. English words; in other
    /// languages the question's own words and the numbers near them still count.
    private struct Answer { var asked: Set<String>, beside: Set<String>, alone: Double, shape: (Shape) -> Bool }
    private static func set(_ s: String) -> Set<String> { Set(s.split(separator: " ").map(String.init)) }
    /// Words that make a question and aren't what it is about; shorter ones count little anyway.
    private static let asking = set("this that these those what when where which with from have does will your their there here about would could should into over than then them they were been being please tell show give find read open file document page text says said know want need")
    /// alone: what a line is worth that only looks like the answer, without any telling word.
    private static let answers: [Answer] = {
        return [
            Answer(asked: set("much cost costs price prices pay paid payment owe owed owes total amount due balance fee fees charge charged bill spend spent money tax vat salary rent budget worth sum subtotal refund deposit discount expensive earn earned"),
                   beside: set("total amount due balance subtotal price fee fees tax vat paid payment sum cost payable charge charges deposit discount refund net gross"), alone: 0.25, shape: { $0.amount }),
            Answer(asked: set("when date dates day due deadline expire expires expiry start starts end ends until since long year month birthday issued signed sent valid renew renewal"),
                   beside: set("date dated due until from deadline issued expires expiry valid effective start end born signed renewal period"), alone: 0.25, shape: { $0.date }),
            Answer(asked: set("who whom whose from sender client customer name contact company person signed wrote author owner landlord tenant employer"),
                   beside: set("from to bill client customer name attn attention signed contact company by between prepared author ship sold"), alone: 0, shape: { _ in true }),
            Answer(asked: set("email mail phone call number address website contact reach where write located location"),
                   beside: set("email mail tel phone mobile fax address www street road website contact"), alone: 0.4, shape: { $0.contact }),
            Answer(asked: set("many number numbers quantity count units items id reference code account"),
                   beside: set("qty quantity number no items units total count id reference ref code account"), alone: 0, shape: { $0.number }),
        ]
    }()

    /// What a line has in it besides words.
    private struct Shape {
        var number = false, amount = false, date = false, contact = false
        init(_ b: ArraySlice<UInt8>) {
            var digits = 0, run = 0, before: UInt8 = 32, sinceDot = -1, seen = 0
            func close() {
                if run > 0 { seen += 1 }
                if run == 2, sinceDot == 2 { amount = true }       // 45.80, 1.234,56
                if run == 4, digits >= 4, !amount { date = date || year }
            }
            var year = false, value = 0
            for c in b {
                if (48...57).contains(c) {
                    if run == 0 { value = 0 }
                    run += 1; digits += 1; number = true
                    value = min(99_999, value * 10 + Int(c - 48))
                    year = run == 4 && (1900...2099).contains(value)
                    if sinceDot >= 0 { sinceDot += 1 }
                } else {
                    close()
                    sinceDot = run > 0 && (c == 0x2E || c == 0x2C) ? 0 : -1
                    run = 0
                    if c == 0x40 { contact = true }
                    if c == 0x24 { amount = true }                 // $
                    if (c == 0xA3 || c == 0xA5) && before == 0xC2 { amount = true }      // £ ¥
                    if c == 0x82 && before == 0xE2 { amount = true }                    // €, ₹ and the other signs of money
                }
                before = c
            }
            close()
            if digits >= 7, digits <= 15, seen <= 5, !amount, !date { contact = true }      // a phone number
        }
    }

    /// The parts of the text that matter for a question, in the text's own order, at most limit letters: always the beginning,
    /// then the lines with the question's words (rare ones first) or with what an answer to it looks like, each with its
    /// neighbours; "…" where something was left out. Without any such line: the beginning and the end.
    public static func excerpt(_ text: String, for question: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        if text.utf8.count <= limit || text.unicodeScalars.count <= limit { return text }
        let b = Array(text.utf8)

        // Lines, long ones in pieces that end with a sentence or at least a word.
        struct Line { var from: Int, to: Int, letters: Int, score = 0.0 }
        var lines: [Line] = [], from = 0, letters = 0, gap = -1, sentence = -1
        func cut(_ to: Int, _ next: Int) {
            if to > from { lines.append(Line(from: from, to: to, letters: b[from..<to].reduce(0) { $0 + ($1 & 0xC0 == 0x80 ? 0 : 1) })) }
            from = next; letters = 0; gap = -1; sentence = -1
        }
        for i in b.indices {
            let c = b[i]
            if c == 10 { cut(i, i + 1); continue }
            if c & 0xC0 != 0x80 {
                if letters >= 300 {
                    let at = sentence > from ? sentence : gap > from ? gap : i
                    let rest = i - at
                    cut(at, at)
                    letters = rest
                }
                letters += 1
            }
            if c == 32 || c == 9 { gap = i + 1; if i > from, ".!?;".utf8.contains(b[i - 1]), letters > 120 { sentence = i + 1 } }
        }
        cut(b.count, b.count)

        // What the question asks for: its own words by how rare they are here, and the kind of answer.
        var said: [String] = []
        PlainWords.each(Array(question.utf8)) { w, _, _, whole in if whole { said.append(String(decoding: w, as: UTF8.self)) }; return true }
        let words = PlainWords.wanted(said.filter { !asking.contains($0) })
        let asked = Set(said), kinds = answers.filter { !$0.asked.isDisjoint(with: asked) }
        let beside = kinds.map { PlainWords.wanted(Array($0.beside)) }
        let hits = lines.map { l in PlainWords.hits(Array(b[l.from..<l.to]), words) }
        let weights = words.indices.map { w -> Double in
            let with = hits.filter { $0.contains { $0.word == w } }.count
            guard with > 0 else { return 0 }
            // Little words ("is", "the", "for") say nothing, unless they are numbers.
            let small = (words[w].forms.first?.count ?? 0) <= 3 && !words[w].digits
            return log(1 + Double(lines.count) / Double(with)) * (small ? 0.2 : 1)
        }
        let top = max(weights.max() ?? 0, 0.001)
        for i in lines.indices {
            let shape = Shape(b[lines[i].from..<lines[i].to])
            var best = [Double](repeating: 0, count: words.count)
            for h in hits[i] { best[h.word] = max(best[h.word], h.fit) }
            var score = zip(best, weights).reduce(0) { $0 + $1.0 * $1.1 } / top
            for (k, kind) in kinds.enumerated() where kind.shape(shape) {
                let near = !PlainWords.hits(Array(b[lines[i].from..<lines[i].to]), beside[k]).isEmpty
                score += near ? 0.6 : max(kind.alone, score > 0.2 ? 0.3 : 0)
            }
            if score > 0.2, shape.number { score += 0.15 }
            lines[i].score = score
        }

        var taken = [Bool](repeating: false, count: lines.count), left = limit
        func take(_ i: Int) -> Bool {
            guard lines.indices.contains(i) else { return false }
            if taken[i] { return true }
            // Two for a gap's sign and one for the line's end, more than ever needed.
            let cost = lines[i].letters + 3
            guard cost <= left else { return false }
            taken[i] = true
            left -= cost
            return true
        }
        let good = lines.indices.filter { lines[$0].score > 0.2 }.sorted { (lines[$0].score, -$0) > (lines[$1].score, -$1) }
        var i = 0
        func beginning(until spare: Int) { while i < lines.count, left > spare, take(i) { i += 1 } }
        beginning(until: good.isEmpty ? limit * 3 / 10 : limit * 7 / 10)
        for g in good where left > 20 {
            guard take(g) else { continue }
            // A label and its value are often on two lines, a table's row makes sense with the one above.
            for near in [g - 1, g + 1] where lines.indices.contains(near) && lines[near].letters <= 160 { _ = take(near) }
        }
        var end = lines.count - 1
        let half = good.isEmpty ? 0 : left / 2
        while end >= 0, left > half, take(end) { end -= 1 }
        beginning(until: 0)

        // Nothing fits when the first line alone is longer than the limit.
        guard let first = taken.firstIndex(of: true) else { return ReaderText.clip(text, limit) }
        var out = first > 0 ? "…\n" : "", last = first - 1
        for i in lines.indices where taken[i] {
            if i > first {
                // Pieces of one line go together again; an empty line in between stays one.
                let between = b[lines[last].to..<lines[i].from]
                out += i > last + 1 ? "\n…\n" : between.isEmpty ? "" : between.count > 1 ? "\n\n" : "\n"
            }
            out += String(decoding: b[lines[i].from..<lines[i].to], as: UTF8.self)
            last = i
        }
        if last < lines.count - 1 { out += "\n…" }
        return ReaderText.clip(out, limit)
    }
}

// MARK: - One reading on its way

/// A thread of its own per reading: a hung one takes nothing away from the app's shared threads, and
/// parsers get more room than those have (8 MB against 512 KB) for files nested absurdly deep.
enum ReaderThread {
    static func run(_ work: @escaping () -> Void) {
        let t = Thread { autoreleasepool { work() } }
        t.stackSize = 8 << 20
        t.qualityOfService = .userInitiated
        t.name = "velodive.reader"
        t.start()
    }
}

/// What a reading has so far. The worker adds, the caller takes it when the time is up.
final class ReadingJob {
    let limit: Int
    /// On nowMillis()'s clock.
    let until: Double
    /// One of many files looked into at once: no pictures are read and nothing is fetched from iCloud.
    let looking: Bool
    private let progress: ((String) -> Void)?
    private let lock = NSLock()
    private var parts: [(place: Int, text: String, seen: Bool)] = []
    private var letters = 0
    private var closed = false
    private var out = FileText()

    init(limit: Int, seconds: Double, looking: Bool, progress: ((String) -> Void)? = nil) {
        self.limit = max(1, limit); self.looking = looking; self.progress = progress
        until = nowMillis() + max(0.01, seconds) * 1000
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var isFull: Bool { locked { letters >= limit } }
    var stop: Bool { nowMillis() >= until || locked { closed || letters >= limit } }
    var left: Int { locked { max(0, limit - letters) } }

    /// Tidied and put in its place (a page's number); the places are in order at the end.
    func add(_ text: String, as layout: ReaderText.Layout = .prose, at place: Int = 0, seen: Bool = false) {
        let neat = ReaderText.tidy(text, layout)
        guard !neat.isEmpty else { return }
        locked {
            guard !closed else { return }
            parts.append((place, neat, seen))
            letters += neat.unicodeScalars.count
        }
    }
    /// What was read there is replaced by a better reading.
    func replace(at place: Int, _ text: String) {
        locked {
            guard !closed else { return }
            for p in parts where p.place == place { letters -= p.text.unicodeScalars.count }
            parts.removeAll { $0.place == place }
        }
        add(text, at: place, seen: true)
    }
    func set(pages: Int) { locked { out.pages = pages } }
    func more() { locked { out.cut = true } }
    func fail(_ why: String) { locked { if !closed, out.problem == nil { out.problem = why } } }
    func say(_ text: String) { if !locked({ closed }) { progress?(text) } }

    func finish(late: Bool) -> FileText {
        locked {
            closed = true
            let inOrder = parts.enumerated().sorted { ($0.element.place, $0.offset) < ($1.element.place, $1.offset) }.map { $0.element }
            let all = inOrder.map { $0.text }.joined(separator: "\n\n")
            out.text = ReaderText.clip(all, limit)
            if out.text.isEmpty {
                out.cut = false
                if out.problem == nil { out.problem = late ? "Reading it takes too long." : "There is no text in it." }
                return out
            }
            out.problem = nil
            if late || out.text.utf8.count < all.utf8.count { out.cut = true }
            let seen = parts.reduce(0) { $0 + ($1.seen ? $1.text.utf8.count : 0) }
            out.how = seen * 2 > all.utf8.count ? .recognised : .text
            return out
        }
    }
}

// MARK: - Opening a file, and only a file

/// An ordinary file, open for reading. Reads never run past its end, and a file that gets shorter in the
/// meantime gives fewer bytes (a mapped one would take the app down).
final class ReaderFile {
    let path: String
    let size: Int64
    let changed: Double
    private let fd: Int32

    private init(path: String, fd: Int32, size: Int64, changed: Double) {
        self.path = path; self.fd = fd; self.size = size; self.changed = changed
    }
    deinit { close(fd) }

    func bytes(_ at: Int64, _ count: Int) -> [UInt8] {
        guard at >= 0, at < size, count > 0 else { return [] }
        let want = Int(min(Int64(count), size - at))
        return [UInt8](unsafeUninitializedCapacity: want) { buffer, got in
            got = 0
            while got < want, let base = buffer.baseAddress {
                let n = pread(fd, base + got, want - got, at + Int64(got))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { break }
                got += n
            }
        }
    }
    /// The whole file when it is no bigger than `most`, else its first `most` bytes.
    func start(_ most: Int) -> [UInt8] { bytes(0, most) }

    /// For a child process that reads it from the beginning.
    var handle: FileHandle? {
        let copy = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        return copy < 0 ? nil : FileHandle(fileDescriptor: copy, closeOnDealloc: true)
    }

    /// Where `path` really leads, or why it is left alone. The person's own files only: nothing hidden, nothing
    /// in a Library folder (keychains, app data) except iCloud Drive's, wherever a link may point.
    static func place(_ path: String) -> (path: String, problem: String?) {
        let given = (path as NSString).standardizingPath
        guard given.hasPrefix("/") else { return (path, Why.gone) }
        if isPrivate(given) { return (given, Why.hidden) }
        guard let real = realpath(given, nil) else {
            return (given, errno == EACCES || errno == EPERM ? Why.notAllowed : Why.gone)
        }
        defer { free(real) }
        let to = String(cString: real)
        return (to, isPrivate(to) ? Why.hidden : nil)
    }

    /// Small letters: the disk doesn't mind which are used. /System/Volumes/Data is the disk's own name for /.
    private static func parts(_ path: String) -> [Substring] {
        let all = path.lowercased().split(separator: "/")
        return all.starts(with: ["system", "volumes", "data"]) ? Array(all.dropFirst(3)) : all
    }
    /// The home folder as it is called, and as it is called without links.
    private static let homes: [[Substring]] = {
        let home = NSHomeDirectory(), real = realpath(home, nil)
        defer { free(real) }
        return [parts(home), parts(real.map { String(cString: $0) } ?? home)]
    }()

    private static func isPrivate(_ path: String) -> Bool {
        let parts = self.parts(path)
        if parts.contains(where: { $0.hasPrefix(".") }) { return true }
        // /Users/someone/Library, and the home folder's wherever it is.
        var library: ArraySlice<Substring>?
        if parts.count > 2, parts[0] == "users", parts[2] == "library" { library = parts[3...] }
        for home in homes where parts.count > home.count && parts.starts(with: home) && parts[home.count] == "library" { library = parts[(home.count + 1)...] }
        if let inside = library { return inside.first != "mobile documents" && inside.first != "cloudstorage" }
        return parts.starts(with: ["library", "keychains"]) || parts.starts(with: ["system", "library", "keychains"])
    }

    /// Kept in iCloud (or another cloud disk) and not on this Mac right now: opening it would fetch it.
    static func isAway(_ st: stat) -> Bool { st.st_flags & UInt32(SF_DATALESS) != 0 }

    /// Before macOS 14 a file that is only in iCloud is a hidden ".name.icloud" next to where it belongs.
    static func hasStandIn(_ path: String) -> Bool {
        let p = path as NSString
        return access(p.deletingLastPathComponent + "/." + p.lastPathComponent + ".icloud", F_OK) == 0
    }

    /// Why.away: it has to be fetched from iCloud first, which only FileOpener.read does.
    static func open(_ path: String) -> (file: ReaderFile?, problem: String?) {
        let to = place(path)
        if let why = to.problem { return (nil, why == Why.gone && hasStandIn(path) ? Why.away : why) }
        var st = stat()
        guard stat(to.path, &st) == 0 else { return (nil, Why.gone) }
        guard st.st_mode & S_IFMT == S_IFREG else { return (nil, st.st_mode & S_IFMT == S_IFDIR ? Why.folder : Why.noFile) }
        if isAway(st) { return (nil, Why.away) }
        // Not blocking: a pipe put there a moment ago must not hold the thread.
        let fd = Darwin.open(to.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return (nil, errno == EACCES || errno == EPERM ? Why.notAllowed : Why.gone) }
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { close(fd); return (nil, Why.noFile) }
        return (ReaderFile(path: to.path, fd: fd, size: Int64(st.st_size), changed: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9), nil)
    }
}

/// Why there is no text, in the person's words.
enum Why {
    static let gone = "It isn't there any more."
    static let hidden = "It is in a hidden place that VeloDive leaves alone."
    static let notAllowed = "macOS doesn't let VeloDive open it."
    static let folder = "That is a folder, not a file."
    static let noFile = "That isn't a file that can be read."
    static let away = "It is still in iCloud."
    static let empty = "It is empty."
    static let locked = "It is locked with a password."
    static let damaged = "It is damaged, or it isn't the kind of file its name says."
    static let noText = "There is no text in it that can be read."
    static let noWords = "There are no words in that picture."
    static let noWordsOnPages = "Its pages are pictures, and no words can be made out on them."
    static let gettingReady = "The Mac is still getting ready to read pictures. That takes a minute the first time."
    static let program = "That is a program, there is no text in it."

    static let film = "That is a video, there is no text in it."
    static let sound = "That is a sound file, there is no text in it."
    static let app = "That is an app, there is no text in it."
    static let packed = "That is a zip file. It has to be unpacked before the files in it can be read."

    static func kind(_ k: FileKind) -> String? {
        switch k {
        case .video: return film
        case .audio: return sound
        case .app: return app
        case .archive: return packed
        case .folder: return folder
        default: return nil
        }
    }
}

// MARK: - What kind of file it is

enum FileOpener {
    /// Endings FileKind doesn't know that are text all the same.
    static let otherText: Set<String> = ["ics", "vcf", "srt", "vtt", "mht", "mhtml", "opml", "bib", "rst", "org", "adoc", "xhtml", "eps", "ps", "msg", "url",
                                         "vcard", "ical", "diff", "patch", "env", "properties", "gpx", "kml", "geojson", "ndjson", "jsonl", "tab", "nfo", "wps"]
    /// Known kinds with nothing in them that can be read here.
    static let neverText: Set<String> = ["sketch", "fig", "xcf", "wpd", "xlsb", "icns", "exe", "dll", "bin", "dat", "ttf", "otf", "woff", "woff2", "dylib", "so", "o", "a",
                                         "gguf", "safetensors", "onnx", "sqlite", "db", "webloc", "ds_store"]
    /// Folders that people see as one file.
    static let packages: Set<String> = ["pages", "numbers", "key", "rtfd"]

    static func read(_ path: String, _ job: ReadingJob) {
        let ending = (path as NSString).pathExtension.lowercased()
        let kind = FileKind.of(ending: ending)
        var opened = ReaderFile.open(path)
        if opened.problem == Why.away {
            // A film is never fetched just to say that it has no text.
            if let why = Why.kind(kind) { return job.fail(why) }
            guard !job.looking, fetch(path, job) else { return job.fail(Why.away) }
            opened = ReaderFile.open(path)
        }
        guard let file = opened.file else {
            if opened.problem == Why.folder { return folder(ReaderFile.place(path).path, ending, job) }
            return job.fail(opened.problem ?? Why.gone)
        }
        guard file.size > 0 else { return job.fail(Why.empty) }
        read(file, ending: ending, kind: kind, job)
    }

    private static func folder(_ path: String, _ ending: String, _ job: ReadingJob) {
        guard packages.contains(ending) else { return job.fail(ending == "app" ? Why.app : Why.folder) }
        if ending == "rtfd" {
            guard let file = ReaderFile.open(path + "/TXT.rtf").file else { return job.fail(Why.damaged) }
            return job.add(ReaderRTF.text(file.start(48 << 20), limit: job.limit))
        }
        OfficeText.appleFolder(path, job)
    }

    static func read(_ file: ReaderFile, ending: String, kind: FileKind, _ job: ReadingJob) {
        let head = file.bytes(0, 4096)
        func starts(_ s: String, at: Int = 0) -> Bool { head.count >= at + s.utf8.count && head[at..<(at + s.utf8.count)].elementsEqual(s.utf8) }
        func starts(_ b: [UInt8]) -> Bool { head.starts(with: b) }

        if head.prefix(1024).place(of: "%PDF-") != nil { return pdf(file, job) }
        if starts([0x50, 0x4B, 3, 4]) || starts([0x50, 0x4B, 5, 6]) { return OfficeText.zipped(file, ending: ending, kind: kind, job) }
        if starts([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) { return OfficeText.old(file, job) }
        if starts("{\\rtf") { return job.add(ReaderRTF.text(file.start(job.looking ? 12 << 20 : 48 << 20), limit: job.limit)) }
        if starts("bplist00") { return webArchive(file, job) }
        // Sound and film that carry another name, and what only programs read.
        if starts("ftyp", at: 4), !["hei", "hev", "mif", "msf", "avi"].contains(where: { starts($0, at: 8) }) { return job.fail(kind == .audio ? Why.sound : Why.film) }
        if starts("ID3") || starts("OggS") || starts("fLaC") || starts("WAVE", at: 8) { return job.fail(Why.sound) }
        if starts([0x1A, 0x45, 0xDF, 0xA3]) || starts("AVI ", at: 8) { return job.fail(Why.film) }
        if starts([0x1F, 0x8B]) || starts("Rar!") || starts([0x37, 0x7A, 0xBC, 0xAF]) || starts("BZh") || starts([0xFD, 0x37, 0x7A]) { return job.fail(Why.packed) }
        if [[0xCF, 0xFA, 0xED, 0xFE], [0xCA, 0xFE, 0xBA, 0xBE], [0x7F, 0x45, 0x4C, 0x46]].contains(where: { starts($0) }) { return job.fail(Why.program) }
        if starts([0x89, 0x50, 0x4E, 0x47]) || starts([0xFF, 0xD8, 0xFF]) || starts("GIF8") || starts([0x49, 0x49, 0x2A, 0]) || starts([0x4D, 0x4D, 0, 0x2A])
            || starts("WEBP", at: 8) || starts("8BPS") || starts("ftyp", at: 4) || (kind == .image && ending != "svg") { return image(file, job) }
        guard let first = ReaderText.decode(head, whole: file.size <= 4096) else { return job.fail(Why.kind(kind) ?? (kind.hasWords ? Why.damaged : Why.noText)) }
        words(file, ending: ending, kind: kind, first: first, job)
    }

    /// Letters as they are, or with a page's or a mail's wrapping around them.
    private static func words(_ file: ReaderFile, ending: String, kind: FileKind, first: String, _ job: ReadingJob) {
        let opening = first.prefix(600).lowercased()
        let mail = ["eml", "emlx", "mht", "mhtml"].contains(ending)
            || (kind == .other && ["return-path:", "received:", "mime-version:", "delivered-to:"].contains(where: { opening.hasPrefix($0) }))
        if mail {
            let data = file.start(job.looking ? 4 << 20 : 24 << 20)
            if Int64(data.count) < file.size { job.more() }
            return job.add(ReaderMail.text(data, stop: { job.stop }))
        }
        let trimmed = opening.drop { $0.isWhitespace || $0 == "\u{FEFF}" }
        if ["html", "htm", "xhtml", "svg"].contains(ending) || trimmed.hasPrefix("<!doctype html") || trimmed.hasPrefix("<html") {
            // Styles and scripts can be most of a page.
            let data = file.start(min(24 << 20, max(1 << 20, job.limit * 40)))
            if Int64(data.count) < file.size { job.more() }
            return job.add(ReaderHTML.text(ReaderHTML.decode(data), limit: job.limit * 2))
        }
        // Only as much as is needed: a log can be gigabytes.
        let data = file.start(max(4096, min(64 << 20, job.limit * 4 + 4096)))
        let whole = Int64(data.count) >= file.size
        guard let text = ReaderText.decode(data, said: ReaderText.saidByFinder(file.path), whole: whole) else { return job.fail(Why.noText) }
        if !whole { job.more() }
        job.add(text, as: kind == .code ? .code : ["csv", "tsv", "tab"].contains(ending) ? .columns : .prose)
    }

    /// A page saved from Safari: a list of its parts, the first being the page itself.
    private static func webArchive(_ file: ReaderFile, _ job: ReadingJob) {
        let data = file.start(64 << 20)
        guard let list = try? PropertyListSerialization.propertyList(from: Data(data), options: [], format: nil),
              let main = (list as? [String: Any])?["WebMainResource"] as? [String: Any], let page = main["WebResourceData"] as? Data else { return job.fail(Why.noText) }
        let said = (main["WebResourceTextEncodingName"] as? String).flatMap(ReaderText.encoding)
        job.add(ReaderHTML.text(ReaderHTML.decode([UInt8](page), said: said), limit: job.limit * 2))
    }

    /// Asks for the file and waits until it is on this Mac or the time is up.
    private static func fetch(_ path: String, _ job: ReadingJob) -> Bool {
        job.say("Getting it from iCloud")
        let at = ReaderFile.place(path).path
        try? FileManager.default.startDownloadingUbiquitousItem(at: URL(fileURLWithPath: at))
        // Other cloud disks fetch a file when it is read. That read waits, so it gets a thread to itself.
        ReaderThread.run {
            let fd = Darwin.open(at, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return }
            var one: UInt8 = 0
            _ = pread(fd, &one, 1, 0)
            close(fd)
        }
        while nowMillis() < job.until - 50 {
            var st = stat()
            if stat(at, &st) == 0, !ReaderFile.isAway(st) { return true }
            usleep(50_000)
        }
        return false
    }

    // MARK: PDF

    /// So many pages are read off their pictures at most.
    private static let mostPictures = 8

    static func pdf(_ file: ReaderFile, _ job: ReadingJob) {
        // Small ones from memory: nothing can pull the file away while it is being read.
        let doc = file.size <= 8 << 20 ? PDFDocument(data: Data(file.start(8 << 20))) : PDFDocument(url: URL(fileURLWithPath: file.path))
        guard let found = doc else { return job.fail(Why.damaged) }
        pdf(found, key: "\(file.path)|\(file.changed)|\(file.size)", job)
    }

    /// key: names this version of the file, for what is remembered of its scanned pages.
    static func pdf(_ doc: PDFDocument, key: String, _ job: ReadingJob) {
        if doc.isLocked, !doc.unlock(withPassword: "") { return job.fail(Why.locked) }
        guard doc.pageCount > 0 else { return job.fail(Why.damaged) }
        let count = doc.pageCount
        job.set(pages: count)

        var pictures: [(page: Int, letters: Int)] = []       // pages whose words are only a picture, and the letters they do have
        for i in 0..<count {
            if job.stop { job.more(); break }
            autoreleasepool {
                guard let page = doc.page(at: i) else { return }
                let text = page.string ?? ""
                let sheet = page.pageRef
                let letters = ReaderText.realLetters(text)
                if !job.looking, letters < 200, pictures.count < mostPictures, letters == 0 || sheet.map({ PDFInside.isPicture($0) }) == true { pictures.append((i, letters)) }
                if letters > 0 { job.add(text, at: i) }
                // What somebody typed into a form or on top of the page isn't part of the page's own text.
                if let typed = sheet.map({ PDFInside.typed(on: $0) }), !typed.isEmpty {
                    let new = typed.filter { !text.contains($0.text) }.map { $0.name.isEmpty ? $0.text : "\($0.name): \($0.text)" }
                    if !new.isEmpty { job.add(new.joined(separator: "\n"), at: i) }
                }
            }
        }
        guard !pictures.isEmpty, !job.stop else { return }
        job.say("Reading the scanned pages")
        let had = job.left
        if pictures.count == mostPictures, count > pictures.count { job.more() }
        // From here on only the reading thread touches the document: PDFKit isn't made for two at once.
        PageEyes.read(pictures.map { p in ("\(key)|\(p.page)", { doc.page(at: p.page)?.pageRef.flatMap(PageEyes.picture) }) }, job) { at, words in
            // The page's own letters stay unless the picture has clearly more (a scanner's stamp is on both).
            let own = pictures[at].letters
            if own == 0 || ReaderText.realLetters(words) > max(own * 2, own + 20) { job.replace(at: pictures[at].page, words) }
        }
        if job.left == had, had == job.limit { job.fail(PageEyes.isGettingReady ? Why.gettingReady : Why.noWordsOnPages) }
    }

    // MARK: Pictures

    static func image(_ file: ReaderFile, _ job: ReadingJob) {
        guard !job.looking else { return job.fail(Why.noWords) }
        guard file.size <= 400 << 20, let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: file.path) as CFURL, nil), CGImageSourceGetCount(source) > 0 else { return job.fail(Why.damaged) }
        look(source, key: "\(file.path)|\(file.changed)|\(file.size)", at: 0, job)
    }

    static func look(_ source: CGImageSource, key: String, at place: Int, _ job: ReadingJob) {
        // A fax or a scanner's TIFF can have many pages; other pictures are one, whatever else is in them.
        let pages = (CGImageSourceGetType(source) as String?) == "public.tiff" ? CGImageSourceGetCount(source) : 1
        var pictures: [(key: String, image: () -> CGImage?)] = []
        for i in 0..<min(pages, mostPictures) {
            let facts = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
            let w = (facts?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0, h = (facts?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            guard w >= 1, h >= 1 else { continue }
            guard w * h <= 200e6 else { return job.fail("That picture is too big to read.") }
            // Turned the way the camera was held. A picture's small print needs more room than a page's.
            let edge = min(max(w, h), PageEyes.edge(w, h, long: 2600))
            pictures.append(("\(key)|\(i)", {
                CGImageSourceCreateThumbnailAtIndex(source, i, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                               kCGImageSourceThumbnailMaxPixelSize: edge, kCGImageSourceShouldCache: false] as CFDictionary)
            }))
        }
        guard !pictures.isEmpty else { return job.fail(Why.damaged) }
        job.set(pages: pages)
        if pages > pictures.count { job.more() }
        job.say(pages > 1 ? "Reading the scanned pages" : "Reading the words in the picture")
        PageEyes.read(pictures, job) { i, words in job.replace(at: place + i, words) }
        if job.left == job.limit { job.fail(PageEyes.isGettingReady ? Why.gettingReady : Why.noWords) }
    }
}

// MARK: - Inside a PDF page

enum PDFInside {
    /// A picture covers the page: more than half a million dots in one of its images.
    static func isPicture(_ page: CGPDFPage) -> Bool {
        guard var dict = page.dictionary else { return false }
        var found: CGPDFDictionaryRef?
        // Pages can share their parent's.
        for _ in 0..<16 where !CGPDFDictionaryGetDictionary(dict, "Resources", &found) {
            var up: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(dict, "Parent", &up), let parent = up else { return false }
            dict = parent
        }
        return found.map { hasImage($0, depth: 0) } ?? false
    }

    private static func hasImage(_ resources: CGPDFDictionaryRef, depth: Int) -> Bool {
        var objects: CGPDFDictionaryRef?
        guard depth < 4, CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let all = objects else { return false }
        var yes = false, looked = 0
        CGPDFDictionaryApplyBlock(all, { _, object, _ in
            looked += 1
            var stream: CGPDFStreamRef?
            guard looked < 200, CGPDFObjectGetValue(object, .stream, &stream), let s = stream, let d = CGPDFStreamGetDictionary(s) else { return looked < 200 }
            var name: UnsafePointer<Int8>?
            guard CGPDFDictionaryGetName(d, "Subtype", &name), let n = name else { return true }
            switch String(cString: n) {
            case "Image":
                var w: CGPDFInteger = 0, h: CGPDFInteger = 0
                if CGPDFDictionaryGetInteger(d, "Width", &w), CGPDFDictionaryGetInteger(d, "Height", &h), w > 0, h > 0, Double(w) * Double(h) > 500_000 { yes = true }
            case "Form":
                var inner: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(d, "Resources", &inner), let r = inner, hasImage(r, depth: depth + 1) { yes = true }
            default: break
            }
            return !yes
        }, nil)
        return yes
    }

    /// The words filled into a form's fields, and notes typed onto the page.
    static func typed(on page: CGPDFPage) -> [(name: String, text: String)] {
        var list: CGPDFArrayRef?
        guard let dict = page.dictionary, CGPDFDictionaryGetArray(dict, "Annots", &list), let notes = list else { return [] }
        var out: [(String, String)] = []
        for i in 0..<min(CGPDFArrayGetCount(notes), 2000) {
            var one: CGPDFDictionaryRef?
            var kind: UnsafePointer<Int8>?
            guard CGPDFArrayGetDictionary(notes, i, &one), let note = one, CGPDFDictionaryGetName(note, "Subtype", &kind), let k = kind else { continue }
            switch String(cString: k) {
            case "Widget":
                guard let value = inherited(note, "V"), !value.isEmpty else { continue }
                // The label a person sees; a field's own name is often "f1_02[0]".
                let label = inherited(note, "TU") ?? inherited(note, "T").flatMap { $0.contains(where: { "[]_#".contains($0) }) ? nil : $0 } ?? ""
                out.append((label, value))
            case "FreeText", "Text":
                if let words = string(note, "Contents"), !words.isEmpty { out.append(("", words)) }
            default: break
            }
        }
        return out
    }

    private static func string(_ d: CGPDFDictionaryRef, _ key: String) -> String? {
        var s: CGPDFStringRef?
        guard CGPDFDictionaryGetString(d, key, &s), let found = s else { return nil }
        return CGPDFStringCopyTextString(found) as String?
    }
    private static func inherited(_ d: CGPDFDictionaryRef, _ key: String) -> String? {
        var at = d
        for _ in 0..<8 {
            if let s = string(at, key) { return s }
            var up: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(at, "Parent", &up), let parent = up else { return nil }
            at = parent
        }
        return nil
    }
}

// MARK: - Reading words off a picture

/// Vision has two readers. The quick one takes 30 ms and is right on clean print; the careful one takes
/// 0.1-0.3 s and reads photos, handwriting and thirty languages. But the first time a new version of an app
/// uses the careful one macOS prepares it for 25 to 110 s, and everything else in Vision waits meanwhile
/// (measured 23 Dec 2026). So the quick one goes first, over all pages, and what it read is what the person
/// gets if the careful one isn't back soon. The careful one carries on, and its result is kept.
enum PageEyes {
    /// How long good quick reading waits for the next page from the careful one: one that is ready takes 0.1-0.3 s.
    private static let patience: Double = 1500
    private static let lane = DispatchSemaphore(value: 1)
    private static let lock = NSLock()
    private static var busySince: Double?
    private static var known: [(key: String, text: String, careful: Bool)] = []

    private static func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    /// The careful reader has been at one picture for longer than it ever takes once it is ready.
    static var isGettingReady: Bool { locked { busySince.map { nowMillis() - $0 > patience } ?? false } }

    private static func remember(_ key: String, _ text: String, careful: Bool) {
        locked {
            if !careful, known.contains(where: { $0.key == key && $0.careful }) { return }
            known.removeAll { $0.key == key }
            known.append((key, text, careful))
            while known.count > 40 || known.reduce(0, { $0 + $1.text.utf8.count }) > 1 << 20 { known.removeFirst() }
        }
    }

    /// Each picture's words as they come, the better reading last. Returns when all are read well enough or the time is up.
    static func read(_ pictures: [(key: String, image: () -> CGImage?)], _ job: ReadingJob, found: @escaping (Int, String) -> Void) {
        let waiting = isGettingReady
        var open: [Int] = []
        for (i, p) in pictures.enumerated() {
            // Read a moment ago; the quick reading will do while there is no better one to be had.
            if let k = locked({ known.last { $0.key == p.key } }), k.careful || waiting { found(i, k.text) } else { open.append(i) }
        }
        guard !open.isEmpty else { return }
        if waiting { job.say("Getting ready to read pictures, which takes a minute the first time") }
        // A little early, so that what is there still gets handed over.
        let end = job.until - min(200, (job.until - nowMillis()) * 0.1)
        let stage = Stage()

        ReaderThread.run {
            var rest: [(at: Int, image: CGImage, way: CGImagePropertyOrientation)] = []
            for i in open {
                guard !stage.isLeft, !job.isFull, let image = autoreleasepool(invoking: { pictures[i].image() }) else { continue }
                var way = CGImagePropertyOrientation.up
                var quick = autoreleasepool { recognise(image, .up, careful: false) }
                if !quick.sure {
                    // Scanned on its side or upside down: the way it reads best.
                    for turn in [CGImagePropertyOrientation.right, .left, .down] where !quick.sure {
                        let t = autoreleasepool { recognise(image, turn, careful: false) }
                        if t.sure { quick = t; way = turn }
                    }
                }
                if quick.sure { remember(pictures[i].key, quick.text, careful: false) }
                stage.put(i, quick.text, sure: quick.sure, careful: false)
                rest.append((i, image, way))
            }
            stage.quickDone()
            for r in rest {
                if stage.isLeft { break }
                // One careful reading at a time in the whole app: they are heavy, and the first can take a minute.
                guard lane.wait(timeout: .now() + max(0, end - nowMillis()) / 1000) == .success else { break }
                locked { busySince = nowMillis() }
                let good = autoreleasepool { recognise(r.image, r.way, careful: true) }
                locked { busySince = nil }
                lane.signal()
                if good.failed { continue }
                remember(pictures[r.at].key, good.text, careful: true)
                stage.put(r.at, good.text, sure: good.sure, careful: true)
            }
            stage.allDone()
        }

        var limit = end
        while true {
            let step = stage.take(until: min(limit, end))
            for n in step.news where n.careful || n.sure { found(n.at, n.text) }
            if step.over || job.stop || nowMillis() >= min(limit, end) { break }
            if step.quickOver, step.anySure, limit == end || !step.news.isEmpty { limit = nowMillis() + patience }
        }
        // The careful reading never came: better the quick one, even where it wasn't sure.
        for n in stage.leave() { found(n.at, n.text) }
    }

    /// Where the reading thread leaves its results for the one that waits.
    private final class Stage {
        struct News { var at: Int, text: String, sure: Bool, careful: Bool }
        private let bell = NSCondition()
        private var fresh: [News] = [], unsure: [Int: News] = [:]
        private var quickOver = false, over = false, left = false, anySure = false

        var isLeft: Bool { bell.lock(); defer { bell.unlock() }; return left }
        func put(_ at: Int, _ text: String, sure: Bool, careful: Bool) {
            bell.lock(); defer { bell.unlock() }
            let n = News(at: at, text: text, sure: sure, careful: careful)
            if careful { unsure[at] = nil } else if sure { anySure = true } else if !text.isEmpty { unsure[at] = n }
            fresh.append(n)
            bell.signal()
        }
        func quickDone() { bell.lock(); quickOver = true; bell.signal(); bell.unlock() }
        func allDone() { bell.lock(); over = true; bell.signal(); bell.unlock() }
        func take(until: Double) -> (news: [News], quickOver: Bool, over: Bool, anySure: Bool) {
            bell.lock(); defer { bell.unlock() }
            if fresh.isEmpty, !over { _ = bell.wait(until: Date(timeIntervalSinceNow: max(0, min(0.5, (until - nowMillis()) / 1000)))) }
            defer { fresh = [] }
            return (fresh, quickOver, over, anySure)
        }
        func leave() -> [News] {
            bell.lock(); defer { bell.unlock() }
            left = true
            return unsure.values.sorted { $0.at < $1.at }
        }
    }

    static func forget() { locked { known = [] } }

    static func warm(_ image: CGImage) -> Bool {
        lane.wait()
        locked { busySince = nowMillis() }
        defer { locked { busySince = nil }; lane.signal() }
        return !recognise(image, .up, careful: true).failed
    }

    private static func recognise(_ image: CGImage, _ way: CGImagePropertyOrientation, careful: Bool) -> (text: String, sure: Bool, failed: Bool) {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = careful ? .accurate : .fast
        request.usesLanguageCorrection = true
        request.recognitionLanguages = languages(careful)
        if #available(macOS 13.0, *), careful { request.automaticallyDetectsLanguage = true }
        do { try VNImageRequestHandler(cgImage: image, orientation: way, options: [:]).perform([request]) } catch { return ("", false, true) }
        let seen: [(CGRect, String, Float)] = ((request.results as [Any]?) ?? []).compactMap {
            guard let o = $0 as? VNRecognizedTextObservation, let best = o.topCandidates(1).first else { return nil }
            return (o.boundingBox, best.string, best.confidence)
        }
        let size = [.left, .right].contains(way) ? (image.height, image.width) : (image.width, image.height)
        let shape = CGFloat(size.0) / CGFloat(max(1, size.1))
        let text = rows(seen.map { (CGRect(x: $0.0.minX * shape, y: $0.0.minY, width: $0.0.width * shape, height: $0.0.height), $0.1) })
        // By letters: a few specks taken for a dot say nothing about the page.
        let all = seen.reduce(0) { $0 + $1.1.count }, clear = seen.reduce(0) { $0 + ($1.2 >= 0.45 ? $1.1.count : 0) }
        return (text, all >= 20 && clear * 10 >= all * 8, false)
    }

    /// The person's own languages first, as far as this reader knows them; English is always one of them.
    private static func languages(_ careful: Bool) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = careful ? .accurate : .fast
        var can: [String] = []
        if #available(macOS 12.0, *) { can = (try? request.supportedRecognitionLanguages()) ?? [] }
        else { can = (try? VNRecognizeTextRequest.supportedRecognitionLanguages(for: request.recognitionLevel, revision: request.revision)) ?? [] }
        var out: [String] = []
        for want in Locale.preferredLanguages + ["en-US"] {
            let base = want.split(separator: "-").first.map(String.init) ?? want
            let hit = can.first { want.hasPrefix($0) } ?? can.first { $0 == base || $0.hasPrefix(base + "-") }
            if let l = hit, !out.contains(l) { out.append(l) }
        }
        return out.isEmpty ? ["en-US"] : out
    }

    /// Words in boxes, back into lines: cells side by side belong to one line, with a tab where there is a gap
    /// ("Total <tab> $55.80"). Not in an article set in columns, where long lines stand next to long lines.
    static func rows(_ seen: [(box: CGRect, text: String)]) -> String {
        struct Row { var cells: [(box: CGRect, text: String)] }
        func beside(_ a: CGRect, _ b: CGRect) -> Bool { abs(a.midY - b.midY) < 0.5 * min(a.height, b.height) && (a.maxX <= b.minX + 0.3 * a.height || b.maxX <= a.minX + 0.3 * b.height) }
        var pairs = 0, long = 0
        if seen.count <= 1500 {
            for i in seen.indices {
                for j in (i + 1)..<max(i + 1, seen.count) where beside(seen[i].box, seen[j].box) {
                    pairs += 1
                    if min(seen[i].text.count, seen[j].text.count) >= 30 { long += 1 }
                }
            }
        }
        let columns = seen.count > 1500 || (long >= 4 && long * 4 >= pairs)
        var rows: [Row] = []
        for s in seen {
            if !columns, let r = rows.lastIndex(where: { row in row.cells.allSatisfy { beside($0.box, s.box) } }) { rows[r].cells.append(s) }
            else { rows.append(Row(cells: [s])) }
        }
        return rows.map { row -> String in
            let cells = row.cells.sorted { $0.box.minX < $1.box.minX }
            var line = "", end: CGFloat?
            for c in cells {
                if let e = end { line += c.box.minX - e > 1.2 * c.box.height ? "\t" : " " }
                line += c.text
                end = c.box.maxX
            }
            return line
        }.joined(separator: "\n")
    }

    // MARK: The picture

    /// The long edge in dots: about `long`, more for a till receipt or a long screenshot, whose print would get too small.
    static func edge(_ w: Double, _ h: Double, long: Double) -> Double {
        let big = max(w, h), small = max(1, min(w, h))
        return min(max(long, 900 * big / small), 9000)
    }

    static func canvas(width: Int, height: Int) -> CGContext? {
        guard width > 0, height > 0, width * height <= 40_000_000,
              let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return c
    }

    static func picture(of page: CGPDFPage) -> CGImage? {
        let box = page.getBoxRect(.cropBox)
        let turned = page.rotationAngle % 180 != 0
        let w = Double(turned ? box.height : box.width), h = Double(turned ? box.width : box.height)
        guard w >= 1, h >= 1, w.isFinite, h.isFinite else { return nil }
        let k = edge(w, h, long: 2000) / max(w, h)
        guard let c = canvas(width: Int(w * k), height: Int(h * k)) else { return nil }
        c.interpolationQuality = .high
        c.scaleBy(x: CGFloat(k), y: CGFloat(k))
        c.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: w, height: h), rotate: 0, preserveAspectRatio: true))
        c.clip(to: box)
        c.drawPDFPage(page)
        return c.makeImage()
    }
}

// MARK: - Text

enum ReaderText {
    /// prose: gaps become one tab. columns: every tab stays, an empty cell is one. code: the space in front of a line stays.
    enum Layout { case prose, columns, code }

    /// For people and for the AI: lines and column gaps stay; runs of spaces and blank lines, invisible
    /// characters and the hyphens a line break needed go.
    static func tidy(_ text: String, _ layout: Layout = .prose) -> String {
        var s = text
        s.makeContiguousUTF8()
        var out: [UInt8] = []
        out.reserveCapacity(s.utf8.count)
        var spaces = 0, tabs = 0, lines = 0
        var joining = false, wasReturn = false
        var last: UInt32 = 0

        func flush() {
            if lines > 0 {
                if !out.isEmpty { out.append(10); if lines > 1 { out.append(10) } }
                if layout == .code { out.append(contentsOf: repeatElement(9, count: min(tabs, 20))); out.append(contentsOf: repeatElement(32, count: min(spaces, 60))) }
                if layout == .columns { out.append(contentsOf: repeatElement(9, count: min(tabs, 200))) }
            } else if tabs > 0 || spaces > 0 {
                if out.isEmpty, layout == .prose { /* nothing in front */ }
                else if tabs > 0 { out.append(contentsOf: repeatElement(9, count: layout == .prose ? 1 : min(tabs, 200))) }
                else if layout == .code { out.append(contentsOf: repeatElement(32, count: min(spaces, 60))) }
                else { out.append(spaces > 2 && layout == .prose ? 9 : 32) }
            }
            spaces = 0; tabs = 0; lines = 0; joining = false
        }
        for u in s.unicodeScalars {
            let v = u.value
            if v > 0x20 && v < 0x7F {
                if spaces | tabs | lines != 0 || joining { flush() }
                out.append(UInt8(v)); last = v; wasReturn = false
                continue
            }
            switch v {
            case 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000: spaces += 1
            case 9: tabs += 1
            case 10, 13, 0x0B, 0x0C, 0x85, 0x2028, 0x2029:
                if v == 10, wasReturn { break }
                // A word broken over two lines at a soft hyphen is one word again.
                if joining { joining = false; spaces = 0; tabs = 0; break }
                lines += 1; spaces = 0; tabs = 0
            case 0xAD, 0xFFFE, 0x02: joining = true
            case 0...0x1F, 0x7F...0x9F, 0x200B, 0x200E, 0x200F, 0x202A...0x202E, 0x2060...0x206F, 0xFEFF, 0xFFFC: break
            case 0x200C, 0x200D: if last >= 0x600 { out.append(contentsOf: Array(String(u).utf8)) }     // part of the writing in Persian, Hindi and emoji
            case 0xFB00...0xFB06:
                if spaces | tabs | lines != 0 || joining { flush() }
                out.append(contentsOf: Array(["ff", "fi", "fl", "ffi", "ffl", "st", "st"][Int(v - 0xFB00)].utf8)); last = v
            default:
                if spaces | tabs | lines != 0 || joining { flush() }
                for b in UTF8.encode(u) ?? UTF8.encodedReplacementCharacter { out.append(b) }
                last = v
            }
            wasReturn = v == 13
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// At most `limit` letters, not in the middle of a word when there is a space nearby.
    static func clip(_ s: String, _ limit: Int) -> String {
        if s.utf8.count <= limit { return s }
        let all = s.unicodeScalars
        guard let end = all.index(all.startIndex, offsetBy: limit, limitedBy: all.endIndex), end < all.endIndex else { return s }
        var cut = end, back = 0
        while cut > all.startIndex, back < 60, !all[cut].properties.isWhitespace { cut = all.index(before: cut); back += 1 }
        if !all[cut].properties.isWhitespace { cut = end }
        return String(all[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Letters and digits that mean something: fonts without a proper table give boxes and private signs instead.
    static func realLetters(_ s: String) -> Int {
        var good = 0, bad = 0
        for u in s.unicodeScalars {
            switch u.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: good += 1
            case 0...0x7F: break
            case 0xFFFD, 0xE000...0xF8FF, 0x80...0x9F: bad += 1
            default: if u.properties.isAlphabetic { good += 1 }
            }
        }
        return bad * 2 > good ? 0 : good
    }

    // MARK: Bytes as text

    /// What the file says about itself, else UTF-8, else the Mac's best guess. nil: these bytes aren't text.
    static func decode(_ bytes: [UInt8], said: String.Encoding? = nil, whole: Bool = true) -> String? {
        if bytes.isEmpty { return "" }
        func wide(_ e: String.Encoding, _ unit: Int, skip: Int) -> String? {
            String(data: Data(bytes[skip...].prefix((bytes.count - skip) / unit * unit)), encoding: e)
        }
        if bytes.starts(with: [0xFF, 0xFE, 0, 0]) { return wide(.utf32LittleEndian, 4, skip: 4) }
        if bytes.starts(with: [0, 0, 0xFE, 0xFF]) { return wide(.utf32BigEndian, 4, skip: 4) }
        if bytes.starts(with: [0xFF, 0xFE]) { return wide(.utf16LittleEndian, 2, skip: 2) ?? half(bytes, big: false) }
        if bytes.starts(with: [0xFE, 0xFF]) { return wide(.utf16BigEndian, 2, skip: 2) ?? half(bytes, big: true) }

        let sample = bytes.prefix(4096)
        var even = 0, odd = 0, odd1 = 0
        for (i, b) in sample.enumerated() {
            if b == 0 { if i & 1 == 0 { even += 1 } else { odd += 1 } }
            else if b < 32, !(9...13).contains(b), b != 27, b != 26, b != 8 { odd1 += 1 }
        }
        let pairs = max(1, sample.count / 2)
        // UTF-16 without its mark: every other byte of Western text is nothing.
        if odd * 10 > pairs * 4, even * 20 < pairs { return readable(wide(.utf16LittleEndian, 2, skip: 0)) }
        if even * 10 > pairs * 4, odd * 20 < pairs { return readable(wide(.utf16BigEndian, 2, skip: 0)) }
        if even + odd > 0 || odd1 * 50 > sample.count { return nil }

        // Writing kept in plain bytes behind an escape sign: only its name gives it away.
        if let s = said, [.iso2022JP].contains(s), let t = String(data: Data(bytes), encoding: s) { return t }
        // A cut in the middle of a letter isn't a mistake.
        var end = bytes.count
        if !whole { var k = 0; while end > 0, k < 4, bytes[end - 1] >= 0x80 { let lead = bytes[end - 1] >= 0xC0; end -= 1; k += 1; if lead { break } } }
        if let t = String(bytes: bytes[..<end], encoding: .utf8) { return t }
        // Mostly UTF-8 with a damaged letter or two stays UTF-8.
        let loose = String(decoding: bytes[..<end], as: UTF8.self)
        var broken = 0, fine = 0
        for u in loose.unicodeScalars where u.value >= 0x80 { if u.value == 0xFFFD { broken += 1 } else { fine += 1 } }
        if fine > broken * 5 { return loose }
        if let s = said, s != .utf8, let t = String(data: Data(bytes), encoding: s) { return t }
        var guess: NSString?
        // The person's language decides between alphabets that would all fit.
        let tried = NSString.stringEncoding(for: Data(bytes.prefix(64 << 10)), encodingOptions: [.likelyLanguageKey: Locale.preferredLanguages.first?.split(separator: "-").first.map(String.init) ?? "en", .allowLossyKey: false],
                                            convertedString: &guess, usedLossyConversion: nil)
        if tried != 0, let t = String(data: Data(bytes), encoding: String.Encoding(rawValue: tried)) { return t }
        return String(data: Data(bytes), encoding: .windowsCP1252) ?? String(data: Data(bytes), encoding: .isoLatin1)
    }

    /// UTF-16 with a broken pair in it (Foundation gives nothing at all).
    private static func half(_ bytes: [UInt8], big: Bool) -> String {
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2)
        var i = 2
        while i + 1 < bytes.count { units.append(big ? UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1]) : UInt16(bytes[i + 1]) << 8 | UInt16(bytes[i])); i += 2 }
        return String(decoding: units, as: UTF16.self)
    }
    private static func readable(_ s: String?) -> String? {
        guard let t = s else { return nil }
        let odd = t.unicodeScalars.prefix(2000).filter { $0.value < 32 && ![9, 10, 11, 12, 13].contains($0.value) }.count
        return odd * 20 > min(2000, t.unicodeScalars.count) ? nil : t
    }

    static func encoding(_ name: String) -> String.Encoding? {
        let clean = name.trimmingCharacters(in: CharacterSet(charactersIn: " \"';\t\r\n"))
        let e = CFStringConvertIANACharSetNameToEncoding(clean as CFString)
        guard !clean.isEmpty, e != kCFStringEncodingInvalidId else { return nil }
        // Pages that say Latin-1 mean Windows' version of it, with its curly quotes.
        if e == CFStringEncoding(CFStringBuiltInEncodings.isoLatin1.rawValue) || e == CFStringEncoding(CFStringBuiltInEncodings.ASCII.rawValue) { return .windowsCP1252 }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(e))
    }

    /// TextEdit writes a file's encoding next to it ("macintosh;0").
    static func saidByFinder(_ path: String) -> String.Encoding? {
        var buffer = [UInt8](repeating: 0, count: 128)
        let n = getxattr(path, "com.apple.TextEncoding", &buffer, buffer.count, 0, 0)
        guard n > 0, n <= buffer.count, let name = String(bytes: buffer[..<n], encoding: .utf8)?.split(separator: ";").first else { return nil }
        return encoding(String(name))
    }
}

// MARK: - Web pages

/// A page's words without its tags. The Mac's own HTML reading needs the main thread and may load what the
/// page points to; this does neither.
enum ReaderHTML {
    static func decode(_ bytes: [UInt8], said: String.Encoding? = nil) -> [UInt8] {
        var named = said
        if named == nil, let head = String(bytes: bytes.prefix(2048).map { $0 < 0x80 ? $0 : 0x3F }, encoding: .ascii)?.lowercased(), let at = head.range(of: "charset=") {
            named = ReaderText.encoding(String(head[at.upperBound...].drop { "\"' ".contains($0) }.prefix { $0.isLetter || $0.isNumber || "-_:".contains($0) }))
        }
        return Array((ReaderText.decode(bytes, said: named, whole: false) ?? "").utf8)
    }

    private static let skipped: Set<String> = ["script", "style", "noscript", "template", "head"]
    private static let blocks: Set<String> = ["p", "div", "br", "tr", "table", "ul", "ol", "dl", "dt", "dd", "h1", "h2", "h3", "h4", "h5", "h6", "section", "article", "header", "footer", "main",
                                              "nav", "aside", "blockquote", "pre", "hr", "form", "figure", "figcaption", "address", "title", "option", "text", "caption", "fieldset", "legend"]
    private static let apart: Set<String> = ["p", "table", "ul", "ol", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "title"]

    /// `limit`: roughly as many bytes as are wanted.
    static func text(_ b: [UInt8], limit: Int = .max) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(min(b.count, 1 << 20))
        var i = 0, pre = 0
        let n = b.count
        func find(_ word: String, from: Int) -> Int? {     // any case, for closing tags and comment ends
            let w = Array(word.utf8)
            var k = from
            while k + w.count <= n {
                if b[k] == w[0], !w.indices.contains(where: { (b[k + $0] | (b[k + $0] >= 65 && b[k + $0] <= 90 ? 32 : 0)) != w[$0] }) { return k }
                k += 1
            }
            return nil
        }
        while i < n, out.count < limit {
            let c = b[i]
            if c == 0x26 { i = entity(b, i, &out); continue }
            guard c == 0x3C, i + 1 < n else {
                // Outside <pre> a line break in the source is only a space.
                if c == 32 || (9...13).contains(c), pre == 0 { if out.last != 32, out.last != 10 { out.append(32) } } else { out.append(c) }
                i += 1
                continue
            }
            let next = b[i + 1]
            if next == 0x21 {          // <!-- -->, <![CDATA[ ]]>, <!doctype>
                if b[i...].starts(with: "<!--".utf8) { i = find("-->", from: i + 4).map { $0 + 3 } ?? n }
                else if b[i...].starts(with: "<![CDATA[".utf8) {
                    let end = find("]]>", from: i + 9) ?? n
                    out.append(contentsOf: b[min(i + 9, end)..<end])
                    i = min(n, end + 3)
                } else { i = close(b, i) }
                continue
            }
            let ending = next == 0x2F
            var k = i + (ending ? 2 : 1)
            let from = k
            while k < n, (b[k] | 32) >= 97 && (b[k] | 32) <= 122 || (48...57).contains(b[k]) || b[k] == 0x3A || b[k] == 0x2D { k += 1 }
            guard k > from, k - from < 40 || next == 0x3F else {
                if next == 0x3F { i = close(b, i) } else { out.append(c); i += 1 }      // "a < b" is text
                continue
            }
            var name = String(decoding: b[from..<k], as: UTF8.self).lowercased()
            if let colon = name.firstIndex(of: ":") { name = String(name[name.index(after: colon)...]) }
            let after = close(b, i)
            i = after
            if !ending, skipped.contains(name), !(after >= 2 && b[after - 2] == 0x2F) {
                // The title is the only thing a page's head says to a reader.
                let end = find("</" + name, from: after) ?? (name == "head" ? after : n)
                if name == "head", let t = find("<title", from: after), t < end, let stop = find("</title", from: t) {
                    var k = close(b, t)
                    while k < stop { if b[k] == 0x26 { k = entity(b, k, &out) } else { out.append(b[k] < 32 ? 32 : b[k]); k += 1 } }
                    out.append(contentsOf: [10, 10])
                }
                i = end
                continue
            }
            if name == "pre" { pre = max(0, pre + (ending ? -1 : 1)) }
            if name == "li", !ending { out.append(contentsOf: Array("\n- ".utf8)) }
            else if name == "td" || name == "th" { if ending { out.append(9) } }
            else if blocks.contains(name), !(name == "br" && ending) {
                out.append(10)
                if apart.contains(name) { out.append(10) }
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Past the tag's end; a > inside quotes doesn't end it.
    private static func close(_ b: [UInt8], _ from: Int) -> Int {
        var k = from + 1, quote: UInt8 = 0
        while k < b.count {
            let c = b[k]
            if quote != 0 { if c == quote { quote = 0 } }
            else if c == 0x3E { return k + 1 }
            else if c == 0x22 || c == 0x27, b[k - 1] == 0x3D { quote = c }
            k += 1
        }
        // A quote that never closes would swallow the page: end at the first > instead.
        return b[from...].firstIndex(of: 0x3E).map { $0 + 1 } ?? b.count
    }

    /// The letter an &entity; stands for, and where reading goes on.
    private static func entity(_ b: [UInt8], _ at: Int, _ out: inout [UInt8]) -> Int {
        var k = at + 1
        while k < b.count, k - at < 12, b[k] != 0x3B, b[k] != 0x26, b[k] != 0x3C, b[k] > 32 { k += 1 }
        let name = String(decoding: b[(at + 1)..<k], as: UTF8.self)
        let done = k < b.count && b[k] == 0x3B ? k + 1 : k
        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let hex = digits.first == "x" || digits.first == "X"
            if let v = UInt32(hex ? digits.dropFirst() : digits, radix: hex ? 16 : 10) {
                // 128-159 are Windows' signs in practice ("&#146;" is an apostrophe).
                if (128...159).contains(v), let s = String(bytes: [UInt8(v)], encoding: .windowsCP1252) { out.append(contentsOf: Array(s.utf8)); return done }
                if let u = Unicode.Scalar(v), v != 0 { out.append(contentsOf: Array(String(u).utf8)); return done }
            }
        } else if done > k, let v = names[name], let u = Unicode.Scalar(v) {
            out.append(contentsOf: Array(String(u).utf8))
            return done
        }
        out.append(0x26)
        return at + 1
    }

    private static let names: [String: UInt32] = {
        // 160...255 have their names in this order.
        let latin = "nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest "
            + "Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig "
            + "agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml"
        var t: [String: UInt32] = ["amp": 38, "lt": 60, "gt": 62, "quot": 34, "apos": 39, "euro": 0x20AC, "hellip": 0x2026, "mdash": 0x2014, "ndash": 0x2013, "lsquo": 0x2018, "rsquo": 0x2019,
                                   "sbquo": 0x201A, "ldquo": 0x201C, "rdquo": 0x201D, "bdquo": 0x201E, "bull": 0x2022, "trade": 0x2122, "ensp": 0x2002, "emsp": 0x2003, "thinsp": 0x2009, "zwnj": 0x200C,
                                   "zwj": 0x200D, "larr": 0x2190, "rarr": 0x2192, "uarr": 0x2191, "darr": 0x2193, "minus": 0x2212, "ne": 0x2260, "le": 0x2264, "ge": 0x2265, "check": 0x2713,
                                   "oelig": 0x153, "OElig": 0x152, "scaron": 0x161, "Scaron": 0x160, "Yuml": 0x178, "lsaquo": 0x2039, "rsaquo": 0x203A, "permil": 0x2030, "dagger": 0x2020, "prime": 0x2032]
        for (i, name) in latin.split(separator: " ").enumerated() { t[String(name)] = UInt32(160 + i) }
        return t
    }()
}

// MARK: - Mail

/// A saved mail: who, to whom, when, about what, then its text and the names of what is attached.
enum ReaderMail {
    static func text(_ bytes: [UInt8], stop: () -> Bool = { false }) -> String {
        var start = 0
        // Mail's own .emlx begins with the message's length on a line of its own.
        if let line = bytes.prefix(24).firstIndex(of: 10), line > 0, bytes[..<line].allSatisfy({ (48...57).contains($0) || $0 == 32 || $0 == 13 }) {
            let count = bytes[..<line].filter { (48...57).contains($0) }.reduce(0) { min(1 << 40, $0 * 10 + Int($1 - 48)) }
            start = line + 1
            if count > 0, start + count < bytes.count { return text(Array(bytes[start..<(start + count)]), stop: stop) }
        }
        var attached: [String] = []
        let mail = Data(bytes[start...])
        let (head, body) = split(mail)
        var out = ["From", "To", "Cc", "Date", "Subject"].compactMap { k in head[k.lowercased()].map { "\(k): \(words($0))" } }.joined(separator: "\n")
        out += "\n\n" + part(head, body, &attached, depth: 0, stop)
        if !attached.isEmpty { out += "\n\nAttached: " + attached.prefix(40).joined(separator: ", ") }
        return out
    }

    private static func split(_ d: Data) -> (head: [String: String], body: Data) {
        // The first empty line ends the headers.
        let crlf = d.range(of: Data([13, 10, 13, 10])), lf = d.range(of: Data([10, 10]))
        let gap = [crlf, lf].compactMap { $0 }.min { $0.lowerBound < $1.lowerBound }
        let top = d[d.startIndex..<(gap?.lowerBound ?? d.endIndex)].prefix(256 << 10)
        let raw = ReaderText.decode([UInt8](top)) ?? String(decoding: top, as: UTF8.self)
        var head: [String: String] = [:], key = ""
        for line in raw.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: true) {
            if let f = line.first, f == " " || f == "\t" { if !key.isEmpty { head[key]? += " " + line.trimmingCharacters(in: .whitespaces) }; continue }
            guard let colon = line.firstIndex(of: ":") else { key = ""; continue }
            key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            // The first of its name counts; a second one belongs to nobody.
            if head[key] == nil { head[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) } else { key = "" }
        }
        return (head, gap.map { d[$0.upperBound...] } ?? Data())
    }

    private static func part(_ head: [String: String], _ body: Data, _ attached: inout [String], depth: Int, _ stop: () -> Bool) -> String {
        guard depth < 8, !stop() else { return "" }
        let kind = head["content-type"] ?? "text/plain"
        let type = kind.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "text/plain"
        let place = head["content-disposition"] ?? ""
        let name = param("filename", place) ?? param("name", kind)
        if type.hasPrefix("multipart/") {
            guard let mark = param("boundary", kind), !mark.isEmpty else { return "" }
            var texts: [(type: String, text: String)] = []
            for piece in pieces(body, mark).prefix(200) {
                let (h, b) = split(piece)
                let t = (h["content-type"] ?? "text/plain").lowercased()
                texts.append((t, part(h, b, &attached, depth: depth + 1, stop)))
            }
            // The same words twice, plain and as a page: the plain ones are enough.
            if type == "multipart/alternative" {
                return (texts.first { $0.type.hasPrefix("text/plain") && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? texts.last { !$0.text.isEmpty })?.text ?? ""
            }
            return texts.map { $0.text }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        if place.lowercased().hasPrefix("attachment") || (name != nil && !type.hasPrefix("text/")) {
            if let n = name { attached.append(words(n)) }
            return ""
        }
        if type == "message/rfc822" {
            let (h, b) = split(body)
            let top = ["From", "Date", "Subject"].compactMap { k in h[k.lowercased()].map { "\(k): \(words($0))" } }.joined(separator: "\n")
            return top + "\n\n" + part(h, b, &attached, depth: depth + 1, stop)
        }
        guard type.hasPrefix("text/") else { return "" }
        let bytes: [UInt8]
        switch (head["content-transfer-encoding"] ?? "").lowercased().trimmingCharacters(in: .whitespaces) {
        case "base64": bytes = [UInt8](Data(base64Encoded: body, options: .ignoreUnknownCharacters) ?? Data())
        case "quoted-printable": bytes = unquote([UInt8](body), header: false)
        default: bytes = [UInt8](body)
        }
        let said = param("charset", kind).flatMap(ReaderText.encoding)
        if type == "text/html" { return ReaderHTML.text(ReaderHTML.decode(bytes, said: said)) }
        return ReaderText.decode(bytes, said: said) ?? ""
    }

    private static func pieces(_ body: Data, _ mark: String) -> [Data] {
        let line = Data(("--" + mark).utf8)
        var out: [Data] = [], from: Data.Index?, at = body.startIndex
        while at < body.endIndex, let r = body.range(of: line, in: at..<body.endIndex) {
            at = r.upperBound
            guard r.lowerBound == body.startIndex || body[r.lowerBound - 1] == 10 else { continue }
            if let f = from, f <= r.lowerBound { out.append(body[f..<r.lowerBound]) }
            if body[r.upperBound...].starts(with: [0x2D, 0x2D]) { return out }
            from = body[r.upperBound...].firstIndex(of: 10).map { $0 + 1 }
        }
        if let f = from, f < body.endIndex { out.append(body[f...]) }
        return out
    }

    private static func param(_ name: String, _ header: String) -> String? {
        // name="value", name=value; long ones come as name*=utf-8''value or in numbered pieces.
        var found: [(Int, String)] = [], coded = false
        for raw in header.split(separator: ";").dropFirst() {
            guard let eq = raw.firstIndex(of: "=") else { continue }
            var key = raw[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = raw[raw.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t\""))
            if key.hasSuffix("*") { coded = true; key.removeLast() }
            if key == name { found.append((0, value)) }
            else if key.hasPrefix(name + "*"), let n = Int(key.dropFirst(name.count + 1)) { found.append((n, value)) }
        }
        guard !found.isEmpty else { return nil }
        let all = found.sorted { $0.0 < $1.0 }.map { $0.1 }.joined()
        guard coded else { return all }
        return (all.components(separatedBy: "''").last ?? all).removingPercentEncoding ?? all
    }

    /// "=?utf-8?Q?Caf=C3=A9?=" in a header, as people see it.
    static func words(_ s: String) -> String {
        guard s.contains("=?") else { return s }
        var out = "", rest = Substring(s), wasCoded = false
        while let a = rest.range(of: "=?") {
            let plain = rest[..<a.lowerBound]
            let bits = rest[a.upperBound...].split(separator: "?", maxSplits: 3, omittingEmptySubsequences: false)
            guard bits.count == 4, bits[3].hasPrefix("=") else { out += rest[..<a.upperBound]; rest = rest[a.upperBound...]; wasCoded = false; continue }
            if !(wasCoded && plain.allSatisfy { $0.isWhitespace }) { out += plain }     // the space between two coded words is only wrapping
            let bytes = bits[1].lowercased() == "b" ? [UInt8](Data(base64Encoded: String(bits[2]), options: .ignoreUnknownCharacters) ?? Data()) : unquote(Array(bits[2].utf8), header: true)
            out += ReaderText.decode(bytes, said: ReaderText.encoding(String(bits[0]))) ?? ""
            rest = bits[3].dropFirst()
            wasCoded = true
        }
        return out + rest
    }

    private static func unquote(_ b: [UInt8], header: Bool) -> [UInt8] {
        func hex(_ c: UInt8) -> UInt8? {
            switch c { case 48...57: return c - 48; case 65...70: return c - 55; case 97...102: return c - 87; default: return nil }
        }
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var i = 0
        while i < b.count {
            if b[i] == 0x3D {
                if i + 2 < b.count, b[i + 1] == 13, b[i + 2] == 10 { i += 3; continue }
                if i + 1 < b.count, b[i + 1] == 10 { i += 2; continue }
                if i + 2 < b.count, let x = hex(b[i + 1]), let y = hex(b[i + 2]) { out.append(x << 4 | y); i += 3; continue }
            }
            out.append(header && b[i] == 0x5F ? 32 : b[i])
            i += 1
        }
        return out
    }
}

// MARK: - RTF

/// RTF read here: the Mac's own reader is as fast on good files, but a damaged one kept it busy without end
/// (measured 23 Dec 2026), and it takes pictures apart that nobody asked for.
enum ReaderRTF {
    private static let skipped: Set<String> = ["fonttbl", "colortbl", "stylesheet", "info", "pict", "fldinst", "listtable", "listoverridetable", "rsidtbl", "generator", "themedata", "colorschememapping",
                                               "datastore", "latentstyles", "xmlnstbl", "objdata", "objclass", "datafield", "filetbl", "revtbl", "template", "nonshppict", "sp", "panose", "mmathPr", "bkmkstart",
                                               "bkmkend", "atnid", "atnauthor", "expandedcolortbl", "pgdsctbl", "pntext", "pnseclvl"]
    /// Starred groups are for programs that know them. These hold words.
    private static let starred: Set<String> = ["shpinst", "shppict", "annotation"]
    private static let signs: [String: UInt32] = ["par": 10, "line": 10, "sect": 10, "page": 10, "row": 10, "nestrow": 10, "cell": 9, "nestcell": 9, "tab": 9, "emdash": 0x2014, "endash": 0x2013, "bullet": 0x2022,
                                                  "lquote": 0x2018, "rquote": 0x2019, "ldblquote": 0x201C, "rdblquote": 0x201D, "emspace": 32, "enspace": 32]

    static func text(_ b: [UInt8], limit: Int) -> String {
        struct State { var skip = false, fallback = 1, font = 0 }
        var out: [UInt8] = [], coded: [UInt8] = []
        var stack: [State] = [], now = State()
        var page = 1252, fonts: [Int: Int] = [:], naming = -1, inFonts = 0
        var star = false, high: UInt32 = 0, drop = 0
        var i = 0
        let n = b.count, most = limit &* 4 &+ 1000

        func flush() {
            guard !coded.isEmpty else { return }
            let cp = fonts[now.font] ?? page
            let e = CFStringConvertWindowsCodepageToEncoding(UInt32(cp))
            let name: String.Encoding = cp == 10000 ? .macOSRoman : e == kCFStringEncodingInvalidId ? .windowsCP1252 : String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(e))
            let s = String(data: Data(coded), encoding: name) ?? String(data: Data(coded), encoding: .isoLatin1) ?? ""
            out.append(contentsOf: Array(s.utf8))
            coded.removeAll(keepingCapacity: true)
        }
        func put(_ v: UInt32) { flush(); if let u = Unicode.Scalar(v) { out.append(contentsOf: Array(String(u).utf8)) } }
        func hex(_ c: UInt8) -> UInt8? { switch c { case 48...57: return c - 48; case 65...70: return c - 55; case 97...102: return c - 87; default: return nil } }

        while i < n, out.count < most {
            let c = b[i]
            switch c {
            case 0x7B:
                flush(); drop = 0; star = false
                guard stack.count < 20_000 else { return String(decoding: out, as: UTF8.self) }
                stack.append(now); i += 1
            case 0x7D:
                flush(); drop = 0; star = false
                now = stack.popLast() ?? State()
                if stack.count < inFonts { inFonts = 0 }
                i += 1
            case 0x5C:
                i += 1
                guard i < n else { break }
                let d = b[i]
                if (d | 32) >= 97 && (d | 32) <= 122 {
                    let from = i
                    while i < n, (b[i] | 32) >= 97 && (b[i] | 32) <= 122, i - from < 40 { i += 1 }
                    let word = String(decoding: b[from..<i], as: UTF8.self)
                    var sign = 1, value: Int?
                    if i < n, b[i] == 0x2D { sign = -1; i += 1 }
                    while i < n, (48...57).contains(b[i]) { value = min(1 << 31, (value ?? 0) * 10 + Int(b[i] - 48)); i += 1 }
                    if i < n, b[i] == 32 { i += 1 }
                    let number = (value ?? 0) * sign
                    if star, !starred.contains(word) { now.skip = true }
                    star = false
                    switch word {
                    case "fonttbl": inFonts = max(1, stack.count); now.skip = true
                    case "f": if inFonts > 0 { naming = number } else { flush(); now.font = number }
                    case "fcharset":
                        // The font says which alphabet its bytes are in.
                        if inFonts > 0, let cp = [0: 0, 2: 0, 77: 10000, 128: 932, 129: 949, 134: 936, 136: 950, 161: 1253, 162: 1254, 163: 1258, 177: 1255, 178: 1256, 186: 1257, 204: 1251, 222: 874, 238: 1250][number], cp > 0 { fonts[naming] = cp }
                    case "ansicpg": if number > 0 { page = number }
                    case "mac": page = 10000
                    case "uc": now.fallback = max(0, min(32, number))
                    case "bin": i = min(n, i + max(0, number))
                    case "u":
                        guard !now.skip else { break }
                        let v = UInt32(truncatingIfNeeded: number < 0 ? number + 65536 : number)
                        if (0xD800..<0xDC00).contains(v) { flush(); high = v }
                        else if (0xDC00..<0xE000).contains(v) { if high != 0 { put(0x10000 + ((high - 0xD800) << 10) + (v - 0xDC00)) }; high = 0 }
                        else { put(v); high = 0 }
                        drop = now.fallback
                    default:
                        if skipped.contains(word) { now.skip = true }
                        else if !now.skip, let v = signs[word] { put(v); drop = 0 }
                    }
                } else {
                    i += 1
                    switch d {
                    case 0x27:
                        guard i + 1 < n, let x = hex(b[i]), let y = hex(b[i + 1]) else { break }
                        i += 2
                        if drop > 0 { drop -= 1 } else if !now.skip { coded.append(x << 4 | y) }
                    case 0x2A: star = true
                    case 0x7E: if !now.skip { put(32) }
                    case 0x5F: if !now.skip { put(0x2D) }
                    case 0x5C, 0x7B, 0x7D: if drop > 0 { drop -= 1 } else if !now.skip { flush(); out.append(d) }
                    case 10, 13: if !now.skip { put(10) }
                    default: break
                    }
                }
            case 10, 13, 0: i += 1
            default:
                if drop > 0 { drop -= 1 }
                else if !now.skip { if c < 0x80 { if !coded.isEmpty { flush() }; out.append(c) } else { coded.append(c) } }
                i += 1
            }
        }
        flush()
        return String(decoding: out, as: UTF8.self)
    }
}
