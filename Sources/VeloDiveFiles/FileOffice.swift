// The text of office files, read without the apps that make them: Word, Excel and PowerPoint (today's
// and the ones before 2007), OpenDocument, EPUB books, Pages, Numbers and Keynote, Outlook's saved mail.
//
// Today's are zip files with XML inside. Only the pieces with words are unpacked, each up to a size that
// can't hurt, and a file that lies about itself (sizes, places, loops) ends in "damaged", never in a crash:
// every number taken from a file is checked before it is used as a place in it.

import Foundation
import Compression
import ImageIO
import PDFKit
import VeloDiveShared

// MARK: - Zip

/// A zip file, read piece by piece from where it lies: a 200 MB presentation costs only its text.
final class ZipBox {
    struct Member { var method: Int, locked: Bool, packed: Int64, size: Int64, at: Int64 }
    private let file: ReaderFile
    private(set) var members: [String: Member] = [:]
    /// In the file's own order.
    private(set) var names: [String] = []

    init?(_ file: ReaderFile) {
        self.file = file
        // The list of contents is at the end, behind a note of up to 64 KB.
        let tailAt = max(0, file.size - 65_557), tail = file.bytes(tailAt, 65_557)
        guard tail.count >= 22, let end = stride(from: tail.count - 22, through: 0, by: -1).first(where: { tail[$0] == 0x50 && tail[$0 + 1] == 0x4B && tail[$0 + 2] == 5 && tail[$0 + 3] == 6 }) else { return nil }
        let size = Int64(tail.u32(end + 12)), said = Int64(tail.u32(end + 16)), endAt = tailAt + Int64(end)
        guard size > 0, size <= 32 << 20, size <= endAt else { return nil }
        // Something may be glued on in front, which moves everything; the list still ends where the end mark begins.
        let at = endAt - size, shift = at - said
        guard shift >= 0 else { return nil }
        let list = file.bytes(at, Int(size))
        var i = 0
        while i + 46 <= list.count, list.u32(i) == 0x0201_4B50, names.count < 65_536 {
            let n = list.u16(i + 28), extra = list.u16(i + 30), note = list.u16(i + 32)
            guard i + 46 + n <= list.count else { break }
            let name = String(decoding: list[(i + 46)..<(i + 46 + n)], as: UTF8.self)
            let m = Member(method: list.u16(i + 10), locked: list.u16(i + 8) & 1 != 0, packed: Int64(list.u32(i + 20)), size: Int64(list.u32(i + 24)), at: Int64(list.u32(i + 42)) + shift)
            if members[name] == nil { names.append(name) }
            members[name] = m
            i += 46 + n + extra + note
        }
        guard !names.isEmpty else { return nil }
    }

    /// A member's bytes, at most so many; whole = there were no more. nil when it isn't there or is broken.
    func read(_ name: String, _ most: Int) -> (bytes: [UInt8], whole: Bool)? {
        guard let m = members[name], !m.locked, most > 0 else { return nil }
        let head = file.bytes(m.at, 30)
        guard head.count == 30, head.u32(0) == 0x0403_4B50 else { return nil }
        let start = m.at + 30 + Int64(head.u16(26)) + Int64(head.u16(28))
        guard start <= file.size, m.packed <= file.size - start else { return nil }
        if m.method == 0 {
            let b = file.bytes(start, Int(min(m.packed, Int64(most))))
            return (b, Int64(b.count) == m.packed)
        }
        return m.method == 8 ? inflate(start, m.packed, most) : nil
    }

    /// Unpacks as it reads. The size the file gives is not believed: `most` is the limit, and what grows more
    /// than any document does (500 times, past 4 MB) is a trap.
    private func inflate(_ start: Int64, _ packed: Int64, _ most: Int) -> (bytes: [UInt8], whole: Bool)? {
        let piece = 64 << 10
        let room = UnsafeMutablePointer<UInt8>.allocate(capacity: piece)
        defer { room.deallocate() }
        var stream = compression_stream(dst_ptr: room, dst_size: 0, src_ptr: UnsafePointer(room), src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(&stream) }
        var out: [UInt8] = [], used: Int64 = 0
        while true {
            let input = file.bytes(start + used, Int(min(Int64(piece), packed - used)))
            used += Int64(input.count)
            let last = input.isEmpty || used >= packed
            let state: compression_status = input.withUnsafeBufferPointer { p in
                stream.src_ptr = p.baseAddress ?? UnsafePointer(room)
                stream.src_size = p.count
                while true {
                    stream.dst_ptr = room
                    stream.dst_size = piece
                    let s = compression_stream_process(&stream, last ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    let made = piece - stream.dst_size
                    out.append(contentsOf: UnsafeBufferPointer(start: room, count: made))
                    if s != COMPRESSION_STATUS_OK || out.count >= most { return s }
                    if stream.src_size == 0, stream.dst_size > 0 { return s }
                    if made == 0, last { return COMPRESSION_STATUS_ERROR }
                }
            }
            if out.count > 4 << 20, Int64(out.count) / 500 > used { return nil }
            if out.count >= most { return (Array(out.prefix(most)), state == COMPRESSION_STATUS_END && out.count == most) }
            if state == COMPRESSION_STATUS_END { return (out, true) }
            // A torn file still gives its first part.
            if state != COMPRESSION_STATUS_OK || last { return out.isEmpty ? nil : (out, false) }
        }
    }
}

extension Array where Element == UInt8 {
    /// Little-endian numbers; past the end they are 0.
    func u16(_ i: Int) -> Int { i >= 0 && i + 2 <= count ? Int(self[i]) | Int(self[i + 1]) << 8 : 0 }
    func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
    func f64(_ i: Int) -> Double { i >= 0 && i + 8 <= count ? Double(bitPattern: UInt64(u32(i)) | UInt64(u32(i + 4)) << 32) : 0 }
}

// MARK: - XML

/// Goes through XML and says where tags begin and end, by their names without the prefix ("w:t" is "t").
/// Nothing outside the file is ever loaded.
final class XMLWalk: NSObject, XMLParserDelegate {
    var start: (String, [String: String]) -> Void = { _, _ in }
    var end: (String) -> Void = { _ in }
    var letters: (String) -> Void = { _ in }
    var stop: () -> Bool = { false }
    private var count = 0

    /// false: ended early, by `stop` or because the XML is broken or cut off there.
    @discardableResult
    func run(_ bytes: [UInt8]) -> Bool {
        // Office files have no use for entities of their own, and those can be made to grow without end.
        if bytes.prefix(8192).place(of: "<!ENTITY") != nil { return false }
        let parser = XMLParser(data: Data(bytes))
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = self
        return parser.parse()
    }
    private func plain(_ name: String) -> String {
        guard let colon = name.utf8.firstIndex(of: 0x3A) else { return name }
        return String(name[name.index(after: colon)...])
    }
    private func check(_ parser: XMLParser) {
        count += 1
        if count & 63 == 0, stop() { parser.abortParsing() }
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        start(plain(name), attributes)
        check(parser)
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { end(plain(name)) }
    func parser(_ parser: XMLParser, foundCharacters s: String) { letters(s) }
    func parser(_ parser: XMLParser, foundCDATA block: Data) { letters(String(decoding: block, as: UTF8.self)) }
}

extension Dictionary where Key == String, Value == String {
    /// An attribute whatever its prefix ("r:id", "w:val").
    func named(_ name: String) -> String? { self[name] ?? first { $0.key.hasSuffix(":" + name) }?.value }
}

extension Collection where Element == UInt8 {
    /// Where these letters begin.
    func place(of word: String) -> Index? {
        let w = Array(word.utf8)
        guard let first = w.first else { return nil }
        var i = startIndex
        while let hit = self[i...].firstIndex(of: first) {
            if self[hit...].starts(with: w) { return hit }
            i = index(after: hit)
        }
        return nil
    }
}

// MARK: - Which kind of office file

enum OfficeText {
    /// Unpacked XML of one piece at most.
    private static func most(_ job: ReadingJob) -> Int { min(job.looking ? 24 << 20 : 48 << 20, max(4 << 20, job.limit * 400)) }
    /// Letters collected before tidying: enough, but not the whole of a huge file.
    private static func enough(_ job: ReadingJob) -> Int { job.limit * 4 + 2000 }

