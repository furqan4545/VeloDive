// Any way of saying when a file is from ("last month", "back in 2024", "on the 3rd", "between March and
// May", "a couple of weeks ago"), turned into a stretch of time. The user, 23 Dec 2026: "Do not hard code
// last month … I can say last year, I can say November, I can say whatever."
//
// It reads a phrase the way a person does: a point ("November", "the 3rd", "Monday", "2 weeks ago"), a
// smaller one inside a larger one ("Monday last week", "Christmas 2024"), then what is done with it
// ("since …", "before …", "between … and …"). Files are always from the past, so a bare name is the
// latest one that has begun. Vague words get a wide stretch: one file too many beats the right one missing.

import Foundation
import VeloDiveShared

public enum SpokenTime {
    /// Seconds since 1970, `until` not included; from = 0: no beginning. said = the person's words ("last month").
    public struct Range: Equatable {
        public var from: Double
        public var until: Double
        public var said: String
        public init(from: Double, until: Double, said: String) { self.from = from; self.until = until; self.said = said }
    }

    /// rest = the text without those words.
    public static func find(_ text: String, now: Date, calendar: Calendar) -> (range: Range, rest: String)? {
        let w = Said.split(text)
        let frame = TimeFrame(now, calendar)
        guard let f = TimeReader.merge(TimeReader(w, frame).mentions(), w, frame) else { return nil }
        return (f.range, Said.text(w.indices.filter { !f.used.contains($0) }.map { w[$0] }))
    }
}

struct TimeSpan: Equatable { var from: Date; var until: Date }

/// Now and the calendar, with the few sums the reader needs. Month names are Gregorian whatever calendar the Mac shows.
struct TimeFrame {
    let now: Date, cal: Calendar, today: Date, tomorrow: Date
    let dayFirst: Bool, south: Bool

    init(_ now: Date, _ calendar: Calendar) {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = calendar.timeZone
        c.firstWeekday = calendar.firstWeekday
        self.now = now
        cal = c
        today = c.startOfDay(for: now)
        tomorrow = c.date(byAdding: .day, value: 1, to: today) ?? now
        let own = calendar.locale.flatMap { $0.identifier.isEmpty ? nil : $0 } ?? Locale.current
        dayFirst = TimeFrame.dayComesFirst(own)
        south = ["AU", "NZ", "ZA", "AR", "CL", "UY", "PY", "BR", "ZW", "NA", "BW", "MZ", "MG", "LS", "SZ"].contains(own.regionCode ?? "")
    }

    func add(_ n: Int, _ unit: Calendar.Component, _ d: Date) -> Date { cal.date(byAdding: unit, value: n, to: d) ?? d }
    func begin(_ unit: Calendar.Component, _ d: Date) -> Date { cal.dateInterval(of: unit, for: d)?.start ?? d }
    func year(_ d: Date) -> Int { cal.component(.year, from: d) }

    /// nil for a day that isn't there (31 February).
    func day(_ y: Int, _ m: Int, _ d: Int) -> Date? {
        guard (1...12).contains(m), (1...31).contains(d),
              let date = cal.date(from: DateComponents(year: y, month: m, day: d)), cal.component(.day, from: date) == d else { return nil }
        return date
    }
    func oneDay(_ d: Date) -> TimeSpan { TimeSpan(from: d, until: add(1, .day, d)) }

    /// This week, month … (0), the one before (1). A week holds both the Sunday and the Monday way of
    /// counting it: "last week" on a Sunday means different days to different people.
    func whole(_ unit: TimeReader.Unit, _ back: Int) -> TimeSpan {
        switch unit {
        case .week:
            let own = begin(.weekOfYear, now)
            var monday = today
            while cal.component(.weekday, from: monday) != 2 { monday = add(-1, .day, monday) }
            return TimeSpan(from: add(-7 * back, .day, min(own, monday)), until: add(7 - 7 * back, .day, max(own, monday)))
        case .month: let m = add(-back, .month, begin(.month, now)); return TimeSpan(from: m, until: add(1, .month, m))
        case .year: let y = add(-back, .year, begin(.year, now)); return TimeSpan(from: y, until: add(1, .year, y))
        case .quarter:
            let m = begin(.month, now), q = add(-((cal.component(.month, from: now) - 1) % 3) - 3 * back, .month, m)
            return TimeSpan(from: q, until: add(3, .month, q))
        default: return oneDay(add(-back, .day, today))
        }
    }

    private static var order: [String: Bool] = [:]
    private static let lock = NSLock()
    /// 3/12 is the third of December nearly everywhere, the twelfth of March in the US.
    private static func dayComesFirst(_ locale: Locale) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let known = order[locale.identifier] { return known }
        let f = DateFormatter.dateFormat(fromTemplate: "Md", options: 0, locale: locale) ?? "M/d"
        let first = (f.firstIndex(of: "d") ?? f.endIndex) < (f.firstIndex(where: { $0 == "M" || $0 == "L" }) ?? f.endIndex)
        order[locale.identifier] = first
        return first
    }
}

struct TimeReader {
    enum Unit { case minute, hour, day, week, month, quarter, year }
    /// Small to large: the larger of two is what the smaller one is looked for in.
    enum Grain: Int { case clock, part, day, weekend, week, month, quarter, season, year }

    /// "Monday": the one before today, the one before that …; "last week": one stretch.
    struct Point {
        var grain: Grain
        var back: (Int) -> TimeSpan?       // 0 = the latest that has begun
        var fixed = false
        var end: Int
        /// Counts only with "in", "last", "from" … in front, or next to another point ("may", "the 3rd", "2024").
        var needs = false
        /// A name that can also describe a thing ("spring pitch", "Christmas party"): with a noun after it, it isn't a time.
        var describes = false
        /// Month and weekday: with a noun after it, it is a time and may be in the name too ("the November invoice").
        var both = false
        var dated = false
        /// The words to give back start here ("the past month" is said as "past month").
        var core: Int?
        /// The day itself, for "before Christmas" when the stretch for "at Christmas" is wider.
        var exact: ((Int) -> TimeSpan?)?
    }

    struct Mention {
        var span: TimeSpan
        var grain: Grain
        var point: Point?                  // still loose: can be looked for inside a larger one said elsewhere
        var used: Swift.Range<Int>
        var core: Swift.Range<Int>
        var prep: Bool
        /// The words of a month or weekday said like an adjective ("the November invoice"), or after "for".
        var about: [String] = []
    }

    struct Found {
        var range: SpokenTime.Range
        var used: Set<Int>
        var about: [String]
        /// Two times that don't go together were said; the later one won.
        var clash = false
    }

    let w: [SaidWord], f: TimeFrame
    init(_ words: [SaidWord], _ frame: TimeFrame) { w = words; f = frame }

    // MARK: - All the times in the words

    func mentions() -> [Mention] {
        var out: [Mention] = [], i = 0
        while i < w.count {
            // "next Friday", "every Monday", "due by Friday": not when a file is from.
            if i > 0, TimeReader.notPast.contains(w[i - 1].low) || TimeReader.notPast.contains(w[i].low) { i += 1; continue }
            guard let m = phrase(i) else { i += 1; continue }
            out.append(m)
            i = max(m.used.upperBound, i + 1)
        }
        return out
    }

