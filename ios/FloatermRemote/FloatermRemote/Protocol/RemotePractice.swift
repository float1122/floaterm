import Foundation

/// One practice record from `GET /v1/practice` (read only on the phone).
struct RemotePracticeRecord: Identifiable, Equatable {
    struct Evidence: Equatable {
        let type: String
        let ref: String

        /// Plain text like `todo:ab12cd34` or `commit:1a2b3c4`.
        var label: String {
            switch type {
            case "todo": "todo:" + ref.prefix(8).lowercased()
            case "commit": "commit:" + ref.prefix(7).lowercased()
            default: type + ":" + ref.prefix(16)
            }
        }
    }

    let id: String
    let kind: String
    let title: String
    let ts: String
    let evidence: [Evidence]

    init(id: String, kind: String, title: String, ts: String, evidence: [Evidence]) {
        self.id = id
        self.kind = kind
        self.title = title
        self.ts = ts
        self.evidence = evidence
    }

    init?(_ object: [String: Any]) {
        guard let id = object["id"] as? String, let kind = object["kind"] as? String,
              ["done", "mistake", "fix", "insight"].contains(kind), let title = object["title"] as? String else { return nil }
        let evidence = (object["evidence"] as? [[String: Any]] ?? []).compactMap { item -> Evidence? in
            guard let type = item["type"] as? String, let ref = item["ref"] as? String, !ref.isEmpty else { return nil }
            return Evidence(type: type, ref: ref)
        }
        guard !evidence.isEmpty else { return nil }
        self.init(id: id, kind: kind, title: title, ts: object["ts"] as? String ?? "", evidence: evidence)
    }

    var kindLabel: String {
        switch kind {
        case "done": "한 일"
        case "mistake": "실수"
        case "fix": "고친 것"
        default: "깨달음"
        }
    }

    var refsText: String { evidence.map(\.label).joined(separator: "  ") }
}

/// The stage and the newest records of one session role. No score: only the stage and how far the next one is.
struct RemotePractice: Equatable {
    var stage: Int
    var stageName: String
    /// Records still needed for the next stage; nil at the top stage.
    var nextAt: Int?
    var records: [RemotePracticeRecord]

    init(stage: Int, stageName: String, nextAt: Int?, records: [RemotePracticeRecord]) {
        self.stage = stage
        self.stageName = stageName
        self.nextAt = nextAt
        self.records = records
    }

    init?(_ object: [String: Any]) {
        guard let stage = (object["stage"] as? NSNumber)?.intValue, (1...5).contains(stage),
              let name = object["stageName"] as? String else { return nil }
        self.init(stage: stage, stageName: name, nextAt: (object["nextAt"] as? NSNumber)?.intValue,
                  records: (object["records"] as? [[String: Any]] ?? []).compactMap(RemotePracticeRecord.init))
    }

    var nextText: String { nextAt.map { "다음 단계까지 \($0)건" } ?? "마지막 단계야" }
}

extension RemoteClient {
    func practice(session: String, limit: Int = 20) async throws -> RemotePractice {
        let object = try await request("GET", "/v1/practice?session=\(Self.query(session))&limit=\(limit)")
        guard let practice = RemotePractice(object) else { throw RemoteClientError.malformed }
        return practice
    }
}