    static func zipped(_ file: ReaderFile, ending: String, kind: FileKind, _ job: ReadingJob) {
        guard let zip = ZipBox(file) else { return job.fail(Why.damaged) }
        if zip.members.values.contains(where: { $0.locked }), zip.members["[Content_Types].xml"]?.locked != false, zip.members["mimetype"] == nil { return job.fail(Why.locked) }
        if zip.members["_rels/.rels"] != nil || zip.members["[Content_Types].xml"] != nil {
            let main = links(zip, of: "").first { $0.type.hasSuffix("/officeDocument") }?.to
                ?? ["word/document.xml", "xl/workbook.xml", "ppt/presentation.xml"].first { zip.members[$0] != nil } ?? ""
            guard zip.members[main] != nil else { return job.fail(Why.damaged) }
            if main.hasSuffix(".bin") { return job.fail("That is Excel's own packed format, which can't be read here.") }
            if main.hasPrefix("xl/") { return sheets(zip, main, job) }
            if main.hasPrefix("ppt/") { return slides(zip, main, job) }
            return word(zip, main, job)
        }
        let mime = zip.read("mimetype", 200).map { String(decoding: $0.bytes, as: UTF8.self) } ?? ""
        if mime.hasPrefix("application/epub") || zip.members["META-INF/container.xml"] != nil && zip.members["content.xml"] == nil { return book(zip, job) }
        if mime.contains("opendocument") || zip.members["content.xml"] != nil { return open(zip, sheet: mime.contains("spreadsheet") || ending == "ods", job) }
        if apple(zip, key: "\(file.path)|\(file.changed)|\(file.size)", job) { return }
        job.fail(kind.hasWords ? Why.damaged : Why.packed)
    }

    // MARK: Pieces that point to other pieces

    private struct Link { var id: String, type: String, to: String }

    /// What a piece points to, with whole paths inside the zip.
    private static func links(_ zip: ZipBox, of part: String) -> [Link] {
        let folder = (part as NSString).deletingLastPathComponent
        let name = (folder.isEmpty ? "" : folder + "/") + "_rels/" + (part as NSString).lastPathComponent + ".rels"
        guard let data = zip.read(name, 4 << 20) else { return [] }
        var out: [Link] = []
        let walk = XMLWalk()
        walk.start = { tag, a in
            guard tag == "Relationship", a["TargetMode"] != "External", let id = a["Id"], let to = a["Target"] else { return }
            out.append(Link(id: id, type: a["Type"] ?? "", to: path(to, from: folder)))
        }
        walk.run(data.bytes)
        return out
    }

    private static func path(_ to: String, from folder: String) -> String {
        var parts = to.hasPrefix("/") ? [] : folder.split(separator: "/")
        for p in to.split(separator: "/") {
            if p == ".." { _ = parts.popLast() } else if p != "." { parts.append(p) }
        }
        return parts.joined(separator: "/")
    }

    // MARK: Word

    private static func word(_ zip: ZipBox, _ main: String, _ job: ReadingJob) {
        let all = links(zip, of: main)
        // A letterhead is often only in the header; the first page's and the other pages' are mostly the same.
        var said: Set<String> = []
        func around(_ type: String, at place: Int) {
            for l in all.filter({ $0.type.hasSuffix("/" + type) }).prefix(12) where !job.stop {
                let text = ReaderText.tidy(wordPiece(zip, l.to, job) ?? "")
                if !text.isEmpty, said.insert(text).inserted { job.add(text, at: place) }
            }
        }
        around("header", at: 0)
        guard let body = wordPiece(zip, main, job) else { return job.fail(Why.damaged) }
        job.add(body, at: 1)
        around("footnotes", at: 2); around("endnotes", at: 3); around("footer", at: 4)
    }

    private static func wordPiece(_ zip: ZipBox, _ name: String, _ job: ReadingJob) -> String? {
        guard let data = zip.read(name, most(job)) else { return nil }
        var out = "", inText = false, skip = 0, cells = 0
        let full = enough(job)
        let walk = XMLWalk()
        walk.stop = { job.stop || out.utf8.count > full }
        walk.start = { tag, a in
            switch tag {
            case "Fallback": skip += 1          // the same box again, for old programs
            case "t": inText = true
            case "tab": if a.isEmpty { out += "\t" }     // with attributes it is only a ruler mark
            case "br", "cr": out += "\n"
            case "noBreakHyphen": out += "-"
            case "tc": cells += 1
            default: break
            }
        }
        walk.end = { tag in
            switch tag {
            case "Fallback": skip = max(0, skip - 1)
            case "t": inText = false
            case "p": out += cells > 0 ? " " : "\n"
            case "tc": cells = max(0, cells - 1); out += "\t"
            case "tr": out += "\n"
            default: break
            }
        }
        walk.letters = { if inText, skip == 0 { out += $0 } }
        if !walk.run(data.bytes) || !data.whole { job.more() }
        return out
    }

    // MARK: Excel

    /// How a cell shows its number.
    struct Look {
        var date = false, time = false, percent = false, thousands = false, decimals: Int?, zeros = 0, before = "", after = ""

        /// From the cell format's code: "#,##0.00 [$€-407]", "dd/mm/yyyy", "0.0%".
        init(code: String) {
            var digits = false, point = false, hasM = false, count = 0
            let c = Array(code)
            var i = 0
            func literal(_ s: String) { if !digits { before += s } else { after += s } }
            scan: while i < c.count {
                switch c[i] {
                case ";": break scan
                case "\"":
                    let end = c[(i + 1)...].firstIndex(of: "\"") ?? c.count
                    literal(String(c[(i + 1)..<end])); i = end
                case "\\": if i + 1 < c.count { literal(String(c[i + 1])) }; i += 1
                case "_", "*": i += 1
                case "[":
                    let end = c[i...].firstIndex(of: "]") ?? c.count
                    let inside = String(c[(i + 1)..<max(i + 1, end)])
                    if inside.hasPrefix("$") { literal(String(inside.dropFirst().prefix { $0 != "-" })) }
                    else if ["h", "hh", "m", "mm", "s", "ss"].contains(inside.lowercased()) { time = true }
                    i = end
                case "0", "#", "?": digits = true; if point { count += 1 } else if c[i] == "0" { zeros += 1 }
                case ".": if digits { point = true }
                case ",": if digits, !point { thousands = true }
                case "%": percent = true
                case "y", "Y", "d", "D": if !code.hasPrefix("General") { date = true }
                case "h", "H", "s", "S": time = true
                case "m", "M": hasM = true
                case "$", "€", "£", "¥", "₹", " ", "(", ")", "-", "+", "/", ":": if !["(", ")", "+", "/", ":"].contains(c[i]) { literal(String(c[i])) }
                case "E", "e": if digits { point = false; decimals = nil; count = 0; digits = false; zeros = 0; return }     // powers of ten: shown plainly
                default: break
                }
                i += 1
            }
            if hasM, !time { date = true }
            if digits { decimals = count }
            if before.count > 8 || date || time { before = "" }
            if after.count > 8 || date || time { after = "" }
        }

        func show(_ v: Double, from1904: Bool) -> String {
            guard v.isFinite else { return "" }
            if date || time, v >= 0, v < 2_958_466 {
                let day = Int(v.rounded(.down)), seconds = Int(((v - Double(day)) * 86400).rounded())
                let clock = String(format: "%02d:%02d", (date ? 0 : day * 24) + seconds / 3600, seconds / 60 % 60) + (seconds % 60 == 0 ? "" : String(format: ":%02d", seconds % 60))
                if !date { return clock }
                // Excel thinks 1900 had a 29 February: days before March 1900 are one further on.
                let d = OfficeText.day(day + (from1904 ? 1462 : day < 60 ? 1 : 0))
                return time && seconds > 0 ? d + " " + clock : d
            }
            guard let places = decimals else { return percent ? Self.plain(v * 100) + "%" : Self.plain(v) }
            var s = String(format: "%.\(min(places, 10))f", abs(percent ? v * 100 : v))
            var whole = String(s.prefix { $0 != "." })
            if whole.count < min(zeros, 20) { whole = String(repeating: "0", count: min(zeros, 20) - whole.count) + whole }
            if thousands {
                var grouped = ""
                for (k, ch) in whole.enumerated() { if k > 0, (whole.count - k) % 3 == 0 { grouped += "," }; grouped.append(ch) }
                whole = grouped
            }
            s = whole + s.drop { $0 != "." }
            return (v < 0 && s.contains(where: { "123456789".contains($0) }) ? "-" : "") + before + s + (percent ? "%" : "") + after
        }

