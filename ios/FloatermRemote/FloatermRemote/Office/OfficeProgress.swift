import Foundation

/// One project of office.json `projects[]`, as drawn on the phone.
struct OfficeProject: Equatable {
    let id: String?
    /// Control/bidi characters stripped, at most `OfficeProgress.maxName` characters, never empty.
    let name: String
    /// 0…100, or nil when the value was missing or of the wrong type.
    let pct: Int?
    /// At most `OfficeProgress.maxSessions`.
    let sessions: [String]

    /// "NN%", or "–" when pct is unknown.
    var pctText: String { pct.map { "\($0)%" } ?? "–" }
    /// Filled part of the bar, 0…1 (0 when pct is unknown).
    var fraction: Double { Double(pct ?? 0) / 100 }

    /// What the office page gets: `{name, pct?, sessions}` (no id, nothing else from the Mac).
    var pageValue: [String: Any] {
        var value: [String: Any] = ["name": name, "sessions": sessions]
        if let pct { value["pct"] = pct }
        return value
    }
}

/// One progress bar: its label and its percent (0…100).
struct OfficeProgressBar: Equatable {
    let label: String
    let pct: Int

    var fraction: Double { Double(pct) / 100 }
}

/// One current todo of an agent and the bars under it (none when the todo has no project).
struct OfficeTaskRow: Equatable {
    let title: String
    let bars: [OfficeProgressBar]
}

/// One checked `taskProjects` item: the todo's project (name, pct) and the todo's share of it.
struct OfficeTaskLink: Equatable {
    let name: String
    let pct: Int?
    let share: Int?

    /// ① 「<project> NN%」 and ② 「이 일 NN%」; a bar whose number is missing is left out on its own.
    var bars: [OfficeProgressBar] {
        var result: [OfficeProgressBar] = []
        if let pct { result.append(OfficeProgressBar(label: "\(name) \(pct)%", pct: pct)) }
        if let share { result.append(OfficeProgressBar(label: "이 일 \(share)%", pct: share)) }
        return result
    }

    /// What the office page gets: `{"project":{name, pct?}, "share"?}`.
    var pageValue: [String: Any] {
        var project: [String: Any] = ["name": name]
        if let pct { project["pct"] = pct }
        var value: [String: Any] = ["project": project]
        if let share { value["share"] = share }
        return value
    }
}

/// The project-progress part of office.json, checked on decode. An absent key, an empty array and a wrong-typed
/// value all read as "no bars"; decoding never fails.
/// - `projects[]`: `{id, name, pct, done, total, sessions[]}`; at most `maxProjects` kept, in order, each with at
///   most `maxSessions` sessions.
/// - `offices[].agents[]`: at most `maxAgents` read, over all rooms, in order.
/// - `agents[].taskProjects[]`: parallel to `tasks[]` (same length, same order), each item
///   `{"project":{id,name,pct},"share":N}` or `{}`. A length different from `tasks` ignores the agent's whole
///   `taskProjects`. The first `maxTasks` of both are read.
/// - pct and share are clamped to 0…100 (floored); names lose control/bidi characters and are cut to `maxName`.
struct OfficeProgress: Equatable {
    static let maxProjects = 30
    static let maxName = 40
    /// Longest todo title kept: Swift = data cap (same as the bridge). The walk page cuts titles to 60 only for
    /// display space (walk/scene.js MAX_TASK).
    static let maxTitle = 200
    static let maxSession = OfficeBridge.maxSession
    /// Count caps, applied while decoding, before anything is drawn.
    static let maxAgents = 100
    static let maxTasks = 20
    /// `taskProjects` is parallel to `tasks`, so it has the same cap.
    static let maxTaskProjects = maxTasks
    static let maxSessions = 50

    /// One agent's current todos: titles and, when its `taskProjects` was usable, one link per title.
    private struct AgentTasks: Equatable {
        let titles: [String]
        /// nil = no usable `taskProjects`; else the same count as `titles` (nil item = no project).
        let links: [OfficeTaskLink?]?
    }

    let projects: [OfficeProject]
    /// Room id → the session (agent) names in it.
    private let roomSessions: [String: [String]]
    /// Agent id → its todos. Agent ids seen more than once are left out.
    private let agents: [String: AgentTasks]

    static let empty = OfficeProgress(office: nil)

    init(office: [String: Any]?) {
        let office = office ?? [:]
        projects = Array(Self.list(office["projects"]).lazy.compactMap(Self.project).prefix(Self.maxProjects))
        var roomSessions: [String: [String]] = [:]
        var agents: [String: AgentTasks] = [:]
        var duplicates: Set<String> = []
        var left = Self.maxAgents
        for room in Self.list(office["offices"]).compactMap({ $0 as? [String: Any] }) {
            guard left > 0 else { break }
            let kept = Array(Self.list(room["agents"]).lazy.compactMap { $0 as? [String: Any] }.prefix(left))
            left -= kept.count
            if let roomID = room["id"] as? String {
                roomSessions[roomID, default: []] += kept.compactMap { Self.session($0["name"]) }
            }
            for agent in kept {
                guard let agentID = agent["id"] as? String else { continue }
                if agents[agentID] != nil { duplicates.insert(agentID) }
                agents[agentID] = Self.agentTasks(agent)
            }
        }
        duplicates.forEach { agents[$0] = nil }
        self.roomSessions = roomSessions
        self.agents = agents
    }

