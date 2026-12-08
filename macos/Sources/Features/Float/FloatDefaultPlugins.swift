import Foundation
import OSLog

/// The default Claude Code plugin set Floaterm comes with: one marketplace pinned to a commit,
/// and the plugins to install from it. Bundled as `recommended-plugins.json`
/// (source: float/skills/recommended.json, copied by float/build.sh), so moving the pin is a file change.
struct FloatRecommendedPlugins: Equatable, Decodable {
    /// GitHub `owner/name`.
    let repo: String
    /// The marketplace's `name` in its marketplace.json.
    let marketplace: String
    /// Full lowercase commit SHA the marketplace is pinned to (never a branch, tag or short SHA).
    let sha: String
    let plugins: [String]

    enum ValidationError: Error, Equatable {
        case malformed
        case badRepo(String)
        case badMarketplace(String)
        case badSHA(String)
        case badPlugin(String)
        case noPlugins
    }

    static let resourceName = "recommended-plugins"

    // Strict patterns: every value ends up as a shell argument, so only plain names pass.
    // A leading "-" is refused so no value can be read as a flag.
    private static let repoPattern = #"^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_][A-Za-z0-9_.-]{0,99}$"#
    private static let shaPattern = #"^[0-9a-f]{40}$"#
    private static let namePattern = #"^[a-z0-9][a-z0-9-]{0,63}$"#

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }

    /// Any entry failing validation refuses the whole set.
    static func parse(_ data: Data) throws -> FloatRecommendedPlugins {
        guard let set = try? JSONDecoder().decode(FloatRecommendedPlugins.self, from: data) else {
            throw ValidationError.malformed
        }
        try set.validate()
        return set
    }

    func validate() throws {
        guard Self.matches(repo, Self.repoPattern), !repo.hasSuffix("/."), !repo.hasSuffix("/..") else {
            throw ValidationError.badRepo(repo)
        }
        guard Self.matches(marketplace, Self.namePattern) else { throw ValidationError.badMarketplace(marketplace) }
        guard Self.matches(sha, Self.shaPattern) else { throw ValidationError.badSHA(sha) }
        guard !plugins.isEmpty else { throw ValidationError.noPlugins }
        for plugin in plugins where !Self.matches(plugin, Self.namePattern) {
            throw ValidationError.badPlugin(plugin)
        }
    }

    /// `owner/repo#<sha>`: Claude Code reads `#ref` as the marketplace's `ref`, and a full SHA there
    /// pins clones and refreshes to that commit (Claude Code v2.1.324 or later).
    var source: String { "\(repo)#\(sha)" }

    var addMarketplaceCommand: [String] {
        ["claude", "plugin", "marketplace", "add", source, "--scope", "user"]
    }

    func installCommand(_ plugin: String) -> [String] {
        ["claude", "plugin", "install", "\(plugin)@\(marketplace)", "--scope", "user"]
    }

    static let listMarketplacesCommand = ["claude", "plugin", "marketplace", "list", "--json"]

    /// What a login already has under our marketplace name.
    enum MarketplaceState: Equatable {
        case absent
        case pinned
        /// Another repo, another ref, or no ref: `existing` is the ref, or "unpinned".
        case mismatch(existing: String)
    }

    /// Pure: reads `claude plugin marketplace list --json` (an array of {name, source, repo, ref, ...}).
    /// nil = output not understood.
    func marketplaceState(listJSON: String) -> MarketplaceState? {
        guard let data = listJSON.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        guard let entry = entries.first(where: { $0["name"] as? String == marketplace }) else { return .absent }
        let ref = entry["ref"] as? String
        if entry["repo"] as? String == repo, ref == sha { return .pinned }
        return .mismatch(existing: ref.flatMap { $0.isEmpty ? nil : $0 } ?? "unpinned")
    }

    /// Changes whenever the app or the bundled set changes, so either one triggers a new run.
    func stamp(appVersion: String) -> String {
        "\(appVersion)|\(repo)#\(sha)|\(plugins.joined(separator: ","))"
    }
}

/// Installs the default plugin set into every Claude login (default and each profile's
/// CLAUDE_CONFIG_DIR) on first launch and after each app update. Runs off the main thread;
/// failures are only logged and recorded, and the next launch tries again.
enum FloatDefaultPlugins {
    private static let logger = Logger(subsystem: "do.float.term", category: "plugins")
    /// A marketplace clone has its own 120 s timeout in Claude Code; leave room above it.
    private static let commandTimeout: TimeInterval = 180

    static let stampKeyPrefix = "floatDefaultPluginsStamp."
    static let installedKeyPrefix = "floatDefaultPluginsInstalled."
    static let statusKeyPrefix = "floatDefaultPluginsStatus."

