import CryptoKit
import Darwin
import Foundation
import Security
import Testing
@testable import Ghostty

/// The bundled relay `floatterm-reply-sign` (FloatOwnerReplySigner): what it writes is what
/// FloatTerm accepts, and it fails closed on bad input, a missing or untrusted key and an
/// unsafe inbox.
struct FloatOwnerReplySignTests {
    private let me = "/Applications/FloatTerm.app"
    private let relay = "/Applications/FloatTerm.app/Contents/MacOS/floatterm-reply-sign"

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("float-sign-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func object(_ line: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
    }

    private func failure(_ body: () throws -> Void) -> FloatOwnerReplySigner.Failure.Kind? {
        do {
            try body()
            return nil
        } catch let failure as FloatOwnerReplySigner.Failure {
            return failure.kind
        } catch {
            return nil
        }
    }

    /// In-memory stand-in for the Keychain item; counts reads so refusals can prove they never read.
    private final class FakeStore: FloatOwnerReplyKeyStore {
        var value: Data?
        var acl: FloatOwnerReplyKeyAccess
        var reads = 0
        var adds = 0

        init(value: Data?, acl: FloatOwnerReplyKeyAccess) {
            self.value = value
            self.acl = acl
        }

        func read() -> FloatOwnerReplyKeyRead {
            reads += 1
            return value.map { .found($0) } ?? .missing
        }

        func add(_ secret: Data) -> FloatOwnerReplyKeyAdd {
            adds += 1
            return .failed(errSecWrPerm)
        }

        func access() -> FloatOwnerReplyKeyAccess { acl }
    }

    private let storedKey = Data(String(repeating: "ab", count: 32).utf8)

    // MARK: Line format

    @Test func aSignedLineIsAcceptedByTheAppAndKeepsOtherFields() throws {
        let key = SymmetricKey(size: .bits256)
        let text = "x 350 y 420 클릭\n\"두 줄\" / done"
        let input = json(["ts": "2026-11-30T00:00:00Z", "message_id": 21, "chat_id": 9_000_000_001, "reply_to": 20, "text": text])
        let line = try FloatOwnerReplySigner.signedLine(input: input, key: key)
        // One line, newline-terminated.
        #expect(line.last == UInt8(ascii: "\n"))
        #expect(line.dropLast().contains(UInt8(ascii: "\n")) == false)
        let entry = try object(line)
        #expect(entry["chat_id"] as? Int == 9_000_000_001)
        #expect(entry["ts"] as? String == "2026-11-30T00:00:00Z")
        #expect(entry["mac"] as? String == FloatOwnerReplyAuth.mac(replyTo: 20, messageID: 21, text: text, key: key))
        #expect(FloatOwnerReplyAuth.isAuthentic(entry, key: key))
        let inbox = String(decoding: line, as: UTF8.self)
        #expect(FloatOwnerAsk.reply(inInbox: inbox, to: [20], key: key) == text)
    }

    @Test func aTamperedOrForeignLineIsRejected() throws {
        let key = SymmetricKey(size: .bits256)
        let line = try FloatOwnerReplySigner.signedLine(input: json(["message_id": 21, "reply_to": 20, "text": "1"]), key: key)
        let entry = try object(line)
        func with(_ field: String, _ value: Any) -> String {
            var copy = entry
            copy[field] = value
            return String(decoding: json(copy), as: UTF8.self)
        }
        #expect(FloatOwnerAsk.reply(inInbox: with("text", "2"), to: [20], key: key) == nil)
        #expect(FloatOwnerAsk.reply(inInbox: with("reply_to", 19), to: [19], key: key) == nil)
        #expect(FloatOwnerAsk.reply(inInbox: with("message_id", 22), to: [20], key: key) == nil)
        // Signed by a relay holding another key.
        #expect(FloatOwnerAsk.reply(inInbox: String(decoding: line, as: UTF8.self), to: [20], key: SymmetricKey(size: .bits256)) == nil)
    }