        /// As a person would write it: 0.3, not 0.30000000000000004; 1207, not 1207.0.
        static func plain(_ v: Double) -> String {
            if v == v.rounded(), abs(v) < 1e15 { return String(Int64(v)) }
            return String(format: "%.15g", v)
        }
    }

    /// Excel's day number as 2026-11-24. Day 0 is 1899-12-30.
    static func day(_ serial: Int) -> String {
        // Days since 1 March of year 0, in the 400-year pattern of the calendar.
        let z = serial - 25_569 + 719_468, era = (z >= 0 ? z : z - 146_096) / 146_097, doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365, doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153
        let month = mp < 10 ? mp + 3 : mp - 9
        return String(format: "%04d-%02d-%02d", yoe + era * 400 + (month <= 2 ? 1 : 0), month, doy - (153 * mp + 2) / 5 + 1)
    }

    /// The formats that have a number and no code in the file.
    static func builtIn(_ id: Int) -> String? {
        switch id {
        case 1: return "0"
        case 2: return "0.00"
        case 3: return "#,##0"
        case 4: return "#,##0.00"
        case 5...8, 41...44: return id == 5 || id == 6 || id == 41 || id == 42 ? "#,##0" : "#,##0.00"
        case 9: return "0%"
        case 10: return "0.00%"
        case 14...17, 27...31, 34...36, 50...54, 57, 58: return "yyyy-mm-dd"
        case 18...21, 32, 33, 45...47, 55, 56: return "hh:mm"
        case 22: return "yyyy-mm-dd hh:mm"
        default: return nil
        }
    }

    private enum Cell { case text(String), shared(Int) }

    private static func sheets(_ zip: ZipBox, _ main: String, _ job: ReadingJob) {
        guard let book = zip.read(main, 8 << 20) else { return job.fail(Why.damaged) }
        let all = links(zip, of: main)
        var list: [(name: String, part: String)] = [], from1904 = false
        let walk = XMLWalk()
        walk.start = { tag, a in
            if tag == "workbookPr" { from1904 = ["1", "true"].contains(a["date1904"] ?? "") }
            if tag == "sheet", let id = a.named("id"), a["state"] != "veryHidden", let part = all.first(where: { $0.id == id })?.to { list.append((a["name"] ?? "", part)) }
        }
        walk.run(book.bytes)

        // Which styles show dates, money, percent.
        var codes: [Int: String] = [:], looks: [Look?] = [], inCells = false
        if let part = all.first(where: { $0.type.hasSuffix("/styles") })?.to, let data = zip.read(part, 16 << 20) {
            let w = XMLWalk()
            w.start = { tag, a in
                if tag == "numFmt", let id = a["numFmtId"].flatMap({ Int($0) }) { codes[id] = a["formatCode"] }
                if tag == "cellXfs" { inCells = true }
                if tag == "xf", inCells, looks.count < 70_000 {
                    let id = a["numFmtId"].flatMap { Int($0) } ?? 0
                    looks.append((codes[id] ?? builtIn(id)).flatMap { $0 == "General" || $0 == "@" ? nil : Look(code: $0) })
                }
            }
            w.end = { if $0 == "cellXfs" { inCells = false } }
            w.run(data.bytes)
        }

        // The rows first, then only the shared words that those rows use.
        let full = enough(job) / 2
        var pages: [[[(column: Int, cell: Cell)]]] = [], wanted: Set<Int> = [], size = 0
        for sheet in list.prefix(400) {
            if size > full || job.stop { job.more(); break }
            autoreleasepool {
                var rows: [[(column: Int, cell: Cell)]] = [], row: [(column: Int, cell: Cell)] = []
                var type = "", style = 0, column = 0, value = "", taking = false, phonetic = false
                let w = XMLWalk()
                w.stop = { job.stop || size > full }
                w.start = { tag, a in
                    switch tag {
                    case "row": row = []; column = 0
                    case "c":
                        type = a["t"] ?? "n"; style = a["s"].flatMap { Int($0) } ?? 0; value = ""
                        column = a["r"].flatMap(Self.column) ?? column + 1
                    case "v", "t": taking = !phonetic
                    case "rPh": phonetic = true
                    default: break
                    }
                }
                w.letters = { if taking { value += $0 } }
                w.end = { tag in
                    switch tag {
                    case "v", "t": taking = false
                    case "rPh": phonetic = false
                    case "c":
                        guard !value.isEmpty else { return }
                        var cell = Cell.text(value)
                        switch type {
                        case "s": if let k = Int(value), k >= 0 { wanted.insert(k); cell = .shared(k); size += 4 }
                        case "b": cell = .text(value == "1" ? "TRUE" : "FALSE")
                        case "n": if let v = Double(value) { cell = .text((looks.indices.contains(style) ? looks[style] : nil)?.show(v, from1904: from1904) ?? Look.plain(v)) }
                        default: break
                        }
                        if case .text(let s) = cell { size += s.utf8.count + 1 }
                        row.append((column, cell))
                    case "row": if !row.isEmpty { rows.append(row) }
                    default: break
                    }
                }
                guard let data = zip.read(sheet.part, most(job)) else { pages.append([]); return }
                if !w.run(data.bytes) || !data.whole { job.more() }
                pages.append(rows)
            }
        }

        var words: [Int: String] = [:]
        if let highest = wanted.max(), let part = all.first(where: { $0.type.hasSuffix("/sharedStrings") })?.to, let data = zip.read(part, job.looking ? 24 << 20 : 48 << 20) {
            var at = -1, text = "", taking = false, phonetic = false
            let w = XMLWalk()
            w.stop = { at > highest || job.stop }
            w.start = { tag, _ in
                switch tag {
                case "si": at += 1; text = ""
                case "t": taking = !phonetic && wanted.contains(at)
                case "rPh": phonetic = true
                default: break
                }
            }
            w.letters = { if taking { text += $0 } }
            w.end = { tag in
                switch tag {
                case "t": taking = false
                case "rPh": phonetic = false
                case "si": if wanted.contains(at) { words[at] = text }
                default: break
                }
            }
            w.run(data.bytes)
        }
        for (i, rows) in pages.enumerated() where !rows.isEmpty && !job.isFull {
            job.add("Sheet: \(list[i].name)\n" + table(rows.map { row in
                row.map { c -> (Int, String) in
                    switch c.cell { case .text(let s): return (c.column, s); case .shared(let k): return (c.column, words[k] ?? "") }
                }
            }), as: .columns, at: i)
        }
        // Words in boxes on top of the cells: a company's name and address, often.
        for name in zip.names where name.hasPrefix("xl/drawings/drawing") && name.hasSuffix(".xml") {
            if job.stop { break }
            if let data = zip.read(name, 4 << 20) { job.add(drawn(data.bytes, job).text, at: 1000) }
        }
    }

    /// "BC12" is column 55.
    static func column(_ cell: String) -> Int? {
        var n = 0
        for b in cell.utf8 { guard b >= 65, b <= 90, n < 20_000 else { break }; n = n * 26 + Int(b) - 64 }
        return n > 0 ? n : nil
    }

    /// Rows as lines, cells apart by tabs; empty cells in between keep the columns in line.
    private static func table(_ rows: [[(Int, String)]]) -> String {
        rows.map { row in
            var line = "", at = 1
            for (column, text) in row {
                if column > at { line += String(repeating: "\t", count: min(column - at, 40)); at = column }
                line += text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
            }
            return line
        }.joined(separator: "\n")
    }

    // MARK: PowerPoint