    /// Projects whose `sessions` include any agent of the room (`offices[].id`).
    func projects(inRoom roomID: String) -> [OfficeProject] {
        let names = Set(roomSessions[roomID] ?? [])
        return projects.filter { !names.isDisjoint(with: $0.sessions) }
    }

    /// Projects whose `sessions` include `session`.
    func projects(forSession session: String) -> [OfficeProject] {
        projects.filter { $0.sessions.contains(session) }
    }

    /// The agent's current todos (`tasks`), each with its bars.
    func taskRows(agentID: String) -> [OfficeTaskRow] {
        guard let tasks = agents[agentID] else { return [] }
        return tasks.titles.indices.map { index in
            OfficeTaskRow(title: tasks.titles[index], bars: tasks.links?[index]?.bars ?? [])
        }
    }

    // MARK: - Page data

    /// office.json as handed to the 3D office page: the Mac's `projects` and every agent's `taskProjects` are
    /// replaced by the values checked here (or removed); everything else passes as the Mac sent it.
    static func pageData(_ office: [String: Any]) -> [String: Any] {
        OfficeProgress(office: office).pageData(office)
    }

    func pageData(_ office: [String: Any]) -> [String: Any] {
        var page = office
        page["projects"] = projects.isEmpty ? nil : projects.map(\.pageValue)
        guard let rooms = office["offices"] as? [Any] else { return page }
        var done: Set<String> = []
        page["offices"] = rooms.map { item -> Any in
            guard var room = item as? [String: Any], let list = room["agents"] as? [Any] else { return item }
            room["agents"] = list.map { entry -> Any in
                guard var agent = entry as? [String: Any] else { return entry }
                agent["taskProjects"] = nil
                // Only the first entry of an id: the page draws only that one.
                guard let id = agent["id"] as? String, done.insert(id).inserted,
                      let links = agents[id]?.links, links.contains(where: { $0 != nil }) else { return agent }
                // Same count on both sides, so the page pairs each todo with its own link.
                agent["tasks"] = Array(Self.list(agent["tasks"]).prefix(links.count))
                agent["taskProjects"] = links.map { $0?.pageValue ?? [:] }
                return agent
            }
            return room
        }
        return page
    }

    // MARK: - Decoding

    private static func list(_ value: Any?) -> [Any] {
        value as? [Any] ?? []
    }

    /// A project entry; nil when it is not an object or has no usable name.
    private static func project(_ value: Any) -> OfficeProject? {
        guard let object = value as? [String: Any], let name = Self.name(object["name"]) else { return nil }
        let sessions = Array(list(object["sessions"]).lazy.compactMap(session).prefix(maxSessions))
        return OfficeProject(id: object["id"] as? String, name: name, pct: percent(object["pct"]), sessions: sessions)
    }

    private static func agentTasks(_ agent: [String: Any]) -> AgentTasks {
        let tasks = list(agent["tasks"])
        let titles = tasks.prefix(maxTasks).map { clean($0 as? String, max: maxTitle) ?? "" }
        guard let links = agent["taskProjects"] as? [Any], links.count == tasks.count else {
            return AgentTasks(titles: titles, links: nil)
        }
        return AgentTasks(titles: titles, links: links.prefix(maxTaskProjects).map(link))
    }

    /// One `taskProjects` item; nil for `{}` or anything unusable (not an object, no project object, no name).
    private static func link(_ value: Any) -> OfficeTaskLink? {
        guard let item = value as? [String: Any], let project = item["project"] as? [String: Any],
              let name = Self.name(project["name"]) else { return nil }
        return OfficeTaskLink(name: name, pct: percent(project["pct"]), share: percent(item["share"]))
    }

    /// A JSON number (not a bool), floored and clamped to 0…100.
    static func percent(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard !double.isNaN else { return nil }
        return Int(min(100, max(0, double.rounded(.down))))
    }

    /// A project name: control/bidi characters stripped, trimmed, at most `maxName` characters; nil when empty.
    static func name(_ value: Any?) -> String? {
        clean(value as? String, max: maxName)
    }

    private static func session(_ value: Any) -> String? {
        clean(value as? String, max: maxSession)
    }

    /// `text` without control/format characters, trimmed, cut to `max` characters; nil when nothing is left.
    private static func clean(_ text: String?, max: Int) -> String? {
        guard let text else { return nil }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.filter { !RemoteCommand.isUnsafe($0) })
        let trimmed = String(scalars).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(max)).trimmingCharacters(in: .whitespaces)
    }
}