    /// One stretch from all that was said: the same thing twice, a day in a month said earlier, a correction.
    static func merge(_ all: [Mention], _ w: [SaidWord], _ f: TimeFrame) -> Found? {
        guard var best = all.first else { return nil }
        var used = Set(best.used), about = best.about, clash = false
        func said(_ r: Swift.Range<Int>) -> String { Said.text(Array(w[r])) }
        var words = said(best.core)
        for m in all.dropFirst() {
            used.formUnion(m.used)
            about += m.about
            if m.span == best.span { continue }
            let coarse = m.grain.rawValue > best.grain.rawValue ? m : best, fine = m.grain.rawValue > best.grain.rawValue ? best : m
            if coarse.grain != fine.grain, let p = fine.point, let s = TimeReader.inside(p, coarse.span) {
                words = said(coarse.core) + " " + said(fine.core)
                best = Mention(span: s, grain: fine.grain, point: nil, used: fine.used, core: fine.core, prep: true)
                continue
            }
            let both = TimeSpan(from: max(m.span.from, best.span.from), until: min(m.span.until, best.span.until))
            if both.from < both.until {
                words = said(fine.core)
                best = fine
                best.span = both
            } else {
                // Said last wins: "from last week, no, last month".
                clash = true
                words = said(m.core)
                best = m
            }
        }
        return Found(range: SpokenTime.Range(from: max(0, best.span.from.timeIntervalSince1970), until: best.span.until.timeIntervalSince1970, said: words),
                     used: used, about: about, clash: clash)
    }

    // MARK: - One phrase: a point and what is done with it

    private static let ever = Date(timeIntervalSince1970: 0)

    private func phrase(_ start: Int) -> Mention? {
        var i = start, prep = false, lead = ""
        // "in", "from", "sometime in", "back in", "some time during": part of the phrase, not of what was said.
        while i < w.count, let n = TimeReader.leads.match(w, i)?.count {
            if !["sometime", "maybe", "probably", "like"].contains(w[i].low) { prep = true }
            lead = w[i].low
            i += n
        }
        guard i < w.count else { return nil }
        func mention(_ s: TimeSpan?, _ g: Grain, _ from: Int, _ end: Int, _ p: Point? = nil, about: [String] = []) -> Mention? {
            guard let s = s, s.from < s.until else { return nil }
            return Mention(span: s, grain: g, point: p, used: start..<end, core: from..<end, prep: prep, about: about)
        }
        let t = w[i].low
        if t == "between", let a = point(i + 1, loose: true), let j = after(a.end, ["and", "to", "&"]), let b = combined(j) {
            guard let to = b.back(0), let from = a.fixed ? a.back(0) : before(a, to) else { return nil }
            return mention(TimeSpan(from: from.from, until: to.until), a.grain, i, b.end)
        }
        // "about a month ago" is wide enough as it is.
        if ["about", "around", "near"].contains(t), let p = ago(i), let s = p.back(0) { return mention(s, p.grain, i, p.end) }
        if ["since", "after", "before", "until", "till", "around", "about", "near", "circa"].contains(t) || (t == "up" && word(i + 1) == "to") {
            var j = i + (t == "up" ? 2 : 1)
            while ["about", "like", "around"].contains(word(j)) { j += 1 }
            guard let p = combined(j), let s = (p.exact ?? p.back)(0) else { return nil }
            let day = p.grain.rawValue <= Grain.part.rawValue
            switch t {
            case "since": return mention(TimeSpan(from: s.from, until: f.tomorrow), .year, i, p.end)
            // "after" the weekend starts when it is over, "after" the third on the fourth.
            case "after": return mention(TimeSpan(from: s.until, until: max(f.tomorrow, s.until.addingTimeInterval(60))), .year, i, p.end)
            case "before": return mention(TimeSpan(from: day ? f.cal.startOfDay(for: s.from) : TimeReader.ever, until: s.from), .year, i, p.end)
            case "until", "till", "up": return mention(TimeSpan(from: TimeReader.ever, until: s.until), .year, i, p.end)
            default: return mention(wider(s, p.grain), p.grain, i, p.end)
            }
        }
        if let m = beside(i) { return mention(m.0, m.1, i, m.2) }
        guard let p = combined(i), var s = p.back(0) else { return nil }
        // "March to May", "from the 3rd until the 10th".
        if let j = after(p.end, ["to", "through", "thru", "until", "till", "-", "–"]), let b = combined(j), let to = b.back(0),
           let from = p.fixed ? s : before(p, to), from.from < to.until {
            return mention(TimeSpan(from: from.from, until: to.until), p.grain, p.core ?? i, b.end)
        }
        if !prep, t == "march", ["to", "into", "up", "down", "around", "along"].contains(word(p.end)) { return nil }       // the verb
        let noun = nounFollows(p.end)
        if p.describes, noun { return nil }
        if p.needs, !prep, !(i == 0 && p.end == w.count) { return nil }
        // "the agenda for today": for then, not from then.
        if lead == "for" || start > 0 && w[start - 1].low == "for", s.until > f.now { return nil }
        // "for 2024", "for November": what it is about, more than when it was made.
        if lead == "for", p.grain == .year, !p.fixed || w[p.end - 1].low.allSatisfy({ $0.isNumber }) { return nil }
        if lead == "during" || lead == "in" || lead == "within" || lead == "over" || lead == "throughout",
           word(i) == "the", let r = rolling(i + 1) { s = r }
        let name = p.both && !p.fixed && (noun || lead == "for") ? w[(p.core ?? i)..<p.end].map { Said.bare($0.low) }.filter { TimeReader.months[$0] != nil || TimeReader.weekdays[$0] != nil } : []
        return mention(s, p.grain, p.core ?? i, p.end, p.fixed ? nil : p, about: name)
    }

    /// "in the last month" is the days up to now, "from last month" the month before this one.
    private func rolling(_ i: Int) -> TimeSpan? {
        guard ["last", "past"].contains(word(i)), let u = TimeReader.units[word(i + 1)] else { return nil }
        return latest(1, u)
    }

    /// "the week before Christmas", "the day after the 10th".
    private func beside(_ start: Int) -> (TimeSpan, Grain, Int)? {
        let i = word(start) == "the" ? start + 1 : start
        guard let u = TimeReader.units[word(i)] ?? (word(i) == "weekend" ? .week : nil), ["before", "after"].contains(word(i + 1)),
              let p = combined(i + 2), let s = (p.exact ?? p.back)(0), !["last", "yesterday"].contains(word(i + 2)) || p.end > i + 3 else { return nil }
        let step: Calendar.Component = u == .day ? .day : u == .week ? .day : u == .month ? .month : .year, n = u == .week ? 7 : 1
        let span = word(i + 1) == "before" ? TimeSpan(from: f.add(-n, step, s.from), until: s.from) : TimeSpan(from: s.until, until: f.add(n, step, s.until))
        return (span, .week, p.end)
    }