    @Test func badRecordsAreRefusedBeforeSigning() {
        let key = SymmetricKey(size: .bits256)
        for input in [
            Data("not json".utf8),
            Data("[1,2]".utf8),
            json(["message_id": 21, "text": "1"]),
            json(["reply_to": 20, "text": "1"]),
            json(["message_id": 21, "reply_to": 20]),
            json(["message_id": 21, "reply_to": 20, "text": 1]),
            json(["message_id": 21, "reply_to": true, "text": "1"]),
            json(["message_id": 21.5, "reply_to": 20, "text": "1"]),
            json(["message_id": "21", "reply_to": 20, "text": "1"]),
            Data(count: FloatOwnerReplySigner.maxInputBytes + 1),
        ] {
            #expect(failure { _ = try FloatOwnerReplySigner.signedLine(input: input, key: key) } == .input)
        }
    }

    // MARK: Key

    @Test func noKeyIsAnErrorAndTheRelayNeverCreatesOne() {
        let store = FakeStore(value: nil, acl: .unreadable(errSecItemNotFound))
        #expect(failure { _ = try FloatOwnerReplySigner.trustedKey(store: store, appIdentities: [me], relays: [relay], selfPath: relay) } == .key)
        #expect(store.adds == 0)
        // Item visible but its value is gone or not a key.
        let empty = FakeStore(value: nil, acl: .entries([[me, relay]]))
        #expect(failure { _ = try FloatOwnerReplySigner.trustedKey(store: empty, appIdentities: [me], relays: [relay], selfPath: relay) } == .key)
        let bad = FakeStore(value: Data("short".utf8), acl: .entries([[me, relay]]))
        #expect(failure { _ = try FloatOwnerReplySigner.trustedKey(store: bad, appIdentities: [me], relays: [relay], selfPath: relay) } == .key)
        #expect(empty.adds == 0 && bad.adds == 0)
    }

    @Test func anOpenOrForeignAccessListIsRefusedWithoutReadingTheKey() {
        for acl: FloatOwnerReplyKeyAccess in [
            .anyApp,
            .entries([]),
            .entries([[]]),
            .entries([[me, "/usr/bin/security"]]),
            .entries([[me], ["/opt/homebrew/bin/node"]]),
            .entries([["/tmp/planter", relay]]),
            .unreadable(errSecDuplicateItem),
        ] {
            let store = FakeStore(value: storedKey, acl: acl)
            #expect(failure { _ = try FloatOwnerReplySigner.trustedKey(store: store, appIdentities: [me], relays: [relay], selfPath: relay) } == .access, "\(acl)")
            #expect(store.reads == 0, "\(acl)")
        }
    }

