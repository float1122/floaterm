import Foundation

/// Made-up panes for previews and screenshots (`-FakeData YES`). No network, no keys.
enum FakeData {
    #if DEBUG
    static let devices: [RemoteDevice] = [
        ["id": "0123456789abcdef", "name": "내 폰", "pairedAt": "2026-01-01T00:00:00Z",
         "expiresAt": "2027-03-01T00:00:00Z", "lastSeen": "2026-12-04T00:00:00Z", "self": true],
        ["id": "fedcba9876543210", "name": "다른 폰", "pairedAt": "2026-02-01T00:00:00Z",
         "expiresAt": "2027-03-01T00:00:00Z", "lastSeen": NSNull(), "self": false],
    ].compactMap(RemoteDevice.init)
    #endif
    static let settings = RemoteSettings([
        "schemaVersion": 1, "revision": 1, "groups": [
            ["id": "terminal", "title": "터미널", "items": [
                ["key": "scrollbackLines", "type": "int", "value": 10000, "range": [0, 1000000], "writable": true],
                ["key": "scrollbackMegabytes", "type": "int", "value": 20, "range": [0, 1000], "writable": true],
                ["key": "showPaneHeader", "type": "bool", "value": true, "writable": true],
                ["key": "fontSize", "type": "enum", "value": "default", "options": ["default"] + (8...36).map(String.init), "writable": true],
                ["key": "fontFamily", "type": "string", "value": "", "writable": true],
                ["key": "hangulFontFamily", "type": "string", "value": "Apple SD Gothic Neo", "writable": true],
                ["key": "autoCompact", "type": "bool", "value": true, "writable": true],
                ["key": "autoCompactThreshold", "type": "int", "value": 80, "range": [50, 95], "writable": true],
                ["key": "autoCompactExclude", "type": "string", "value": "controller", "writable": true],
            ]],
            ["id": "assistant", "title": "비서 모드", "items": ["login", "signup", "purchase", "send", "post", "organize", "call", "delete"].map {
                ["key": "assistant." + $0, "type": "enum", "value": ["login", "organize"].contains($0) ? "auto" : "ask",
                 "options": ["ask", "auto", "off"], "writable": false] as [String: Any]
            }],
            ["id": "status", "title": "맥 상태", "items": [
                ["key": "accountsSignedIn", "type": "int", "value": 3, "writable": false],
                ["key": "cloudRegistered", "type": "bool", "value": true, "writable": false],
                ["key": "ownerBotRegistered", "type": "bool", "value": false, "writable": false],
                ["key": "peersCount", "type": "int", "value": 2, "writable": false],
                ["key": "hostsCount", "type": "int", "value": 1, "writable": false],
                ["key": "presetsCount", "type": "int", "value": 4, "writable": false],
            ]],
        ],
    ])!
    static let mac = PairedMac(host: "mac.example-tailnet.ts.net", port: 47_822, name: "Work Mac", device: "0123456789abcdef",
                               macKx: "", expiresAt: "2027-03-01T00:00:00Z")

    static let panes: [RemotePane] = [
        RemotePane(id: "A1", title: "controller", sessionName: "controller", role: "controller", state: "working", isController: true,
                   busy: true, profileName: "Account 1", remaining5h: 64, tail: """
                   ⏺ Reading 3 files…
                   ⏺ Plan: split the parser, then add tests
                     ⎿ 2 subagents running
                   ✻ Working… (42s · esc to interrupt)
                   """),
        RemotePane(id: "B2", title: "build", sessionName: "build", role: "worker", state: "idle", isController: false,
                   profileName: "Account 2", remaining5h: 88, tail: """
                   $ make test
                   ok   parser        0.41s
                   ok   server        1.12s
                   PASS (37 tests)
                   $
                   """),
        RemotePane(id: "C3", title: "docs", sessionName: "docs", role: "worker", state: "question", isController: false,
                   profileName: "Account 1", remaining5h: 64, tail: """
                   Edit file docs/guide.md
                   Do you want to make this edit?
                   ❯ 1. Yes
                     2. No, and tell Claude what to do
                   """, profileID: "p1",
                   prompt: RemotePrompt(hash: "0f1e2d3c4b5a6978", title: "Edit file", detail: "docs/guide.md",
                                        question: "Do you want to make this edit?",
                                        options: [.init(number: 1, label: "Yes"), .init(number: 2, label: "No, and tell Claude what to do")])),
        RemotePane(id: "D4", title: "deploy", sessionName: "deploy", role: nil, state: "done", isController: false,
                   profileName: "Account 3", remaining5h: 12, tail: """
                   $ export API_TOKEN=‹가림›
                   uploading build 214… done
                   health check: 200 OK
                   """),
    ]

    static let profiles = [RemoteProfile(id: "p1", name: "Account 1"), RemoteProfile(id: "p2", name: "Account 2"),
                           RemoteProfile(id: "p3", name: "Account 3")]

    /// Stage 4 without a Mac: a working pane refuses a line with the Mac's own words; everything else goes through.
    static func refusal(for command: RemoteCommand, pane: RemotePane) -> String? {
        if case .send = command, pane.state == "working" {
            return "Claude가 아직 작업 중이거나 답을 기다리는 중이라 안 보냈어 (state: running)"
        }
        return nil
    }

    /// One sample owner link (example.com only).
    static let links = [OwnerLink(name: "예시 서비스", url: URL(string: "https://example.com")!)]

