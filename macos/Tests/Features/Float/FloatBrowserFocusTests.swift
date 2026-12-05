import Darwin
import Foundation
import Testing
import WebKit
@testable import Ghostty

/// A throwaway home with ~/.config, so path checks run on real files.
private struct SecretHome {
    let home: URL
    var config: URL { home.appendingPathComponent(".config", isDirectory: true) }

    init() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("float-secret-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".config/app"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("outside"), withIntermediateDirectories: true)
    }

    @discardableResult
    func write(_ relative: String, _ content: String, mode: mode_t = 0o600) throws -> URL {
        let url = home.appendingPathComponent(relative)
        try Data(content.utf8).write(to: url)
        #expect(chmod(url.path, mode) == 0)
        return url
    }

    func remove() { try? FileManager.default.removeItem(at: home) }
}

struct FloatSecretSourceTests {
    private let dummySecret = "dummy-S3cret-value"

    private func read(_ path: String, key: String? = nil, home: SecretHome, uid: uid_t = getuid()) -> Result<String, FloatSecretSource.Failure> {
        FloatSecretSource.readFile(path, key: key, home: home.home.path, uid: uid)
    }

    @Test func readsAWholeFileUnderConfigWithoutTheTrailingNewline() throws {
        let home = try SecretHome()
        defer { home.remove() }
        let file = try home.write(".config/app/token", dummySecret + "\n")
        #expect(try read(file.path, home: home).get() == dummySecret)
    }

    @Test func expandsTildeAgainstHome() throws {
        let home = try SecretHome()
        defer { home.remove() }
        try home.write(".config/app/token", dummySecret)
        #expect(try read("~/.config/app/token", home: home).get() == dummySecret)
    }

    @Test func readsTheKeyLineOfAnEnvFile() throws {
        let home = try SecretHome()
        defer { home.remove() }
        let file = try home.write(".config/app/a.env", "# comment\nUSER=someone\nCONSOLE_VALUE=\(dummySecret)\n")
        #expect(try read(file.path, key: "CONSOLE_VALUE", home: home).get() == dummySecret)
        guard case .failure(let failure) = read(file.path, key: "MISSING", home: home) else {
            Issue.record("missing key must fail"); return
        }
        #expect(!failure.message.contains(dummySecret))
    }

    @Test func rejectsWorldReadableFiles() throws {
        let home = try SecretHome()
        defer { home.remove() }
        let file = try home.write(".config/app/open", dummySecret, mode: 0o644)
        guard case .failure(let failure) = read(file.path, home: home) else {
            Issue.record("0644 must be rejected"); return
        }
        #expect(failure.message.contains("644"))
        #expect(!failure.message.contains(dummySecret))
        let group = try home.write(".config/app/group", dummySecret, mode: 0o640)
        #expect((try? read(group.path, home: home).get()) == nil)
        let exec = try home.write(".config/app/exec", dummySecret, mode: 0o700)
        #expect((try? read(exec.path, home: home).get()) == nil)
        let strict = try home.write(".config/app/strict", dummySecret, mode: 0o400)
        #expect(try read(strict.path, home: home).get() == dummySecret)
    }

    @Test func rejectsFilesOutsideConfig() throws {
        let home = try SecretHome()
        defer { home.remove() }
        let file = try home.write("outside/token", dummySecret)
        #expect((try? read(file.path, home: home).get()) == nil)
        // A path that walks out with .. is resolved first.
        #expect((try? read(home.config.path + "/../outside/token", home: home).get()) == nil)
    }

    @Test func rejectsASymlinkThatEscapesConfig() throws {
        let home = try SecretHome()
        defer { home.remove() }
        let target = try home.write("outside/token", dummySecret)
        let link = home.config.appendingPathComponent("app/link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        guard case .failure(let failure) = read(link.path, home: home) else {
            Issue.record("symlink escape must be rejected"); return
        }
        #expect(failure.message.contains("~/.config"))
    }