    private static func slides(_ zip: ZipBox, _ main: String, _ job: ReadingJob) {
        guard let deck = zip.read(main, 8 << 20) else { return job.fail(Why.damaged) }
        let all = links(zip, of: main)
        var order: [String] = []
        let walk = XMLWalk()
        walk.start = { tag, a in if tag == "sldId", let id = a.first(where: { $0.key.hasSuffix(":id") })?.value, let to = all.first(where: { $0.id == id })?.to { order.append(to) } }
        walk.run(deck.bytes)
        job.set(pages: order.count)
        for (i, slide) in order.enumerated() {
            if job.stop { job.more(); break }
            autoreleasepool {
                guard let data = zip.read(slide, 16 << 20) else { return }
                let own = drawn(data.bytes, job)
                var text = own.text
                for l in links(zip, of: slide) where l.type.hasSuffix("/diagramData") || l.type.hasSuffix("/notesSlide") {
                    guard let more = zip.read(l.to, 8 << 20) else { continue }
                    let words = ReaderText.tidy(drawn(more.bytes, job).text)
                    if !words.isEmpty { text += (l.type.hasSuffix("/notesSlide") ? "\nNotes: " : "\n") + words }
                }
                if ReaderText.realLetters(text) > 0 { job.add("Slide \(i + 1)\n" + text, at: i) }
            }
        }
    }

    /// The words in Microsoft's drawings: slides, notes, boxes on a sheet.
    private static func drawn(_ bytes: [UInt8], _ job: ReadingJob) -> (text: String, whole: Bool) {
        var out = "", inText = false, field = false, skip = 0, cells = 0
        let full = enough(job)
        let walk = XMLWalk()
        walk.stop = { job.stop || out.utf8.count > full }
        walk.start = { tag, a in
            switch tag {
            case "t": inText = true
            case "fld": field = a["type"] == "slidenum"
            case "Fallback": skip += 1
            case "br": out += "\n"
            case "tab": if a.isEmpty { out += "\t" }
            case "tc": cells += 1
            default: break
            }
        }
        walk.end = { tag in
            switch tag {
            case "t": inText = false
            case "fld": field = false
            case "Fallback": skip = max(0, skip - 1)
            case "p": out += cells > 0 ? " " : "\n"
            case "tc": cells = max(0, cells - 1); out += "\t"
            case "tr": out += "\n"
            default: break
            }
        }
        walk.letters = { if inText, !field, skip == 0 { out += $0 } }
        let whole = walk.run(bytes)
        return (out, whole)
    }

    // MARK: OpenDocument

    private static func open(_ zip: ZipBox, sheet: Bool, _ job: ReadingJob) {
        // A locked one says so in its list; its pieces look like broken ones.
        if let list = zip.read("META-INF/manifest.xml", 1 << 20), list.bytes.place(of: "encryption-data") != nil { return job.fail(Why.locked) }
        guard let data = zip.read("content.xml", most(job)) else { return job.fail(Why.damaged) }
        // A letter's head and foot are kept with the styles.
        if !sheet, let styles = zip.read("styles.xml", 8 << 20) {
            job.add(openPiece(styles.bytes, only: ["header", "header-first"], job).text, at: 0)
            job.add(openPiece(styles.bytes, only: ["footer", "footer-first"], job).text, at: 2)
        }
        let body = openPiece(data.bytes, only: [], job)
        if !body.whole || !data.whole { job.more() }
        job.set(pages: body.pages)
        job.add(body.text, as: sheet ? .columns : .prose, at: 1)
    }

    private static func openPiece(_ bytes: [UInt8], only: Set<String>, _ job: ReadingJob) -> (text: String, whole: Bool, pages: Int) {
        var out = "", cell = "", depth = 0, cells = 0, times = 1, skip = 0, wanted = only.isEmpty ? 1 : 0, pages = 0
        let full = enough(job)
        func put(_ s: String) { if cells > 0 { cell += s } else { out += s } }
        let walk = XMLWalk()
        walk.stop = { job.stop || out.utf8.count > full }
        walk.start = { tag, a in
            if only.contains(tag) { wanted += 1 }
            switch tag {
            case "p", "h": depth += 1
            case "tab": put("\t")
            case "s": put(String(repeating: " ", count: min(200, max(1, a.named("c").flatMap { Int($0) } ?? 1))))
            case "line-break": put(cells > 0 ? " " : "\n")
            case "tracked-changes", "annotation", "forms": skip += 1
            case "table": if only.isEmpty, skip == 0, cells == 0, let n = a.named("name") { out += "\nSheet: \(n)\n" }
            case "page": if only.isEmpty { pages += 1; out += "\nSlide \(pages)\n" }
            case "notes": out += "\nNotes: "
            case "table-cell", "covered-table-cell": cells += 1; if cells == 1 { cell = ""; times = min(60, max(1, a.named("number-columns-repeated").flatMap { Int($0) } ?? 1)) }
            default: break
            }
        }
        walk.end = { tag in
            if only.contains(tag) { wanted = max(0, wanted - 1) }
            switch tag {
            case "p", "h": depth = max(0, depth - 1); if wanted > 0 { put(cells > 0 ? " " : "\n") }
            case "tracked-changes", "annotation", "forms": skip = max(0, skip - 1)
            case "table-cell", "covered-table-cell":
                cells = max(0, cells - 1)
                if cells == 0 { let c = cell.trimmingCharacters(in: .whitespaces); for _ in 0..<times { out += c + "\t" }; cell = "" }
            case "table-row": if cells == 0 { out += "\n" }
            default: break
            }
        }
        walk.letters = { if depth > 0, skip == 0, wanted > 0 { put($0) } }
        let whole = walk.run(bytes)
        return (out, whole, pages)
    }

    // MARK: Books

    private static func book(_ zip: ZipBox, _ job: ReadingJob) {
        var root = ""
        let box = XMLWalk()
        box.start = { tag, a in if tag == "rootfile", root.isEmpty { root = a["full-path"] ?? "" } }
        if let c = zip.read("META-INF/container.xml", 1 << 20) { box.run(c.bytes) }
        guard let list = zip.read(root, 8 << 20) else { return job.fail(Why.damaged) }
        var parts: [String: String] = [:], order: [String] = []
        let walk = XMLWalk()
        walk.start = { tag, a in
            if tag == "item", let id = a["id"], let to = a["href"] { parts[id] = to }
            if tag == "itemref", let id = a["idref"] { order.append(id) }
        }
        walk.run(list.bytes)
        let folder = (root as NSString).deletingLastPathComponent
        for (i, id) in order.enumerated() {
            if job.stop { job.more(); break }
            autoreleasepool {
                guard let to = parts[id], let page = zip.read(path(to.removingPercentEncoding ?? to, from: folder), 8 << 20) else { return }
                job.add(ReaderHTML.text(ReaderHTML.decode(page.bytes), limit: job.limit * 4), at: i)
            }
        }
        if job.left == job.limit { job.fail(zip.members["META-INF/encryption.xml"] != nil ? "It is protected, so only the app it was bought for can read it." : Why.noText) }
    }

    // MARK: Pages, Numbers, Keynote

    /// false: this isn't one of them.
    private static func apple(_ zip: ZipBox, key: String, _ job: ReadingJob) -> Bool {
        guard zip.names.contains(where: { $0.hasSuffix(".iwa") || $0.hasPrefix("QuickLook/") || $0 == "index.apxl" }) || zip.members["index.xml"] != nil else { return false }
        if zip.names.contains(where: { $0.hasPrefix(".iwp") }) { job.fail(Why.locked); return true }
        appleParts(names: zip.names, key: key, job) { zip.read($0, 48 << 20)?.bytes }
        return true
    }

    static func appleFolder(_ path: String, _ job: ReadingJob) {
        // The words are in a zip inside the folder, the previews next to it.
        let inner = ReaderFile.open(path + "/Index.zip").file
        let zip = inner.flatMap(ZipBox.init)
        if access(path + "/.iwpv2", F_OK) == 0 { return job.fail(Why.locked) }
        appleParts(names: (zip?.names ?? []) + ["QuickLook/Preview.pdf", "preview.jpg", "QuickLook/Thumbnail.jpg"], key: "\(path)|\(inner?.changed ?? 0)", job) { name in
            if let b = zip?.read(name, 48 << 20)?.bytes { return b }
            return ReaderFile.open(path + "/" + name).file?.start(48 << 20)
        }
    }