    static func text(for pane: String) -> RemotePaneText? {
        guard let row = panes.first(where: { $0.id == pane }) else { return nil }
        let body = (1...18).map { "  line \($0) of earlier output" }.joined(separator: "\n") + "\n" + (row.tail ?? "")
        return RemotePaneText(pane: pane, hash: "0000000000000000", text: body, redacted: body.components(separatedBy: "‹가림›").count - 1,
                              truncated: false)
    }

    // MARK: Stage 3 (chat, cards, avatar) — all made up.

    static let messages: [RemoteChatMessage] = [
        RemoteChatMessage(id: "a101", from: "owner", ts: "2027-01-15T09:00:00Z", text: "오늘 빌드 어디까지 됐어?", state: "read"),
        RemoteChatMessage(id: "c1736931605000a1b2", from: "controller", ts: "2027-01-15T09:00:05Z",
                          text: "파서 나누기 끝났고 테스트 37개 다 통과했어. 문서 칸은 수정 허락을 기다리는 중이야."),
        RemoteChatMessage(id: "a102", from: "owner", ts: "2027-01-15T09:01:00Z", text: "좋아. 배포는 내가 정할게", state: "read"),
        RemoteChatMessage(id: "c1736931670000c3d4", from: "controller", ts: "2027-01-15T09:01:10Z",
                          text: "그럼 배포 방법을 골라 줘. 위 카드에 두 가지 적어 뒀어."),
    ]

    static let asks: [RemoteAsk] = [
        RemoteAsk(id: "q-1", kind: "code", title: "로그인 인증 코드를 알려 줘", detail: "example.com 이 보낸 6자리 코드가 필요해.",
                  sessionName: "build", choices: [], takesCode: true),
        RemoteAsk(id: "q-2", kind: "approve", title: "이 수정 허락할까?", detail: "docs/guide.md 를 고치려고 해.",
                  sessionName: "docs", choices: ["허락", "거절"], takesCode: false),
    ]

    static let decisions: [RemoteDecision] = [
        RemoteDecision(id: "d-7", title: "배포를 어떻게 할까?", from: "deploy",
                       options: [.init(id: "a", label: "지금 바로 전체 배포"), .init(id: "b", label: "10%만 먼저 내보내기")],
                       recommend: "b"),
    ]

    /// Stage 3b: a made-up practice page (`worker-a` style data, fake refs).
    static let practice = RemotePractice(stage: 2, stageName: "익힘", nextAt: 41, records: [
        RemotePracticeRecord(id: "p0a1b2c3d4e5f", kind: "done", title: "파서를 둘로 나누고 테스트 37개 통과", ts: "2027-01-15T09:00:00Z",
                             evidence: [.init(type: "todo", ref: "AB12CD34-0000-4000-8000-000000000001"),
                                        .init(type: "commit", ref: "1a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d")]),
        RemotePracticeRecord(id: "p1b2c3d4e5f60", kind: "insight", title: "큰 파일은 먼저 쪼개고 고치면 빨라", ts: "2027-01-14T18:00:00Z",
                             evidence: [.init(type: "mem", ref: "4021")]),
    ])

    /// Two generations drawn from plain shapes.
    static let avatars: [RemoteAvatar] = [
        avatar(gen: 2, model: "model-b", face: "#8FD3FE", cheek: "#FF8FA3", mouth: [["M", 22, 42], ["Q", 32, 50, 42, 42]]),
        avatar(gen: 1, model: "model-a", face: "#FFCC88", cheek: "#E07A5F", mouth: [["M", 24, 44], ["L", 40, 44]]),
    ]

    private static func avatar(gen: Int, model: String, face: String, cheek: String, mouth: [[Any]]) -> RemoteAvatar {
        let shape: [String: Any] = [
            "v": 1, "viewBox": [0, 0, 64, 64],
            "background": ["linear": ["x1": 0, "y1": 0, "x2": 64, "y2": 64,
                                      "stops": [["offset": 0, "color": "#203040"], ["offset": 1, "color": "#405060"]]]],
            "elements": [
                ["type": "circle", "cx": 32, "cy": 32, "r": 24, "fill": face, "stroke": ["color": "#102030", "width": 2]],
                ["type": "ellipse", "cx": 24, "cy": 28, "rx": 3, "ry": 4, "fill": "#102030"],
                ["type": "ellipse", "cx": 40, "cy": 28, "rx": 3, "ry": 4, "fill": "#102030"],
                ["type": "circle", "cx": 18, "cy": 38, "r": 4, "fill": cheek, "opacity": 0.6],
                ["type": "circle", "cx": 46, "cy": 38, "r": 4, "fill": cheek, "opacity": 0.6],
                ["type": "path", "d": mouth, "stroke": ["color": "#102030", "width": 3]],
            ],
        ]
        return RemoteAvatar(["gen": gen, "modelID": model, "createdAt": "2027-01-1\(gen)T00:00:00Z",
                             "note": gen == 2 ? "1세대를 보고 눈매를 다듬었어" : "처음 그린 얼굴", "shape": shape])!
    }
}

extension FakeData {
    static let dashboard: [RemoteDashboardCard] = [
        RemoteDashboardCard(["key": "example", "title": "Example", "rows": [
            ["label": "items", "today": 12, "yesterday": 9, "d7": 70, "total": 900]
        ], "now": 3, "note": "Preview data", "updatedAt": "2026-01-31T12:00:00Z"]),
        RemoteDashboardCard(["key": "example_error", "error": "timeout"]),
    ].compactMap { $0 }
}
