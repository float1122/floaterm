import Foundation
import Testing
@testable import Ghostty

struct FloatPaneRoleTests {
    private let controller = "C0C0C0C0-0000-0000-0000-000000000001"
    private let mail = "AAAA0000-0000-0000-0000-000000000002"
    private let appa = "BBBB0000-0000-0000-0000-000000000003"

    @Test func plainNamesPassAndOddOnesAreRefused() {
        #expect(FloatPaneRoleRules.refusal("control-room") == nil)
        #expect(FloatPaneRoleRules.refusal("appa_main.2") == nil)
        #expect(FloatPaneRoleRules.refusal("메일") == nil)
        #expect(FloatPaneRoleRules.refusal("") != nil)
        #expect(FloatPaneRoleRules.refusal("two words") != nil)
        #expect(FloatPaneRoleRules.refusal("-dash") != nil)
        #expect(FloatPaneRoleRules.refusal("a;rm") != nil)
        #expect(FloatPaneRoleRules.refusal("a\u{1B}[2J") != nil)
        #expect(FloatPaneRoleRules.refusal(String(repeating: "a", count: 41)) != nil)
    }

    @Test func controllerAnswersToFloatIdeUntilARoleIsSet() {
        var roles = FloatPaneRoleRules.Roles()
        #expect(FloatPaneRoleRules.effective(paneID: controller.lowercased(), roles: roles, controllerPaneID: controller) == "control-room")
        #expect(FloatPaneRoleRules.effective(paneID: mail, roles: roles, controllerPaneID: controller) == nil)
        roles.set(controller.lowercased(), role: "boss")
        roles.set(mail, role: "mail")
        #expect(FloatPaneRoleRules.effective(paneID: controller, roles: roles, controllerPaneID: controller) == "boss")
        #expect(FloatPaneRoleRules.effective(paneID: mail.lowercased(), roles: roles, controllerPaneID: controller) == "mail")
        roles.set(mail, role: nil)
        #expect(FloatPaneRoleRules.effective(paneID: mail, roles: roles, controllerPaneID: controller) == nil)
    }

    @Test func aRoleHeldByAnotherPaneIsFound() {
        var roles = FloatPaneRoleRules.Roles()
        roles.set(mail, role: "mail")
        let open = [controller, mail, appa]
        #expect(FloatPaneRoleRules.holder(of: "MAIL", except: appa, paneIDs: open, roles: roles, controllerPaneID: controller) == mail)
        #expect(FloatPaneRoleRules.holder(of: "mail", except: mail, paneIDs: open, roles: roles, controllerPaneID: controller) == nil)
        // The controller's default counts as taken.
        #expect(FloatPaneRoleRules.holder(of: "control-room", except: appa, paneIDs: open, roles: roles, controllerPaneID: controller) == controller)
    }

    @Test func eachNewClaudeProcessIsRenamedOnce() {
        #expect(FloatPaneRoleRules.needsRename(role: "mail", claudeStart: 100, renamedStart: nil))
        #expect(!FloatPaneRoleRules.needsRename(role: "mail", claudeStart: 100, renamedStart: 100))
        // A restart or account switch starts a new process: rename again.
        #expect(FloatPaneRoleRules.needsRename(role: "mail", claudeStart: 200, renamedStart: 100))
        #expect(!FloatPaneRoleRules.needsRename(role: nil, claudeStart: 200, renamedStart: nil))
        #expect(!FloatPaneRoleRules.needsRename(role: "mail", claudeStart: nil, renamedStart: nil))
        #expect(FloatPaneRoleRules.renameLine("mail") == "/rename mail")
    }

    @Test func rolesPersistAndSettingOneRenamesTheRunningClaudeAgain() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("roles-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = FloatPaneRoleStore(fileURL: url)
        store.set(mail.lowercased(), role: "mail")
        store.noteRenamed(mail, claudeStart: 42)
        #expect(store.renamed[mail] == 42)
        store.set(mail, role: "mailbox")
        #expect(store.renamed[mail] == nil)
        let reloaded = FloatPaneRoleStore(fileURL: url)
        #expect(reloaded.roles.role(of: mail) == "mailbox")
    }

    @Test func toolIsControllerOnlyAndTheServerDeclaresIt() throws {
        #expect(FloatControllerTools.handles("pane_set_role"))
        #expect(FloatPaneRoleTools.names == ["pane_set_role"])
        let mcp = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("float/mcp/main.swift")
        let source = try String(contentsOf: mcp, encoding: .utf8)
        #expect(source.contains("\"name\": \"pane_set_role\""))
    }
}