    private static func appleParts(names: [String], key: String, _ job: ReadingJob, _ read: (String) -> [UInt8]?) {
        if names.contains("QuickLook/Preview.pdf"), let b = read("QuickLook/Preview.pdf"), let doc = PDFDocument(data: Data(b)) {
            FileOpener.pdf(doc, key: key, job)
            if job.left < job.limit { return }
        }
        // The body first, then slides in the order they were made, then the rest; tables after all of it.
        let pieces = names.filter { $0.hasSuffix(".iwa") && !["TemplateSlide", "MasterSlide", "Stylesheet", "Metadata"].contains(where: $0.contains) }
        func rank(_ n: String) -> Int { n.contains("Document") ? 0 : n.contains("Slide") ? 1 : 2 }
        let box = AppleOffice(pieces.sorted { (rank($0), $0.count, $0) < (rank($1), $1.count, $1) }, stop: { nowMillis() >= job.until }, read)
        let tables = box.tables(stop: { job.stop })
        var said: Set<String> = []
        for t in box.texts() where said.insert(t).inserted {
            if job.stop { job.more(); break }
            job.add(t, at: 0)
        }
        for t in tables { job.add(t, as: .columns, at: 1) }
        guard !job.looking, job.left == job.limit else { return }
        for name in ["preview.jpg", "QuickLook/Thumbnail.jpg", "preview-web.jpg"] where names.contains(name) {
            guard let b = read(name), let source = CGImageSourceCreateWithData(Data(b) as CFData, nil), CGImageSourceGetCount(source) > 0 else { continue }
            FileOpener.look(source, key: key, at: 2, job)
            return
        }
    }

    // MARK: Before 2007

    static func old(_ file: ReaderFile, _ job: ReadingJob) {
        guard let box = OldBox(file) else { return job.fail(Why.damaged) }
        // Today's files with a password are wrapped up like this.
        if box.streams["EncryptedPackage"] != nil || box.streams["EncryptedSummary"] != nil { return job.fail(Why.locked) }
        if let head = box.read("WordDocument", 64) {
            if head.u16(10) & 0x100 != 0 { return job.fail(Why.locked) }
            guard let text = oldWord(box, job) else { return doc(file, job) }
            return job.add(text)
        }
        let most = job.looking ? 12 << 20 : 48 << 20
        if let book = box.read("Workbook", most) ?? box.read("Book", most) { return OldExcel.read(book, job) }
        if let show = box.read("PowerPoint Document", most) { return job.add(oldSlides(show)) }
        if let subject = box.words("0037") {
            // A mail saved from Outlook.
            let top = [("From", "0C1A"), ("To", "0E04"), ("Cc", "0E03")].compactMap { n, id in box.words(id).flatMap { $0.isEmpty ? nil : "\(n): \($0)" } } + ["Subject: " + subject]
            return job.add(top.joined(separator: "\n") + "\n\n" + (box.words("1000") ?? ""))
        }
        job.fail(Why.noText)
    }

    /// Word 97 to 2003: the text lies in pieces, and a list says where each begins and whether its letters take one byte or two.
    /// nil: older than that, or not as it should be.
    private static func oldWord(_ box: OldBox, _ job: ReadingJob) -> String? {
        let most = job.looking ? 12 << 20 : 48 << 20
        guard let b = box.read("WordDocument", most), b.u16(0) == 0xA5EC, b.u16(2) >= 0xC1,
              let list = box.read(b.u16(10) & 0x200 != 0 ? "1Table" : "0Table", most) else { return nil }
        var i = b.u32(0x1A2)
        let end = i + b.u32(0x1A6)
        guard end <= list.count, i < end else { return nil }
        while i < end, list[i] == 1 { i += 3 + list.u16(i + 1) }        // how some of it looks
        guard i + 5 < end, list[i] == 2 else { return nil }
        let count = (list.u32(i + 1) - 4) / 12, from = i + 5
        guard count > 0, from + count * 12 + 4 <= end else { return nil }
        var out = "", fields: [Bool] = []       // open fields; true: still in the part that only Word reads
        let full = enough(job)
        for k in 0..<count {
            if job.stop || out.utf8.count > full { job.more(); break }
            let letters = list.u32(from + k * 4 + 4) - list.u32(from + k * 4), place = list.u32(from + (count + 1) * 4 + k * 8 + 2)
            guard letters > 0 else { continue }
            let narrow = place & 0x4000_0000 != 0, at = narrow ? (place & 0x3FFF_FFFF) / 2 : place & 0x3FFF_FFFF
            let to = min(b.count, at + min(letters, full) * (narrow ? 1 : 2))
            guard at < to else { continue }
            let text = narrow ? String(bytes: b[at..<to], encoding: .windowsCP1252) ?? String(decoding: b[at..<to].map { UInt16($0) }, as: UTF16.self)
                : String(decoding: stride(from: at, to: to - 1, by: 2).map { UInt16(b.u16($0)) }, as: UTF16.self)
            for u in text.unicodeScalars {
                switch u.value {
                case 0x13: fields.append(true)               // "PAGE", a link's address, then what it shows
                case 0x14: if !fields.isEmpty { fields[fields.count - 1] = false }
                case 0x15: _ = fields.popLast()
                case _ where fields.contains(true): break
                case 7: out += "\t"                          // the end of a table's cell
                case 0x1E: out += "-"
                case 0x1F: out += "\u{AD}"
                default: out.unicodeScalars.append(u)
                }
            }
        }
        // A row ends with one more cell end.
        return out.replacingOccurrences(of: "\t\t", with: "\n")
    }

    /// Word files from before 97 go through the Mac's own textutil, a program of its own: 45 ms, and a file that brings
    /// its reader down takes nothing else with it. It gets the open file, not the name.
    private static func doc(_ file: ReaderFile, _ job: ReadingJob) {
        guard let input = file.handle else { return job.fail(Why.gone) }
        let tool = Process(), pipe = Pipe()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
        tool.arguments = ["-convert", "txt", "-format", "doc", "-encoding", "UTF-8", "-noload", "-stdin", "-stdout"]
        tool.standardInput = input
        tool.standardOutput = pipe
        tool.standardError = FileHandle.nullDevice
        do { try tool.run() } catch { return job.fail(Why.noText) }
        // Ends the tool when the time is up, which ends the reading below too.
        let over = DispatchWorkItem { if tool.isRunning { tool.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + max(0.01, (job.until - nowMillis()) / 1000), execute: over)
        var out: [UInt8] = []
        let most = enough(job), fd = pipe.fileHandleForReading.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while out.count < most {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            out.append(contentsOf: buffer[..<n])
        }
        over.cancel()
        if out.count >= most { job.more() }
        if tool.isRunning { tool.terminate() }
        withExtendedLifetime(pipe) {}
        guard !out.isEmpty else { return job.fail(Why.damaged) }
        job.add(String(decoding: out, as: UTF8.self))
    }

    /// Old PowerPoint: boxes in boxes; the ones with words are of two kinds.
    private static func oldSlides(_ b: [UInt8]) -> String {
        var out: [String] = [], ends: [Int] = [b.count]
        var i = 0
        while i + 8 <= b.count {
            while let e = ends.last, i >= e, ends.count > 1 { ends.removeLast() }
            let kind = b.u16(i + 2), size = b.u32(i + 4), isBox = b[i] & 15 == 15
            let end = min(b.count, i + 8 + size)
            i += 8
            switch kind {
            case 1016, 4041: i = end        // what all slides look like: "Click to edit the title"
            case 4000: out.append(String(decoding: stride(from: i, to: end - 1, by: 2).map { UInt16(b.u16($0)) }, as: UTF16.self)); i = end
            case 4008: out.append(String(bytes: b[i..<end], encoding: .windowsCP1252) ?? ""); i = end
            default: if isBox, ends.count < 64 { ends.append(end) } else { i = end }
            }
        }
        var said: Set<String> = []
        return out.filter { !$0.isEmpty && said.insert($0).inserted }.joined(separator: "\n")
    }
}

// MARK: - Files in Microsoft's old box

/// Word, Excel and PowerPoint files from before 2007: a small disk inside a file.
final class OldBox {
    private let file: ReaderFile
    private let sector: Int
    private var next: [Int] = [], smallNext: [Int] = [], small: [UInt8] = []
    /// By name, with the folder's in front when it isn't at the top.
    private(set) var streams: [String: (start: Int, size: Int)] = [:]