    /// The latest one of `p` that begins before `to` does: "between November and January".
    private func before(_ p: Point, _ to: TimeSpan) -> TimeSpan? {
        TimeReader.seek(p, to.from.addingTimeInterval(1)).flatMap { p.back($0) }
    }

    private func wider(_ s: TimeSpan, _ g: Grain) -> TimeSpan {
        switch g {
        case .clock: return TimeSpan(from: s.from.addingTimeInterval(-1800), until: s.until.addingTimeInterval(1800))
        case .part: return TimeSpan(from: s.from.addingTimeInterval(-7200), until: s.until.addingTimeInterval(7200))
        case .day, .weekend, .week: return TimeSpan(from: f.add(-3, .day, s.from), until: f.add(3, .day, s.until))
        case .month: return TimeSpan(from: f.add(-15, .day, s.from), until: f.add(15, .day, s.until))
        case .quarter, .season: return TimeSpan(from: f.add(-1, .month, s.from), until: f.add(1, .month, s.until))
        case .year: return TimeSpan(from: f.add(-3, .month, s.from), until: f.add(3, .month, s.until))
        }
    }

    // MARK: - Points inside points

    /// A point and the ones right after it: "Monday last week", "the summer of 2024", "yesterday at 3 pm".
    private func combined(_ i: Int) -> Point? {
        guard var p = point(i) else { return nil }
        for _ in 0..<3 {
            var j = p.end, gap = ""
            while j < w.count, j - p.end < 3, TimeReader.gaps.contains(w[j].low), w[j - 1].stop < 2 { gap = w[j].low == "the" ? gap : w[j].low; j += 1 }
            guard j < w.count, w[j - 1].stop < 2, let q = point(j) ?? (word(j - 1) == "the" ? point(j - 1) : nil) else { return p }
            if gap == "or" || gap == "and" {        // "October or November", "November 2024 and January 2025"
                guard let last = combined(j), last.grain == p.grain, !p.dated || !last.dated || p.fixed == last.fixed, let y = last.back(0), let x = p.fixed ? p.back(0) : before(p, y) ?? p.back(0) else { return p }
                let both = TimeSpan(from: min(x.from, y.from), until: max(x.until, y.until))
                var out = fixed(both, p.grain, last.end, core: p.core)
                out.needs = p.needs && last.needs                 // "the first and the third" may be files
                out.dated = true
                return out
            }
            guard let both = TimeReader.nest(p, q) else { return p }
            p = both
        }
        return p
    }

    private static func nest(_ a: Point, _ b: Point) -> Point? {
        var out: Point
        if a.grain == b.grain {
            guard a.dated != b.dated else { return nil }
            let date = a.dated ? a : b, weekday = a.dated ? b : a
            out = date
            // "Friday the 13th" is the latest 13th that was a Friday. With a month said, the date counts.
            if date.needs, let one = weekday.back(0) {
                func fits(_ k: Int) -> TimeSpan? {
                    date.back(k).flatMap { d in (d.from.timeIntervalSince(one.from) / 86400).rounded().truncatingRemainder(dividingBy: 7) == 0 ? d : nil }
                }
                if let newest = (0..<14).first(where: { fits($0) != nil }) { out.back = { $0 < 0 ? nil : fits(newest + $0) } }
            }
        } else {
            let big = a.grain.rawValue > b.grain.rawValue ? a : b, small = a.grain.rawValue > b.grain.rawValue ? b : a
            guard !small.fixed, big.back(0).flatMap({ inside(small, $0) }) != nil || !big.fixed else { return nil }
            out = small
            out.back = { k in big.back(k).flatMap { inside(small, $0) } }
            out.exact = small.exact.map { exact in { k in big.back(k).flatMap { s in inside(small, s, exact) } } }
            out.fixed = big.fixed
        }
        out.end = b.end
        out.core = a.core
        out.needs = false
        out.describes = false
        out.dated = true
        return out
    }

    /// The latest one of `p` that begins inside `s`.
    static func inside(_ p: Point, _ s: TimeSpan, _ which: ((Int) -> TimeSpan?)? = nil) -> TimeSpan? {
        guard let k = seek(p, s.until), let c = p.back(k), c.from >= s.from else { return nil }
        return (which ?? p.back)(k)
    }

    /// How far back the first one that begins before `end` is. Far away it leaps, by how far apart
    /// the last two were ("noon in 2019" is 2,500 noons ago), near it walks.
    private static func seek(_ p: Point, _ end: Date) -> Int? {
        var k = -1, none = 0, last: (k: Int, from: Date)?, leaps = true
        for _ in 0..<120 {
            // So many in a row that don't exist: it never happens ("November in the spring").
            guard let c = p.back(k) else {
                none += 1
                if p.fixed && k >= 0 || none > 14 { return nil }
                k += 1
                continue
            }
            none = 0
            if c.from < end {
                guard let l = last, k > l.k + 1 else { return k }
                k = l.k + 1                                       // leapt too far: walk from there
                leaps = false
                last = nil
                continue
            }
            var step = 1
            if leaps, let l = last, l.from > c.from {
                step = max(1, Int(c.from.timeIntervalSince(end) / (l.from.timeIntervalSince(c.from) / Double(k - l.k)) * 0.85))
            }
            last = (k, c.from)
            k += step
        }
        return nil
    }

    // MARK: - One point

    private func word(_ i: Int) -> String { i >= 0 && i < w.count ? Said.bare(w[i].low) : "" }
    private func after(_ i: Int, _ any: Set<String>) -> Int? { i < w.count && any.contains(w[i].low) ? i + 1 : nil }

    /// A thing is named right after: "the spring pitch", "the November invoice".
    private func nounFollows(_ i: Int) -> Bool {
        guard i < w.count, i > 0, w[i - 1].stop == 0 else { return false }
        let t = w[i].low
        return !Said.small.contains(t) && !FileWordTables.done.contains(t) && !TimeReader.leads.has(t) && t.first?.isLetter == true && !Said.verbs.contains(t)
    }

    private func fixed(_ s: TimeSpan, _ g: Grain, _ end: Int, core: Int? = nil) -> Point {
        Point(grain: g, back: { $0 == 0 ? s : nil }, fixed: true, end: end, core: core)
    }

    private func point(_ i: Int, loose: Bool = false) -> Point? {
        guard i < w.count else { return nil }
        let t = word(i)
        if t == "the" {
            if word(i + 1) == "other", let p = other(i + 2) { return p }
            if word(i + 1) == "day", word(i + 2) == "before", word(i + 3) == "yesterday" { return fixed(f.oneDay(f.add(-2, .day, f.today)), .day, i + 4) }
            if ["year", "month", "week", "night", "weekend"].contains(word(i + 1)), word(i + 2) == "before", word(i + 3) == "last" { return beforeLast(i + 1) }
            guard var p = point(i + 1, loose: loose) else { return nil }
            // "the last month" is said as "last month", "the weekend" with its "the".
            if p.core == nil, p.fixed, ["last", "past", "previous", "this"].contains(word(i + 1)) { p.core = i + 1 }
            if ["spring", "summer", "autumn", "fall", "winter"].contains(word(i + 1)) { p.needs = false }
            return p
        }
        if t == "day", word(i + 1) == "before", word(i + 2) == "yesterday" { return fixed(f.oneDay(f.add(-2, .day, f.today)), .day, i + 3) }
        if ["year", "month", "week", "night", "weekend"].contains(t), word(i + 1) == "before", word(i + 2) == "last" { return beforeLast(i) }
        if let p = slice(i) { return p }
        if let p = simple(i) { return p }
        if let p = relative(i) { return p }
        if let p = ago(i) { return p }
        if let p = date(i, loose: loose) { return p }
        return named(i)
    }

