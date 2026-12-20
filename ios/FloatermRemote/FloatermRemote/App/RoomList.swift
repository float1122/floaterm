import Foundation

/// One room in the 「대화」 tab: the controller chat and the alerts. More rooms get their own case and place in
/// `fixedOrder`.
enum RoomID: String, Hashable, CaseIterable {
    case controller, alerts

    /// The order on a tie (same last activity, or none): controller, alerts.
    static let fixedOrder: [RoomID] = [.controller, .alerts]

    var title: String {
        switch self {
        case .controller: "컨트롤러"
        case .alerts: "알림"
        }
    }

    var icon: String {
        switch self {
        case .controller: "bubble.left.and.bubble.right"
        case .alerts: "bell"
        }
    }

    /// The grey second line of a room with nothing in it yet.
    var emptyPreview: String {
        switch self {
        case .controller: "아직 대화 없음"
        case .alerts: "알림 없음"
        }
    }

    var rank: Int { Self.fixedOrder.firstIndex(of: self) ?? Self.fixedOrder.count }

    /// The room open at launch for screenshots (`-Screen`). No option, `rooms` and other tabs: the list.
    /// `alerts-room`: 알림. Any other screen opened on the chat before the room list, so it opens 컨트롤러.
    static func launchPath(screen: String?) -> [RoomID] {
        switch screen ?? "" {
        case "", "rooms", "profile", "dashboard": []
        case "alerts-room": [.alerts]
        default: [.controller]
        }
    }
}

/// What a room row shows: the last preview, when that was, and the unread count.
struct RoomSummary: Identifiable, Equatable {
    let id: RoomID
    var preview: String
    var lastAt: Date?
    var unread: Int

    var title: String { id.title }
    /// No preview yet: the row shows the room's placeholder instead of a blank line.
    var isEmpty: Bool { preview.isEmpty }
    var shownPreview: String { isEmpty ? id.emptyPreview : preview }
}

/// Built on the phone from what it already has (no Mac route): sorting, previews and the row time.
enum RoomList {
    static let previewLimit = 80

    /// Newest activity first, like Telegram. A room without any time goes below the ones with a time; a tie keeps
    /// `RoomID.fixedOrder`.
    static func sorted(_ rooms: [RoomSummary]) -> [RoomSummary] {
        rooms.sorted { a, b in
            switch (a.lastAt, b.lastAt) {
            case let (x?, y?) where x != y: return x > y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.id.rank < b.id.rank
            }
        }
    }

    /// One short line: control, format (bidi overrides and isolates included) and separator characters removed,
    /// runs of whitespace and line breaks made one space, at most `previewLimit` characters (an ellipsis when cut).
    static func preview(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.properties.generalCategory == .lineSeparator
                || scalar.properties.generalCategory == .paragraphSeparator {
                pendingSpace = !scalars.isEmpty
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format: continue
            default: break
            }
            if (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value) { continue }
            if pendingSpace { scalars.append(" ") }
            pendingSpace = false
            scalars.append(scalar)
        }
        let line = String(scalars)
        guard line.count > previewLimit else { return line }
        return String(line.prefix(previewLimit - 1)) + "…"
    }

    /// The text the chat list shows for a stored message, else its file's name.
    static func chatPreview(_ message: RemoteChatMessage) -> String {
        let text = preview(message.text)
        return text.isEmpty ? preview(message.attachment?.name ?? "") : text
    }

    /// The owner's own message still in the send queue.
    static func queuedPreview(_ item: ChatQueue.Item) -> String {
        let text = preview(item.text)
        return text.isEmpty ? preview(item.attachment?.name ?? "") : text
    }

    private static let plainStamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let fractionalStamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// An ISO-8601 time from the Mac, with or without fractional seconds; nil when it does not parse.
    static func date(_ ts: String) -> Date? {
        plainStamp.date(from: ts) ?? fractionalStamp.date(from: ts)
    }

    private static let koreaClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let koreaDay: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        formatter.dateFormat = "M/d"
        return formatter
    }()

    /// "HH:mm" for today, else "M/d" (Korea time).
    static func timeLabel(_ date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul") ?? .current
        return calendar.isDate(date, inSameDayAs: now) ? koreaClock.string(from: date) : koreaDay.string(from: date)
    }
}

extension AppModel {
    /// The 「대화」 tab's rows, sorted. 알림 is left out when the Mac has no `GET /v1/alerts` (older Mac).
    var rooms: [RoomSummary] {
        var rows = [controllerRoom]
        if !alertsUnsupported { rows.append(alertsRoom) }
        return RoomList.sorted(rows)
    }

    /// The last stored message or the owner's own newer message still in the queue (so a send bumps the room
    /// right away). This chat keeps no read marker, so the row shows no unread count.
    private var controllerRoom: RoomSummary {
        let last = messages.last
        var preview = last.map(RoomList.chatPreview) ?? ""
        var lastAt = last.flatMap { RoomList.date($0.ts) }
        if let queued = queue.items.last, lastAt.map({ queued.createdAt > $0 }) ?? true {
            preview = RoomList.queuedPreview(queued)
            lastAt = queued.createdAt
        }
        return RoomSummary(id: .controller, preview: preview, lastAt: lastAt, unread: 0)
    }

    /// The newest alert's title (what the alerts list shows). Unread is `unreadAlerts`. A deduped repeat keeps its
    /// place in the list, so the newest is picked by time (the later row on a tie).
    private var alertsRoom: RoomSummary {
        let last = alerts.reversed().max {
            (RoomList.date($0.ts) ?? .distantPast) < (RoomList.date($1.ts) ?? .distantPast)
        }
        return RoomSummary(id: .alerts, preview: last.map { RoomList.preview($0.title) } ?? "",
                           lastAt: last.flatMap { RoomList.date($0.ts) }, unread: unreadAlerts)
    }

    /// A chat, card or 화면 push (「대화하기」): the 「대화」 tab with the 컨트롤러 room open.
    func openControllerRoom() {
        selectedTab = AppTab.chat.rawValue
        roomPath = [.controller]
    }
}