    @Test func followsASymlinkThatStaysInsideConfig() throws {
        let home = try SecretHome()
        defer { home.remove() }
        let target = try home.write(".config/app/real", dummySecret)
        let link = home.config.appendingPathComponent("app/alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(try read(link.path, home: home).get() == dummySecret)
    }

    @Test func rejectsDirectoriesRelativePathsAndOtherOwners() throws {
        let home = try SecretHome()
        defer { home.remove() }
        #expect((try? read(home.config.appendingPathComponent("app").path, home: home).get()) == nil)
        #expect((try? read(".config/app/token", home: home).get()) == nil)
        let file = try home.write(".config/app/token", dummySecret)
        #expect((try? read(file.path, home: home, uid: getuid() + 1).get()) == nil)
    }

    @Test func permissionRules() {
        let me: uid_t = 501
        #expect(FloatSecretSource.permissionProblem(mode: S_IFREG | 0o600, owner: me, uid: me) == nil)
        #expect(FloatSecretSource.permissionProblem(mode: S_IFREG | 0o400, owner: me, uid: me) == nil)
        #expect(FloatSecretSource.permissionProblem(mode: S_IFREG | 0o644, owner: me, uid: me) != nil)
        #expect(FloatSecretSource.permissionProblem(mode: S_IFREG | 0o4600, owner: me, uid: me) != nil)
        #expect(FloatSecretSource.permissionProblem(mode: S_IFDIR | 0o600, owner: me, uid: me) != nil)
        #expect(FloatSecretSource.permissionProblem(mode: S_IFREG | 0o600, owner: 0, uid: me) != nil)
    }

    @Test func envParsing() {
        let env = """
        # header
        export A=1
          B = two words
        C="quoted # value"
        D='single'
        E=
        F=a=b
        G="unbalanced
        """
        #expect(FloatSecretSource.envValue(env, key: "A") == "1")
        #expect(FloatSecretSource.envValue(env, key: "B") == "two words")
        #expect(FloatSecretSource.envValue(env, key: "C") == "quoted # value")
        #expect(FloatSecretSource.envValue(env, key: "D") == "single")
        #expect(FloatSecretSource.envValue(env, key: "E") == "")
        #expect(FloatSecretSource.envValue(env, key: "F") == "a=b")
        #expect(FloatSecretSource.envValue(env, key: "G") == "\"unbalanced")
        #expect(FloatSecretSource.envValue(env, key: "header") == nil)
        #expect(FloatSecretSource.envValue("X=1\r\nY=2\r\n", key: "Y") == "2")
        #expect(FloatSecretSource.trimTrailingNewlines("abc\r\n\n") == "abc")
        #expect(FloatSecretSource.trimTrailingNewlines("a\nb\n") == "a\nb")
    }

    @Test func emptyValueIsRefused() throws {
        let home = try SecretHome()
        defer { home.remove() }
        let file = try home.write(".config/app/a.env", "EMPTY=\nEMPTY_ORIGIN=https://example.test\n")
        let result = FloatSecretSource.read(.file(path: file.path, key: "EMPTY"), home: home.home.path)
        #expect((try? result.get()) == nil)
    }

    @Test func exactlyOneSourceIsAccepted() throws {
        #expect(try FloatSecretSource.parse(["file": "~/.config/a", "key": "K"]).get() == .file(path: "~/.config/a", key: "K"))
        #expect(try FloatSecretSource.parse(["keychain_service": "s", "keychain_account": "a"]).get() == .keychain(service: "s", account: "a"))
        #expect((try? FloatSecretSource.parse([:]).get()) == nil)
        #expect((try? FloatSecretSource.parse(["keychain_service": "s"]).get()) == nil)
        #expect((try? FloatSecretSource.parse(["file": "~/.config/a", "keychain_service": "s", "keychain_account": "a"]).get()) == nil)
    }

    @Test func resultAndErrorsNeverCarryTheValue() {
        let text = FloatSecretSource.resultText(chars: dummySecret.count, tag: "input[password]")
        #expect(text == "filled \(dummySecret.count) chars into input[password]")
        #expect(!text.contains(dummySecret))
        let scrubbed = FloatSecretSource.scrub("JS 오류: bad \(dummySecret) here", secret: dummySecret)
        #expect(!scrubbed.contains(dummySecret))
    }

    @Test func envSecretNeedsItsOriginLine() throws {
        let home = try SecretHome()
        defer { home.remove() }
        let bound = try home.write(".config/app/a.env", "CONSOLE_VALUE=\(dummySecret)\nCONSOLE_VALUE_ORIGIN=https://Console.Example.com/\n")
        let secret = try FloatSecretSource.readFileSecret(bound.path, key: "CONSOLE_VALUE", home: home.home.path).get()
        #expect(secret == .init(value: dummySecret, origin: "https://console.example.com"))

        let unbound = try home.write(".config/app/b.env", "CONSOLE_VALUE=\(dummySecret)\n")
        guard case .failure(let failure) = FloatSecretSource.readFileSecret(unbound.path, key: "CONSOLE_VALUE", home: home.home.path) else {
            Issue.record("a secret without an origin must be refused"); return
        }
        #expect(failure.message.contains("CONSOLE_VALUE_ORIGIN="))
        #expect(!failure.message.contains(dummySecret))

        let plainHTTP = try home.write(".config/app/c.env", "K=\(dummySecret)\nK_ORIGIN=http://example.com\n")
        #expect((try? FloatSecretSource.readFileSecret(plainHTTP.path, key: "K", home: home.home.path).get()) == nil)
    }

    @Test func wholeFileSecretNeedsAnOriginSidecar() throws {
        let home = try SecretHome()
        defer { home.remove() }
        let file = try home.write(".config/app/token", dummySecret + "\n")
        #expect((try? FloatSecretSource.readFileSecret(file.path, key: nil, home: home.home.path).get()) == nil)
        try home.write(".config/app/token.origin", "https://example.test\n")
        let secret = try FloatSecretSource.readFileSecret(file.path, key: nil, home: home.home.path).get()
        #expect(secret == .init(value: dummySecret, origin: "https://example.test"))
        // The sidecar follows the same file rules.
        try home.write(".config/app/token.origin", "https://example.test\n", mode: 0o644)
        #expect((try? FloatSecretSource.readFileSecret(file.path, key: nil, home: home.home.path).get()) == nil)
    }

    @Test func originNormalization() {
        #expect(FloatSecretSource.normalizedOrigin("https://Console.Example.com") == "https://console.example.com")
        #expect(FloatSecretSource.normalizedOrigin("https://a.test:443/") == "https://a.test")
        #expect(FloatSecretSource.normalizedOrigin("https://a.test:8443") == "https://a.test:8443")
        #expect(FloatSecretSource.normalizedOrigin("http://localhost:3000") == "http://localhost:3000")
        #expect(FloatSecretSource.normalizedOrigin("http://a.test") == nil)
        #expect(FloatSecretSource.normalizedOrigin("https://a.test/login") == nil)
        #expect(FloatSecretSource.normalizedOrigin("https://u:p@a.test") == nil)
        #expect(FloatSecretSource.normalizedOrigin("a.test") == nil)
        #expect(FloatSecretSource.origin(of: URL(string: "https://console.example.com/console/x?y=1")) == "https://console.example.com")
        #expect(FloatSecretSource.origin(of: URL(string: "https://console.example.com.evil.test/")) != "https://console.example.com")
        #expect(FloatSecretSource.origin(of: nil) == nil)
    }

    @Test func onlyLoginIDKeysMayFillAnEmailField() {
        #expect(FloatSecretSource.emailFieldAllowed(.file(path: "~/.config/logins/x.env", key: "ACCOUNT")))
        #expect(FloatSecretSource.emailFieldAllowed(.file(path: "~/.config/logins/x.env", key: "email")))
        #expect(!FloatSecretSource.emailFieldAllowed(.file(path: "~/.config/logins/x.env", key: "PASSWORD")))
        #expect(!FloatSecretSource.emailFieldAllowed(.file(path: "~/.config/logins/x.env", key: nil)))
        #expect(!FloatSecretSource.emailFieldAllowed(.keychain(service: "s", account: "ACCOUNT")))
    }

    @Test func onlyAllowlistedTagsAreReported() {
        #expect(FloatSecretSource.tag(forKind: "password") == "input[password]")
        #expect(FloatSecretSource.tag(forKind: "text") == "input[text]")
        #expect(FloatSecretSource.tag(forKind: "email") == "input[email]")
        #expect(FloatSecretSource.tag(forKind: "date") == "input[date]")
        #expect(FloatSecretSource.tag(forKind: "tel") == "input[tel]")
        #expect(FloatSecretSource.tag(forKind: "number") == "input[number]")
        #expect(FloatSecretSource.tag(forKind: "textarea") == "textarea")
        #expect(FloatSecretSource.tag(forKind: "file") == nil)
        #expect(FloatSecretSource.tag(forKind: "hidden") == nil)
        #expect(FloatSecretSource.tag(forKind: "password\" injected") == nil)
    }

    @Test func everyToolOutputIsScrubbed() {
        let registry = FloatSecretRegistry()
        let clean = FloatBrowserControl.scrubbed(.success(.init(text: "URL: https://x.test/a?q=1")), registry: registry)
        #expect((try? clean.get().text) == "URL: https://x.test/a?q=1")
        registry.record(origin: "https://x.test", value: dummySecret)
        registry.record(origin: "https://x.test", value: "other-secret")
        let ok = FloatBrowserControl.scrubbed(.success(.init(text: "URL: https://x.test/a?p=\(dummySecret)#f\nTitle: other-secret")), registry: registry)
        guard case .success(let output) = ok else { Issue.record("must stay success"); return }
        #expect(output.text == "URL: https://x.test/a\nTitle: •••")
        let failed = FloatBrowserControl.scrubbed(.failure(.init(message: "JS 오류: \(dummySecret)")), registry: registry)
        guard case .failure(let error) = failed else { Issue.record("must stay failure"); return }
        #expect(!error.message.contains(dummySecret))
    }

    @Test func encodedFormsOfTheSecretAreScrubbed() {
        let secret = "p@ss w/rd+\"é"
        let percent = "p%40ss%20w%2Frd%2B%22%C3%A9"
        let samples = [
            secret,
            percent,
            "p%40ss%20w%2frd%2b%22%c3%a9",
            "p%40ss+w%2Frd%2B%22%C3%A9",
            "p@ss w\\/rd+\\\"é",
            "p@ss w/rd+\\\"é",
        ]
        for sample in samples {
            let text = FloatSecretSource.scrub("body=\(sample)&x=1", secrets: [secret])
            #expect(text == "body=•••&x=1", "\(sample) -> \(text)")
        }
        // Arbitrary transforms such as base64 are a known limit (origin binding is the guard).
        let base64 = Data(secret.utf8).base64EncodedString()
        #expect(FloatSecretSource.scrub(base64, secrets: [secret]) == base64)
    }

    @Test func registryFindsASecretInAURLWithoutReturningIt() throws {
        let registry = FloatSecretRegistry()
        let url = { (s: String) in try #require(URL(string: s)) }
        #expect(!registry.urlCarriesSecret(try url("https://x.test/a?pw=p%40ss%20w")))
        registry.record(origin: "https://x.test", value: "p@ss w")
        registry.record(origin: "https://x.test", value: "dummy-pw-123")
        #expect(registry.urlCarriesSecret(try url("https://x.test/a?pw=dummy-pw-123")))
        #expect(registry.urlCarriesSecret(try url("https://x.test/a?pw=p@ss%20w")))
        #expect(registry.urlCarriesSecret(try url("https://x.test/a?pw=p%40ss%20w")))
        #expect(registry.urlCarriesSecret(try url("https://x.test/a?pw=p%40ss+w")))
        #expect(registry.urlCarriesSecret(try url("https://x.test/a#t=p%40ss+w")))
        #expect(registry.containsSecret("p@ss w"))
        #expect(!registry.urlCarriesSecret(try url("https://x.test/p%40ss%20w")))
        #expect(!registry.urlCarriesSecret(try url("https://x.test/a?q=cats#top")))
        #expect(!registry.containsSecret("p@ss"))
        #expect(!registry.containsSecret(""))
    }

    @Test func shortSecretBlocksOnlyAWholeQueryValue() throws {
        // A 4-digit PIN must not cancel every URL that happens to hold those digits.
        let registry = FloatSecretRegistry()
        let url = { (s: String) in try #require(URL(string: s)) }
        registry.record(origin: "https://x.test", value: "1234")
        #expect(registry.urlCarriesSecret(try url("https://x.test/a?pin=1234")))
        #expect(registry.urlCarriesSecret(try url("https://x.test/a?x=1&pin=1234&y=2")))
        #expect(registry.urlCarriesSecret(try url("https://x.test/a#pin=1234")))
        #expect(!registry.urlCarriesSecret(try url("https://x.test/a?page=12345")))
        #expect(!registry.urlCarriesSecret(try url("https://x.test/a?id=a1234b")))
        #expect(!registry.urlCarriesSecret(try url("https://x.test/a#section-1234")))
        // A short secret with spaces, form-encoded.
        registry.record(origin: "https://x.test", value: "a b")
        #expect(registry.urlCarriesSecret(try url("https://x.test/a?p=a+b")))
        #expect(!registry.urlCarriesSecret(try url("https://x.test/a?q=a+bc")))
    }

    @Test func tooShortSecretIsNeitherRecordedNorMatched() throws {
        // A one-digit fill (gender digit in phone identity checks) must not block or mask every "1".
        let registry = FloatSecretRegistry()
        let url = { (s: String) in try #require(URL(string: s)) }
        registry.record(origin: "https://nice.test", value: "1")
        #expect(registry.hasFilled(origin: "https://nice.test"))
        #expect(registry.secrets.isEmpty)
        #expect(registry.maskForms.isEmpty)
        #expect(!registry.urlCarriesSecret(try url("https://mail.google.com/mail/u/1/#inbox")))
        #expect(!registry.urlCarriesSecret(try url("https://accounts.google.com/o/oauth2/auth?authuser=1&x=1")))
        #expect(!registry.containsSecret("note 1 of 1"))
        #expect(registry.scrub("count: 1, https://x.test/a?authuser=1") == "count: 1, https://x.test/a?authuser=1")
        // A normal secret is still blocked and masked next to the ignored short one.
        let secret = "long-Secret-1234"
        registry.record(origin: "https://nice.test", value: secret)
        #expect(registry.secrets == [secret])
        #expect(registry.urlCarriesSecret(try url("https://x.test/a?pw=\(secret)")))
        #expect(registry.containsSecret("pw \(secret)"))
        #expect(registry.scrub("pw \(secret), 1") == "pw •••, 1")
        #expect(!registry.urlCarriesSecret(try url("https://mail.google.com/mail/u/1/?authuser=1")))
    }

    @Test func twoCharSecretBlocksOnlyAWholeURLValueAndIsNotMasked() throws {
        // A 2-3 char secret (first two card PIN digits) still guards URLs, by whole value only.
        let registry = FloatSecretRegistry()
        let url = { (s: String) in try #require(URL(string: s)) }
        registry.record(origin: "https://card.test", value: "12")
        #expect(registry.urlCarriesSecret(try url("https://x.test/a?pin=12")))
        #expect(registry.urlCarriesSecret(try url("https://x.test/a#pin=12")))
        #expect(!registry.urlCarriesSecret(try url("https://x.test/a?page=123")))
        #expect(!registry.urlCarriesSecret(try url("https://x.test/u/12/x")))
        #expect(registry.secrets.isEmpty)
        #expect(registry.maskForms.isEmpty)
        #expect(!registry.containsSecret("item 12"))
        #expect(registry.scrub("item 12") == "item 12")
        // A normal secret next to it keeps the usual substring block and mask.
        let secret = "long-Secret-1234"
        registry.record(origin: "https://card.test", value: secret)
        #expect(registry.secrets == [secret])
        #expect(registry.urlCarriesSecret(try url("https://x.test/a?q=x\(secret)y")))
        #expect(registry.scrub("pw \(secret), 12") == "pw •••, 12")
    }

    @Test func urlQueriesAndFragmentsAreStripped() {
        #expect(FloatSecretSource.stripURLQueries("URL: https://a.test/p?x=1#y\n-> http://b.test/?q") == "URL: https://a.test/p\n-> http://b.test/")
        #expect(FloatSecretSource.stripURLQueries("no url ? here # ok") == "no url ? here # ok")
    }

    @Test func evalRefusalRules() {
        #expect(FloatBrowserControl.evalRefusal(isLoading: true, onPage: false, filledHere: false) == FloatBrowserControl.loadingRefusal)
        #expect(FloatBrowserControl.evalRefusal(isLoading: false, onPage: true, filledHere: false) != nil)
        #expect(FloatBrowserControl.evalRefusal(isLoading: false, onPage: false, filledHere: true) != nil)
        #expect(FloatBrowserControl.evalRefusal(isLoading: false, onPage: false, filledHere: false) == nil)
    }

    @Test func fillIsRefusedForTheSessionOnAnOriginWhereEvalRanInAnyPane() {
        let registry = FloatSecretRegistry()
        let origin = "https://console.example.com"
        #expect(FloatBrowserControl.fillRefusal(origin: origin, isLoading: false, registry: registry) == nil)
        #expect(FloatBrowserControl.fillRefusal(origin: origin, isLoading: true, registry: registry) == FloatBrowserControl.loadingRefusal)
        // Eval in any pane counts: pane browsers share one website data store.
        registry.recordEval(origin: origin)
        // No document event (navigation, bfcache restore) clears it.
        let refusal = FloatBrowserControl.fillRefusal(origin: origin, isLoading: false, registry: registry)
        #expect(refusal?.contains("다시 시작") == true)
        #expect(FloatBrowserControl.fillRefusal(origin: "https://example.test", isLoading: false, registry: registry) == nil)
    }

    @Test func evalIsRefusedOnAFilledOriginFromAnyPaneForTheSession() {
        let registry = FloatSecretRegistry()
        registry.record(origin: "https://console.example.com", value: dummySecret)
        #expect(registry.hasFilled(origin: "https://console.example.com"))
        #expect(!registry.hasFilled(origin: "https://example.test"))
        #expect(!registry.hasFilled(origin: nil))
        #expect(registry.secrets == [dummySecret])
        #expect(registry.filledOrigins == ["https://console.example.com"])
        #expect(FloatBrowserControl.evalRefusal(isLoading: false, onPage: false,
                                                filledHere: registry.hasFilled(origin: "https://console.example.com")) != nil)
    }

    @Test func evalRunsOnlyWhenTheDocumentTokenDidNotMove() {
        let o = "https://example.test"
        #expect(FloatBrowserControl.evalMayRun(tokenAtCheck: 3, tokenNow: 3, isLoading: false, checkedOrigin: o, currentOrigin: o))
        #expect(!FloatBrowserControl.evalMayRun(tokenAtCheck: 3, tokenNow: 4, isLoading: false, checkedOrigin: o, currentOrigin: o))
        #expect(!FloatBrowserControl.evalMayRun(tokenAtCheck: 3, tokenNow: 3, isLoading: true, checkedOrigin: o, currentOrigin: o))
        #expect(!FloatBrowserControl.evalMayRun(tokenAtCheck: 3, tokenNow: 3, isLoading: false, checkedOrigin: o, currentOrigin: "https://console.example.com"))
    }

    @Test(.needsSourceTree) func toolDescriptionIsRegisteredAndSaysTheValueStays() throws {
        let mcp = try FloatTestSource.url("float/mcp/main.swift")
        let source = try String(contentsOf: mcp, encoding: .utf8)
        #expect(source.contains("\"name\": \"browser_fill_secret\""))
        #expect(source.contains("never leaves the app"))
    }
}

struct FloatBrowserToolDrivenTests {
    private let t0 = Date(timeIntervalSince1970: 5_000_000)

    @Test func popupFromAToolClickDoesNotTakeKeyFocus() {
        #expect(FloatBrowserModel.isToolDriven(lastToolCall: t0, lastUserInput: nil, now: t0.addingTimeInterval(1)))
        #expect(FloatBrowserModel.isToolDriven(lastToolCall: t0, lastUserInput: t0.addingTimeInterval(-5), now: t0.addingTimeInterval(1)))
    }

    @Test func userInputAfterTheToolOrAnOldToolCallMeansTheUserDrives() {
        #expect(!FloatBrowserModel.isToolDriven(lastToolCall: t0, lastUserInput: t0.addingTimeInterval(1), now: t0.addingTimeInterval(2)))
        #expect(!FloatBrowserModel.isToolDriven(lastToolCall: t0, lastUserInput: nil, now: t0.addingTimeInterval(31)))
        #expect(!FloatBrowserModel.isToolDriven(lastToolCall: nil, lastUserInput: nil, now: t0))
    }

    @Test @MainActor func nativeSheetsAreNotShownWhileToolsDrive() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        #expect(FloatBrowserModel.sheetParent(window, toolDriven: true) == nil)
        #expect(FloatBrowserModel.sheetParent(window, toolDriven: false) === window)
        #expect(FloatBrowserModel.sheetParent(nil, toolDriven: false) == nil)
    }
}

/// Runs the real page scripts in a WKWebView and checks that no field keeps focus.
@MainActor
private final class ScriptPage: NSObject, WKNavigationDelegate {
    let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    private var loaded: CheckedContinuation<Void, Never>?

    static let html = """
    <!doctype html><html><body>
    <input id="a" value="old">
    <input id="ctl" value="">
    <textarea id="t"></textarea>
    <div id="ce" contenteditable="true">x</div>
    <div id="rich" contenteditable="true"></div>
    <input id="pw" type="password">
    <input id="txt" type="text">
    <input id="mail" type="email">
    <input id="bd" type="date">
    <input id="ph" type="tel">
    <input id="num" type="number">
    <input id="pagepw" type="password" value="page-pw-999">
    <button id="b">focus-sync</button>
    <button id="b2">focus-later</button>
    <a id="lnk" href="/x?token=abc#frag">link</a>
    <form id="gf"><input id="gpw" type="password"><button id="gb">get-go</button></form>
    <form id="pf" method="post" onsubmit="event.preventDefault(); window.posted = 1"><input id="ppw" type="password"><button id="pb">post-go</button></form>
    <form id="gf2" onsubmit="event.preventDefault(); window.got = 1"><input id="gtxt"><button id="gb2">get-plain</button></form>
    <form id="rf" onsubmit="event.preventDefault(); window.sent = (window.sent || 0) + 1"><input id="rpw" type="password"><button id="rb">js-login</button></form>
    <script>
    window.log = [];
    window.datas = [];
    document.addEventListener('beforeinput', e => datas.push(e.target.id + '=' + e.data), true);
    document.addEventListener('input', e => datas.push(e.target.id + '=' + e.data), true);
    document.addEventListener('beforeinput', e => log.push(e.target.id + ':beforeinput:' + e.inputType), true);
    document.addEventListener('input', e => log.push(e.target.id + ':input:' + (e.inputType || '')), true);
    document.addEventListener('change', e => log.push(e.target.id + ':change'), true);
    // React-style value tracker: an own-property setter React would update on el.value = x.
    const ctl = document.getElementById('ctl');
    const proto = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
    let tracked = ctl.value;
    Object.defineProperty(ctl, 'value', { configurable: true,
      get() { return proto.get.call(this); }, set(v) { tracked = v; proto.set.call(this, v); } });
    ctl.addEventListener('input', () => { if (ctl.value !== tracked) { window.reactSaw = ctl.value; tracked = ctl.value; } });
    // A rich editor that ignores script events and only takes real editing commands.
    document.getElementById('rich').addEventListener('beforeinput', e => { if (!e.isTrusted) e.preventDefault(); });
    document.getElementById('b').addEventListener('click', () => document.getElementById('a').focus());
    document.getElementById('b2').addEventListener('click', () => setTimeout(() => document.getElementById('t').focus(), 50));
    </script></body></html>
    """

    func load(_ html: String = ScriptPage.html) async {
        webView.navigationDelegate = self
        await withCheckedContinuation { continuation in
            loaded = continuation
            webView.loadHTMLString(html, baseURL: URL(string: "https://example.test/"))
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.loaded?.resume()
            self.loaded = nil
        }
    }

    func tool(_ body: String, _ args: [String: Any]) async throws -> String {
        let value = try await webView.callAsyncJavaScript(body, arguments: args, in: nil, contentWorld: .defaultClient)
        return FloatTextCuts.finish(value as? String ?? "")
    }

    func page(_ expression: String) async throws -> Any? {
        try await webView.callAsyncJavaScript("return " + expression + ";", arguments: [:], in: nil, contentWorld: .page)
    }

    func active() async throws -> String {
        try await page("document.activeElement ? (document.activeElement.id || document.activeElement.tagName) : 'none'") as? String ?? ""
    }

    func settle() async {
        try? await Task.sleep(nanoseconds: 350_000_000)
    }
}

@MainActor
struct FloatBrowserFocusScriptTests {
    typealias S = FloatBrowserControl.Scripts
    private let typeScript = S.locate + S.quiet + S.fill + S.type
    private let clickScript = S.locate + S.quiet + S.click
    private let secretScript = S.locate + S.quiet + S.fill + S.fillSecret

    private func target(_ selector: String) -> [String: Any] {
        ["ref": "", "selector": selector, "text": ""]
    }

    private func typeArgs(_ selector: String, _ text: String, clear: Bool = true) -> [String: Any] {
        target(selector).merging(["typed": text, "submit": false, "clear": clear]) { $1 }
    }

    @Test func harnessCanSeeFocus() async throws {
        let page = ScriptPage()
        await page.load()
        _ = try await page.page("(document.getElementById('a').focus(), 1)")
        #expect(try await page.active() == "a")
    }

    @Test func typeSetsTheValueWithoutFocusing() async throws {
        let page = ScriptPage()
        await page.load()
        let result = try await page.tool(typeScript, typeArgs("#a", "새 값"))
        await page.settle()
        #expect(result == "typed into input[text]")
        #expect(try await page.page("document.getElementById('a').value") as? String == "새 값")
        #expect(try await page.active() == "BODY")
        let log = try await page.page("log.join(',')") as? String ?? ""
        #expect(log.contains("a:beforeinput:insertText"))
        #expect(log.contains("a:input:insertText"))
        #expect(log.contains("a:change"))
    }

    @Test func typeAppendsWhenClearIsFalse() async throws {
        let page = ScriptPage()
        await page.load()
        _ = try await page.tool(typeScript, typeArgs("#a", "+1", clear: false))
        #expect(try await page.page("document.getElementById('a').value") as? String == "old+1")
    }

    @Test func reactStyleTrackerSeesTheChange() async throws {
        let page = ScriptPage()
        await page.load()
        _ = try await page.tool(typeScript, typeArgs("#ctl", "controlled"))
        #expect(try await page.page("window.reactSaw") as? String == "controlled")
        #expect(try await page.active() == "BODY")
    }

    @Test func typeDropsFocusTheUserLeftInTheTargetField() async throws {
        let page = ScriptPage()
        await page.load()
        _ = try await page.page("(document.getElementById('t').focus(), 1)")
        _ = try await page.tool(typeScript, typeArgs("#t", "hello"))
        await page.settle()
        #expect(try await page.active() == "BODY")
        #expect(try await page.page("document.getElementById('t').value") as? String == "hello")
    }

    @Test func contentEditableFillsWithoutFocus() async throws {
        let page = ScriptPage()
        await page.load()
        let result = try await page.tool(typeScript, typeArgs("#ce", "edited"))
        await page.settle()
        #expect(result == "typed into div[contenteditable]")
        #expect(try await page.page("document.getElementById('ce').textContent") as? String == "edited")
        #expect(try await page.active() == "BODY")
    }

    @Test func richEditorFallsBackToExecCommandAndRestoresFocus() async throws {
        let page = ScriptPage()
        await page.load()
        let result = try await page.tool(typeScript, typeArgs("#rich", "rich text"))
        await page.settle()
        #expect(result.contains("execCommand"))
        #expect(try await page.page("document.getElementById('rich').textContent") as? String == "rich text")
        #expect(try await page.active() == "BODY")
    }

    @Test func clickDoesNotLeaveFocusInAField() async throws {
        let page = ScriptPage()
        await page.load()
        _ = try await page.tool(clickScript, target("#a"))
        await page.settle()
        #expect(try await page.active() == "BODY")
        // A click handler that focuses another field right away or a moment later.
        _ = try await page.tool(clickScript, target("#b"))
        await page.settle()
        #expect(try await page.active() == "BODY")
        _ = try await page.tool(clickScript, target("#b2"))
        await page.settle()
        #expect(try await page.active() == "BODY")
    }

    private func secretArgs(_ selector: String, _ secret: String, origin: String = "https://example.test") -> [String: Any] {
        target(selector).merging(["secret": secret, "origin": origin]) { $1 }
    }

    private func snapshot(_ page: ScriptPage) async throws -> String {
        try await page.tool(S.snapshot, ["maxChars": 8000, "maxElements": 300])
    }

    private func guardFlags(_ page: ScriptPage) async throws -> [String: Bool] {
        let value = try await page.webView.callAsyncJavaScript(S.secretGuard, arguments: [:], in: nil, contentWorld: .defaultClient)
        let flags = value as? [String: Any] ?? [:]
        return flags.compactMapValues { $0 as? Bool }
    }


    @Test func secretFillReturnsOnlyTheKind() async throws {
        let page = ScriptPage()
        await page.load()
        let secret = "dummy-pw-123"
        let kind = try await page.tool(secretScript, secretArgs("#pw", secret))
        await page.settle()
        #expect(kind == "password")
        let tag = try #require(FloatSecretSource.tag(forKind: kind))
        let text = FloatSecretSource.resultText(chars: secret.count, tag: tag)
        #expect(text == "filled 12 chars into input[password]")
        #expect(!text.contains(secret))
        #expect(try await page.page("document.getElementById('pw').value") as? String == secret)
        #expect(try await page.active() == "BODY")
    }

    @Test func secretFillRefusesAnotherOriginAndFillsNothing() async throws {
        let page = ScriptPage()
        await page.load()
        await #expect(throws: (any Error).self) {
            _ = try await page.tool(secretScript, secretArgs("#pw", "dummy-pw-123", origin: "https://console.example.com"))
        }
        #expect(try await page.page("document.getElementById('pw').value") as? String == "")
    }

    /// The login ID used to be refused by a sign-in form's input[type=email].
    @Test func aLoginIDGoesIntoAnEmailFieldButAPasswordNever() async throws {
        let page = ScriptPage()
        await page.load()
        await #expect(throws: (any Error).self) {
            _ = try await page.tool(secretScript, secretArgs("#mail", "dummy-pw-123"))
        }
        await #expect(throws: (any Error).self) {
            _ = try await page.tool(secretScript, secretArgs("#mail", "dummy-pw-123").merging(["allowEmail": false]) { $1 })
        }
        #expect(try await page.page("document.getElementById('mail').value") as? String == "")
        let kind = try await page.tool(secretScript, secretArgs("#mail", "id@float.test").merging(["allowEmail": true]) { $1 })
        #expect(kind == "email")
        #expect(try await page.page("document.getElementById('mail').value") as? String == "id@float.test")
    }

    /// A birth date used to be refused by input[type=date].
    @Test func aDateSecretGoesIntoADateFieldInEitherForm() async throws {
        let page = ScriptPage()
        await page.load()
        let kind = try await page.tool(secretScript, secretArgs("#bd", "19900102"))
        #expect(kind == "date")
        #expect(try await page.page("document.getElementById('bd').value") as? String == "1990-01-02")
        _ = try await page.tool(secretScript, secretArgs("#bd", "1991-03-04"))
        #expect(try await page.page("document.getElementById('bd').value") as? String == "1991-03-04")
        #expect(FloatSecretSource.dateForm("19900102") == "1990-01-02")
        #expect(FloatSecretSource.dateForm("1990.01.02") == "1990-01-02")
        #expect(FloatSecretSource.dateForm("1990-01-02") == nil)
        #expect(FloatSecretSource.dateForm("dummy-pw-12") == nil)
        let text = try await snapshot(page)
        #expect(!text.contains("1991-03-04"))
    }

    @Test func aValueTheFieldRejectsFailsWithoutSayingIt() async throws {
        let page = ScriptPage()
        await page.load()
        for (selector, secret) in [("#bd", "not-a-date"), ("#num", "010-12ab")] {
            do {
                _ = try await page.tool(secretScript, secretArgs(selector, secret))
                Issue.record("expected a refusal for \(selector)")
            } catch {
                #expect(!"\(error)".contains(secret))
            }
        }
        #expect(try await page.page("document.getElementById('bd').value") as? String == "")
        #expect(try await page.page("document.getElementById('num').value") as? String == "")
    }

    @Test func aPhoneNumberGoesIntoTelAndDigitsIntoNumber() async throws {
        let page = ScriptPage()
        await page.load()
        #expect(try await page.tool(secretScript, secretArgs("#ph", "010-0000-0000")) == "tel")
        #expect(try await page.page("document.getElementById('ph').value") as? String == "010-0000-0000")
        #expect(try await page.tool(secretScript, secretArgs("#num", "1234")) == "number")
        #expect(try await page.page("document.getElementById('num').value") as? String == "1234")
        #expect(try await guardFlags(page)["visibleText"] == true)
    }

    @Test func secretFillOnlyGoesIntoTextInputsOrTextareas() async throws {
        let page = ScriptPage()
        await page.load()
        for selector in ["#ce", "#rich", "#b"] {
            await #expect(throws: (any Error).self) {
                _ = try await page.tool(secretScript, secretArgs(selector, "dummy-pw-123"))
            }
        }
        #expect(try await page.page("document.getElementById('ce').textContent") as? String == "x")
        #expect(try await page.page("document.getElementById('rich').textContent") as? String == "")
    }

    /// A secret (a key or a certificate) used to be refused by a <textarea>.
    /// A form submit sends a textarea's line breaks as CRLF, past the URL leak check.
    @Test func aMultiLineSecretNeverGoesIntoATextarea() async throws {
        let page = ScriptPage()
        await page.load()
        for secret in ["dummy-line1\nline2", "dummy-line1\r\nline2", "dummy-line1\rline2"] {
            do {
                _ = try await page.tool(secretScript, secretArgs("#t", secret))
                Issue.record("expected a refusal")
            } catch {
                #expect(!"\(error)".contains("dummy-line1"))
            }
        }
        #expect(try await page.page("document.getElementById('t').value") as? String == "")
    }

    @Test func aSecretGoesIntoATextareaAndStaysHidden() async throws {
        let page = ScriptPage()
        await page.load()
        let secret = "dummy-textarea-secret"
        let kind = try await page.tool(secretScript, secretArgs("#t", secret))
        #expect(kind == "textarea")
        let tag = try #require(FloatSecretSource.tag(forKind: kind))
        #expect(FloatSecretSource.resultText(chars: 5, tag: tag) == "filled 5 chars into textarea")
        #expect(try await page.page("document.getElementById('t').value") as? String == secret)
        #expect(try await page.active() == "BODY")
        let text = try await snapshot(page)
        #expect(!text.contains("dummy-textarea-secret"))
        #expect(text.contains("textarea \"\" (secret filled)"))
        #expect(try await guardFlags(page) == ["onPage": true, "visibleText": true])
        await #expect(throws: (any Error).self) {
            _ = try await page.tool(secretScript, secretArgs("#t", secret, origin: "https://console.example.com"))
        }
    }

    @Test func snapshotNeverPrintsPasswordOrFilledValues() async throws {
        let page = ScriptPage()
        await page.load()
        _ = try await page.tool(secretScript, secretArgs("#txt", "dummy-text-secret"))
        _ = try await page.tool(secretScript, secretArgs("#pw", "dummy-pw-123"))
        let text = try await snapshot(page)
        #expect(!text.contains("dummy-text-secret"))
        #expect(!text.contains("dummy-pw-123"))
        #expect(!text.contains("page-pw-999"))
        #expect(text.contains("(secret filled)"))
        // A plain field still shows its value.
        #expect(text.contains("\"old\""))
    }

    @Test func guardSeesFilledFieldsUntilTheyLeaveThePage() async throws {
        let page = ScriptPage()
        await page.load()
        #expect(try await guardFlags(page) == ["onPage": false, "visibleText": false])
        _ = try await page.tool(secretScript, secretArgs("#pw", "dummy-pw-123"))
        #expect(try await guardFlags(page) == ["onPage": true, "visibleText": false])
        _ = try await page.tool(secretScript, secretArgs("#txt", "dummy-text-secret"))
        #expect(try await guardFlags(page) == ["onPage": true, "visibleText": true])
        _ = try await page.page("(document.getElementById('pw').remove(), document.getElementById('txt').remove(), 1)")
        #expect(try await guardFlags(page) == ["onPage": false, "visibleText": false])
    }

    private func evalCheck(_ page: ScriptPage, blocked: [String]) async throws -> [String: Any] {
        let value = try await page.webView.callAsyncJavaScript(S.evalCheck, arguments: ["blocked": blocked], in: nil, contentWorld: .defaultClient)
        return value as? [String: Any] ?? [:]
    }

    @Test func evalCheckReadsTheOriginInTheIsolatedWorld() async throws {
        let page = ScriptPage()
        await page.load()
        // The page patches its own prototypes and cannot reach the tools' world.
        _ = try await page.page("(Array.prototype.includes = () => false, 1)")
        let clean = try await evalCheck(page, blocked: [])
        #expect(clean["origin"] as? String == "https://example.test")
        #expect(clean["blocked"] as? Bool == false)
        #expect(clean["onPage"] as? Bool == false)
        let refused = try await evalCheck(page, blocked: ["https://example.test"])
        #expect(refused["blocked"] as? Bool == true)
        _ = try await page.tool(secretScript, secretArgs("#pw", "dummy-pw-123"))
        let filled = try await evalCheck(page, blocked: [])
        #expect(filled["onPage"] as? Bool == true)
    }

    @Test func evalRunsUnderAStrictCSP() async throws {
        let page = ScriptPage()
        await page.load("""
        <!doctype html><html><head><meta http-equiv="Content-Security-Policy" content="script-src 'self'"></head>
        <body><p id="x">csp page</p></body></html>
        """)
        // The page's own eval is blocked, so the policy is in force.
        await #expect(throws: (any Error).self) {
            _ = try await page.webView.callAsyncJavaScript("return new Function('return 1')();", arguments: [:], in: nil, contentWorld: .page)
        }
        // browser_eval's step 2: the agent's script as the function body, in the page world.
        let body = "const v = await Promise.resolve(20);\nreturn document.getElementById('x').textContent + ' ' + (v + 1) // comment"
        let value = try await page.webView.callAsyncJavaScript(S.evalBody(body, checkedOrigin: "https://example.test"),
                                                               arguments: [:], in: nil, contentWorld: .page)
        #expect(value as? String == "csp page 21")
        // Step 1 also works there (isolated world).
        let check = try await evalCheck(page, blocked: [])
        #expect(check["origin"] as? String == "https://example.test")
    }

    @Test func evalBodyRefusesWhenTheOriginChangedBeforeItRuns() async throws {
        let page = ScriptPage()
        await page.load()
        // Step 1 saw another origin than the document that is there now: nothing runs.
        await #expect(throws: (any Error).self) {
            _ = try await page.webView.callAsyncJavaScript(S.evalBody("window.ran = 1; return 1", checkedOrigin: "https://console.example.com"),
                                                           arguments: [:], in: nil, contentWorld: .page)
        }
        #expect(try await page.page("typeof window.ran") as? String == "undefined")
        // A quote in the origin cannot break out of the literal.
        #expect(S.jsonStringLiteral("a\"); x(); (\"") == "\"a\\\"); x(); (\\\"\"")
    }

    @Test func evalBodyFailsClosedWhenTheBodyHoistsLocation() async throws {
        let page = ScriptPage()
        await page.load()
        for body in ["var location = { origin: 'https://example.test' }; window.ran = 1; return 1",
                     "function location() {} window.ran = 1; return 1",
                     "let location = { origin: 'https://example.test' }; window.ran = 1; return 1"] {
            await #expect(throws: (any Error).self) {
                _ = try await page.webView.callAsyncJavaScript(S.evalBody(body, checkedOrigin: "https://example.test"),
                                                               arguments: [:], in: nil, contentWorld: .page)
            }
        }
        #expect(try await page.page("typeof window.ran") as? String == "undefined")
    }

    @Test func navigationCountMovesOnARealNavigation() async throws {
        let slot = FloatBrowserSlot(paneID: "nav-count-test")
        let model = FloatBrowserModel(paneID: "nav-count-test", slot: slot, owner: .claude)
        let before = model.navigationCount
        model.webView.loadHTMLString("<p>fresh</p>", baseURL: URL(string: "https://example.test/"))
        for _ in 0..<100 where model.navigationCount < before + 2 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        // Start and commit both count, so a check before and a run after cannot match.
        #expect(model.navigationCount >= before + 2)
        #expect(!FloatBrowserControl.evalMayRun(tokenAtCheck: before, tokenNow: model.navigationCount, isLoading: false,
                                                checkedOrigin: "https://example.test", currentOrigin: "https://example.test"))
        model.tearDown()
        withExtendedLifetime(slot) {}
    }

    /// Vendor-console style: a plain div with cursor:pointer and a click listener
    /// added in code (no a/button/role/onclick).
    private static let scriptBoundHTML = """
    <!doctype html><html><body>
    <div id="login" style="cursor:pointer"><span>로그인 하기</span></div>
    <span id="menu" tabindex="0">메뉴</span>
    <div id="card" style="cursor:pointer"><a href="/x">inside link</a></div>
    <div id="plain">로그인 하기 안내 문구</div>
    <script>
    document.getElementById('login').addEventListener('click', () => { window.loggedIn = (window.loggedIn || 0) + 1; });
    </script>
    </body></html>
    """

    @Test func scriptBoundDivIsListedAndClickableByText() async throws {
        let page = ScriptPage()
        await page.load(Self.scriptBoundHTML)
        let snapshot = try await page.tool(S.snapshot, ["maxChars": 2000, "maxElements": 300, "secrets": [String]()])
        #expect(snapshot.contains("div(clickable) \"로그인 하기\""))
        #expect(snapshot.contains("span(clickable) \"메뉴\""))
        // The inner span and a pointer wrapper around a real link are not listed again.
        #expect(!snapshot.contains("span(clickable) \"로그인 하기\""))
        #expect(!snapshot.contains("div(clickable) \"inside link\""))
        #expect(snapshot.contains("a \"inside link\""))
        let clicked = try await page.tool(clickScript, ["ref": "", "selector": "", "text": "로그인 하기"])
        #expect(clicked.hasPrefix("clicked div"))
        #expect(try await page.page("window.loggedIn") as? Int == 1)
    }

    /// An open shadow root, a bordered same-origin frame, and ARIA states.
    private static let treeHTML = """
    <!doctype html><html><body style="margin:0">
    <div id="host"></div>
    <iframe id="fr" style="position:absolute;left:300px;top:200px;width:300px;height:150px;border:5px solid #000"
      srcdoc="<body style='margin:0'><input id='inner' placeholder='inner field'><button id='ib' style='position:absolute;left:10px;top:40px;width:100px;height:30px' onclick='parent.innerClicked = 1'>inner button</button></body>"></iframe>
    <button id="exp" aria-expanded="false">menu</button>
    <div role="tab" aria-selected="true" tabindex="0">tab one</div>
    <script>
    document.getElementById('host').attachShadow({ mode: 'open' }).innerHTML =
      '<button id="sb" onclick="window.shadowClicked = 1">shadow button</button>';
    </script>
    </body></html>
    """

    private func loadTree() async throws -> ScriptPage {
        let page = ScriptPage()
        await page.load(Self.treeHTML)
        for _ in 0..<60 {
            if try await page.page("!!(document.getElementById('fr').contentDocument && document.getElementById('fr').contentDocument.getElementById('ib'))") as? Bool == true { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return page
    }

    private func ref(_ snapshot: String, _ line: String) throws -> String {
        let match = try #require(snapshot.split(separator: "\n").first { $0.contains(line) })
        return String(match.dropFirst().prefix { $0 != "]" })
    }

    @Test func snapshotReachesShadowRootsFramesAndStates() async throws {
        let page = try await loadTree()
        let text = try await snapshot(page)
        #expect(text.contains("shadow › button \"shadow button\""))
        #expect(text.contains("frame › button \"inner button\""))
        #expect(text.contains("frame › input[text] \"inner field\""))
        #expect(text.contains("button \"menu\" (collapsed)"))
        #expect(text.contains("div[role=tab] \"tab one\" (selected)"))
        // Refs find elements in both, and clicks land.
        _ = try await page.tool(clickScript, ["ref": try ref(text, "shadow button"), "selector": "", "text": ""])
        #expect(try await page.page("window.shadowClicked") as? Int == 1)
        _ = try await page.tool(clickScript, ["ref": try ref(text, "inner button"), "selector": "", "text": ""])
        #expect(try await page.page("window.innerClicked") as? Int == 1)
    }

    @Test func typeFillsAFieldInAFrameButSecretsStayInTheTopPage() async throws {
        let page = try await loadTree()
        _ = try await page.tool(typeScript, typeArgs("#inner", "프레임 값"))
        #expect(try await page.page("document.getElementById('fr').contentDocument.getElementById('inner').value") as? String == "프레임 값")
        await #expect(throws: (any Error).self) {
            _ = try await page.tool(secretScript, secretArgs("#inner", "dummy-pw-123"))
        }
        #expect(try await page.page("document.getElementById('fr').contentDocument.getElementById('inner').value") as? String == "프레임 값")
    }

    @Test func aFramedTargetsPointIsInTopPageCoordinates() async throws {
        let page = try await loadTree()
        let info = try await page.webView.callAsyncJavaScript(S.locate + S.point, arguments: target("#ib"), in: nil, contentWorld: .defaultClient) as? [String: Any]
        // Frame at (300, 200) with a 5px border; the button's center is (60, 55) inside it.
        #expect((info?["x"] as? NSNumber)?.doubleValue == 365)
        #expect((info?["y"] as? NSNumber)?.doubleValue == 260)
        #expect(info?["hit"] as? Bool == true)
    }

    @Test func aMissingTargetSaysNotFound() async throws {
        let page = ScriptPage()
        await page.load(Self.scriptBoundHTML)
        do {
            _ = try await page.tool(clickScript, ["ref": "", "selector": "button, [role=button]", "text": ""])
            Issue.record("expected not found")
        } catch {
            #expect(FloatBrowserControl.jsErrorText(error).contains("not found: no element matches"))
        }
    }

    @Test func secretFormWithoutAMethodStillSubmits() async throws {
        // React-style login: no method attribute, submit handled by script (fetch POST).
        // The tools no longer refuse it; a secret in a URL is stopped at navigation.
        let page = ScriptPage()
        await page.load()
        _ = try await page.tool(secretScript, secretArgs("#rpw", "dummy-pw-123"))
        let clicked = try await page.tool(clickScript, target("#rb"))
        #expect(clicked.hasPrefix("clicked button"))
        #expect(try await page.page("window.sent") as? Int == 1)
        _ = try await page.tool(typeScript, target("#rpw").merging(["typed": "", "submit": true, "clear": false]) { $1 })
        #expect(try await page.page("window.sent") as? Int == 2)
        // A POST form with a secret submits; a form without one is untouched.
        _ = try await page.tool(secretScript, secretArgs("#ppw", "dummy-pw-123"))
        _ = try await page.tool(clickScript, target("#pb"))
        #expect(try await page.page("window.posted") as? Int == 1)
        _ = try await page.tool(clickScript, target("#gb2"))
        #expect(try await page.page("window.got") as? Int == 1)
    }

    @Test func navigationCarryingASecretInItsURLIsCancelled() async throws {
        let slot = FloatBrowserSlot(paneID: "secret-nav-test")
        let model = FloatBrowserModel(paneID: "secret-nav-test", slot: slot, owner: .claude)
        let registry = FloatSecretRegistry()
        registry.record(origin: "https://example.test", value: "dummy-pw-123")
        model.secretRegistry = registry
        let html = """
        <form id="f" action="/login"><input name="pw" type="password" value="dummy-pw-123"></form>
        <form id="g" action="/search"><input name="q" value="cats"></form>
        """
        model.webView.loadHTMLString(html, baseURL: URL(string: "https://example.test/start"))
        for _ in 0..<100 where model.webView.isLoading || model.webView.url?.path != "/start" {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        // A method-less (GET) form with the secret: cancelled before it starts.
        let before = model.navigationCount
        _ = try await model.webView.evaluateJavaScript("document.getElementById('f').submit(); 1")
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(model.navigationCount == before)
        #expect(model.webView.url?.path == "/start")
        // A GET form without the secret still starts navigating (the test host does not resolve).
        _ = try await model.webView.evaluateJavaScript("document.getElementById('g').submit(); 1")
        for _ in 0..<100 where model.navigationCount == before {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(model.navigationCount > before)
        model.tearDown()
        withExtendedLifetime(slot) {}
    }

    @Test func snapshotDropsURLQueriesWhileASecretIsKnown() async throws {
        let page = ScriptPage()
        await page.load()
        _ = try await page.page("(history.pushState({}, '', '/p?code=abc#frag'), 1)")
        let plain = try await page.tool(S.snapshot, ["maxChars": 8000, "maxElements": 300, "secrets": [String]()])
        #expect(plain.contains("token=abc"))
        #expect(plain.contains("/p?code=abc"))
        let masked = try await page.tool(S.snapshot, ["maxChars": 8000, "maxElements": 300,
                                                      "secrets": FloatSecretSource.encodedForms("dummy-pw-123")])
        #expect(!masked.contains("token=abc"))
        #expect(!masked.contains("code=abc"))
        #expect(masked.contains("-> /x"))
    }

    @Test func secretNeverRidesInInputEventData() async throws {
        let page = ScriptPage()
        await page.load()
        _ = try await page.tool(secretScript, secretArgs("#pw", "dummy-pw-123"))
        let secretEvents = try await page.page("datas.filter(d => d.startsWith('pw=')).join(',')") as? String ?? ""
        #expect(secretEvents == "pw=null,pw=null")
        // browser_type keeps data for normal text (React-style editors may read it).
        _ = try await page.tool(typeScript, typeArgs("#a", "plain"))
        let typed = try await page.page("datas.filter(d => d.startsWith('a=')).join(',')") as? String ?? ""
        #expect(typed == "a=plain,a=plain")
    }

    @Test func snapshotAndWaitScrubASecretThePageDisplays() async throws {
        let page = ScriptPage()
        await page.load()
        let secret = "Zq9-secret-Xy7"
        _ = try await page.tool(secretScript, secretArgs("#txt", secret))
        // A page that copies the value into visible text and the title.
        _ = try await page.page("(document.body.insertAdjacentHTML('beforeend', '<p id=\"shown\"></p>'), document.getElementById('shown').textContent = 'echo ' + document.getElementById('txt').value, document.title = 'T ' + document.getElementById('txt').value, 1)")
        let cut = try #require(try await page.page("document.body.innerText.indexOf('\(secret)')") as? Int)
        #expect(cut >= 0)
        for maxChars in [8000, cut + 7] {
            let text = try await page.tool(S.snapshot, ["maxChars": maxChars, "maxElements": 300, "secrets": [secret]])
            #expect(!text.contains(secret))
            #expect(!text.contains("Zq9-sec"))
        }
        let found = try await page.webView.callAsyncJavaScript(S.waitText, arguments: ["needle": "echo", "secrets": [secret]], in: nil, contentWorld: .defaultClient) as? Bool
        #expect(found == true)
        let hidden = try await page.webView.callAsyncJavaScript(S.waitText, arguments: ["needle": "Zq9-sec", "secrets": [secret]], in: nil, contentWorld: .defaultClient) as? Bool
        #expect(hidden == false)
    }

    @Test func textMatchAndClickResultNeverUseASecretValue() async throws {
        let page = ScriptPage()
        await page.load()
        _ = try await page.tool(secretScript, secretArgs("#txt", "dummy-text-secret"))
        await #expect(throws: (any Error).self) {
            _ = try await page.tool(clickScript, ["ref": "", "selector": "", "text": "dummy-text"])
        }
        let clicked = try await page.tool(clickScript, target("#txt"))
        #expect(!clicked.contains("dummy-text-secret"))
    }

    @Test func pageWorldCannotSeeTheToolsSecretList() async throws {
        let page = ScriptPage()
        await page.load()
        _ = try await page.tool(secretScript, secretArgs("#pw", "dummy-pw-123"))
        #expect(try await page.page("typeof window.__floatSecretSet") as? String == "undefined")
    }
}

/// A FloatWebView in an off-screen window, so tool clicks go through real NSEvents.
@MainActor
private final class WindowPage {
    let view = FloatWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
    let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 640),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    /// Stands in for the terminal: holds keyboard focus before and after a tool click.
    let terminal = NSTextView(frame: NSRect(x: 0, y: 600, width: 800, height: 40))
    var userInputs = 0

    static let html = """
    <!doctype html><html><body style="margin:0">
    <button id="b" style="position:absolute;left:100px;top:200px;width:120px;height:40px"
      onclick="window.clicks = (window.clicks || []).concat(event.isTrusted)">go</button>
    <button id="under" style="position:absolute;left:400px;top:200px;width:120px;height:40px"
      onclick="window.underClicked = 1">under</button>
    <div style="position:absolute;left:390px;top:190px;width:200px;height:80px;background:#fff"></div>
    <div id="track" style="position:absolute;left:100px;top:400px;width:300px;height:20px;background:#ddd"></div>
    <iframe id="fr" style="position:absolute;left:500px;top:350px;width:200px;height:100px;border:0"
      srcdoc="<button style='width:200px;height:100px' onclick='parent.framed = event.isTrusted'>in frame</button>"></iframe>
    <script>
    const track = document.getElementById('track');
    track.addEventListener('pointerdown', e => { window.drag = { start: e.clientX, moves: 0, trusted: e.isTrusted }; });
    // Counts moves between down and up: WebKit reads e.buttons from the hardware state.
    window.addEventListener('pointermove', e => { if (window.drag && window.drag.end === undefined) { window.drag.moves++; window.drag.last = e.clientX; } });
    window.addEventListener('pointerup', e => { if (window.drag) window.drag.end = e.clientX; });
    </script>
    </body></html>
    """

    init() {
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 640))
        view.frame = NSRect(x: 0, y: 40, width: 800, height: 600)
        terminal.frame = NSRect(x: 0, y: 0, width: 800, height: 40)
        root.addSubview(view)
        root.addSubview(terminal)
        window.contentView = root
        window.orderFrontRegardless()
        window.makeFirstResponder(terminal)
        view.onUserInput = { [weak self] in self?.userInputs += 1 }
    }

    func load() async throws {
        view.loadHTMLString(Self.html, baseURL: URL(string: "https://example.test/"))
        for _ in 0..<100 {
            if !view.isLoading, try await page("document.readyState") as? String == "complete" { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func page(_ expression: String) async throws -> Any? {
        try await view.callAsyncJavaScript("return " + expression + ";", arguments: [:], in: nil, contentWorld: .page)
    }

    func click(_ selector: String) async -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError>? {
        await withCheckedContinuation { continuation in
            FloatBrowserControl.nativeClick(view, ["ref": "", "selector": selector, "text": ""]) {
                continuation.resume(returning: $0.map { $0.map { .init(text: FloatTextCuts.finish($0.text), imagePath: $0.imagePath) } })
            }
        }
    }

    func toolClick(at point: CGPoint) async -> Bool {
        await withCheckedContinuation { continuation in
            view.sendToolClick(at: point) { continuation.resume(returning: $0 == .sent) }
        }
    }

    func close() {
        window.orderOut(nil)
        window.close()
    }
}

/// A window that could become key, so "never made key" means something; counts every time it does.
private final class KeyCountingWindow: NSWindow {
    var becameKey = 0
    override var canBecomeKey: Bool { true }
    override func becomeKey() {
        becameKey += 1
        super.becomeKey()
    }
}

/// One tool mouse event as the view saw it.
private struct SeenToolEvent: Equatable {
    let type: NSEvent.EventType
    let point: CGPoint
    let window: Int
    let at: TimeInterval
}

/// A tool-driven FloatBrowserModel in an off-screen, key-capable window, with a stand-in terminal
/// holding keyboard focus and every tool mouse event recorded (FloatWebView.onToolMouseEvent).
@MainActor
private final class ToolClickPage {
    let slot: FloatBrowserSlot
    let model: FloatBrowserModel
    let view: FloatWebView
    let window = KeyCountingWindow(contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 640),
                                   styleMask: [.titled], backing: .buffered, defer: false)
    let terminal = NSTextView(frame: NSRect(x: 0, y: 0, width: 800, height: 40))
    var seen: [SeenToolEvent] = []
    var activations = 0
    private var observer: NSObjectProtocol?

    init(paneID: String = UUID().uuidString) {
        slot = FloatBrowserSlot(paneID: paneID)
        model = FloatBrowserModel(paneID: paneID, slot: slot, owner: .claude,
                                  configuration: FloatBrowserModel.makeConfiguration(dataStore: .nonPersistent()))
        view = model.webView as! FloatWebView
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 640))
        view.frame = NSRect(x: 0, y: 40, width: 800, height: 600)
        root.addSubview(view)
        root.addSubview(terminal)
        window.contentView = root
        window.orderFrontRegardless()
        window.makeFirstResponder(terminal)
        view.onToolMouseEvent = { [weak self] event in
            guard let self else { return }
            let local = self.view.convert(event.locationInWindow, from: nil)
            let topLeft = self.view.isFlipped ? local : CGPoint(x: local.x, y: self.view.bounds.height - local.y)
            self.seen.append(.init(type: event.type, point: topLeft, window: event.windowNumber, at: ProcessInfo.processInfo.systemUptime))
        }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.activations += 1 }
        }
    }

    func load(_ html: String) async throws {
        view.loadHTMLString(html, baseURL: URL(string: "https://example.test/"))
        for _ in 0..<100 {
            if !view.isLoading, try await page("document.readyState") as? String == "complete" { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func page(_ expression: String) async throws -> Any? {
        try await view.callAsyncJavaScript("return " + expression + ";", arguments: [:], in: nil, contentWorld: .page)
    }

    func toolClick(at point: CGPoint) async -> Bool {
        await toolClickResult(at: point) == .sent
    }

    func toolClickResult(at point: CGPoint, expectedLabel: String? = nil, expectedElementKey: String? = nil) async -> FloatWebView.ToolClickResult {
        await withCheckedContinuation { continuation in
            view.sendToolClick(at: point, expectedLabel: expectedLabel, expectedElementKey: expectedElementKey) { continuation.resume(returning: $0) }
        }
    }

    /// Two tool clicks started back to back, so their pauses overlap; results in call order.
    func overlappingClicks(_ first: CGPoint, _ second: CGPoint) async -> [FloatWebView.ToolClickResult] {
        await withCheckedContinuation { continuation in
            var results: [Int: FloatWebView.ToolClickResult] = [:]
            for (index, point) in [first, second].enumerated() {
                view.sendToolClick(at: point) { result in
                    results[index] = result
                    if results.count == 2 { continuation.resume(returning: [results[0]!, results[1]!]) }
                }
            }
        }
    }

    /// Runs `expression` in the tools-only JS world (where the click keeps its state).
    func tools(_ expression: String) async throws -> Any? {
        try await view.callAsyncJavaScript("return " + expression + ";", arguments: [:], in: nil, contentWorld: .defaultClient)
    }

    /// FloatBrowserControl.nativeClick: nil means "use the script click instead".
    func nativeClick(_ selector: String, judged: FloatAssistantGuard.Judged? = nil) async -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError>? {
        await withCheckedContinuation { continuation in
            FloatBrowserControl.nativeClick(view, ["ref": "", "selector": selector, "text": ""], judged: judged) {
                continuation.resume(returning: $0.map { $0.map { .init(text: FloatTextCuts.finish($0.text), imagePath: $0.imagePath) } })
            }
        }
    }

    /// The old click without the arming drag: buttonless move, down, up, sent straight to the view.
    func clickWithoutArm(at point: CGPoint) {
        for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            let local = view.isFlipped ? point : CGPoint(x: point.x, y: view.bounds.height - point.y)
            guard let event = NSEvent.mouseEvent(with: type, location: view.convert(local, to: nil), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1,
                                                 pressure: type == .leftMouseDown ? 1 : 0) else { continue }
            switch type {
            case .mouseMoved: view.mouseMoved(with: event)
            case .leftMouseDown: view.mouseDown(with: event)
            default: view.mouseUp(with: event)
            }
        }
    }

    var downsOrUps: Int { seen.filter { $0.type == .leftMouseDown || $0.type == .leftMouseUp }.count }

    /// Runs a page tool through the same entry as the MCP call (assistant guard first), with this
    /// pane's role answered as `role` only while the guard reads it (synchronously, on entry).
    func runTool(_ tool: String, args: [String: Any], role: String?) async -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        await withCheckedContinuation { continuation in
            let previous = FloatPaneRoleStore.automationRole
            let paneID = model.paneID
            FloatPaneRoleStore.automationRole = { $0 == paneID ? role : previous?($0) }
            model.noteToolCall()
            FloatBrowserControl.runPageTool(tool, model: model, args: args) { result in
                continuation.resume(returning: result.map { .init(text: FloatTextCuts.finish($0.text), imagePath: $0.imagePath) })
            }
            FloatPaneRoleStore.automationRole = previous
        }
    }

    func close() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        FloatAssistantGuard.automationConfigs[model.paneID.uppercased()] = nil
        view.onToolMouseEvent = nil
        view.onToolClickArmed = nil
        window.orderOut(nil)
        window.close()
        model.tearDown()
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct FloatBrowserToolClickArmTests {
    /// Button A turns on only after a trusted mousemove, like a clickjacking-guarded "Authorize".
    static let html = """
    <!doctype html><html><body style="margin:0">
    <button id="a" disabled style="position:absolute;left:100px;top:200px;width:160px;height:40px"
      onclick="window.aClicks = (window.aClicks || 0) + 1">Authorize</button>
    <button id="send" style="position:absolute;left:300px;top:200px;width:120px;height:40px"
      onclick="window.sendClicks = (window.sendClicks || 0) + 1">Send</button>
    <button id="buy" style="position:absolute;left:300px;top:300px;width:120px;height:40px"
      onclick="window.buyClicks = (window.buyClicks || 0) + 1">Buy now</button>
    <button id="del" style="position:absolute;left:300px;top:400px;width:120px;height:40px"
      onclick="window.delClicks = (window.delClicks || 0) + 1">Delete</button>
    <button id="open" style="position:absolute;left:500px;top:200px;width:120px;height:40px"
      onclick="window.openClicks = (window.openClicks || 0) + 1">Open</button>
    <button id="swap" style="position:absolute;left:100px;top:300px;width:160px;height:40px"
      onclick="window.swapClicks = (window.swapClicks || 0) + 1">Swap</button>
    <button id="flip" style="position:absolute;left:100px;top:400px;width:160px;height:40px"
      onclick="window.flipClicks = (window.flipClicks || 0) + 1">Open later</button>
    <span id="lbl" style="display:none">Keep</span>
    <button id="named" aria-labelledby="lbl" style="position:absolute;left:500px;top:300px;width:120px;height:40px"
      onclick="window.namedClicks = (window.namedClicks || 0) + 1">Go</button>
    <style>#pse::before { content: "Keep"; } #pse.hot::before { content: "Delete"; }</style>
    <button id="pse" style="position:absolute;left:660px;top:100px;width:120px;height:40px"
      onclick="window.pseClicks = (window.pseClicks || 0) + 1"></button>
    <button id="pic" style="position:absolute;left:660px;top:200px;width:120px;height:40px"
      onclick="window.picClicks = (window.picClicks || 0) + 1"><img alt="Follow" width="16" height="16"
      src="data:image/gif;base64,R0lGODlhAQABAAAAACw="></button>
    <button id="ico" style="position:absolute;left:660px;top:300px;width:120px;height:40px"
      onclick="window.icoClicks = (window.icoClicks || 0) + 1"><svg width="16" height="16"><path d="M0 0h16v16z"/></svg></button>
    <button id="late" style="position:absolute;left:500px;top:400px;width:120px;height:40px"
      onclick="window.lateClicks = (window.lateClicks || 0) + 1">Late</button>
    <iframe id="fr" style="position:absolute;left:660px;top:500px;width:120px;height:60px;border:0"
      srcdoc="<button style='width:120px;height:60px' onclick='parent.framedClicks = (parent.framedClicks || 0) + 1'>in frame</button>"></iframe>
    <script>
    // Registered before any tool gate: renames #late when the press itself arrives. An attribute, not its
    // text: replacing the text node under the press would make WebKit drop the click by itself.
    window.addEventListener('pointerdown', e => { if (e.target.id === 'late') e.target.setAttribute('aria-label', 'Delete'); }, true);
    // Same node, text and name; only what it shows outside its text changes on the first trusted move.
    document.getElementById('pse').addEventListener('mousemove', e => { if (e.isTrusted) e.currentTarget.classList.add('hot'); });
    document.getElementById('pic').addEventListener('mousemove', e => { if (e.isTrusted) e.currentTarget.querySelector('img').alt = 'Unfollow'; });
    document.getElementById('ico').addEventListener('mousemove', e => { if (e.isTrusted) e.currentTarget.querySelector('path').setAttribute('d', 'M0 0h8v8z'); });
    // Same node, new label on hover (like "Subscribed" turning into "Unsubscribe").
    document.getElementById('flip').addEventListener('mousemove', e => { if (e.isTrusted) e.currentTarget.textContent = 'Delete'; });
    // Same node and visible text, new accessible name.
    document.getElementById('named').addEventListener('mousemove', e => { if (e.isTrusted) document.getElementById('lbl').textContent = 'Delete'; });
    document.addEventListener('mousemove', e => { if (e.isTrusted) document.getElementById('a').disabled = false; });
    // Replaced by a look-alike on the first trusted move: the element under the point changes in the pause.
    document.getElementById('swap').addEventListener('mousemove', e => {
      if (!e.isTrusted) return;
      const twin = e.currentTarget.cloneNode(true);
      twin.id = 'swap2';
      e.currentTarget.replaceWith(twin);
    }, { once: true });
    </script>
    </body></html>
    """

    /// Guarded buttons, each refused in `ask` mode without an approval.
    static let guardedButtons: [(kind: FloatAssistant.Kind, selector: String, counter: String, point: CGPoint)] = [
        (.send, "#send", "sendClicks", CGPoint(x: 360, y: 220)),
        (.purchase, "#buy", "buyClicks", CGPoint(x: 360, y: 320)),
        (.delete, "#del", "delClicks", CGPoint(x: 360, y: 420)),
    ]

    /// Fixed modes for the page's pane (never the user's config file): send, purchase and delete ask.
    private static func injectModes(_ page: ToolClickPage) {
        var config = FloatAssistant.Config.defaults
        config.modes[.send] = .ask
        config.modes[.purchase] = .ask
        config.modes[.delete] = .ask
        FloatAssistantGuard.automationConfigs[page.model.paneID.uppercased()] = config
    }

    @Test func dragArmsThenDownUpAllAtTheTargetAfterAPause() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        let target = CGPoint(x: 180, y: 220)
        let responder = page.window.firstResponder
        let wasKey = page.window.isKeyWindow
        let wasActive = NSApp.isActive
        #expect(await page.toolClick(at: target))
        // No move after the check: the arming drag already put the pointer there.
        #expect(page.seen.map(\.type) == [.leftMouseDragged, .leftMouseDown, .leftMouseUp])
        for event in page.seen {
            #expect(abs(event.point.x - target.x) < 0.5 && abs(event.point.y - target.y) < 0.5)
            // An event for this window only, not a system (cursor-moving) event.
            #expect(event.window == page.window.windowNumber)
        }
        if page.seen.count == 3 {
            #expect(page.seen[1].at - page.seen[0].at >= page.view.toolClickSettle * 0.8)
            #expect(page.seen[2].at - page.seen[1].at < page.view.toolClickSettle)
        }
        #expect(page.window.firstResponder === responder)
        #expect(page.window.firstResponder === page.terminal)
        #expect(page.window.isKeyWindow == wasKey)
        #expect(page.window.becameKey == 0)
        #expect(NSApp.isActive == wasActive)
        #expect(page.activations == 0)
    }

    @Test func aButtonEnabledOnlyByATrustedMoveTakesTheToolClickInAnInactiveWindow() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        #expect(!page.window.isKeyWindow)
        #expect(await page.toolClick(at: CGPoint(x: 180, y: 220)))
        for _ in 0..<40 where try await page.page("window.aClicks === undefined") as? Bool == true {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(try await page.page("window.aClicks") as? Int == 1)
        #expect(page.window.becameKey == 0)
        #expect(page.window.firstResponder === page.terminal)
    }

    @Test func browserClickInAnAssistantPaneRefusesAGuardedLabelBeforeAnyMouseEvent() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        Self.injectModes(page)
        try await page.load(Self.html)
        for guarded in Self.guardedButtons {
            let refused = await page.runTool("browser_click", args: ["selector": guarded.selector], role: "assistant")
            guard case .failure(let error) = refused else { Issue.record("guarded \(guarded.kind) click went through: \(refused)"); continue }
            #expect(error.message == FloatAssistant.refusalMessage(kind: guarded.kind, mode: .ask))
            #expect(page.seen.isEmpty)
            try await Task.sleep(nanoseconds: 300_000_000)
            #expect(page.seen.isEmpty)
            #expect(try await page.page("window.\(guarded.counter) === undefined") as? Bool == true)
        }

        // Control: an unguarded label in the same pane does get the native click (the sink works).
        let open = await page.runTool("browser_click", args: ["selector": "#open"], role: "assistant")
        guard case .success = open else { Issue.record("unguarded click refused: \(open)"); return }
        #expect(page.seen.map(\.type) == [.leftMouseDragged, .leftMouseDown, .leftMouseUp])
        #expect(try await page.page("window.openClicks") as? Int == 1)
    }

    @Test func clickAtInAnAssistantPaneRefusesAGuardedLabelBeforeAnyMouseEvent() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        Self.injectModes(page)
        try await page.load(Self.html)
        page.view.screenshotScale = 1
        for guarded in Self.guardedButtons {
            let refused = await page.runTool("browser_click_at", args: ["x": guarded.point.x, "y": guarded.point.y], role: "assistant")
            guard case .failure(let error) = refused else { Issue.record("guarded \(guarded.kind) click_at went through: \(refused)"); continue }
            #expect(error.message == FloatAssistant.refusalMessage(kind: guarded.kind, mode: .ask))
            #expect(page.seen.isEmpty)
            try await Task.sleep(nanoseconds: 300_000_000)
            #expect(page.seen.isEmpty)
            #expect(try await page.page("window.\(guarded.counter) === undefined") as? Bool == true)
        }

        let open = await page.runTool("browser_click_at", args: ["x": 560, "y": 220], role: "assistant")
        guard case .success = open else { Issue.record("unguarded click_at refused: \(open)"); return }
        #expect(page.seen.map(\.type) == [.leftMouseDragged, .leftMouseDown, .leftMouseUp])
        #expect(try await page.page("window.openClicks") as? Int == 1)
    }

    /// Control: the old click (no arming drag) does not reach a move-gated button in an inactive window.
    /// If this WebKit passes buttonless moves to an inactive page, the control does not apply: recorded
    /// as a known issue with that reason instead of a failure.
    @Test func withoutTheArmTheMoveGatedButtonStaysDisabled() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        #expect(!page.window.isKeyWindow)
        page.clickWithoutArm(at: CGPoint(x: 180, y: 220))
        try await Task.sleep(nanoseconds: 800_000_000)
        let enabled = try await page.page("!document.getElementById('a').disabled") as? Bool
        let clicks = try await page.page("window.aClicks === undefined") as? Bool
        withKnownIssue("this WebKit forwards buttonless moves to an inactive page; the no-arm control does not apply", isIntermittent: true) {
            #expect(enabled == false)
            #expect(clicks == true)
        }
    }

    @Test func windowGoneDuringThePauseFailsWithoutAClickOrScriptFallback() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        page.view.onToolClickArmed = { [weak page] in page?.view.removeFromSuperview() }
        let result = await page.nativeClick("#open")
        guard case .failure(let error)? = result else { Issue.record("expected a failure (no script fallback), got \(String(describing: result))"); return }
        #expect(error.message.contains("browser window closed"))
        #expect(page.seen.map(\.type) == [.leftMouseDragged])
        #expect(page.downsOrUps == 0)
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(try await page.page("window.openClicks === undefined") as? Bool == true)
    }

    @Test func navigationDuringThePauseFailsWithoutDownOrUp() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        page.view.toolClickSettle = 1
        page.view.onToolClickArmed = { [weak page] in
            page?.view.loadHTMLString("<!doctype html><p>moved</p>", baseURL: URL(string: "https://other.test/"))
        }
        let result = await page.toolClickResult(at: CGPoint(x: 560, y: 220))
        guard case .aborted = result else { Issue.record("expected aborted, got \(result)"); return }
        #expect(page.seen.map(\.type) == [.leftMouseDragged])
        #expect(page.downsOrUps == 0)
    }

    @Test func elementChangeDuringThePauseFailsWithoutDownOrUpOrScriptFallback() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        let result = await page.nativeClick("#swap")
        guard case .failure(let error)? = result else { Issue.record("expected a failure (no script fallback), got \(String(describing: result))"); return }
        #expect(error.message.contains("another element"))
        #expect(page.downsOrUps == 0)
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(try await page.page("document.getElementById('swap2') !== null") as? Bool == true)
        #expect(try await page.page("window.swapClicks === undefined") as? Bool == true)
    }

    @Test func focusAPersonMovesDuringThePauseIsKept() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        let other = NSTextView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        page.window.contentView?.addSubview(other)
        page.view.onToolClickArmed = { [weak page] in _ = page?.window.makeFirstResponder(other) }
        #expect(await page.toolClick(at: CGPoint(x: 560, y: 220)))
        #expect(page.window.firstResponder === other)
        #expect(page.window.becameKey == 0)
    }

    @Test func labelThatTurnsIntoAGuardedOneOnHoverIsNotClickedInAnAssistantPane() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        Self.injectModes(page)
        try await page.load(Self.html)
        let result = await page.runTool("browser_click", args: ["selector": "#flip"], role: "assistant")
        guard case .failure(let error) = result else { Issue.record("expected a failure, got \(result)"); return }
        #expect(error.message.contains("label changed"))
        #expect(page.seen.map(\.type) == [.leftMouseDragged])
        #expect(page.downsOrUps == 0)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(try await page.page("document.getElementById('flip').textContent") as? String == "Delete")
        #expect(try await page.page("window.flipClicks === undefined") as? Bool == true)
    }

    @Test func labelChangeOnHoverAbortsClickAtToo() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        Self.injectModes(page)
        try await page.load(Self.html)
        page.view.screenshotScale = 1
        let result = await page.runTool("browser_click_at", args: ["x": 180, "y": 420], role: "assistant")
        guard case .failure(let error) = result else { Issue.record("expected a failure, got \(result)"); return }
        #expect(error.message.contains("label changed"))
        #expect(page.downsOrUps == 0)
        #expect(try await page.page("window.flipClicks === undefined") as? Bool == true)
    }

    @Test(arguments: [("pse", CGPoint(x: 720, y: 120)), ("pic", CGPoint(x: 720, y: 220)), ("ico", CGPoint(x: 720, y: 320))])
    func iconOrGeneratedTextChangeOnHoverAborts(id: String, point: CGPoint) async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        let result = await page.toolClickResult(at: point)
        #expect(result == .aborted("the icon or generated text changed before the click"), "#\(id)")
        #expect(page.downsOrUps == 0)
        #expect(try await page.page("window.\(id)Clicks === undefined") as? Bool == true)
    }

    @Test func frameAtThePointIsRefusedForAGuardedClick() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        let result = await page.toolClickResult(at: CGPoint(x: 720, y: 530), expectedLabel: "in frame")
        #expect(result == .aborted("a frame is at that point; its content was not checked"))
        #expect(page.seen.isEmpty)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(try await page.page("window.framedClicks === undefined") as? Bool == true)
    }

    @Test func clickAtRefusesAnotherElementThanTheGuardKept() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        _ = try await page.tools("(window.__floatJudged = new Map([['k1', document.getElementById('send')], ['k2', document.getElementById('open')]])).size")
        // Same label as the guard read, but not the element it read: refused before any event.
        let other = await page.toolClickResult(at: CGPoint(x: 560, y: 220), expectedLabel: "Open", expectedElementKey: "k1")
        #expect(other == .aborted("not what the assistant guard checked at that point"))
        #expect(page.seen.isEmpty)
        #expect(await page.toolClickResult(at: CGPoint(x: 560, y: 220), expectedLabel: "Open", expectedElementKey: "k2") == .sent)
    }

    @Test func gateDropsAPressWhoseTargetChangesAsItArrives() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        // The page relabels #late in its own pointerdown handler: after the check, before the click handler.
        #expect(await page.toolClick(at: CGPoint(x: 560, y: 420)))
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(try await page.page("document.getElementById('late').getAttribute('aria-label')") as? String == "Delete")
        #expect(try await page.page("window.lateClicks === undefined") as? Bool == true)
        // The gate is gone after its second: a click that reads the same all the way through lands.
        try await Task.sleep(nanoseconds: 800_000_000)
        #expect(await page.toolClick(at: CGPoint(x: 560, y: 420)))
        for _ in 0..<40 where try await page.page("window.lateClicks === undefined") as? Bool == true {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(try await page.page("window.lateClicks") as? Int == 1)
    }

    @Test func gateLetsAPersonsClickElsewhereThrough() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        // While the tool click on #a is armed, a person clicks #open.
        page.view.onToolClickArmed = { [weak page] in page?.clickWithoutArm(at: CGPoint(x: 560, y: 220)) }
        #expect(await page.toolClick(at: CGPoint(x: 180, y: 220)))
        for _ in 0..<40 where try await page.page("window.aClicks === undefined || window.openClicks === undefined") as? Bool == true {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(try await page.page("window.openClicks") as? Int == 1)
        #expect(try await page.page("window.aClicks") as? Int == 1)
    }

    @Test func accessibleNameChangeOnHoverAborts() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        let result = await page.toolClickResult(at: CGPoint(x: 560, y: 320))
        #expect(result == .aborted("the label changed before the click"))
        #expect(page.downsOrUps == 0)
        #expect(try await page.page("window.namedClicks === undefined") as? Bool == true)
    }

    @Test func resizeDuringThePauseAborts() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        page.view.onToolClickArmed = { [weak page] in page?.view.setFrameSize(NSSize(width: 700, height: 600)) }
        let result = await page.toolClickResult(at: CGPoint(x: 560, y: 220))
        #expect(result == .aborted("the browser was resized before the click"))
        #expect(page.downsOrUps == 0)
        #expect(try await page.page("window.openClicks === undefined") as? Bool == true)
    }

    @Test func clickAtRefusesAPointThatNoLongerReadsAsTheGuardJudged() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        let refused = await page.toolClickResult(at: CGPoint(x: 560, y: 220), expectedLabel: "Not this")
        #expect(refused == .aborted("not what the assistant guard checked at that point"))
        // Refused before the arming drag.
        #expect(page.seen.isEmpty)
        #expect(await page.toolClickResult(at: CGPoint(x: 560, y: 220), expectedLabel: "Open") == .sent)
    }

    @Test func browserClickRefusesAnElementOtherThanTheJudgedOne() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        _ = try await page.tools("(window.__floatJudged = new Map([['k1', document.getElementById('send')], ['k2', document.getElementById('open')]])).size")
        // The guard judged #send, the click found #open: refused, and not handed to the script click.
        let other = await page.nativeClick("#open", judged: .init(label: "Open", elementKey: "k1"))
        guard case .failure(let error)? = other else { Issue.record("expected a failure, got \(String(describing: other))"); return }
        #expect(error.message.contains("assistant guard"))
        // Right element, but it reads differently from what was judged.
        let relabeled = await page.nativeClick("#open", judged: .init(label: "Opened", elementKey: "k2"))
        guard case .failure? = relabeled else { Issue.record("expected a failure, got \(String(describing: relabeled))"); return }
        #expect(page.seen.isEmpty)
        let same = await page.nativeClick("#open", judged: .init(label: "Open", elementKey: "k2"))
        guard case .success? = same else { Issue.record("expected the click, got \(String(describing: same))"); return }
        #expect(page.downsOrUps == 2)
    }

    @Test func overlappingClicksEachCheckTheirOwnTarget() async throws {
        let page = ToolClickPage()
        defer { page.close() }
        try await page.load(Self.html)
        let results = await page.overlappingClicks(CGPoint(x: 560, y: 220), CGPoint(x: 360, y: 220))
        #expect(results == [.sent, .sent])
        #expect(page.seen.map(\.type).prefix(2) == [.leftMouseDragged, .leftMouseDragged])
        for _ in 0..<40 where try await page.page("window.sendClicks === undefined") as? Bool == true {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(try await page.page("window.openClicks") as? Int == 1)
        #expect(try await page.page("window.sendClicks") as? Int == 1)
        // Every entry was used up by its own check.
        #expect(try await page.tools("window.__floatToolArms.size") as? Int == 0)
    }

    /// The tool click never moves the person's cursor or reroutes through the window/app event queue.
    @Test(.needsSourceTree) func toolClickPostsNoSystemEventsAndTakesNoFocus() throws {
        let banned = ["CGWarpMouseCursorPosition", "CGDisplayMoveCursorToPoint", "CGAssociateMouseAndMouseCursorPosition",
                      ".post(tap:", "CGEventPost", "postEvent(", "sendEvent(", "makeKey(", "makeKeyAndOrderFront(",
                      "NSApp.activate", "activate(ignoringOtherApps:", "NSRunningApplication"]
        let model = try String(contentsOf: try FloatTestSource.url("macos/Sources/Features/Float/Browser/FloatBrowserModel.swift"), encoding: .utf8)
        let start = try #require(model.range(of: "final class FloatWebView: WKWebView {"))
        let webView = String(model[start.lowerBound...])
        let control = try String(contentsOf: try FloatTestSource.url("macos/Sources/Features/Float/Browser/FloatBrowserControl.swift"), encoding: .utf8)
        for token in banned {
            #expect(!webView.contains(token), "FloatWebView must not use \(token)")
            #expect(!control.contains(token), "FloatBrowserControl must not use \(token)")
        }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct FloatBrowserNativeClickTests {
    @Test func nativeClickIsTrustedAndLeavesFocusAlone() async throws {
        let page = WindowPage()
        defer { page.close() }
        try await page.load()
        let result = await page.click("#b")
        guard case .success(let output) = result else { Issue.record("no native click: \(String(describing: result))"); return }
        #expect(output.text == "clicked button \"go\" (native)")
        for _ in 0..<40 where try await page.page("window.clicks === undefined") as? Bool == true {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(try await page.page("window.clicks") as? [Bool] == [true])
        #expect(page.userInputs == 0)
        #expect(page.window.firstResponder === page.terminal)
    }

    @Test func dragMovesInStepsAndReleasesAtTheEnd() async throws {
        let page = WindowPage()
        defer { page.close() }
        try await page.load()
        let sent = await withCheckedContinuation { continuation in
            page.view.sendToolDrag(from: CGPoint(x: 110, y: 410), to: CGPoint(x: 350, y: 410), steps: 10, duration: 0.2) {
                continuation.resume(returning: $0)
            }
        }
        #expect(sent)
        for _ in 0..<40 where try await page.page("!(window.drag && window.drag.end !== undefined)") as? Bool == true {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(try await page.page("window.drag.trusted") as? Bool == true)
        #expect(try await page.page("window.drag.start") as? Int == 110)
        #expect(try await page.page("window.drag.end") as? Int == 350)
        // WebKit coalesces moves within a frame; some must still arrive in between.
        #expect((try await page.page("window.drag.moves") as? Int ?? 0) >= 2)
        #expect(page.userInputs == 0)
        #expect(page.window.firstResponder === page.terminal)
    }

    @Test func clickAtReachesAButtonInsideAFrame() async throws {
        let page = WindowPage()
        defer { page.close() }
        try await page.load()
        // Screenshot at 2x: pixel (1200, 800) is view point (600, 400), inside the frame.
        page.view.screenshotScale = 2
        let point = try #require(page.view.viewPoint(screenshotX: 1200, y: 800))
        #expect(point == CGPoint(x: 600, y: 400))
        #expect(await page.toolClick(at: point))
        for _ in 0..<40 where try await page.page("window.framed === undefined") as? Bool == true {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(try await page.page("window.framed") as? Bool == true)
        #expect(page.view.viewPoint(screenshotX: 1700, y: 10) == nil)
    }

    @Test func toolCallsTurnOffElementFullscreenUntilUserInput() {
        let slot = FloatBrowserSlot(paneID: "fullscreen-test")
        let model = FloatBrowserModel(paneID: "fullscreen-test", slot: slot, owner: .claude)
        #expect(model.webView.configuration.preferences.isElementFullscreenEnabled)
        model.noteToolCall()
        #expect(!model.webView.configuration.preferences.isElementFullscreenEnabled)
        (model.webView as? FloatWebView)?.onUserInput?()
        #expect(model.webView.configuration.preferences.isElementFullscreenEnabled)
        model.tearDown()
        withExtendedLifetime(slot) {}
    }

    @Test func coveredElementIsLeftToTheScriptClick() async throws {
        let page = WindowPage()
        defer { page.close() }
        try await page.load()
        #expect(await page.click("#under").map { _ in true } == nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(try await page.page("window.underClicked === undefined") as? Bool == true)
        let info = try await page.view.callAsyncJavaScript(FloatBrowserControl.Scripts.locate + FloatBrowserControl.Scripts.point,
                                                           arguments: ["ref": "", "selector": "#under", "text": ""], in: nil, contentWorld: .defaultClient)
        #expect((info as? [String: Any])?["hit"] as? Bool == false)
    }

    @Test func noWindowMeansNoNativeClick() async throws {
        let view = FloatWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: WKWebViewConfiguration())
        let result = await withCheckedContinuation { continuation in
            FloatBrowserControl.nativeClick(view, ["ref": "", "selector": "#b", "text": ""]) { continuation.resume(returning: $0) }
        }
        #expect(result.map { _ in true } == nil)
    }

    @Test func pagePointsScaleToViewPoints() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        // pageZoom 2: the page is 400 CSS px wide.
        #expect(FloatBrowserControl.viewPoint(["x": 100, "y": 50, "width": 400], in: view) == CGPoint(x: 200, y: 100))
        #expect(FloatBrowserControl.viewPoint(["x": 100, "y": 50, "width": 800], in: view) == CGPoint(x: 100, y: 50))
        // Off screen or malformed: nothing to click.
        #expect(FloatBrowserControl.viewPoint(["x": 900, "y": 50, "width": 800], in: view) == nil)
        #expect(FloatBrowserControl.viewPoint(["x": 1, "y": 1, "width": 0], in: view) == nil)
    }
}

struct FloatAgentDownloadTests {
    /// Downloads a tool starts are saved without asking, never opened,
    /// in a dated folder of their own; executables are only flagged.
    @Test func toolDownloadsGoToADatedAgentFolder() {
        var parts = DateComponents()
        parts.year = 2026; parts.month = 10; parts.day = 28; parts.hour = 4
        let date = Calendar(identifier: .gregorian).date(from: parts)!
        let folder = FloatDownloads.agentDirectory(for: date, downloads: URL(fileURLWithPath: "/Users/x/Downloads"))
        #expect(folder.path == "/Users/x/Downloads/FloatTerm-agent/2026-10-28")
    }

    @Test func executablesAreFlagged() {
        for name in ["setup.EXE", "a.app", "b.pkg", "c.dmg", "run.command", "x.sh"] {
            #expect(FloatDownloads.isExecutable(name), "\(name)")
        }
        for name in ["document.pdf", "archive.zip", "photo.jpg", "noext"] {
            #expect(!FloatDownloads.isExecutable(name), "\(name)")
        }
    }

    @Test func onlyTheOwnersOwnDownloadsAreAskedAbout() {
        #expect(FloatBrowserModel.downloadPlan(toolDriven: true) == .saveForAgent)
        #expect(FloatBrowserModel.downloadPlan(toolDriven: false) == .askOwner)
    }
}

/// A snapshot of a console page could print a stored auth value (a plain text field, already
/// filled by the page). Credential-like fields and values saved in ~/.config never reach a tool result.
@MainActor
struct FloatSnapshotSecretTests {
    typealias S = FloatBrowserControl.Scripts
    private let fieldValue = "console-demo:Q8dummyValueForTests12345"

    private func snapshot(_ page: ScriptPage, secrets: [String] = []) async throws -> String {
        try await page.tool(S.snapshot, ["maxChars": 4000, "maxElements": 200, "secrets": secrets])
    }

    @Test func aFieldLabelledLikeACredentialShowsNoValue() async throws {
        let page = ScriptPage()
        await page.load("""
        <!doctype html><html><body>
        <div class="row"><span>Basic Auth 헤더</span><div><input type="text" id="ba" value="\(fieldValue)"></div></div>
        <div class="row"><label for="tk">API token</label><input type="text" id="tk" value="tok-1234567890abcdef"></div>
        <div class="row"><label for="nm">회사 이름</label><input type="text" id="nm" value="예시상사"></div>
        </body></html>
        """)
        let text = try await snapshot(page)
        #expect(!text.contains(fieldValue))
        #expect(!text.contains("tok-1234567890abcdef"))
        #expect(text.contains("[가림]"))
        // An ordinary field still shows its value.
        #expect(text.contains("예시상사"))
    }

    // Stored secrets never go into the page; the snapshot's output is scrubbed on the way out.
    @Test func aStoredSecretShownAnywhereOnThePageIsMaskedOnTheWayOut() async throws {
        let page = ScriptPage()
        await page.load("<!doctype html><html><body><p>현재 값: \(fieldValue)</p><input id=\"x\" value=\"\(fieldValue)\"></body></html>")
        let raw = try await snapshot(page)
        guard case .success(let output) = FloatBrowserControl.scrubbed(.success(.init(text: raw, imagePath: nil)),
                                                                         registry: FloatSecretRegistry(), stored: [fieldValue]) else {
            Issue.record("scrubbed changed the result kind"); return
        }
        #expect(!output.text.contains(fieldValue))
        #expect(output.text.contains("•••"))
    }

    private func raw(_ page: ScriptPage, maxChars: Int) async throws -> String {
        let value = try await page.webView.callAsyncJavaScript(S.snapshot, arguments: ["maxChars": maxChars, "maxElements": 200, "secrets": [String]()],
                                                               in: nil, contentWorld: .defaultClient)
        return value as? String ?? ""
    }

    private func handedOn(_ raw: String, stored: [String]) -> String {
        guard case .success(let output) = FloatBrowserControl.scrubbed(.success(.init(text: raw, imagePath: nil)),
                                                                         registry: FloatSecretRegistry(), stored: stored) else { return "" }
        return output.text
    }

    // The page used to cut its text before Swift masked stored secrets, so a cut inside one kept its start.
    @Test func aStoredSecretCutByThePageTextLimitShowsNoPart() async throws {
        let page = ScriptPage()
        await page.load("<!doctype html><html><body><p>앞글 \(String(repeating: "가", count: 600)) \(fieldValue) 뒷글</p></body></html>")
        let at = try #require(try await page.page("document.body.innerText.indexOf('\(fieldValue)')") as? Int)
        // The limit itself inside the secret: masked whole, then cut.
        let atLimit = handedOn(try await raw(page, maxChars: at + 10), stored: [fieldValue])
        #expect(!atLimit.contains("console-de"))
        #expect(atLimit.contains("가 ••"))
        // The page's own cut (limit + pad) inside the secret: the start it kept is dropped.
        let atPageCut = handedOn(try await raw(page, maxChars: at + 10 - FloatTextCuts.pad), stored: [fieldValue])
        #expect(!atPageCut.contains("console-de"))
        #expect(atPageCut.contains("앞글 가가"))
        #expect(atPageCut.hasSuffix(FloatTextCuts.truncatedNote))
        for text in [atLimit, atPageCut] {
            #expect(!text.contains("\u{E000}") && !text.contains("\u{E001}") && !text.contains("\u{E002}"))
        }
    }

    @Test func aStoredSecretCutByTheLabelLimitShowsNoPart() async throws {
        let page = ScriptPage()
        await page.load("<!doctype html><html><body><button>\(String(repeating: "가", count: 70)) \(fieldValue)</button></body></html>")
        let text = handedOn(try await raw(page, maxChars: 4000), stored: [fieldValue])
        #expect(!text.contains("console-d"))
        #expect(text.contains("[1] button \"\(String(repeating: "가", count: 70)) ••"))
    }

    // When the page itself dropped text, the last characters it kept may be a secret's start: they go too.
    @Test func aPartThePageCutLosesItsLastStoredSecretLength() {
        let part = "\u{E000}5,1,1\u{E001}abcdefghij\u{E002}"
        #expect(FloatTextCuts.finish("A" + part + "Z", tail: 3) == "Aabcde" + FloatTextCuts.truncatedNote + "Z")
        #expect(FloatTextCuts.finish("A" + part + "Z", tail: 8) == "Aab" + FloatTextCuts.truncatedNote + "Z")
        #expect(FloatTextCuts.finish("A\u{E000}5,0,0\u{E001}abc\u{E002}Z", tail: 8) == "AabcZ")
        #expect(FloatTextCuts.finish("x\u{E001}y\u{E002}") == "xy")
    }

    @Test func markersAPageShowsAreDroppedSoItCannotFakeAPart() async throws {
        let page = ScriptPage()
        await page.load("<!doctype html><html><body><p>가&#xE002;나 &#xE000;3,0,0&#xE001;다라마바&#xE002; \(fieldValue)</p></body></html>")
        let text = handedOn(try await raw(page, maxChars: 4000), stored: [fieldValue])
        #expect(text.contains("가나 3,0,0다라마바 •••"))
        #expect(!text.contains("console-d"))
    }
}

struct FloatStoredSecretsTests {
    @Test func onlySecretLikeKeysOfEightOrMoreCharactersCount() {
        let env = """
        # comment
        CONSOLE_BASIC_USER=console-user-appa
        CONSOLE_BASIC_PASS=abcdefgh12345678
        CONSOLE_VALUE="console-user-appa:quoted-value-99"
        CONSOLE_VALUE_ORIGIN=https://console.example.com
        PASSWORD=short
        export API_KEY=sk-0123456789
        ACCOUNT=someone@example.test
        """
        #expect(FloatStoredSecrets.values(fromEnv: env) == ["abcdefgh12345678", "console-user-appa:quoted-value-99", "sk-0123456789"])
    }

    @Test func storedValuesAreReadFromTheConfigFolders() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("float-stored-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let logins = home.appendingPathComponent(".config/logins")
        let extra = home.appendingPathComponent(".config/app-a")
        try FileManager.default.createDirectory(at: logins, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".config/floaterm"), withIntermediateDirectories: true)
        try "# extra folders\n.config/app-a\n../outside\n/abs\n".write(to: home.appendingPathComponent(FloatStoredSecrets.extraFoldersList),
                                                                     atomically: true, encoding: .utf8)
        try "PASSWORD=login-pass-1234\nPASSWORD_ORIGIN=https://x.test\n".write(to: logins.appendingPathComponent("a.env"), atomically: true, encoding: .utf8)
        try "CONSOLE_VALUE=console-value-5678\n".write(to: extra.appendingPathComponent("b.env"), atomically: true, encoding: .utf8)
        let store = FloatStoredSecrets()
        #expect(Set(store.values(home: home)) == ["login-pass-1234", "console-value-5678"])
    }

    @Test func everyToolResultLosesStoredValues() {
        let result: Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> =
            .success(.init(text: "[34] input[text] \"console-user-appa:stored-9999\"", imagePath: nil))
        guard case .success(let output) = FloatBrowserControl.scrubbed(result, registry: FloatSecretRegistry(),
                                                                         stored: ["console-user-appa:stored-9999"]) else {
            Issue.record("scrubbed changed the result kind"); return
        }
        #expect(!output.text.contains("stored-9999"))
    }
}