    private func other(_ i: Int) -> Point? {
        let d = f.today
        switch word(i) {
        case "day", "night", "evening", "morning", "afternoon": return fixed(TimeSpan(from: f.add(-14, .day, d), until: d), .month, i + 1)
        case "week", "weekend": return fixed(TimeSpan(from: f.add(-35, .day, d), until: f.add(-6, .day, d)), .month, i + 1)
        case "month": return fixed(TimeSpan(from: f.add(-4, .month, d), until: f.add(-20, .day, d)), .season, i + 1)
        case "year": return fixed(TimeSpan(from: f.add(-4, .year, d), until: f.add(-10, .month, d)), .year, i + 1)
        default: return nil
        }
    }

    private func beforeLast(_ i: Int) -> Point? {
        switch word(i) {
        case "night": let d = f.add(-2, .day, f.today); return fixed(part("night", d), .part, i + 3)
        case "weekend": return weekend(1).map { fixed($0, .weekend, i + 3) }
        default: return TimeReader.units[word(i)].map { fixed(f.whole($0, 2), grain($0), i + 3) }
        }
    }

    private func grain(_ u: Unit) -> Grain {
        switch u {
        case .minute, .hour: return .clock
        case .day: return .day
        case .week: return .week
        case .month: return .month
        case .quarter: return .quarter
        case .year: return .year
        }
    }

    /// "early November", "the end of last year", "the first week of March", "mid 2025", "the last two weeks of June".
    private func slice(_ i: Int) -> Point? {
        var j = i + 1, which = TimeReader.slices[word(i)], n = 0, unit: Unit?
        if which == nil || word(i) == "last", let ord = Said.ordinal(word(i)) ?? (word(i) == "last" ? -1 : nil) {
            if word(j) == "half" { which = ord == 1 ? 3 : 4; j += 1 }
            else {
                if let c = count(j) { n = c.hi; j = c.end } else { n = 1 }
                if word(j) == "part" { which = ord == 1 ? 0 : 2; unit = nil; n = 0 }
                else if let u = TimeReader.units[word(j)], u == .week || u == .day || u == .month { unit = u; which = ord == -1 ? 6 : 5 }
                else if TimeReader.weekdays[word(j)] != nil || word(j) == "weekend" { which = 7 }
                else { return nil }
                j += 1
            }
            guard ["of", "in"].contains(word(j)) else { return nil }
        }
        guard var kind = which else { return nil }
        if kind == 2, word(i) == "late", ["last", "at"].contains(word(j)), word(j + 1) == "night" { return point(j) }
        let of = ["of", "in", "part", "on"].contains(word(j))
        while ["of", "in", "the", "part", "on"].contains(word(j)), j - i < 5 { j += 1 }
        // "the beginning of the year": this one, or the one before when it is still to come.
        var big: Point?
        if of, let u = TimeReader.units[word(j)], u != .minute, u != .hour, u != .day, word(j - 1) == "the" {
            big = Point(grain: grain(u), back: { [f] in f.whole(u, $0) }, end: j + 1)
        } else { big = combined(j) }
        guard let outer = big, outer.grain.rawValue >= Grain.part.rawValue else { return nil }
        if outer.grain.rawValue <= Grain.day.rawValue {        // "early this morning", "late yesterday"
            var p = outer
            p.core = i
            if outer.grain == .day, kind == 2 { p.back = { [f] k in outer.back(k).map { TimeSpan(from: f.add(12, .hour, $0.from), until: $0.until) } } }
            return p
        }
        if kind == 0, word(i) == "earlier" { kind = 8 }
        let ord = Said.ordinal(word(i)) ?? -1
        let cut: (TimeSpan) -> TimeSpan? = { [f] s in
            let days = max(1, f.cal.dateComponents([.day], from: s.from, to: s.until).day ?? 1)
            func share(_ a: Double, _ b: Double) -> TimeSpan {
                if outer.grain == .year {
                    let months = a == 0 ? (0, 4) : b == 1 ? (8, 12) : (3, 9)
                    return TimeSpan(from: f.add(months.0, .month, s.from), until: f.add(months.1, .month, s.from))
                }
                return TimeSpan(from: f.add(Int(Double(days) * a), .day, s.from), until: f.add(Int((Double(days) * b).rounded(.up)), .day, s.from))
            }
            func most(_ from: Date, _ step: Int, _ u: Unit?) -> Date { u == .month ? f.add(step, .month, from) : f.add(step * (u == .week ? 7 : 1), .day, from) }
            switch kind {
            case 0: return share(0, 0.36)
            case 1: return share(0.28, 0.73)
            case 2: return share(0.6, 1)
            case 3: return TimeSpan(from: s.from, until: f.add((days + 1) / 2, .day, s.from))
            case 4: return TimeSpan(from: f.add(days / 2, .day, s.from), until: s.until)
            case 5: let from = most(s.from, (ord - 1) * n, unit); return TimeSpan(from: from, until: min(s.until, most(from, n, unit)))
            case 6: return TimeSpan(from: max(s.from, most(s.until, -n, unit)), until: s.until)
            case 8: return s
            default: return nil
            }
        }
        var p = outer
        if kind == 7 {          // "the first Monday of November", "the last weekend in June"
            guard let day = point(i + 1) else { return nil }
            p = day
            let long = day.grain == .weekend ? 2 : 1, weekday = day.grain == .weekend ? 7 : TimeReader.weekdays[word(i + 1)] ?? 1
            p.back = { [f] k in
                guard let s = outer.back(k), ord != 0 else { return nil }
                // From its start on for the nth, from its end back for the last.
                var d = ord > 0 ? s.from : f.add(-1, .day, s.until)
                while f.cal.component(.weekday, from: d) != weekday { d = f.add(ord > 0 ? 1 : -1, .day, d) }
                if ord > 1 { d = f.add(7 * (ord - 1), .day, d) }
                d = f.cal.startOfDay(for: d)
                return d >= s.from && d < s.until ? TimeSpan(from: d, until: f.add(long, .day, d)) : nil
            }
        } else {
            let start = f.now
            p.back = { k in
                guard let first = outer.back(0).flatMap(cut) else { return nil }
                return outer.back(k + (first.from > start && !outer.fixed ? 1 : 0)).flatMap(cut)
            }
        }
        p.end = outer.end
        p.core = nil
        p.needs = false
        p.describes = false
        p.both = false
        // Rounded to a piece: "the 3rd in early November" is nobody's sentence, a month's piece still holds days.
        p.grain = outer.grain == .month ? .week : outer.grain == .year ? .season : outer.grain
        return p
    }

