import Foundation
import Testing
@testable import Ghostty

struct FloatNoteToolsTests {
    private let pane = "11111111-2222-3333-4444-555555555555"

    private func build(_ tool: String, _ args: [String: Any] = [:], scope: String? = "floatterm",
                       controller: Bool = false) -> Result<FloatNoteTools.Request, FloatBrowserControl.ControlError> {
        FloatNoteTools.request(tool: tool, paneID: pane, scope: scope, args: args, sessionID: "s-1",
                               isController: controller, secrets: ["dummy-pw-123"])
    }

    private func stdin(_ result: Result<FloatNoteTools.Request, FloatBrowserControl.ControlError>) throws -> [String: Any] {
        let text = try #require(try result.get().stdin)
        let json = try JSONSerialization.jsonObject(with: Data(text.utf8))
        return try #require(json as? [String: Any])
    }

    @Test func setSendsTheValueOnStdinNeverAsAnArgument() throws {
        let result = build("note_set", ["slot": "task", "key": "남은단계", "value": "B 빌드", "source": "msg 1001"])
        let req = try result.get()
        #expect(req.arguments == ["note", "set", "--pane", pane, "--scope", "floatterm"])
        #expect(!req.arguments.contains("B 빌드"))
        let body = try stdin(result)
        #expect(body["value"] as? String == "B 빌드")
        #expect(body["source"] as? String == "msg 1001")
        #expect(body["session_id"] as? String == "s-1")
        #expect(body["secrets"] as? [String] == ["dummy-pw-123"])
    }

    @Test func deleteAndListArguments() throws {
        let del = build("note_delete", ["slot": "carry", "key": "repo"])
        #expect(try del.get().arguments == ["note", "delete", "--pane", pane, "--scope", "floatterm"])
        #expect(try stdin(del)["value"] == nil)
        #expect(try build("note_list").get() == .init(arguments: ["note", "list", "--pane", pane, "--scope", "floatterm"], stdin: nil))
        #expect(try build("note_list", scope: nil).get().arguments == ["note", "list", "--pane", pane])
    }

    @Test func refusals() {
        #expect((try? build("notes_all").get()) == nil)
        #expect((try? build("notes_all", controller: true).get()) == .init(arguments: ["note", "list-all"], stdin: nil))
        #expect((try? build("note_set", ["slot": "other", "key": "k", "value": "v"]).get()) == nil)
        #expect((try? build("note_set", ["slot": "carry", "key": "k", "value": "v"], scope: nil).get()) == nil)
        #expect((try? build("note_set", ["slot": "task", "key": "k", "value": "v"], scope: nil).get()) != nil)
        #expect((try? build("note_set", ["slot": "task", "key": "", "value": "v"]).get()) == nil)
        #expect((try? build("note_set", ["slot": "task", "key": "k"]).get()) == nil)
    }

    @Test func repliesReadTheCLIAnswer() {
        let json = { (s: String) in Data(s.utf8) }
        #expect((try? FloatNoteTools.reply(tool: "note_set", status: 0, data: json(#"{"ok":true,"result":"added"}"#)).get().text) == "넣었어")
        #expect((try? FloatNoteTools.reply(tool: "note_set", status: 0, data: json(#"{"ok":true,"result":"updated"}"#)).get().text) == "고쳤어")
        #expect((try? FloatNoteTools.reply(tool: "note_delete", status: 0, data: json(#"{"ok":true,"result":"missing"}"#)).get().text) == "그런 키가 없어")
        guard case .failure(let refused) = FloatNoteTools.reply(tool: "note_set", status: 0, data: json(#"{"ok":false,"error":"비밀값으로 보여서 저장 안 했어"}"#)) else {
            Issue.record("expected a refusal"); return
        }
        #expect(refused.message.contains("비밀값"))
        #expect((try? FloatNoteTools.reply(tool: "note_list", status: 1, data: Data()).get()) == nil)
        let listed = try? FloatNoteTools.reply(tool: "note_list", status: 0, data: json(
            #"{"ok":true,"scope":"floatterm","task":[{"key":"약속","value":"06:00 적용 뒤 확인","source":"msg 1001"}],"carry":[]}"#)).get().text
        #expect(listed == "[task — 끝낼 때까지, 이 패널]\n- 약속: 06:00 적용 뒤 확인 (msg 1001)\n[carry — 다음에도, 역할 floatterm]\n(없음)")
    }

    @Test func sessionStartPrintsTheNotes() {
        #expect(FloatMemoryBridge.hookScript.contains(#"note render --pane "$id" --scope "$role" 2>/dev/null"#))
    }
}