    init?(_ file: ReaderFile) {
        self.file = file
        let head = file.bytes(0, 512)
        guard head.count == 512, head.u16(30) == 9 || head.u16(30) == 12, head.u16(32) == 6 else { return nil }
        sector = 1 << head.u16(30)
        let sectors = Int(file.size) / sector + 1

        // Where the lists of sectors are: 109 in the head, the rest in a chain.
        var lists = (0..<109).map { head.u32(76 + $0 * 4) }.filter { $0 < sectors }
        var more = head.u32(68), guarded = 0
        while more < sectors, guarded < 4096 {
            let b = file.bytes(Int64(more + 1) * Int64(sector), sector)
            guard b.count == sector else { break }
            lists += (0..<(sector / 4 - 1)).map { b.u32($0 * 4) }.filter { $0 < sectors }
            more = b.u32(sector - 4)
            guarded += 1
        }
        guard lists.count <= sectors else { return nil }
        for l in lists {
            let b = file.bytes(Int64(l + 1) * Int64(sector), sector)
            next += (0..<(sector / 4)).map { b.u32($0 * 4) }
            if next.count > sectors + sector { break }
        }
        let folder = chain(head.u32(48), most: 16 << 20)
        guard folder.count >= 128 else { return nil }
        let smallList = chain(head.u32(60), most: 16 << 20)
        smallNext = stride(from: 0, to: smallList.count - 3, by: 4).map { smallList.u32($0) }

        // The names hang in a tree; the first one is the root, whose own stream holds all the small ones.
        let entries = folder.count / 128
        func entry(_ i: Int) -> (name: String, type: Int, left: Int, right: Int, child: Int, start: Int, size: Int) {
            let o = i * 128, n = max(0, min(64, folder.u16(o + 64)) - 2) / 2
            return (String(decoding: (0..<n).map { UInt16(folder.u16(o + $0 * 2)) }, as: UTF16.self), Int(folder[o + 66]), folder.u32(o + 68), folder.u32(o + 72), folder.u32(o + 76), folder.u32(o + 116), folder.u32(o + 120))
        }
        let root = entry(0)
        small = chain(root.start, most: min(64 << 20, max(0, root.size)))
        var open: [(Int, String)] = [(root.child, "")], seen: Set<Int> = []
        while let (i, folder) = open.popLast() {
            guard i < entries, seen.insert(i).inserted else { continue }
            let e = entry(i)
            open.append((e.left, folder)); open.append((e.right, folder))
            if e.type == 2 { streams[folder + e.name] = (e.start, e.size) }
            if e.type == 1 { open.append((e.child, folder + e.name + "/")) }
        }
    }

    private func chain(_ start: Int, most: Int) -> [UInt8] {
        var out: [UInt8] = [], at = start, steps = 0
        while at < next.count, out.count < most, steps <= next.count {
            let b = file.bytes(Int64(at + 1) * Int64(sector), sector)
            guard !b.isEmpty else { break }
            out += b
            at = next[at]
            steps += 1
        }
        return out
    }

    func read(_ name: String, _ most: Int) -> [UInt8]? {
        guard let s = streams[name], s.size > 0 else { return nil }
        let want = min(s.size, most)
        if s.size >= 4096 { return Array(chain(s.start, most: want).prefix(want)) }
        var out: [UInt8] = [], at = s.start, steps = 0
        while at < smallNext.count, out.count < want, steps <= smallNext.count, at * 64 < small.count {
            out += small[(at * 64)..<min(small.count, at * 64 + 64)]
            at = smallNext[at]
            steps += 1
        }
        return Array(out.prefix(want))
    }

    /// One of Outlook's pieces of a mail, by its number.
    func words(_ id: String) -> String? {
        if let b = read("__substg1.0_\(id)001F", 8 << 20) { return String(decoding: stride(from: 0, to: b.count - 1, by: 2).map { UInt16(b.u16($0)) }, as: UTF16.self) }
        return read("__substg1.0_\(id)001E", 8 << 20).flatMap { ReaderText.decode($0) }
    }
}

/// Excel before 2007: records one after another, each with its number and its length.
enum OldExcel {
    static func read(_ b: [UInt8], _ job: ReadingJob) {
        var words: [String] = [], names: [(at: Int, name: String)] = [], codes: [Int: String] = [:], formats: [Int] = [], from1904 = false
        var looks: [Int: OfficeText.Look?] = [:]
        var rows: [Int: [Int: String]] = [:], waiting: (Int, Int)?, sheet = -1, depth = 0, size = 0
        let full = job.limit * 4 + 2000

        func look(_ xf: Int) -> OfficeText.Look? {
            if let l = looks[xf] { return l }
            let id = formats.indices.contains(xf) ? formats[xf] : 0
            let l = (codes[id] ?? OfficeText.builtIn(id)).flatMap { $0 == "General" || $0 == "@" ? nil : OfficeText.Look(code: $0) }
            looks[xf] = l
            return l
        }
        func put(_ row: Int, _ column: Int, _ s: String) { if !s.isEmpty { rows[row, default: [:]][column] = s; size += s.utf8.count + 1 } }
        func number(_ row: Int, _ column: Int, _ xf: Int, _ v: Double) { put(row, column, look(xf)?.show(v, from1904: from1904) ?? OfficeText.Look.plain(v)) }
        func packed(_ r: Int) -> Double {
            let v = r & 2 != 0 ? Double(Int32(truncatingIfNeeded: r) >> 2) : Double(bitPattern: UInt64(r & ~3) << 32)
            return r & 1 != 0 ? v / 100 : v
        }
        func done() {
            guard !rows.isEmpty else { return }
            let name = names.indices.contains(sheet) ? names[sheet].name : ""
            let text = rows.sorted { $0.key < $1.key }.map { row -> String in
                var line = "", at = 0
                for (c, s) in row.value.sorted(by: { $0.key < $1.key }) { line += String(repeating: "\t", count: min(max(0, c - at), 40)) + s.replacingOccurrences(of: "\n", with: " "); at = c }
                return line
            }.joined(separator: "\n")
            job.add((name.isEmpty ? "" : "Sheet: \(name)\n") + text, as: .columns, at: max(0, sheet))
            rows = [:]
        }

        var i = 0
        while i + 4 <= b.count {
            if job.stop || size > full { job.more(); break }
            let kind = b.u16(i), n = b.u16(i + 2), at = i + 4
            guard at + n <= b.count else { job.more(); break }
            i = at + n
            switch kind {
            case 0x2F: return job.fail(Why.locked)
            case 0x809, 0x409, 0x209: depth += 1; if depth == 1, !names.isEmpty { let k = names.firstIndex { $0.at == at - 4 }; if let k = k { sheet = k } }
            case 0x0A: depth = max(0, depth - 1); if depth == 0 { done() }
            case 0x22: from1904 = b.u16(at) == 1
            case 0x85: if n > 8 { names.append((b.u32(at), short(b, at + 6, at + n))) }
            case 0xE0: formats.append(b.u16(at + 2))
            case 0x41E: if n > 5 { codes[b.u16(at)] = long(b, at + 2, at + n) }
            case 0xFC:
                // The words of all sheets, going on over as many records as they need.
                var pieces = [at..<(at + n)]
                while i + 4 <= b.count, b.u16(i) == 0x3C, i + 4 + b.u16(i + 2) <= b.count { pieces.append((i + 4)..<(i + 4 + b.u16(i + 2))); i += 4 + b.u16(i + 2) }
                words = shared(b, pieces, count: b.u32(at + 4), job)
            case 0xFD: let k = b.u32(at + 6); if n >= 10, words.indices.contains(k) { put(b.u16(at), b.u16(at + 2), words[k]) }
            case 0x203: if n >= 14 { number(b.u16(at), b.u16(at + 2), b.u16(at + 4), b.f64(at + 6)) }
            case 0x27E: if n >= 10 { number(b.u16(at), b.u16(at + 2), b.u16(at + 4), packed(b.u32(at + 6))) }
            case 0xBD:
                for k in 0..<max(0, (n - 6) / 6) { number(b.u16(at), b.u16(at + 2) + k, b.u16(at + 4 + k * 6), packed(b.u32(at + 6 + k * 6))) }
            case 0x204: if n > 8 { put(b.u16(at), b.u16(at + 2), long(b, at + 6, at + n)) }
            case 0x06, 0x206, 0x406:
                guard n >= 14 else { break }
                if b.u16(at + 12) == 0xFFFF {
                    // Not a number: words (in the next record), yes or no, or a mistake.
                    waiting = b[at + 6] == 0 ? (b.u16(at), b.u16(at + 2)) : nil
                    if b[at + 6] == 1 || b[at + 6] == 2 { put(b.u16(at), b.u16(at + 2), sign(b[at + 8], wrong: b[at + 6] == 2)) }
                } else { number(b.u16(at), b.u16(at + 2), b.u16(at + 4), b.f64(at + 6)) }
            case 0x205: if n >= 8 { put(b.u16(at), b.u16(at + 2), sign(b[at + 6], wrong: b[at + 7] != 0)) }
            case 0x207: if let w = waiting, n > 3 { put(w.0, w.1, long(b, at, at + n)) }; waiting = nil
            default: break
            }
        }
        done()
    }