    private func simple(_ i: Int) -> Point? {
        let d = f.today
        func back(_ days: Int) -> TimeSpan { TimeSpan(from: f.add(-days, .day, d), until: f.tomorrow) }
        guard let (what, n) = TimeReader.fixedWords.match(w, i) ?? (["todays": "today", "yesterdays": "yesterday"][word(i)].map { ($0, 1) }) else { return nil }
        let e = i + n
        switch what {
        case "today": return fixed(f.oneDay(d), .day, e)
        case "yesterday": return fixed(f.oneDay(f.add(-1, .day, d)), .day, e)
        case "tonight": return fixed(part("evening", d), .part, e)
        case "recently": return nounFollows(e) ? nil : fixed(back(30), .month, e)
        case "now": return fixed(TimeSpan(from: f.now.addingTimeInterval(-1800), until: f.now.addingTimeInterval(60)), .clock, e)
        case "earlier": return nounFollows(e) || word(e) == "than" ? nil : fixed(back(1), .week, e)
        case "while": return fixed(TimeSpan(from: TimeReader.ever, until: f.add(-7, .day, d)), .year, e)
        case "long": return fixed(TimeSpan(from: TimeReader.ever, until: f.add(-6, .month, d)), .year, e)
        case "days": return fixed(TimeSpan(from: f.add(-10, .day, d), until: d), .week, e)
        case "weeks": return fixed(TimeSpan(from: f.add(-70, .day, d), until: f.add(-6, .day, d)), .month, e)
        case "months": return fixed(TimeSpan(from: f.add(-14, .month, d), until: f.add(-1, .month, d)), .season, e)
        case "years": return fixed(TimeSpan(from: TimeReader.ever, until: f.add(-1, .year, d)), .year, e)
        case "yeartime": let y = f.add(-1, .year, d); return fixed(TimeSpan(from: f.add(-21, .day, y), until: f.add(22, .day, y)), .month, e)
        default: return nil
        }
    }

    /// this/last/past + a unit, a number of them, a weekday, a month, a season …
    private func relative(_ i: Int) -> Point? {
        let t = word(i)
        guard ["this", "last", "past", "previous", "current"].contains(t) else { return nil }
        if t == "this", ["past", "last"].contains(word(i + 1)) { return relative(i + 1).map { var p = $0; p.core = i; return p } }
        let old = t == "last" || t == "previous", j = i + 1, d = f.today
        if let c = count(j), let u = TimeReader.units[word(c.end)], !(c.end == j) {
            // "the last 10 days": up to now.
            guard t != "this", t != "current" else { return nil }
            return fixed(latest(c.hi, u), u == .day || u == .week ? .month : .year, c.end + 1)
        }
        if let u = TimeReader.units[word(j)] {
            if u == .minute || u == .hour || t == "past" { return fixed(latest(1, u), grain(u), j + 1) }
            if word(j) == "night" { return fixed(old ? part("night", f.add(-1, .day, d)) : part("evening", d), .part, j + 1) }
            if u == .day { return nil }                         // "the last day": of what?
            return fixed(f.whole(u, old ? 1 : 0), grain(u), j + 1)
        }
        if TimeReader.parts[word(j)] != nil {
            let day = old ? f.add(-1, .day, d) : d
            let s = part(word(j), day)
            return fixed(s.from > f.now ? part(word(j), f.add(-1, .day, day)) : s, .part, j + 1)
        }
        guard var p = weekendPoint(j) ?? named(j) ?? monthPoint(j), p.grain != .year || TimeReader.holidays[word(j)] != nil else { return nil }
        p.end = max(p.end, j + 1)
        let k = (0..<3).first { k in guard old || t == "past", let s = p.back(k) else { return true }; return s.until <= f.now || p.grain == .day } ?? 0
        guard let s = p.back(p.grain == .day && t == "this" && p.back(-1) != nil ? -1 : k) else { return nil }
        // It stays loose: "last Christmas", "last Friday" are single ones, "last November 2024" never said.
        return Point(grain: p.grain, back: { $0 == 0 ? s : nil }, fixed: true, end: p.end, exact: p.exact.map { e in { $0 == 0 ? e(k) : nil } })
    }

    /// The n days, weeks … up to now.
    private func latest(_ n: Int, _ u: Unit) -> TimeSpan {
        let d = f.today
        switch u {
        case .minute: return TimeSpan(from: f.now.addingTimeInterval(-60 * Double(max(n, 5))), until: f.tomorrow)
        case .hour: return TimeSpan(from: f.now.addingTimeInterval(-3600 * Double(n)), until: f.tomorrow)
        case .day: return TimeSpan(from: f.add(-n, .day, d), until: f.tomorrow)
        case .week: return TimeSpan(from: f.add(-7 * n, .day, d), until: f.tomorrow)
        case .month: return TimeSpan(from: f.add(-n, .month, d), until: f.tomorrow)
        case .quarter: return TimeSpan(from: f.add(-3 * n, .month, d), until: f.tomorrow)
        case .year: return TimeSpan(from: f.add(-n, .year, d), until: f.tomorrow)
        }
    }

    /// "two weeks ago", "a couple of months back", "a year and a half ago", "a week or two ago", "3 days ago".
    private func ago(_ start: Int) -> Point? {
        var i = start
        while ["about", "around", "over", "almost", "nearly", "roughly", "like", "exactly", "maybe", "just"].contains(word(i)), i - start < 2 { i += 1 }
        var lo = 0, hi = 0, unit: Unit?, j = i
        if word(i) == "half", ["a", "an"].contains(word(i + 1)), word(i + 2) == "year" { (lo, hi, unit, j) = (6, 6, .month, i + 3) }
        else if let c = count(i), let u = TimeReader.units[word(c.end)] {
            (lo, hi, unit, j) = (c.lo, c.hi, u, c.end + 1)
            if word(j) == "and", word(j + 1) == "a", word(j + 2) == "half" {
                j += 3
                switch u {
                case .year: (lo, hi, unit) = (lo * 12 + 6, hi * 12 + 6, .month)
                case .month: (lo, hi, unit) = (lo * 4 + 2, hi * 4 + 2, .week)
                case .week: (lo, hi, unit) = (lo * 7 + 3, hi * 7 + 4, .day)
                default: hi += 1
                }
            } else if word(j) == "or", let c2 = count(j + 1) { hi = max(hi, c2.hi); j = c2.end; if TimeReader.units[word(j)] != nil { j += 1 } }
            else if word(j) == "or", word(j + 1) == "so" { hi += 1; j += 2 }
        }
        guard let u = unit, ["ago", "back", "earlier"].contains(word(j)), (1...2000).contains(hi) else { return nil }
        j += 1
        if word(j) == "today" { j += 1 }
        let s = f.today
        switch u {
        case .minute: return fixed(TimeSpan(from: f.now.addingTimeInterval(-60 * Double(2 * hi + 10)), until: f.now.addingTimeInterval(60)), .clock, j)
        case .hour: return fixed(TimeSpan(from: f.now.addingTimeInterval(-3600 * (Double(hi) * 1.25 + 0.5)), until: f.now.addingTimeInterval(-3600 * max(0, Double(lo) * 0.75 - 0.5))), .clock, j)
        case .day:
            let pad = hi <= 2 ? 0 : hi <= 6 ? 1 : hi <= 13 ? 2 : 3
            return fixed(TimeSpan(from: f.add(-hi - pad, .day, s), until: f.add(1 - lo + (lo <= 2 ? 0 : pad), .day, s)), .day, j)
        case .week:
            return fixed(TimeSpan(from: f.add(-7 * hi - min(10, 3 + hi), .day, s), until: f.add(1 - 7 * lo + min(10, 3 + lo), .day, s)), .week, j)
        case .month, .quarter:
            // All of that calendar month, and two weeks to each side of the day itself.
            let a = f.add(-hi * (u == .month ? 1 : 3), .month, s), b = f.add(-lo * (u == .month ? 1 : 3), .month, s)
            return fixed(TimeSpan(from: min(f.begin(.month, a), f.add(-15, .day, a)), until: max(f.add(1, .month, f.begin(.month, b)), f.add(16, .day, b))), .month, j)
        case .year:
            let a = f.add(-hi, .year, s), b = f.add(-lo, .year, s)
            return fixed(TimeSpan(from: f.begin(.year, a), until: max(f.add(1, .year, f.begin(.year, b)), f.add(3, .month, f.add(1, .day, b)))), .year, j)
        }
    }

