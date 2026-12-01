import Foundation
import Security
import Testing
@testable import Ghostty

/// The XCTest host never touches the real login Keychain: ad-hoc signed test builds get a new
/// cdhash on every rebuild, so each SecItem call there would raise a SecurityAgent prompt again.
@Suite(.enabled(if: !FloatKeychainGate.realKeychainAllowed))
struct FloatKeychainGateTests {
    @Test func theGateIsClosedUnderXCTestUnlessOptedIn() {
        #expect(FloatKeychainGate.defaultAllowed([:]))
        #expect(!FloatKeychainGate.defaultAllowed(["XCTestConfigurationFilePath": "/x"]))
        #expect(FloatKeychainGate.defaultAllowed(["XCTestConfigurationFilePath": "/x",
                                                  "FLOATTERM_REAL_KEYCHAIN_TESTS": "1"]))
        #expect(!FloatKeychainGate.defaultAllowed(["XCTestConfigurationFilePath": "/x",
                                                   "FLOATTERM_REAL_KEYCHAIN_TESTS": "0"]))
        #expect(!FloatKeychainGate.allow())
    }

    @Test func theSecretStoreReportsNotFoundAndNeverCallsSecItem() {
        let before = FloatKeychainGate.passedCalls
        let store = FloatKeychainSecretStore(service: "do.float.term.gate.test-\(UUID().uuidString)",
                                             account: "test", label: "Floaterm gate test")
        #expect(store.read() == .missing)
        #expect(store.add(Data("x".utf8)) == .failed(errSecNotAvailable))
        #expect(store.access() == .unreadable(errSecNotAvailable))
        #expect(store.delete() == errSecItemNotFound)
        #expect(store.trustedRead() == .missing)
        #expect(store.replace(with: Data("y".utf8)) == .failed(errSecNotAvailable))
        #expect(FloatKeychainGate.passedCalls == before)
    }

    @Test func theTokenVaultStoresNothingAndNeverCallsSecItem() {
        let before = FloatKeychainGate.passedCalls
        let vault = FloatKeychainVault()
        let account = "gate-test-\(UUID().uuidString)"
        #expect(throws: (any Error).self) { try vault.write("token", account: account) }
        #expect(vault.read(account: account) == nil)
        vault.delete(account: account)
        #expect(FloatKeychainGate.passedCalls == before)
    }

    @Test func theTokenStoreKeepsNoMetadataWhenTheVaultIsBlocked() throws {
        let before = FloatKeychainGate.passedCalls
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gate-\(UUID().uuidString)")
        let store = FloatClaudeTokenStore(vault: FloatKeychainVault(), directory: dir)
        #expect(throws: (any Error).self) {
            try store.save(.init(token: "t", validFor: nil), profileID: "p")
        }
        #expect(store.records["p"] == nil)
        #expect(store.token(for: "p") == nil)
        #expect(FloatKeychainGate.passedCalls == before)
    }

    @Test func theTaggerKeyAndListPinAndSecretSourceNeverCallSecItem() {
        let before = FloatKeychainGate.passedCalls
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gate-\(UUID().uuidString).key")
        let tagger = FloatTaggerExternalKey(
            store: FloatKeychainSecretStore(service: "do.float.term.gate.test-\(UUID().uuidString)",
                                            account: "api-key", label: "Floaterm gate test"),
            file: file)
        #expect(!tagger.save("key"))
        #expect(tagger.read() == nil)
        #expect(!tagger.isStored)

        let pins = FloatKeychainListPinStore(name: "gate", service: "do.float.term.gate.test-\(UUID().uuidString)")
        #expect(pins.load() == nil)
        pins.save(FloatListPinState(confirmedHash: "aa", confirmedText: "/a\n"))
        #expect(pins.load() == nil)

        guard case .failure = FloatSecretSource.readKeychain(service: "do.float.term.gate.test", account: "x") else {
            Issue.record("readKeychain should fail while the gate is closed")
            return
        }
        #expect(FloatKeychainGate.passedCalls == before)
    }

    /// Every source file that calls SecItem* goes through the gate. FloatClaudeLogin is the one
    /// exception: it reads attributes only, with UI disabled, and never returns item data.
    @Test func everySecItemCallSiteIsGated() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
        let call = try Regex(#"SecItem(Add|Update|Delete|CopyMatching)\("#)
        var ungated: [String] = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift", url.lastPathComponent != "FloatClaudeLogin.swift",
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let lines = text.components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains(call) {
                // The gate check sits within the few lines before the call, in the same function.
                let window = lines[max(0, index - 12)..<index].joined(separator: "\n")
                if !window.contains("FloatKeychainGate.allow()") {
                    ungated.append("\(url.lastPathComponent):\(index + 1)")
                }
            }
        }
        #expect(ungated.isEmpty, "\(ungated)")
    }
}

/// Debug test builds carry a name distinct from the live app, so a prompt they raise is recognisable.
struct FloatTestBuildNameTests {
    @Test func theDebugHostIsNamedFloatermTest() {
        #if DEBUG
        #expect(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String == "Floaterm Test")
        #expect(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String == "Floaterm Test")
        #endif
    }
}