    private static func sign(_ v: UInt8, wrong: Bool) -> String {
        wrong ? [0: "#NULL!", 7: "#DIV/0!", 15: "#VALUE!", 23: "#REF!", 29: "#NAME?", 36: "#NUM!"][v] ?? "#N/A" : v != 0 ? "TRUE" : "FALSE"
    }
    private static func letters(_ b: [UInt8], _ at: Int, _ count: Int, wide: Bool, _ end: Int) -> String {
        guard at <= end, end <= b.count else { return "" }
        if wide { return String(decoding: stride(from: at, to: min(end, at + count * 2) - 1, by: 2).map { UInt16(b.u16($0)) }, as: UTF16.self) }
        return String(bytes: b[at..<min(end, at + count)], encoding: .windowsCP1252) ?? ""
    }
    private static func short(_ b: [UInt8], _ at: Int, _ end: Int) -> String { at + 2 <= end ? letters(b, at + 2, Int(b[at]), wide: b[at + 1] & 1 != 0, end) : "" }
    private static func long(_ b: [UInt8], _ at: Int, _ end: Int) -> String { at + 3 <= end ? letters(b, at + 3, b.u16(at), wide: b[at + 2] & 1 != 0, end) : "" }

    private static func shared(_ b: [UInt8], _ pieces: [Range<Int>], count: Int, _ job: ReadingJob) -> [String] {
        var out: [String] = [], piece = 0, i = (pieces.first?.lowerBound ?? 0) + 8
        func skip(_ n: Int) {
            var left = n
            while left > 0, piece < pieces.count {
                let here = min(left, max(0, pieces[piece].upperBound - i))
                i += here; left -= here
                if left > 0 { piece += 1; if piece < pieces.count { i = pieces[piece].lowerBound } }
            }
        }
        func settle() { while piece < pieces.count, i >= pieces[piece].upperBound { piece += 1; if piece < pieces.count { i = pieces[piece].lowerBound } } }
        while out.count < count, piece < pieces.count, out.count < 2_000_000 {
            if out.count & 1023 == 0, job.stop { break }
            settle()
            guard piece < pieces.count, i + 3 <= pieces[piece].upperBound else { break }
            var left = b.u16(i), flags = b[i + 2], units: [UInt16] = []
            i += 3
            let runs = flags & 8 != 0 ? b.u16(i) : 0
            if flags & 8 != 0 { i += 2 }
            let extra = flags & 4 != 0 ? b.u32(i) : 0
            if flags & 4 != 0 { i += 4 }
            while left > 0 {
                guard piece < pieces.count else { break }
                let end = pieces[piece].upperBound, wide = flags & 1 != 0
                let here = min(left, max(0, end - i) / (wide ? 2 : 1))
                for k in 0..<here { units.append(wide ? UInt16(b.u16(i + k * 2)) : UInt16(b[i + k])) }
                i += here * (wide ? 2 : 1); left -= here
                // The rest is in the next record, which says anew how wide its letters are.
                if left > 0 { piece += 1; guard piece < pieces.count, !pieces[piece].isEmpty else { break }; i = pieces[piece].lowerBound; flags = b[i]; i += 1 }
            }
            out.append(String(decoding: units, as: UTF16.self))
            skip(runs * 4 + extra)
        }
        return out
    }
}

// MARK: - Apple's office files

/// What a Pages, Numbers or Keynote file says. Its pieces (.iwa) are packed lists of things, each with a number of its
/// own, a type, and numbered fields that hold values or the numbers of other things.
final class AppleOffice {
    private struct Thing { var piece: Int, from: Int, to: Int, type: Int }
    private var pieces: [[UInt8]] = [], things: [Int: Thing] = [:], order: [Thing] = []

    init(_ names: [String], stop: () -> Bool, _ read: (String) -> [UInt8]?) {
        var size = 0
        for name in names {
            if stop() || size > 96 << 20 { break }
            autoreleasepool {
                guard let packed = read(name) else { return }
                let raw = Self.unpack(packed)
                size += raw.count
                pieces.append(raw)
                index(raw, pieces.count - 1)
            }
        }
    }

    private func index(_ b: [UInt8], _ piece: Int) {
        var i = 0
        while i < b.count, let size = Self.number(b, &i), size > 0, size <= b.count - i {
            let head = Self.fields(b, i, i + size)
            let id = head.first { $0.id == 1 }?.value ?? 0
            i += size
            for part in head where part.id == 2 {
                let info = Self.fields(b, part.from, part.to)
                guard let type = info.first(where: { $0.id == 1 })?.value, let length = info.first(where: { $0.id == 3 })?.value, length <= b.count - i else { return }
                let t = Thing(piece: piece, from: i, to: i + length, type: type)
                if things[id] == nil { things[id] = t }
                if type == 2001 || type == 2005 || type == 6001 { order.append(t) }
                i += length
            }
        }
    }

    private func fields(_ t: Thing) -> [Field] { Self.fields(pieces[t.piece], t.from, t.to) }
    private func text(_ t: Thing, _ f: Field) -> String { String(decoding: pieces[t.piece][f.from..<f.to], as: UTF8.self) }
    /// The thing a field points to.
    private func thing(_ t: Thing, _ f: Field?) -> Thing? {
        guard let f = f, let id = Self.fields(pieces[t.piece], f.from, f.to).first(where: { $0.id == 1 })?.value else { return nil }
        return things[id]
    }

    /// Running text: the body, boxes, heads and feet, slides, notes. Page and section breaks are signs of their own in it.
    private func words(_ t: Thing) -> String {
        fields(t).filter { $0.id == 3 && $0.to > $0.from }.map { text(t, $0) }.joined().replacingOccurrences(of: "\u{4}", with: "\n").replacingOccurrences(of: "\u{5}", with: "\n")
    }
    /// Without what stands in a table's cells, once tables() has been through them.
    func texts() -> [String] { order.filter { $0.type != 6001 && !inTables.contains([$0.piece, $0.from]) }.map(words).filter { !$0.isEmpty } }
    private var inTables: Set<[Int]> = []