    /// 2 · two · twenty five · a couple of · a few · two or three.
    private func count(_ i: Int) -> (lo: Int, hi: Int, end: Int)? {
        var j = i
        if word(j) == "a", ["couple", "few", "dozen"].contains(word(j + 1)) { j += 1 }
        switch word(j) {
        case "couple": return (2, 3, word(j + 1) == "of" ? j + 2 : j + 1)
        case "few": return (2, 5, j + 1)
        case "several": return (3, 8, j + 1)
        case "dozen": return (12, 12, j + 1)
        case "a", "an": return (1, 1, j + 1)
        default: break
        }
        guard let n = Said.number(w, j), n.value > 0, n.value < 2000 else { return nil }
        if ["or", "to", "-"].contains(word(n.end)), let m = Said.number(w, n.end + 1), m.value > n.value, m.value < 2000 { return (n.value, m.value, m.end) }
        return (n.value, n.value, n.end)
    }

    // MARK: - Dates

    private func monthPoint(_ i: Int) -> Point? {
        guard let m = TimeReader.months[word(i)] else { return nil }
        let y = f.year(f.now)
        let now = f.now
        let first = f.day(y, m, 1).map { $0 <= now ? 0 : 1 } ?? 0
        return Point(grain: .month, back: { k in f.day(y - k - first, m, 1).map { TimeSpan(from: $0, until: f.add(1, .month, $0)) } }, end: i + 1,
                     needs: ["may", "mar"].contains(word(i)), both: true)
    }

    /// A day in every year: the latest that has begun.
    private func yearly(_ grain: Grain, _ end: Int, _ day: @escaping (Int) -> TimeSpan?) -> Point {
        let y = f.year(f.now), now = f.now
        let first = day(y).map { $0.from <= now ? 0 : 1 } ?? 0
        return Point(grain: grain, back: { day(y - $0 - first) }, end: end)
    }

    private func date(_ i: Int, loose: Bool) -> Point? {
        func monthly(_ d: Int, _ end: Int) -> Point {      // "the 3rd"
            let month = f.begin(.month, f.now), today = f.today
            func at(_ n: Int) -> TimeSpan? {
                let m = f.add(-n, .month, month), c = f.cal.dateComponents([.year, .month], from: m)
                return f.day(c.year ?? 0, c.month ?? 0, d).map(f.oneDay)
            }
            let newest = (0..<4).first { at($0).map { $0.from <= today } ?? false } ?? 0        // not every month has a 31st
            return Point(grain: .day, back: { $0 < 0 ? nil : at(newest + $0) }, end: end, needs: true, dated: true)
        }
        func inYear(_ m: Int, _ d: Int, _ end: Int) -> Point? {      // "December 3rd", "3 Dec", with a year or without
            guard (1...31).contains(d), f.day(2024, m, d) != nil else { return nil }
            if let y = yearNumber(end, after: true) { return f.day(y.value, m, d).map { var p = fixed(f.oneDay($0), .day, y.end); p.dated = true; return p } }
            var p = yearly(.day, end) { f.day($0, m, d).map(f.oneDay) }
            // "February 29th" is in a leap year.
            if p.back(0) == nil, let newest = (1..<9).first(where: { p.back($0) != nil }) { let any = p.back; p.back = { $0 < 0 ? nil : any(newest + $0) } }
            p.dated = true
            return p
        }
        let t = word(i)
        if let n = numeric(i) { return n }
        // "December 3rd", "December the third", "Dec 3".
        if let m = TimeReader.months[t], w[i].stop == 0 {
            let j = word(i + 1) == "the" ? i + 2 : i + 1
            if let d = dayNumber(j) { return inYear(m, d.value, d.end) }
        }
        guard let d = dayNumber(i) else { return nil }
        let j = word(d.end) == "of" ? d.end + 1 : d.end
        if let m = TimeReader.months[word(j)] { return inYear(m, d.value, j + 1) }
        // "the 3rd of last month" comes together in combined(); a bare number is a day only between two ("between 10 and 20 December").
        guard d.ordinal || loose, !nounFollows(d.end) else { return nil }
        return monthly(d.value, d.end)
    }

    /// 3, 3rd, third, twenty third, thirty-first.
    private func dayNumber(_ i: Int) -> (value: Int, end: Int, ordinal: Bool)? {
        let t = word(i)
        if let o = Said.ordinal(t), (1...31).contains(o) { return (o, i + 1, true) }
        if t == "twenty" || t == "thirty", let o = Said.ordinal(word(i + 1)), o < 10 { return ((t == "twenty" ? 20 : 30) + o, i + 2, true) }
        guard let n = Said.number(w, i), (1...31).contains(n.value), TimeReader.units[word(n.end)] == nil else { return nil }
        return (n.value, n.end, false)
    }

