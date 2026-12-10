import Foundation

/// Tidying of an internet app's to-do text before it is checked and stored: an empty title taken from the
/// detail's first line, an overlong title cut, and time zone names or UTC offsets written as KST.
enum FloatTodoInput {
    /// A title taken from the detail is at most this many characters.
    static let derivedTitleLimit = 80

    /// The first line of `detail` with text in it, without markdown marks, at most `derivedTitleLimit`
    /// characters. nil when no line has text.
    static func titleFromDetail(_ detail: String) -> String? {
        for line in detail.components(separatedBy: .newlines) {
            var text = replace(line, leadingMarks, with: "")
            text = replace(text, links, with: "$1")
            text = replace(text, inlineMarks, with: "")
            text = text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            return String(text.prefix(derivedTitleLimit)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// `title` cut to `chars` characters and `bytes` UTF-8 bytes (whole characters only).
    static func cut(_ title: String, chars: Int, bytes: Int) -> String {
        var out = String(title.prefix(chars))
        while out.utf8.count > bytes { out.removeLast() }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Times written in another zone, rewritten in KST:
    /// - an ISO time with `T` and an offset ("2026-12-10T15:00+05:30") becomes the same instant in KST
    ///   ("2026-12-10T18:30 KST"); a date, a space and a time range ("2026-12-10 10:00-12:00") is not ISO;
    /// - "HH:MM", or a range "HH:MM-HH:MM", right before "UTC±N", "GMT±HH:MM" or an IANA name ("Area/City",
    ///   its offset at `now`, so with daylight saving) moves by the difference to +9, with "(+1일)"/"(-1일)"
    ///   when the day changes;
    /// - a known zone with no time before it becomes the word KST;
    /// - a zone the system does not know, or an offset no zone has (past −12…+14), stays as written, time too.
    static func kst(_ text: String, now: Date = Date()) -> String {
        guard !text.isEmpty else { return text }
        var out = replacing(text, isoTimes) { isoInKST($0) }
        out = replacing(out, zonedClockTimes) { clockInKST($0, now: now) }
        out = replacing(out, ianaNames) { m in offset(of: group(m.0, 0, m.1) ?? "", now: now) == nil ? nil : "KST" }
        out = replacing(out, namedOffsets) { m in
            offset(of: squeezed(group(m.0, 0, m.1) ?? ""), now: now) == nil ? nil : "KST"
        }
        out = replace(out, doubled, with: "KST")
        return out
    }

    private static func squeezed(_ zone: String) -> String {
        zone.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\u{2212}", with: "-")
    }

    static let seoul = TimeZone(identifier: "Asia/Seoul") ?? TimeZone(secondsFromGMT: 9 * 3600)!

    /// Seconds east of UTC for "UTC+11", "GMT-03:30" or an IANA name; nil when unknown or out of range.
    static func offset(of zone: String, now: Date) -> Int? {
        if let m = namedOffsetParts.firstMatch(in: zone, range: NSRange(zone.startIndex..., in: zone)) {
            let sign = group(m, 1, zone) == "+" ? 1 : -1
            guard let h = Int(group(m, 2, zone) ?? ""), let min = Int(group(m, 3, zone) ?? "0"), min < 60 else { return nil }
            let seconds = sign * (h * 3600 + min * 60)
            // Real zones run from UTC−12 to UTC+14.
            guard (-12 * 3600)...(14 * 3600) ~= seconds else { return nil }
            return seconds
        }
        return TimeZone(identifier: zone)?.secondsFromGMT(for: now)
    }

    /// "2026-12-10T15:00+05:30" → "2026-12-10T18:30 KST"; nil (left as is) when it is not a real time.
    private static func isoInKST(_ m: (NSTextCheckingResult, String)) -> String? {
        let (match, text) = m
        guard let date = group(match, 1, text), let h = Int(group(match, 2, text) ?? ""), let min = Int(group(match, 3, text) ?? ""),
              let off = offset(of: "UTC" + (group(match, 5, text) ?? "") + (group(match, 6, text) ?? "") + ":" + (group(match, 7, text) ?? "00"), now: Date()),
              h < 24, min < 60 else { return nil }
        let parts = date.split(separator: "-").compactMap { Int($0) }
        let seconds = group(match, 4, text)
        guard parts.count == 3, let zone = TimeZone(secondsFromGMT: off) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let wanted = DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: h, minute: min, second: Int(seconds ?? "0") ?? 0)
        guard wanted.isValidDate(in: calendar), let instant = calendar.date(from: wanted) else { return nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = seoul
        format.dateFormat = seconds == nil ? "yyyy-MM-dd'T'HH:mm" : "yyyy-MM-dd'T'HH:mm:ss"
        return format.string(from: instant) + " KST"
    }

    /// "15:00 UTC+11" → "13:00 KST"; "23:30 GMT+05:30" → "03:00 KST (+1일)"; "10:00-11:30 UTC+11" →
    /// "08:00-09:30 KST". nil (left as written) for an unknown zone or a clock that is not a time.
    private static func clockInKST(_ m: (NSTextCheckingResult, String), now: Date) -> String? {
        let (match, text) = m
        guard let h = Int(group(match, 1, text) ?? ""), let min = Int(group(match, 2, text) ?? ""), h < 24, min < 60,
              let zone = group(match, 6, text) ?? group(match, 7, text),
              let off = offset(of: squeezed(zone), now: now) else { return nil }
        let shift = (seoul.secondsFromGMT(for: now) - off) / 60
        let start = moved(h * 60 + min, by: shift)
        guard let sep = group(match, 3, text) else { return start.clock + " KST" + mark(start.day) }
        guard let h2 = Int(group(match, 4, text) ?? ""), let min2 = Int(group(match, 5, text) ?? ""), h2 < 24, min2 < 60 else {
            return nil
        }
        let end = moved(h2 * 60 + min2, by: shift)
        if start.day == end.day { return start.clock + sep + end.clock + " KST" + mark(end.day) }
        return start.clock + mark(start.day) + sep + end.clock + " KST" + mark(end.day)
    }

    /// Minutes of the day moved by `shift` minutes: "HH:MM" and how many days it crossed.
    private static func moved(_ minutes: Int, by shift: Int) -> (clock: String, day: Int) {
        let total = minutes + shift
        let day = Int((Double(total) / 1440).rounded(.down))
        let clock = ((total % 1440) + 1440) % 1440
        return (String(format: "%02d:%02d", clock / 60, clock % 60), day)
    }

    private static func mark(_ day: Int) -> String {
        day == 0 ? "" : day > 0 ? " (+\(day)일)" : " (\(day)일)"
    }

    // MARK: Patterns

    private static let leadingMarks = try! NSRegularExpression(
        pattern: #"^\s*(?:(?:#{1,6}|>|[-*+]|\d{1,3}[.)]|\[[ xX]\])\s*)+"#)
    private static let links = try! NSRegularExpression(pattern: #"!?\[([^\]]*)\]\([^)]*\)"#)
    private static let inlineMarks = try! NSRegularExpression(pattern: #"\*\*|__|~~|`|(?<!\w)[*_](?=\S)|(?<=\S)[*_](?!\w)"#)
    private static let ianaNames = try! NSRegularExpression(
        pattern: #"\b(?:Africa|America|Antarctica|Arctic|Asia|Atlantic|Australia|Europe|Indian|Pacific|Etc)/[A-Za-z][A-Za-z0-9_+\-]*(?:/[A-Za-z][A-Za-z0-9_+\-]*)?"#)
    private static let namedOffsets = try! NSRegularExpression(
        pattern: #"\b(?:UTC|GMT)\s*[+\-\x{2212}]\s*\d{1,2}(?::?\d{2})?(?!\d)"#)
    private static let namedOffsetParts = try! NSRegularExpression(pattern: #"^(?:UTC|GMT)([+\-\x{2212}])(\d{1,2})(?::?(\d{2}))?$"#)
    private static let isoTimes = try! NSRegularExpression(
        pattern: #"(\d{4}-\d{2}-\d{2})T(\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?([+\-\x{2212}])(\d{2})(?::?(\d{2}))?(?!\d)"#)
    private static let zone = #"(?:UTC|GMT)\s*[+\-\x{2212}]\s*\d{1,2}(?::?\d{2})?(?!\d)|\b(?:Africa|America|Antarctica|Arctic|Asia|Atlantic|Australia|Europe|Indian|Pacific|Etc)/[A-Za-z][A-Za-z0-9_+\-]*(?:/[A-Za-z][A-Za-z0-9_+\-]*)?"#
    private static let zonedClockTimes = try! NSRegularExpression(
        pattern: #"(?<![\w.:])(\d{1,2}):(\d{2})(?::\d{2})?(?:\s*([-\x{2013}~])\s*(\d{1,2}):(\d{2})(?::\d{2})?)?\s*(?:\(\s*("# + zone + #")\s*\)|("# + zone + #"))"#)
    private static let doubled = try! NSRegularExpression(pattern: #"KST(?:\s*\(\s*KST\s*\)|\s+KST)+"#)

    private static func replace(_ text: String, _ pattern: NSRegularExpression, with template: String) -> String {
        pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    /// Each match replaced by what `make` returns for it; nil keeps the match as it was.
    private static func replacing(_ text: String, _ pattern: NSRegularExpression,
                                  _ make: ((NSTextCheckingResult, String)) -> String?) -> String {
        let out = NSMutableString(string: text)
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let new = make((match, text)) else { continue }
            out.replaceCharacters(in: match.range, with: new)
        }
        return out as String
    }

    private static func group(_ match: NSTextCheckingResult, _ index: Int, _ text: String) -> String? {
        guard index < match.numberOfRanges, let range = Range(match.range(at: index), in: text) else { return nil }
        return String(text[range])
    }
}