    /// Every table, row by row, cells apart by tabs.
    func tables(stop: () -> Bool) -> [String] {
        var out: [String] = []
        for t in order where t.type == 6001 {
            if stop() { break }
            let own = fields(t)
            guard let storeAt = own.first(where: { $0.id == 4 }) else { continue }
            let store = Self.fields(pieces[t.piece], storeAt.from, storeAt.to)
            // Lists by key: the words, the longer texts, how numbers look.
            func list(_ id: Int) -> [Int: (Thing, [Field])] {
                guard let l = thing(t, store.first { $0.id == id }) else { return [:] }
                var all: [Int: (Thing, [Field])] = [:]
                for e in fields(l) where e.id == 3 {
                    let entry = Self.fields(pieces[l.piece], e.from, e.to)
                    if let key = entry.first(where: { $0.id == 1 })?.value { all[key] = (l, entry) }
                }
                return all
            }
            let strings = list(4).compactMapValues { l, e in e.first { $0.id == 3 && $0.to >= $0.from }.map { text(l, $0) } }
            let rich = list(17).compactMapValues { l, e -> String? in
                guard let holder = thing(l, e.first { $0.id == 9 }), let inner = thing(holder, fields(holder).first { $0.id == 1 }) else { return nil }
                inTables.insert([inner.piece, inner.from])
                return words(inner)
            }
            let looks = list(22).compactMapValues { l, e -> Look? in e.first { $0.id == 6 }.map { Look(self, l, $0) } }

            guard let tilesAt = store.first(where: { $0.id == 3 }) else { continue }
            let tiles = Self.fields(pieces[t.piece], tilesAt.from, tilesAt.to)
            let height = tiles.first { $0.id == 2 }?.value ?? 256
            var rows: [(Int, String)] = []
            for tile in tiles where tile.id == 1 && !stop() && rows.count < 100_000 {
                let f = Self.fields(pieces[t.piece], tile.from, tile.to)
                guard let sheet = thing(t, f.first { $0.id == 2 }) else { continue }
                let first = min(1 << 30, f.first { $0.id == 1 }?.value ?? 0) &* min(1 << 16, height)
                for r in fields(sheet) where r.id == 5 {
                    let row = Self.fields(pieces[sheet.piece], r.from, r.to)
                    guard let cells = row.first(where: { $0.id == 6 }), let places = row.first(where: { $0.id == 7 }) else { continue }
                    let wide = row.first { $0.id == 8 }?.value == 1, b = pieces[sheet.piece]
                    var line = "", at = 0
                    for c in 0..<min(1000, (places.to - places.from) / 2) {
                        let place = b.u16(places.from + c * 2)
                        guard place != 0xFFFF else { continue }
                        let s = Self.cell(b, cells.from + place * (wide ? 4 : 1), cells.to, strings, rich, looks)
                        guard !s.isEmpty else { continue }
                        line += String(repeating: "\t", count: min(c - at, 40)) + s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
                        at = c
                    }
                    if !line.isEmpty { rows.append((first &+ min(1 << 30, row.first { $0.id == 1 }?.value ?? 0), line)) }
                }
            }
            guard !rows.isEmpty else { continue }
            let name = own.first { $0.id == 8 && $0.to > $0.from }.map { "Table: " + text(t, $0) + "\n" } ?? ""
            out.append(name + rows.sorted { $0.0 < $1.0 }.map { $0.1 }.joined(separator: "\n"))
        }
        return out
    }

    /// How a number is shown: 257 money, 258 percent, and how many places.
    private struct Look {
        var kind = 0, places: Int?, money = ""
        init(_ box: AppleOffice, _ l: Thing, _ f: Field) {
            for x in AppleOffice.fields(box.pieces[l.piece], f.from, f.to) {
                if x.id == 1 { kind = x.value }
                if x.id == 2, x.value <= 10 { places = x.value }
                if x.id == 3, x.to > x.from { money = box.text(l, x) }
            }
        }
    }

    /// One cell: its kind, a list of what is stored for it, then those things one after another.
    private static func cell(_ b: [UInt8], _ at: Int, _ end: Int, _ strings: [Int: String], _ rich: [Int: String], _ looks: [Int: Look]) -> String {
        guard at >= 0, at + 12 <= end, end <= b.count, b[at] == 5 else { return "" }
        let kind = b[at + 1], has = b.u32(at + 8)
        var i = at + 12, number: Double?, seconds: Double?, out = "", look: Look?
        for bit in 0..<19 where has & (1 << bit) != 0 {
            let size = bit == 0 ? 16 : bit < 3 ? 8 : 4
            guard i + size <= end else { break }
            switch bit {
            case 0:
                // Sixteen bytes: digits, and where the decimal point is.
                var digits = Double(b[i + 14] & 1)
                for k in stride(from: 13, through: 0, by: -1) { digits = digits * 256 + Double(b[i + k]) }
                let places = (Int(b[i + 15] & 0x7F) << 7 | Int(b[i + 14]) >> 1) - 0x1820
                number = (places < 0 ? digits / pow(10, Double(-places)) : digits * pow(10, Double(places))) * (b[i + 15] & 0x80 != 0 ? -1 : 1)
            case 1: number = b.f64(i)
            case 2: seconds = b.f64(i)
            case 3: out = strings[b.u32(i)] ?? ""
            case 4: out = rich[b.u32(i)] ?? ""
            case 13, 14: if look == nil { look = looks[b.u32(i)] }
            default: break
            }
            i += size
        }
        if !out.isEmpty { return out }
        switch kind {
        case 5:
            guard let s = seconds, s.isFinite, abs(s) < 1e11 else { return "" }
            let minutes = Int((s / 60).rounded(.down)), day = OfficeText.day(36_892 + Int((s / 86_400).rounded(.down))), m = ((minutes % 1440) + 1440) % 1440
            return m == 0 ? day : day + String(format: " %02d:%02d", m / 60, m % 60)
        case 6: return number.map { $0 > 0 ? "TRUE" : "FALSE" } ?? ""
        case 7: return number.map { $0.isFinite && abs($0) < 1e9 ? String(format: "%d:%02d:%02d", Int($0) / 3600, abs(Int($0)) / 60 % 60, abs(Int($0)) % 60) : "" } ?? ""
        case 2, 10:
            guard let v = number, v.isFinite else { return "" }
            if look?.kind == 258 { return (look?.places).map { String(format: "%.\($0)f%%", v * 100) } ?? OfficeText.Look.plain((v * 1e8).rounded() / 1e6) + "%" }
            let isMoney = kind == 10 || look?.kind == 257
            guard let places = look?.places ?? (isMoney ? 2 : nil) else { return OfficeText.Look.plain(v) }
            let sign = ["USD": "$", "EUR": "€", "GBP": "£", "JPY": "¥", "INR": "₹"][look?.money ?? ""] ?? (look?.money ?? "").appending(look?.money.isEmpty == false ? " " : "")
            return (v < 0 ? "-" : "") + (isMoney ? sign : "") + String(format: "%.\(places)f", abs(v))
        default: return ""
        }
    }

    private struct Field { var id: Int, value: Int, from: Int, to: Int }

    private static func number(_ b: [UInt8], _ i: inout Int) -> Int? {
        var v: UInt64 = 0, shift: UInt64 = 0
        while i < b.count, shift < 64 {
            let c = b[i]
            i += 1
            v |= UInt64(c & 127) << shift
            if c < 128 { return Int(truncatingIfNeeded: v & 0x7FFF_FFFF_FFFF_FFFF) }
            shift += 7
        }
        return nil
    }

    private static func fields(_ b: [UInt8], _ from: Int, _ to: Int) -> [Field] {
        guard from >= 0, to <= b.count, from <= to else { return [] }
        var out: [Field] = [], i = from
        while i < to, let key = number(b, &i), i <= to {
            let id = key >> 3
            switch key & 7 {
            case 0: guard let v = number(b, &i), i <= to else { return out }; out.append(Field(id: id, value: v, from: 0, to: 0))
            case 1: i += 8
            case 5: i += 4
            case 2:
                guard let n = number(b, &i), n <= to - i else { return out }
                out.append(Field(id: id, value: 0, from: i, to: i + n))
                i += n
            default: return out
            }
        }
        return out
    }

    /// Pieces of up to 64 KB, each with a 4-byte head.
    private static func unpack(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [], i = 0
        while i + 4 <= b.count, b[i] == 0, out.count < 64 << 20 {
            let end = i + 4 + (b.u32(i) >> 8)
            guard end <= b.count else { break }
            i += 4
            guard let size = number(b, &i), size <= 64 << 20 else { break }
            let base = out.count
            out.reserveCapacity(base + size)
            while i < end, out.count - base < size {
                let tag = Int(b[i])
                i += 1
                if tag & 3 == 0 {
                    var n = tag >> 2
                    if n >= 60 { let k = n - 59; guard i + k <= end else { return out }; n = (0..<k).reduce(0) { $0 | Int(b[i + $1]) << (8 * $1) }; i += k }
                    n += 1
                    guard n <= end - i else { return out }
                    out += b[i..<(i + n)]
                    i += n
                } else {
                    var n = 0, back = 0
                    switch tag & 3 {
                    case 1: guard i < end else { return out }; n = (tag >> 2 & 7) + 4; back = (tag >> 5) << 8 | Int(b[i]); i += 1
                    case 2: guard i + 2 <= end else { return out }; n = (tag >> 2) + 1; back = b.u16(i); i += 2
                    default: guard i + 4 <= end else { return out }; n = (tag >> 2) + 1; back = b.u32(i); i += 4
                    }
                    guard back > 0, back <= out.count - base else { return out }
                    for _ in 0..<n { out.append(out[out.count - back]) }
                }
            }
            i = end
        }
        return out
    }
}
