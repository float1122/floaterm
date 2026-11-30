import Foundation

/// Markdown to HTML for the file viewer. Everything is escaped before any markup is added, so raw HTML
/// in a document stays text. Images and links only allow relative paths, http and https.
enum FloatMarkdown {
    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for char in text {
            switch char {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(char)
            }
        }
        return out
    }

    /// A complete HTML page. Scripts are blocked by the content security policy.
    static func page(_ markdown: String, title: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">\
        <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy)">\
        <meta name="viewport" content="width=device-width,initial-scale=1"><title>\(escape(title))</title>\
        <style>\(css)</style></head><body><main>\(body(markdown))</main></body></html>
        """
    }

    /// No network: remote images are never requested. Local files and data URLs only; no scripts, no frames.
    static let contentSecurityPolicy = "default-src 'none'; img-src file: data:; style-src 'unsafe-inline'"

    static let css = """
    :root { color-scheme: light dark; }
    body { font: 15px/1.6 -apple-system, "Apple SD Gothic Neo", sans-serif; margin: 0; background: Canvas; color: CanvasText; }
    main { max-width: 820px; margin: 0 auto; padding: 24px 22px 48px; }
    h1,h2,h3,h4 { line-height: 1.25; margin: 1.4em 0 .5em; }
    h1 { font-size: 1.8em; border-bottom: 1px solid rgba(127,127,127,.3); padding-bottom: .3em; }
    h2 { font-size: 1.4em; border-bottom: 1px solid rgba(127,127,127,.2); padding-bottom: .2em; }
    code { font: 13px/1.5 ui-monospace, Menlo, monospace; background: rgba(127,127,127,.15); padding: .1em .35em; border-radius: 4px; }
    pre { background: rgba(127,127,127,.12); padding: 12px 14px; border-radius: 8px; overflow-x: auto; }
    pre code { background: none; padding: 0; }
    blockquote { margin: 1em 0; padding: .2em 1em; border-left: 3px solid rgba(127,127,127,.4); color: rgba(127,127,127,1); }
    table { border-collapse: collapse; margin: 1em 0; display: block; overflow-x: auto; }
    th, td { border: 1px solid rgba(127,127,127,.35); padding: 6px 10px; text-align: left; }
    th { background: rgba(127,127,127,.12); }
    img { max-width: 100%; height: auto; }
    a { color: #3b82f6; }
    hr { border: 0; border-top: 1px solid rgba(127,127,127,.35); margin: 2em 0; }
    """

    /// Block-level rendering: headings, fenced code, quotes, lists, tables, rules and paragraphs.
    static func body(_ markdown: String) -> String {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var html = ""
        var index = 0
        var paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty {
                html += "<p>\(inline(paragraph.joined(separator: " ")))</p>\n"
                paragraph.removeAll()
            }
        }
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                flush()
                var code: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                html += "<pre><code>\(escape(code.joined(separator: "\n")))</code></pre>\n"
                index += 1
                continue
            }
            if trimmed.isEmpty {
                flush()
                index += 1
                continue
            }
            if let heading = heading(trimmed) {
                flush()
                html += "<h\(heading.level)>\(inline(heading.text))</h\(heading.level)>\n"
                index += 1
                continue
            }
            if isRule(trimmed) {
                flush()
                html += "<hr>\n"
                index += 1
                continue
            }
            if trimmed.hasPrefix(">") {
                flush()
                var quoted: [String] = []
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    quoted.append(String(lines[index].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                html += "<blockquote>\(body(quoted.joined(separator: "\n")))</blockquote>\n"
                continue
            }
            if isTableStart(lines, index) {
                flush()
                let (table, next) = table(lines, from: index)
                html += table
                index = next
                continue
            }
            if let kind = listKind(trimmed) {
                flush()
                let tag = kind == .ordered ? "ol" : "ul"
                html += "<\(tag)>\n"
                while index < lines.count, let item = listItem(lines[index].trimmingCharacters(in: .whitespaces)), item.kind == kind {
                    html += "<li>\(inline(item.text))</li>\n"
                    index += 1
                }
                html += "</\(tag)>\n"
                continue
            }
            paragraph.append(trimmed)
            index += 1
        }
        flush()
        return html
    }

    /// Inline markup on an already-trimmed line: code spans, images, links, bold, italic.
    static func inline(_ text: String) -> String {
        // Split on code spans first so their contents are not formatted.
        let parts = escape(text).components(separatedBy: "`")
        var out = ""
        for (offset, part) in parts.enumerated() {
            if offset % 2 == 1 {
                out += "<code>\(part)</code>"
            } else {
                out += emphasis(links(part))
            }
        }
        return out
    }

    // MARK: Helpers

    private enum ListKind { case bullet, ordered }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.dropFirst(hashes).hasPrefix(" ") else { return nil }
        return (hashes, String(line.dropFirst(hashes + 1)).trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ line: String) -> Bool {
        let compact = line.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func listKind(_ line: String) -> ListKind? {
        listItem(line)?.kind
    }

    private static func listItem(_ line: String) -> (kind: ListKind, text: String)? {
        for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) {
            return (.bullet, String(line.dropFirst(2)))
        }
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty, line.dropFirst(digits.count).hasPrefix(". ") else { return nil }
        return (.ordered, String(line.dropFirst(digits.count + 2)))
    }

    private static func cells(_ line: String) -> [String] {
        var row = line.trimmingCharacters(in: .whitespaces)
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|") { row.removeLast() }
        return row.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func isTableStart(_ lines: [String], _ index: Int) -> Bool {
        guard index + 1 < lines.count, lines[index].contains("|") else { return false }
        let separator = lines[index + 1].trimmingCharacters(in: .whitespaces)
        guard separator.contains("-"), separator.contains("|") || separator.hasPrefix("-") else { return false }
        return cells(separator).allSatisfy { cell in
            !cell.isEmpty && cell.allSatisfy { $0 == "-" || $0 == ":" }
        }
    }

    private static func table(_ lines: [String], from start: Int) -> (String, Int) {
        let header = cells(lines[start])
        var html = "<table><thead><tr>"
        for cell in header { html += "<th>\(inline(cell))</th>" }
        html += "</tr></thead><tbody>\n"
        var index = start + 2
        while index < lines.count, lines[index].contains("|"), !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
            html += "<tr>"
            for cell in cells(lines[index]) { html += "<td>\(inline(cell))</td>" }
            html += "</tr>\n"
            index += 1
        }
        html += "</tbody></table>\n"
        return (html, index)
    }

    /// Links and images on escaped text. Only relative paths, http and https are allowed as targets.
    private static func links(_ text: String) -> String {
        var out = ""
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "[") {
            let isImage = open > rest.startIndex && rest[rest.index(before: open)] == "!"
            let prefixEnd = isImage ? rest.index(before: open) : open
            out += String(rest[..<prefixEnd])
            let afterOpen = rest.index(after: open)
            guard let close = rest[afterOpen...].firstIndex(of: "]"),
                  rest.index(after: close) < rest.endIndex, rest[rest.index(after: close)] == "(",
                  let end = rest[rest.index(after: close)...].firstIndex(of: ")") else {
                out += String(rest[prefixEnd..<rest.index(after: open)])
                rest = rest[afterOpen...]
                continue
            }
            let label = String(rest[afterOpen..<close])
            let target = String(rest[rest.index(close, offsetBy: 2)..<end])
            if isAllowed(target) {
                out += isImage
                    ? "<img src=\"\(target)\" alt=\"\(label)\">"
                    : "<a href=\"\(target)\">\(label)</a>"
            } else {
                out += label
            }
            rest = rest[rest.index(after: end)...]
        }
        out += String(rest)
        return out
    }

    private static func isAllowed(_ target: String) -> Bool {
        let lower = target.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return true }
        return !lower.contains(":") && !lower.hasPrefix("/") && !lower.hasPrefix("#") && !lower.isEmpty
    }

    /// **bold**, *italic* and _italic_ on text that may already hold tags.
    private static func emphasis(_ text: String) -> String {
        wrap(wrap(wrap(text, "**", "strong"), "*", "em"), "_", "em")
    }

    private static func wrap(_ text: String, _ delimiter: String, _ tag: String) -> String {
        let parts = text.components(separatedBy: delimiter)
        // Only complete pairs are marked up; an unpaired delimiter stays as written.
        guard parts.count > 2, parts.count % 2 == 1 else { return text }
        var out = parts[0]
        for (offset, part) in parts.dropFirst().enumerated() {
            out += offset % 2 == 0 ? "<\(tag)>\(part)" : "</\(tag)>\(part)"
        }
        return out
    }
}