    @Test func theRelayMustBeListedBeforeItReadsTheKey() throws {
        let store = FakeStore(value: storedKey, acl: .entries([[me]]))
        #expect(failure { _ = try FloatOwnerReplySigner.trustedKey(store: store, appIdentities: [me], relays: [], selfPath: relay) } == .access)
        #expect(failure { _ = try FloatOwnerReplySigner.trustedKey(store: store, appIdentities: [me], relays: ["/other/relay"], selfPath: relay) } == .access)
        #expect(store.reads == 0)
        // Listed: the item FloatTerm made (before "Always Allow") and after it both work.
        let key = try FloatOwnerReplySigner.trustedKey(store: store, appIdentities: [me], relays: [relay], selfPath: relay)
        #expect(key.withUnsafeBytes { Data($0) } == FloatOwnerReplyAuth.hexBytes(String(decoding: storedKey, as: UTF8.self)))
        store.acl = .entries([[me, relay]])
        _ = try FloatOwnerReplySigner.trustedKey(store: store, appIdentities: ["/elsewhere/FloatTerm.app", me], relays: [relay], selfPath: relay)
        // The same item passes FloatTerm's own check with that relay list.
        #expect(FloatOwnerReplyAuth.accessIsTrusted(store.acl, selfApp: me, relays: [relay]))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLOATTERM_SKIP_KEYCHAIN_TESTS"] == nil))
    func theRelayReadsAKeychainItemTheAppCreated() throws {
        // A throwaway item (unique service), so the real reply key is never touched.
        let store = FloatKeychainReplyKeyStore(service: "do.float.term.owner-reply.sign-test-\(UUID().uuidString)")
        defer { SecItemDelete(store.baseQuery as CFDictionary) }
        let app = try #require(FloatOwnerReplyAuth.selfApp)
        #expect(failure { _ = try FloatOwnerReplySigner.trustedKey(store: store, appIdentities: [app], relays: [relay], selfPath: relay) } == .key)
        let made = try #require(FloatOwnerReplyAuth.loadOrCreateKey(from: store, selfApp: app, relays: []))
        let read = try FloatOwnerReplySigner.trustedKey(store: store, appIdentities: [app], relays: [relay], selfPath: relay)
        #expect(read.withUnsafeBytes { Data($0) } == made.withUnsafeBytes { Data($0) })
    }

    // MARK: Inbox

    @Test func theInboxIsCreatedPrivateAndAppendedToAndTheAppReadsIt() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = dir.appendingPathComponent("inbox.jsonl")
        let key = SymmetricKey(size: .bits256)
        try FloatOwnerReplySigner.append(try FloatOwnerReplySigner.signedLine(input: json(["message_id": 21, "reply_to": 20, "text": "1"]), key: key), to: inbox)
        try FloatOwnerReplySigner.append(try FloatOwnerReplySigner.signedLine(input: json(["message_id": 22, "reply_to": 20, "text": "2"]), key: key), to: inbox)
        let mode = try #require(FileManager.default.attributesOfItem(atPath: inbox.path)[.posixPermissions] as? Int)
        #expect(mode == 0o600)
        #expect(FloatOwnerReplyAuth.isPrivateFile(inbox))
        let text = FloatOwnerReplyAuth.readInbox(at: inbox)
        #expect(text.split(separator: "\n").count == 2)
        #expect(FloatOwnerAsk.reply(inInbox: text, to: [20], key: key) == "2")
    }

    @Test func anUnsafeInboxIsRefusedAndLeftAlone() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let line = Data("{}\n".utf8)
        // Readable by others: refused, not chmod-ed, not written.
        let open = dir.appendingPathComponent("open.jsonl")
        try Data("old\n".utf8).write(to: open)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: open.path)
        #expect(failure { try FloatOwnerReplySigner.append(line, to: open) } == .inbox)
        #expect(try Data(contentsOf: open) == Data("old\n".utf8))
        #expect(try FileManager.default.attributesOfItem(atPath: open.path)[.posixPermissions] as? Int == 0o644)
        // A symlink (to a private file) is never followed.
        let target = dir.appendingPathComponent("target.jsonl")
        try Data("old\n".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        let link = dir.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(failure { try FloatOwnerReplySigner.append(line, to: link) } == .inbox)
        #expect(try Data(contentsOf: target) == Data("old\n".utf8))
        // A directory, or a missing parent folder.
        #expect(failure { try FloatOwnerReplySigner.append(line, to: dir) } == .inbox)
        #expect(failure { try FloatOwnerReplySigner.append(line, to: dir.appendingPathComponent("none/inbox.jsonl")) } == .inbox)
    }

    // MARK: Build

    @Test func theBuildShipsAndSignsTheRelayWithTheSharedCore() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let build = try String(contentsOf: root.appendingPathComponent("float/build.sh"), encoding: .utf8)
        #expect(build.contains("-o \"$APP/Contents/MacOS/floatterm-reply-sign\" \"$ROOT/float/reply-sign/main.swift\""))
        #expect(build.contains("Browser/FloatOwnerReplyCore.swift"))
        #expect(build.contains("--sign \"$SIGN_IDENTITY\" \"$APP/Contents/MacOS/floatterm-reply-sign\""))
        // The relay only reports "ok" or an error; it never prints the key.
        let main = try String(contentsOf: root.appendingPathComponent("float/reply-sign/main.swift"), encoding: .utf8)
        #expect(!main.contains("print(key"))
        #expect(!main.contains("hex("))
    }
}
