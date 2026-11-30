import Foundation

/// What happened in a pane's browser between tool calls (popups, page moves,
/// downloads, held dialogs), appended to the next tool result so the pane's
/// Claude learns about it without polling.
struct FloatBrowserEvents {
    static let limit = 20

    private(set) var pending: [String] = []
    /// Download id → last reported state, to report each change once.
    private var downloads: [UUID: String] = [:]

    mutating func note(_ event: String) {
        pending.append(event)
        if pending.count > Self.limit { pending.removeFirst(pending.count - Self.limit) }
    }

    /// The pending events plus download changes since the last drain; clears them.
    mutating func drain(downloadItems: [(id: UUID, name: String, state: String)]) -> [String] {
        for item in downloadItems where downloads[item.id] != item.state {
            downloads[item.id] = item.state
            note("다운로드 \(item.state): \(Self.pageText(item.name))")
        }
        defer { pending = [] }
        return pending
    }

    /// A URL as events show it: no query or fragment (tokens live there).
    static func bare(_ url: URL?) -> String {
        guard let url else { return "about:blank" }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        parts.query = nil
        parts.fragment = nil
        return parts.string ?? url.absoluteString
    }

    /// Page-supplied text (a dialog message, a file name) for a tool result: one line,
    /// at most `limit` characters, JSON-quoted and labeled, so it cannot pass for a
    /// line Floaterm wrote.
    static func pageText(_ text: String, limit: Int = 120) -> String {
        let flat = String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : $0
        }))
        let line = flat.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        let cut = line.count > limit ? String(line.prefix(limit)) + "…" : line
        let data = try? JSONSerialization.data(withJSONObject: cut, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return "페이지 글 " + (data.map { String(decoding: $0, as: UTF8.self) } ?? "\"\"")
    }

    static func appended(to text: String, _ events: [String]) -> String {
        guard !events.isEmpty else { return text }
        return text + "\n\n## 그사이 일어난 일\n" + events.map { "- " + $0 }.joined(separator: "\n")
    }
}

extension FloatDownloads.Item {
    var eventState: String {
        switch state {
        case .running: return "시작"
        case .finished: return "완료"
        case .failed(let reason): return "실패 (\(reason))"
        }
    }
}