    /// 3/12, 3/12/25, 12/2025, 2025-12-03, 3.12.2025.
    private func numeric(_ i: Int) -> Point? {
        let t = w[i].low
        guard t.count >= 3, t.count <= 10, t.first?.isNumber == true, let mark = t.first(where: { !$0.isNumber }), "/-.".contains(mark) else { return nil }
        let p = t.split(separator: mark, omittingEmptySubsequences: false).map { Int($0) ?? -1 }
        guard (2...3).contains(p.count), !p.contains(-1), t.count > 3 || mark == "/" else { return nil }
        func full(_ y: Int) -> Int { y < 100 ? 2000 + y : y }
        func one(_ y: Int, _ m: Int, _ d: Int) -> Point? { f.day(y, m, d).map { var q = fixed(f.oneDay($0), .day, i + 1); q.dated = true; return q } }
        if p.count == 3 {
            if p[0] > 31 { return one(p[0], p[1], p[2]) }
            let first = f.dayFirst ? (p[1], p[0]) : (p[0], p[1])
            return one(full(p[2]), first.0, first.1) ?? one(full(p[2]), first.1, first.0)
        }
        guard mark == "/" else { return nil }          // "2.1" is a version
        if p[1] > 1900 { return f.day(p[1], p[0], 1).map { fixed(TimeSpan(from: $0, until: f.add(1, .month, $0)), .month, i + 1) } }
        var (m, d) = f.dayFirst ? (p[1], p[0]) : (p[0], p[1])
        if m > 12 { swap(&m, &d) }
        guard f.day(2024, m, d) != nil else { return nil }
        var q = yearly(.day, i + 1) { f.day($0, m, d).map(f.oneDay) }
        q.dated = true
        return q
    }

    /// 2024 · twenty twenty four · two thousand (and) nineteen · the year 2024. `after`: straight after a date, where a comma may stand.
    private func yearNumber(_ i: Int, after: Bool = false) -> (value: Int, end: Int)? {
        var j = i
        if word(j) == "of" || word(j) == "in", after { j += 1 }
        if word(j) == "the", word(j + 1) == "year" { j += 2 } else if word(j) == "year" { j += 1 }
        let t = word(j), last = f.year(f.now) + 1
        if t.count == 4, let y = Int(t), (1980...last).contains(y) { return (y, j + 1) }
        func rest(_ k: Int) -> (Int, Int)? { Said.number(w, k).flatMap { (0...99).contains($0.value) ? ($0.value, $0.end) : nil } }
        if t == "two", word(j + 1) == "thousand" {
            let k = word(j + 2) == "and" ? j + 3 : j + 2
            if let r = rest(k), r.0 > 0, 2000 + r.0 <= last { return (2000 + r.0, r.1) }
            return (2000, j + 2)
        }
        if t == "twenty", let r = rest(j + 1), r.0 >= 10, 2000 + r.0 <= last { return (2000 + r.0, r.1) }
        if t == "nineteen", let r = rest(j + 1), r.0 >= 80 { return (1900 + r.0, r.1) }
        return nil
    }

    private func clock(_ i: Int) -> Point? {
        var t = w[i].low, end = i + 1, half = -1
        if t == "noon" || t == "midday" { t = "12"; half = 1 } else if t == "midnight" { t = "12"; half = 0 }
        for (tail, h) in [("am", 0), ("pm", 1)] where t.hasSuffix(tail) && t.count > 2 { t = String(t.dropLast(2)); half = h }
        if half < 0, ["am", "pm"].contains(word(end)) { half = word(end) == "am" ? 0 : 1; end += 1 }
        let p = t.split(separator: ":").map(String.init), h: Int
        if let n = Int(p.first ?? "") { h = n } else if half >= 0, let n = Said.number(w, i), n.end == end - 1 { h = n.value } else { return nil }
        let m = p.count > 1 ? Int(p[1]) ?? -1 : 0
        guard p.count <= 2, half >= 0 || p.count == 2, (0...59).contains(m), (0...23).contains(h), half < 0 || (1...12).contains(h) else { return nil }
        let hour = half < 0 ? h : h % 12 + 12 * half
        let first = (f.cal.date(byAdding: .minute, value: hour * 60 + m, to: f.today) ?? f.now) <= f.now ? 0 : 1
        return Point(grain: .clock, back: { k in
            let t = f.add(hour * 60 + m, .minute, f.add(-k - first, .day, f.today))
            return TimeSpan(from: t.addingTimeInterval(-900), until: t.addingTimeInterval(3600))
        }, end: end)
    }

    // MARK: - Names: weekdays, seasons, holidays, quarters, years

    private func named(_ i: Int) -> Point? {
        guard i < w.count else { return nil }
        let t = word(i)
        if let p = monthPoint(i) { return p }
        if let d = TimeReader.weekdays[t] {
            let today = f.cal.component(.weekday, from: f.now)
            let gap = (today - d + 7) % 7        // said on a Wednesday, "Wednesday" is the one before
            return Point(grain: .day, back: { k in
                if k == -1 { return gap == 0 ? f.oneDay(f.today) : nil }
                return f.oneDay(f.add(-(gap == 0 ? 7 : gap) - 7 * k, .day, f.today))
            }, end: i + 1, needs: ["sat", "sun", "mon", "wed", "fri"].contains(t), both: true)
        }
        if let p = weekendPoint(i) { return p }
        if let m = TimeReader.seasons[t] {
            let start = f.south ? (m + 5) % 12 + 1 : m
            var p = yearly(.season, i + 1) { f.day($0, start, 1).map { TimeSpan(from: $0, until: f.add(3, .month, $0)) } }
            p.needs = true
            p.describes = true
            return p
        }
        if TimeReader.parts[t] != nil {
            let first = part(t, f.today).from <= f.now ? 0 : 1
            var p = Point(grain: .part, back: { k in self.part(t, f.add(-k - first, .day, f.today)) }, end: i + 1)
            p.needs = true
            p.describes = true
            return p
        }
        if let q = quarter(i) { return q }
        if let h = TimeReader.holidayNames.match(w, i) ?? TimeReader.holidays[t].map({ _ in (t, 1) }), let rule = TimeReader.holidays[h.0] {
            var p = yearly(.day, i + h.count) { y in rule(f, y).map { TimeSpan(from: f.add(h.0 == "christmas" ? -1 : 0, .day, $0.from), until: f.add(1, .day, $0.until)) } }
            let exact = yearly(.day, 0) { rule(f, $0) }
            p.exact = exact.back
            p.describes = true
            return p
        }
        if let y = yearNumber(i), let from = f.day(y.value, 1, 1) {
            var p = fixed(TimeSpan(from: from, until: f.add(1, .year, from)), .year, y.end)
            p.needs = true
            p.describes = true
            return p
        }
        return clock(i)
    }

    /// Q3 · the third quarter.
    private func quarter(_ i: Int) -> Point? {
        let t = word(i)
        var q = 0, end = i + 1
        if t.count == 2, t.first == "q", let n = t.last?.wholeNumberValue { q = n }
        else if t == "q", let n = Said.number(w, i + 1) { q = n.value; end = n.end }
        else if let o = Said.ordinal(t), word(i + 1) == "quarter" { q = o; end = i + 2 }
        guard (1...4).contains(q) else { return nil }
        var p = yearly(.quarter, end) { f.day($0, q * 3 - 2, 1).map { TimeSpan(from: $0, until: f.add(3, .month, $0)) } }
        p.needs = true
        p.describes = true
        return p
    }

    private func weekend(_ back: Int) -> TimeSpan? {
        var d = f.today
        while f.cal.component(.weekday, from: d) != 7 { d = f.add(-1, .day, d) }
        d = f.add(-7 * back, .day, d)
        return TimeSpan(from: d, until: f.add(2, .day, d))
    }
    private func weekendPoint(_ i: Int) -> Point? {
        guard word(i) == "weekend" || word(i) == "weekends" else { return nil }
        return Point(grain: .weekend, back: { k in k < 0 ? nil : self.weekend(k) }, end: i + 1, describes: true)
    }

