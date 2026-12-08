import Foundation
import Testing
@testable import Ghostty

/// Default plugin set: bundled file validation, argv per login, pin check, and when it runs. Never runs `claude`.
struct FloatDefaultPluginsTests {
    typealias R = FloatRecommendedPlugins
    typealias P = FloatDefaultPlugins

    static let sha = "74a2c64106b8436ee9eaeef995af863689167d05"
    static let oldSHA = String(repeating: "b", count: 40)
    static let profileA = FloatProfile(id: "a1", name: "A")
    static let list = ["claude", "plugin", "marketplace", "list", "--json"]
    static let add = ["claude", "plugin", "marketplace", "add", "float1122/floaterm-skills#\(sha)", "--scope", "user"]
    static func install(_ name: String) -> [String] {
        ["claude", "plugin", "install", "\(name)@floaterm-skills", "--scope", "user"]
    }

    private func json(repo: String = "float1122/floaterm-skills", marketplace: String = "floaterm-skills",
                      sha: String = Self.sha, plugins: [String] = ["work-weight", "pane-notes"]) -> Data {
        let object: [String: Any] = ["repo": repo, "marketplace": marketplace, "sha": sha, "plugins": plugins]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    private func set(_ plugins: [String] = ["work-weight", "pane-notes"], sha: String = Self.sha) throws -> R {
        try R.parse(json(sha: sha, plugins: plugins))
    }

    /// Fresh defaults domain per test; the caller removes it.
    private func freshDefaults() -> (UserDefaults, String) {
        let name = "FloatDefaultPluginsTests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    /// Records each argv; fails the commands whose joined text contains any of `failing`.
    /// `marketplace list --json` answers `list` (default: no marketplaces).
    private final class FakeRunner {
        var calls: [(argv: [String], profile: String)] = []
        var failing: [String] = []
        var list = "[]"
        func run(_ argv: [String], _ profile: FloatProfile) -> (status: Int32, output: String) {
            calls.append((argv, profile.id))
            let text = argv.joined(separator: " ")
            let status: Int32 = failing.contains { text.contains($0) } ? 1 : 0
            return (status, argv == R.listMarketplacesCommand ? list : "")
        }
        var argvs: [[String]] { calls.map(\.argv) }
        var installed: [String] { calls.filter { $0.argv[2] == "install" }.map { $0.argv[3] } }
        var added: Bool { calls.contains { $0.argv.prefix(4) == ["claude", "plugin", "marketplace", "add"] } }
        /// Real-shaped list output with another marketplace and one floaterm-skills entry.
        static func listing(repo: String = "float1122/floaterm-skills", ref: String?) -> String {
            var entry: [String: Any] = ["name": "floaterm-skills", "source": "github", "repo": repo,
                                        "installLocation": "/x/plugins/marketplaces/floaterm-skills"]
            if let ref { entry["ref"] = ref }
            let other: [String: Any] = ["name": "other", "source": "github", "repo": "o/p"]
            return String(decoding: try! JSONSerialization.data(withJSONObject: [other, entry]), as: UTF8.self)
        }
    }

    private func status(_ d: UserDefaults) -> String? { d.string(forKey: P.statusKey(Self.profileA)) }
    private func stamp(_ d: UserDefaults) -> String? { d.string(forKey: P.stampKey(Self.profileA)) }

    // MARK: Bundled file

    @Test(.needsSourceTree) func bundledFileParsesWithTheTwentyPinnedPlugins() throws {
        let data = try Data(contentsOf: FloatTestSource.url("float/skills/recommended.json"))
        let set = try R.parse(data)
        #expect(set.repo == "float1122/floaterm-skills")
        #expect(set.marketplace == "floaterm-skills")
        #expect(set.sha == Self.sha)
        #expect(set.plugins.count == 20)
        #expect(Set(set.plugins).count == 20)
        #expect(set.source == "float1122/floaterm-skills#\(Self.sha)")
    }

    @Test func rejectsANonSHARef() {
        for ref in ["main", "v1.0.0", "74a2c64", "74a2c64106b8436ee9eaeef995af863689167d0",
                    "74A2C64106B8436EE9EAEEF995AF863689167D05", "74a2c64106b8436ee9eaeef995af863689167d05x", ""] {
            #expect(throws: R.ValidationError.badSHA(ref)) { try R.parse(json(sha: ref)) }
        }
    }

    @Test func rejectsBadRepoMarketplaceAndPluginNames() {
        for repo in ["float1122", "float1122/floaterm-skills/x", "-x/y", "a/b;rm", "a/..", "a b/c", "a/b#main"] {
            #expect(throws: R.ValidationError.badRepo(repo)) { try R.parse(json(repo: repo)) }
        }
        #expect(throws: R.ValidationError.badMarketplace("Floaterm")) { try R.parse(json(marketplace: "Floaterm")) }
        for name in ["-force", "Work", "a b", "x@y", "x;y", "$(id)", "a/b", ""] {
            #expect(throws: R.ValidationError.badPlugin(name)) { try R.parse(json(plugins: ["ok-one", name])) }
        }
        #expect(throws: R.ValidationError.noPlugins) { try R.parse(json(plugins: [])) }
        #expect(throws: R.ValidationError.malformed) { try R.parse(Data("{\"repo\":1}".utf8)) }
    }

    // MARK: Marketplace pin check

    @Test func absentMarketplaceIsAddedPinnedThenInstalled() throws {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let fake = FakeRunner()
        P.run(set: try set(), profiles: [Self.profileA], appVersion: "1.0 (1)", defaults: defaults, runner: fake.run)
        #expect(fake.argvs == [Self.list, Self.add, Self.install("work-weight"), Self.install("pane-notes")])
        #expect(fake.calls.allSatisfy { $0.profile == "a1" })
        #expect(!fake.argvs.joined().contains("--force"))
        #expect(!fake.calls.contains { $0.argv.contains("uninstall") || $0.argv.contains("remove") })
        #expect(status(defaults) == "ok")
        #expect(stamp(defaults) != nil)
    }

    @Test func matchingPinInstallsWithoutAdding() throws {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let fake = FakeRunner()
        fake.list = FakeRunner.listing(ref: Self.sha)
        P.run(set: try set(), profiles: [Self.profileA], appVersion: "1.0 (1)", defaults: defaults, runner: fake.run)
        #expect(fake.argvs == [Self.list, Self.install("work-weight"), Self.install("pane-notes")])
        #expect(status(defaults) == "ok")
    }

    @Test func unpinnedExistingEntryInstallsNothingAndRecordsMismatch() throws {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let fake = FakeRunner()
        fake.list = FakeRunner.listing(ref: nil)
        P.run(set: try set(), profiles: [Self.profileA], appVersion: "1.0 (1)", defaults: defaults, runner: fake.run)
        #expect(fake.argvs == [Self.list])
        #expect(status(defaults) == "pin mismatch: existing unpinned")
        #expect(stamp(defaults) != nil)
        #expect(defaults.stringArray(forKey: P.installedKey(Self.profileA)) == nil)
        // Not retried at the same version.
        fake.calls = []
        P.run(set: try set(), profiles: [Self.profileA], appVersion: "1.0 (1)", defaults: defaults, runner: fake.run)
        #expect(fake.calls.isEmpty)
    }

    @Test func olderPinOrOtherRepoInstallsNothingAndRecordsMismatch() throws {
        for (repo, ref) in [("float1122/floaterm-skills", Self.oldSHA), ("someone/fork", Self.sha)] {
            let (defaults, name) = freshDefaults()
            defer { defaults.removePersistentDomain(forName: name) }
            let fake = FakeRunner()
            fake.list = FakeRunner.listing(repo: repo, ref: ref)
            P.run(set: try set(), profiles: [Self.profileA], appVersion: "1.0 (1)", defaults: defaults, runner: fake.run)
            #expect(fake.argvs == [Self.list])
            #expect(status(defaults) == "pin mismatch: existing \(ref)")
            #expect(stamp(defaults) != nil)
        }
    }

    @Test func failedAddInstallsNothingAndRetries() throws {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let fake = FakeRunner()
        fake.failing = ["marketplace add"]
        P.run(set: try set(), profiles: [Self.profileA], appVersion: "1.0 (1)", defaults: defaults, runner: fake.run)
        #expect(fake.argvs == [Self.list, Self.add])
        #expect(fake.installed.isEmpty)
        #expect(stamp(defaults) == nil)
        #expect(status(defaults)?.hasPrefix("failed:") == true)
    }

    @Test func malformedOrFailedListInstallsNothingAndRetries() throws {
        for (output, failing) in [("not json", [String]()), ("{\"name\":\"x\"}", []), ("[]", ["marketplace list"])] {
            let (defaults, name) = freshDefaults()
            defer { defaults.removePersistentDomain(forName: name) }
            let fake = FakeRunner()
            fake.list = output
            fake.failing = failing
            P.run(set: try set(), profiles: [Self.profileA], appVersion: "1.0 (1)", defaults: defaults, runner: fake.run)
            #expect(fake.argvs == [Self.list])
            #expect(stamp(defaults) == nil)
            #expect(status(defaults)?.hasPrefix("failed:") == true)
        }
    }

    @Test func runsEveryLoginSeparately() throws {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let fake = FakeRunner()
        let ran = P.run(set: try set(["work-weight"]), profiles: [.default, Self.profileA], appVersion: "1.0 (1)",
                        defaults: defaults, runner: fake.run)
        #expect(ran.map(\.id) == ["default", "a1"])
        #expect(fake.calls.map(\.profile) == ["default", "default", "default", "a1", "a1", "a1"])
    }

    // MARK: Trigger

    @Test func sameVersionSkipsAndNewVersionRuns() throws {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let fake = FakeRunner()
        let s = try set()
        P.run(set: s, profiles: [Self.profileA], appVersion: "1.0 (1)", defaults: defaults, runner: fake.run)
        #expect(status(defaults) == "ok")
        fake.calls = []
        #expect(P.run(set: s, profiles: [Self.profileA], appVersion: "1.0 (1)", defaults: defaults, runner: fake.run).isEmpty)
        #expect(fake.calls.isEmpty)
        // Update: pin already there, nothing new to install.
        fake.list = FakeRunner.listing(ref: Self.sha)
        P.run(set: s, profiles: [Self.profileA], appVersion: "1.1 (2)", defaults: defaults, runner: fake.run)
        #expect(fake.argvs == [Self.list])
        #expect(status(defaults) == "ok")
    }

    @Test func userRemovedPluginIsNotReinstalledButANewOneIs() throws {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let fake = FakeRunner()
        P.run(set: try set(["work-weight", "pane-notes"]), profiles: [Self.profileA], appVersion: "1.0 (1)",
              defaults: defaults, runner: fake.run)
        // The user uninstalls pane-notes; the next release adds my-todos at the same pin.
        fake.calls = []
        fake.list = FakeRunner.listing(ref: Self.sha)
        let next = try set(["work-weight", "pane-notes", "my-todos"])
        P.run(set: next, profiles: [Self.profileA], appVersion: "1.1 (2)", defaults: defaults, runner: fake.run)
        #expect(!fake.added)
        #expect(fake.installed == ["my-todos@floaterm-skills"])
        #expect(defaults.stringArray(forKey: P.installedKey(Self.profileA)) == next.plugins)
    }

    @Test func failedInstallKeepsGoingRecordsStatusAndRetriesNextLaunch() throws {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let fake = FakeRunner()
        fake.failing = ["work-weight@"]
        let s = try set()
        P.run(set: s, profiles: [Self.profileA], appVersion: "1.0 (1)", defaults: defaults, runner: fake.run)
        #expect(fake.installed == ["work-weight@floaterm-skills", "pane-notes@floaterm-skills"])
        #expect(status(defaults)?.hasPrefix("failed:") == true)
        #expect(stamp(defaults) == nil)
        #expect(defaults.stringArray(forKey: P.installedKey(Self.profileA)) == nil)
        // Same version, next launch: tried again in full (still a first run).
        fake.failing = []
        fake.calls = []
        fake.list = FakeRunner.listing(ref: Self.sha)
        P.run(set: s, profiles: [Self.profileA], appVersion: "1.0 (1)", defaults: defaults, runner: fake.run)
        #expect(fake.installed.count == 2)
        #expect(status(defaults) == "ok")
    }

    @Test func missingCLIIsAFailureNotACrash() throws {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let fake = FakeRunner()
        fake.failing = ["claude"]  // every command: 127 from the shell in real life
        P.run(set: try set(), profiles: [Self.profileA], appVersion: "1.0 (1)", defaults: defaults, runner: fake.run)
        #expect(fake.argvs == [Self.list])
        #expect(stamp(defaults) == nil)
        #expect(status(defaults)?.hasPrefix("failed:") == true)
    }

    @Test func pluginsToInstallRule() throws {
        let s = try set(["a", "b", "c"])
        #expect(P.pluginsToInstall(set: s, recorded: nil) == ["a", "b", "c"])
        #expect(P.pluginsToInstall(set: s, recorded: ["a", "b", "c"]) == [])
        #expect(P.pluginsToInstall(set: s, recorded: ["a"]) == ["b", "c"])
    }
}
