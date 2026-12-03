import Foundation
import Security
import Testing
@testable import Ghostty

/// Settings ▸ 기억 ▸ 법률검토: self-only Keychain OC key + 0600 key file, `floatterm-legal` MCP
/// registration, and `legal-review` skill install/disable.
struct FloatLegalMCPTests {
    private static let sampleKey = "oc-sample-SECRET-9a8b7c"

    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "floatterm-legal-mcp-\(UUID().uuidString)")!
    }

    private func scratchDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("floatterm-legal-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// In-memory stand-in for the Keychain item.
    private final class FakeStore: FloatSecretStore {
        var value: Data?
        init(value: Data? = nil) { self.value = value }
        func access() -> FloatSecretAccess { .entries([["me"]]) }
        func read() -> FloatSecretRead { value.map { .found($0) } ?? .missing }
        func add(_ secret: Data) -> FloatSecretAdd {
            guard value == nil else { return .duplicate }
            value = secret
            return .added
        }
        func delete() -> OSStatus {
            value = nil
            return errSecSuccess
        }
    }

    // MARK: MCP registration

    @Test func registerCommandContainsServerEnvAndScriptNeverTheKey() throws {
        let keyPath = "/tmp/FloatTerm Support/legal-mcp/oc.key"
        let logPath = "/tmp/FloatTerm Support/legal-mcp/logs"
        let scriptPath = "/Applications/FloatTerm.app/Contents/Resources/legal-mcp/run_server.py"
        let quote = FloatClaudeBridge.shellQuoted

        let fresh = try #require(FloatLegalMCP.registerScript(
            existing: nil, serverScript: scriptPath, keyFile: keyPath, logDir: logPath, quote: quote))
        #expect(fresh.contains("floatterm-legal"))
        #expect(fresh.contains("LAW_OC_FILE=\(keyPath)"))
        #expect(fresh.contains("LEGAL_MCP_LOG_DIR=\(logPath)"))
        #expect(fresh.contains("run_server.py"))
        #expect(fresh.contains("/usr/bin/env"))
        #expect(fresh.contains("'-B' '-E' '-s'"))
        #expect(!fresh.contains(Self.sampleKey))

        let desired = FloatLegalMCP.desiredEntry(serverScript: scriptPath, keyFile: keyPath, logDir: logPath)
        #expect(FloatLegalMCP.registerScript(
            existing: desired, serverScript: scriptPath, keyFile: keyPath, logDir: logPath, quote: quote) == nil)

        let old = FloatMCPRegistration.Entry(
            command: "/usr/bin/env",
            args: ["python3", "-B", "-E", "-s", "/Apps/Old.app/Contents/Resources/legal-mcp/run_server.py"],
            env: ["LAW_OC_FILE": "/old/oc.key", "LEGAL_MCP_LOG_DIR": "/old/logs"])
        let swap = try #require(FloatLegalMCP.registerScript(
            existing: old, serverScript: scriptPath, keyFile: keyPath, logDir: logPath, quote: quote))
        #expect(swap.hasPrefix("claude mcp remove --scope user floatterm-legal >/dev/null 2>&1 && "))
        #expect(swap.contains("LAW_OC_FILE=\(keyPath)"))
        #expect(swap.contains("LAW_OC_FILE=/old/oc.key"))
        #expect(!swap.contains(Self.sampleKey))

        #expect(FloatLegalMCP.unregisterScript(existing: nil) == nil)
        #expect(FloatLegalMCP.unregisterScript(existing: old) == "claude mcp remove --scope user floatterm-legal")
    }

    @Test func registeredConfigReadsEnvAndArgsForLegalServer() throws {
        let json = """
        {"mcpServers":{"floatterm-legal":{"type":"stdio","command":"/usr/bin/env",\
        "args":["python3","-B","-E","-s","/Apps/F.app/Contents/Resources/legal-mcp/run_server.py"],\
        "env":{"LAW_OC_FILE":"/tmp/oc.key","LEGAL_MCP_LOG_DIR":"/tmp/logs"}}}}
        """
        let entry = try #require(FloatLegalMCP.registered(inConfig: Data(json.utf8)))
        #expect(entry.command == "/usr/bin/env")
        #expect(entry.args == ["python3", "-B", "-E", "-s", "/Apps/F.app/Contents/Resources/legal-mcp/run_server.py"])
        #expect(entry.env == ["LAW_OC_FILE": "/tmp/oc.key", "LEGAL_MCP_LOG_DIR": "/tmp/logs"])
        #expect(FloatLegalMCP.registered(inConfig: Data(#"{"mcpServers":{}}"#.utf8)) == nil)
    }

    // MARK: Keychain store, 0600 key file, 0700 dirs, setting

    @Test func keyFileIs0600In0700DirAndEmptiedWhenOff() throws {
        let root = try scratchDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let legalDir = FloatLegalMCP.directory(support: root)
        let file = FloatLegalMCP.keyFile(support: root)
        let logDir = FloatLegalMCP.logDirectory(support: root)

        #expect(FloatLegalOCKey.service == "do.float.term.legal-oc")
        let store = FakeStore()
        let key = FloatLegalOCKey(store: store, file: file, selfApp: "me")
        #expect(!key.isStored)
        #expect(!key.writeFile())

        #expect(key.save("  \(Self.sampleKey)\n"))
        #expect(key.isStored)
        #expect(key.read() == Self.sampleKey)
        #expect(key.writeFile())
        try FloatLegalMCP.prepareLogDirectory(logDir)

        #expect(try String(contentsOf: file, encoding: .utf8) == Self.sampleKey)
        let dirMode = try #require(FileManager.default.attributesOfItem(atPath: legalDir.path)[.posixPermissions] as? NSNumber)
        let fileMode = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        let logMode = try #require(FileManager.default.attributesOfItem(atPath: logDir.path)[.posixPermissions] as? NSNumber)
        #expect(dirMode.intValue & 0o777 == 0o700)
        #expect(fileMode.intValue & 0o777 == 0o600)
        #expect(logMode.intValue & 0o777 == 0o700)

        // Turning off empties the key file while keeping it 0600.
        key.clearFile()
        #expect(try Data(contentsOf: file).isEmpty)
        let clearedMode = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        #expect(clearedMode.intValue & 0o777 == 0o600)

        // An untrusted item (someone else's access list) is never read.
        let foreign = FloatLegalOCKey(store: store, file: file, selfApp: "other")
        #expect(foreign.read() == nil)
    }

    @Test func badKeysAreRefusedAndApplyNeverLeaksTheKey() {
        let key = FloatLegalOCKey(store: FakeStore(), file: URL(fileURLWithPath: "/nonexistent/oc.key"), selfApp: "me")
        #expect(!key.save(""))
        #expect(!key.save("   "))
        #expect(!key.save("abc\ndef"))
        #expect(!key.save("abc\u{0}def"))
        #expect(!key.save(String(repeating: "a", count: 5000)))
        #expect(!key.isStored)

        let saved = FloatLegalMCP.applyKey(draft: Self.sampleKey, keyStored: false, saveKey: { key.save($0) })
        #expect(saved.saved)
        #expect(saved.keyDraft.isEmpty)
        #expect(saved.keyStored)
        #expect(saved.note == "저장됨")
        #expect(!saved.note.contains(Self.sampleKey))

        let failed = FloatLegalMCP.applyKey(draft: Self.sampleKey, keyStored: false, saveKey: { _ in false })
        #expect(!failed.saved)
        #expect(failed.keyFailed)
        #expect(failed.keyDraft == Self.sampleKey)
        #expect(!failed.note.contains(Self.sampleKey))
    }

    @Test func realKeychainIsNeverTouchedWhileGateIsClosed() {
        guard !FloatKeychainGate.realKeychainAllowed else { return }
        let before = FloatKeychainGate.passedCalls
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("legal-gate-\(UUID().uuidString).key")
        let key = FloatLegalOCKey(
            store: FloatKeychainSecretStore(service: "do.float.term.legal-oc.gate-test-\(UUID().uuidString)",
                                            account: FloatLegalOCKey.account, label: "Floaterm legal gate test"),
            file: file)
        #expect(!key.save(Self.sampleKey))
        #expect(key.read() == nil)
        #expect(!key.isStored)
        #expect(FloatKeychainGate.passedCalls == before)
    }

    @Test func enabledSettingRoundTripsThroughDefaults() {
        let store = defaults()
        #expect(!FloatLegalMCP.isEnabled(in: store))
        FloatLegalMCP.setEnabledValue(true, in: store)
        #expect(FloatLegalMCP.isEnabled(in: store))
        FloatLegalMCP.setEnabledValue(false, in: store)
        #expect(!FloatLegalMCP.isEnabled(in: store))
    }

    // MARK: Skill install and disable

    @Test func skillInstallWritesSkipsBacksUpForeignAndDisablesSafely() throws {
        let fm = FileManager.default
        let root = try scratchDir()
        defer { try? fm.removeItem(at: root) }
        let skills = root.appendingPathComponent("skills", isDirectory: true)
        let skillDir = skills.appendingPathComponent(FloatLegalMCP.skillFolderName, isDirectory: true)
        let file = skillDir.appendingPathComponent(FloatLegalMCP.skillFileName)
        let disabled = skillDir.appendingPathComponent(FloatLegalMCP.skillDisabledFileName)

        // Fresh install -> written; repeat -> unchanged.
        #expect(try FloatLegalMCP.installSkill(into: skills) == .written)
        #expect(try String(contentsOf: file, encoding: .utf8) == FloatLegalMCP.skillContent)
        #expect(try FloatLegalMCP.installSkill(into: skills) == .unchanged)

        // Foreign file (no marker) -> backed up as .bak-<stamp>, never lost.
        try Data("user custom legal skill".utf8).write(to: file)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        guard case .replaced(let backup) = try FloatLegalMCP.installSkill(into: skills, now: now) else {
            Issue.record("expected backup of foreign SKILL.md")
            return
        }
        #expect(try String(contentsOf: backup, encoding: .utf8) == "user custom legal skill")
        #expect(try String(contentsOf: file, encoding: .utf8) == FloatLegalMCP.skillContent)
        #expect(!backup.lastPathComponent.hasSuffix(".md"))

        // Older Floaterm copy (has marker) -> refreshed without backup.
        try Data("old\n\(FloatLegalMCP.skillMarker)\n".utf8).write(to: file)
        #expect(try FloatLegalMCP.installSkill(into: skills, now: now.addingTimeInterval(1)) == .written)

        // Off -> our file renamed to SKILL.md.disabled (never deleted).
        #expect(try FloatLegalMCP.disableSkill(in: skills, now: now) == .disabled(disabled))
        #expect(!fm.fileExists(atPath: file.path))
        #expect(try String(contentsOf: disabled, encoding: .utf8) == FloatLegalMCP.skillContent)
        #expect(try FloatLegalMCP.disableSkill(in: skills, now: now) == .missing)

        // Re-enable then disable again -> updates SKILL.md.disabled cleanly.
        #expect(try FloatLegalMCP.installSkill(into: skills, now: now) == .written)
        #expect(try FloatLegalMCP.disableSkill(in: skills, now: now) == .disabled(disabled))
        #expect(!fm.fileExists(atPath: file.path))
        #expect(try String(contentsOf: disabled, encoding: .utf8) == FloatLegalMCP.skillContent)

        // Foreign file when turning off -> untouched.
        try Data("foreign skill".utf8).write(to: file)
        #expect(try FloatLegalMCP.disableSkill(in: skills, now: now) == .foreignUntouched)
        #expect(try String(contentsOf: file, encoding: .utf8) == "foreign skill")
    }

    @Test func skillTargetsCoverSharedAndOwnFoldersOnce() throws {
        let fm = FileManager.default
        let root = try scratchDir()
        defer { try? fm.removeItem(at: root) }
        let shared = root.appendingPathComponent(".claude", isDirectory: true)
        let linked = root.appendingPathComponent("p1", isDirectory: true)
        let own = root.appendingPathComponent("p2", isDirectory: true)
        let bare = root.appendingPathComponent("p3", isDirectory: true)
        for dir in [shared.appendingPathComponent("skills"), linked, own.appendingPathComponent("skills"), bare] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: linked.appendingPathComponent("skills"),
                                  withDestinationURL: shared.appendingPathComponent("skills"))
        let targets = FloatLegalMCP.skillTargets(shared: shared, profileDirectories: [linked, own, bare])
        #expect(targets.map(\.path) == [shared.appendingPathComponent("skills").path,
                                        own.appendingPathComponent("skills").path])
    }

    @Test(.needsSourceTree) func skillConstantMatchesRepoSkillFile() throws {
        let url = try FloatTestSource.url("skills/legal-review/SKILL.md")
        let repoContent = try String(contentsOf: url, encoding: .utf8)
        #expect(FloatLegalMCP.skillContent == repoContent)
        #expect(repoContent.contains("name: legal-review"))
        #expect(repoContent.contains(FloatLegalMCP.skillMarker))
        #expect(repoContent.contains("법률 자문이 아님 (not legal advice)"))
        for tool in ["law_find", "law_search", "law_article", "law_history",
                     "case_search", "case_text", "case_lookup", "decision_text",
                     "admrul_search", "admrul_text"] {
            #expect(repoContent.contains(tool), "SKILL.md should mention \(tool)")
        }
    }
}