    /// The hours are generous: "last night" goes on till six.
    private func part(_ name: String, _ day: Date) -> TimeSpan {
        let h = TimeReader.parts[name] ?? (0, 24)
        return TimeSpan(from: f.add(h.0, .hour, day), until: f.add(h.1, .hour, day))
    }

    // MARK: - Words

    static let units: [String: Unit] = [
        "minute": .minute, "minutes": .minute, "min": .minute, "mins": .minute, "hour": .hour, "hours": .hour, "hr": .hour, "hrs": .hour,
        "day": .day, "days": .day, "night": .day, "nights": .day, "week": .week, "weeks": .week, "month": .month, "months": .month,
        "quarter": .quarter, "quarters": .quarter, "year": .year, "years": .year, "yr": .year, "yrs": .year,
    ]
    static let months: [String: Int] = {
        var t: [String: Int] = [:]
        for (i, names) in ["january jan", "february feb", "march mar", "april apr", "may", "june jun", "july jul", "august aug", "september sep sept",
                           "october oct", "november nov", "december dec"].enumerated() { names.split(separator: " ").forEach { t[String($0)] = i + 1 } }
        return t
    }()
    static let weekdays: [String: Int] = {
        var t: [String: Int] = [:]
        for (i, names) in ["sunday sun", "monday mon", "tuesday tue tues", "wednesday wed", "thursday thu thurs", "friday fri", "saturday sat"].enumerated() {
            names.split(separator: " ").forEach { t[String($0)] = i + 1 }
        }
        return t
    }()
    private static let seasons = ["spring": 3, "springtime": 3, "summer": 6, "summertime": 6, "autumn": 9, "fall": 9, "winter": 12]
    private static let parts: [String: (Int, Int)] = ["morning": (4, 12), "afternoon": (12, 18), "evening": (17, 24), "night": (18, 30)]
    private static let slices = ["early": 0, "earlier": 0, "beginning": 0, "start": 0, "mid": 1, "middle": 1, "late": 2, "later": 2, "end": 2]
    private static let notPast: Set<String> = ["next", "every", "each", "by", "upcoming", "coming", "due", "tomorrow"]
    private static let gaps: Set<String> = ["on", "in", "of", "during", "the", "at", "over", "from", "or", "and", "back", "sometime"]

    static let leads = PhraseTable<Bool>(["in", "on", "from", "during", "at", "over", "within", "of", "for", "dated", "throughout", "sometime", "sometime in", "sometime during",
        "some time in", "some time during", "back in", "back on", "way back in", "as of", "maybe", "probably", "like"].map { ($0, true) })
    private static let fixedWords = PhraseTable<String>([
        ("today", "today"), ("yesterday", "yesterday"), ("tonight", "tonight"), ("earlier today", "today"), ("later today", "today"), ("recently", "recently"),
        ("lately", "recently"), ("just now", "now"), ("a minute ago", "now"), ("a second ago", "now"), ("a moment ago", "now"), ("a few minutes ago", "now"),
        ("moments ago", "now"), ("minutes ago", "now"), ("earlier", "earlier"), ("a while ago", "while"), ("a while back", "while"), ("awhile ago", "while"),
        ("awhile back", "while"), ("while ago", "while"), ("while back", "while"), ("quite a while ago", "while"), ("some time ago", "while"), ("sometime ago", "while"),
        ("a long time ago", "long"), ("long time ago", "long"), ("a long time back", "long"), ("long ago", "long"), ("ages ago", "long"), ("forever ago", "long"),
        ("days ago", "days"), ("weeks ago", "weeks"), ("months ago", "months"), ("years ago", "years"), ("years back", "years"), ("months back", "months"),
        ("this time last year", "yeartime"), ("same time last year", "yeartime"),
    ])

    private static let holidayNames = PhraseTable<String>([
        ("christmas eve", "christmas eve"), ("christmas day", "christmas day"), ("xmas", "christmas"), ("christmas time", "christmas"), ("new year's eve", "new year's eve"),
        ("new years eve", "new year's eve"), ("new year's day", "new year"), ("new years day", "new year"), ("new year's", "new year"), ("new years", "new year"),
        ("new year", "new year"), ("valentine's day", "valentine"), ("valentines day", "valentine"), ("black friday", "black friday"), ("eid al fitr", "eid"),
        ("eid al adha", "big eid"), ("independence day", "independence"), ("mother's day", "mothers"), ("mothers day", "mothers"),
        ("father's day", "fathers"), ("fathers day", "fathers"), ("labor day", "labor"), ("boxing day", "boxing"),
    ])
    private static let holidays: [String: (TimeFrame, Int) -> TimeSpan?] = {
        func on(_ m: Int, _ d: Int) -> (TimeFrame, Int) -> TimeSpan? { { f, y in f.day(y, m, d).map(f.oneDay) } }
        func nth(_ n: Int, _ weekday: Int, _ m: Int, plus: Int = 0) -> (TimeFrame, Int) -> TimeSpan? {
            { f, y in f.day(y, m, 1).map { first in f.oneDay(f.add((weekday - f.cal.component(.weekday, from: first) + 7) % 7 + 7 * (n - 1) + plus, .day, first)) } }
        }
        /// A date that moves with the moon: looked up in that calendar for the year it falls in.
        func moon(_ m: Int, _ d: Int, days: Int) -> (TimeFrame, Int) -> TimeSpan? {
            { f, y in
                var c = Calendar(identifier: .islamicUmmAlQura)
                c.timeZone = f.cal.timeZone
                guard let start = f.day(y, 1, 1), let from = c.nextDate(after: start, matching: DateComponents(month: m, day: d), matchingPolicy: .nextTime) else { return nil }
                return TimeSpan(from: f.cal.startOfDay(for: from), until: f.add(days, .day, f.cal.startOfDay(for: from)))
            }
        }
        return ["christmas": on(12, 25), "christmas day": on(12, 25), "christmas eve": on(12, 24), "boxing": on(12, 26), "new year's eve": on(12, 31), "new year": on(1, 1),
                "halloween": on(10, 31), "valentine": on(2, 14), "independence": on(7, 4), "thanksgiving": nth(4, 5, 11), "black friday": nth(4, 5, 11, plus: 1),
                "labor": nth(1, 2, 9), "mothers": nth(2, 1, 5), "fathers": nth(3, 1, 6), "ramadan": moon(9, 1, days: 30), "eid": moon(10, 1, days: 3), "big eid": moon(12, 10, days: 4),
                "easter": { f, y in
                    let a = y % 19, b = y / 100, c = y % 100, h = (19 * a + b - b / 4 - (b - (b + 8) / 25 + 1) / 3 + 15) % 30
                    let l = (32 + 2 * (b % 4) + 2 * (c / 4) - h - c % 4) % 7, m = (a + 11 * h + 22 * l) / 451, n = h + l - 7 * m + 114
                    return f.day(y, n / 31, n % 31 + 1).map(f.oneDay)
                }]
    }()
}