    static func stampKey(_ profile: FloatProfile) -> String { stampKeyPrefix + profile.id }
    static func installedKey(_ profile: FloatProfile) -> String { installedKeyPrefix + profile.id }
    static func statusKey(_ profile: FloatProfile) -> String { statusKeyPrefix + profile.id }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return "\(short) (\(build))"
    }

    /// Runs one argv for a login and returns its exit status (0 = success) and stdout.
    typealias Runner = (_ argv: [String], _ profile: FloatProfile) -> (status: Int32, output: String)

    /// Pure: whether a login still needs the run for `stamp`.
    static func needsRun(recorded: String?, stamp: String) -> Bool { recorded != stamp }

    /// Pure: which plugins to install for a login.
    static func pluginsToInstall(set: FloatRecommendedPlugins, recorded: [String]?) -> [String] {
        // Rule: first run installs the whole set; later runs install only plugins new since the last successful run, so a plugin the user removed is never reinstalled.
        guard let recorded else { return set.plugins }
        let known = Set(recorded)
        return set.plugins.filter { !known.contains($0) }
    }

    /// Synchronous core. For each login whose recorded stamp differs: checks the existing marketplace entry,
    /// adds the pinned one only when absent, then installs (one failed install doesn't stop the rest).
    /// Stamp and set are recorded when all succeeded, or on a pin mismatch. Returns the logins run.
    @discardableResult
    static func run(set: FloatRecommendedPlugins, profiles: [FloatProfile], appVersion: String,
                    defaults: UserDefaults, prepare: (FloatProfile) -> Void = { _ in },
                    runner: Runner) -> [FloatProfile] {
        // Defense in depth: a set that didn't come through parse() is still refused whole.
        guard (try? set.validate()) != nil else {
            logger.error("recommended plugin set failed validation; nothing run")
            return []
        }
        let stamp = set.stamp(appVersion: appVersion)
        var ran: [FloatProfile] = []
        for profile in profiles where needsRun(recorded: defaults.string(forKey: stampKey(profile)), stamp: stamp) {
            ran.append(profile)
            prepare(profile)
            let fail = { (reason: String) in
                defaults.set("failed: " + reason, forKey: statusKey(profile))
                logger.error("default plugins failed for \(profile.id, privacy: .public): \(reason, privacy: .public)")
            }
            let list = runner(FloatRecommendedPlugins.listMarketplacesCommand, profile)
            guard list.status == 0, let state = set.marketplaceState(listJSON: list.output) else {
                fail("marketplace list (\(list.status))")
                continue
            }
            switch state {
            case .mismatch(let existing):
                // An older or different pin is never moved automatically; moving it is a separate reviewed release step.
                // Nothing is installed; the stamp is recorded so only the next app/set change checks again.
                defaults.set(stamp, forKey: stampKey(profile))
                defaults.set("pin mismatch: existing \(existing)", forKey: statusKey(profile))
                logger.error("default plugins skipped for \(profile.id, privacy: .public): pin mismatch")
                continue
            case .absent:
                let add = runner(set.addMarketplaceCommand, profile)
                guard add.status == 0 else {
                    fail("marketplace add (\(add.status))")
                    continue
                }
            case .pinned:
                break
            }
            var failed: [String] = []
            for plugin in pluginsToInstall(set: set, recorded: defaults.stringArray(forKey: installedKey(profile))) {
                let status = runner(set.installCommand(plugin), profile).status
                if status != 0 { failed.append("install \(plugin) (\(status))") }
            }
            if failed.isEmpty {
                defaults.set(stamp, forKey: stampKey(profile))
                defaults.set(set.plugins, forKey: installedKey(profile))
                defaults.set("ok", forKey: statusKey(profile))
                logger.info("default plugins ready for \(profile.id, privacy: .public)")
            } else {
                fail(failed.joined(separator: "; "))
            }
        }
        return ran
    }

    /// Called once at app launch. Never blocks: all work is on a background queue.
    static func startAtLaunch() {
        guard let url = Bundle.main.url(forResource: FloatRecommendedPlugins.resourceName, withExtension: "json") else {
            logger.error("\(FloatRecommendedPlugins.resourceName, privacy: .public).json missing from the app bundle")
            return
        }
        let profiles = FloatProfileStore.shared.all
        let version = appVersion
        DispatchQueue.global(qos: .utility).async {
            let set: FloatRecommendedPlugins
            do {
                set = try FloatRecommendedPlugins.parse(Data(contentsOf: url))
            } catch {
                logger.error("recommended plugins not loaded: \(String(describing: error), privacy: .public)")
                return
            }
            run(set: set, profiles: profiles, appVersion: version, defaults: .standard,
                prepare: { try? FloatProfileStore.shared.prepare($0) },
                runner: liveRunner)
        }
    }

    /// `claude` in a login shell with the profile's CLAUDE_CONFIG_DIR, as FloatMCPRegistration does.
    /// Every argument comes from the validated set and is single-quoted.
    static func liveRunner(_ argv: [String], _ profile: FloatProfile) -> (status: Int32, output: String) {
        let command = argv.map(FloatClaudeBridge.shellQuoted).joined(separator: " ")
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
        if let dir = profile.configDirectory { env["CLAUDE_CONFIG_DIR"] = dir.path }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", FloatShell.prefixed(script: command, directory: FloatShell.claudeDirectory)]
        process.environment = FloatShell.environment(env, directory: FloatShell.claudeDirectory)
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            // A login shell that prompts or hangs (offline clone) must not hold the queue forever.
            let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + commandTimeout, execute: killer)
            // Read before waiting, so a full pipe can't stall the child.
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            killer.cancel()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        } catch {
            logger.error("plugin shell failed: \(error.localizedDescription, privacy: .public)")
            return (-1, "")
        }
    }
}
