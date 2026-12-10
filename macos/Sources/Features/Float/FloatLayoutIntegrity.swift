import CryptoKit
import Foundation

/// Integrity of the launch commands that a relaunch re-types into restored panes (audit 12/11 D-M1).
///
/// layout.json / layout.prev.json and the AppKit window-restoration state are plain files any process
/// of the user can write, and a restored pane re-runs its saved launch command. Each saved launch is
/// therefore signed with the controller-stamp key (FloatControllerStamp, Keychain, HMAC-SHA256) over
/// the pane ID, folder and launch fields. On restore, a launch whose MAC does not verify (unsigned old
/// save, tampered, or no key) is never re-run as saved: a Claude launch comes back in the plain shape
/// the app builds itself (`claude` or `claude --resume <validated id>`, every other saved flag and
/// argument dropped), anything else comes back as a plain shell, the folder is not auto-trusted, and an
/// event is recorded. Pure except `currentKey` and `record`.
enum FloatLayoutIntegrity {
    static let domain = "floaterm-layout-v1"

    enum Verdict: Equatable {
        case verified
        /// Nothing is re-run for this leaf (plain shell).
        case noLaunch
        case unsigned
        case badMAC
        case noKey

        /// The `layout_leaf_unverified` reason; nil when the leaf is used as saved.
        var reason: String? {
            switch self {
            case .verified, .noLaunch: return nil
            case .unsigned: return "unsigned"
            case .badMAC: return "bad_mac"
            case .noKey: return "no_key"
            }
        }
    }

    /// One leaf whose saved launch was not used as saved. `action`: safe_shape | dropped.
    struct Rejection: Equatable {
        let paneID: String
        let reason: String
        let action: String
    }

    /// Pure: the bytes the MAC covers. Length-prefixed; a missing value is "-", so fields can't be re-split
    /// and nil can't pass for "".
    static func message(paneID: String, cwd: String?, launch: FloatLaunch?) -> Data {
        let parts: [String?] = [
            domain, paneID, cwd,
            launch?.command, launch?.client?.rawValue, launch?.profileID, launch?.homeProfileID, launch?.presetName,
        ]
        return Data(parts.map { $0.map { "\($0.utf8.count):\($0)" } ?? "-" }.joined(separator: "\n").utf8)
    }

    static func message(_ leaf: FloatLayoutSnapshot.Leaf) -> Data {
        message(paneID: leaf.paneID, cwd: leaf.cwd, launch: leaf.launch)
    }

    static func mac(paneID: String, cwd: String?, launch: FloatLaunch?, key: SymmetricKey) -> String {
        FloatAPIAppStore.hex(Data(HMAC<SHA256>.authenticationCode(
            for: message(paneID: paneID, cwd: cwd, launch: launch), using: key)))
    }

    static func mac(_ leaf: FloatLayoutSnapshot.Leaf, key: SymmetricKey) -> String {
        mac(paneID: leaf.paneID, cwd: leaf.cwd, launch: leaf.launch, key: key)
    }

    static func verdict(paneID: String, cwd: String?, launch: FloatLaunch?, mac stamp: String?,
                        key: SymmetricKey?) -> Verdict {
        guard launch != nil else { return .noLaunch }
        guard let key else { return .noKey }
        guard let stamp, !stamp.isEmpty else { return .unsigned }
        guard let stored = FloatAPIAppStore.unhex(stamp), stored.count == 32,
              HMAC<SHA256>.isValidAuthenticationCode(
                stored, authenticating: message(paneID: paneID, cwd: cwd, launch: launch), using: key)
        else { return .badMAC }
        return .verified
    }

    static func verdict(_ leaf: FloatLayoutSnapshot.Leaf, key: SymmetricKey?) -> Verdict {
        verdict(paneID: leaf.paneID, cwd: leaf.cwd, launch: leaf.launch, mac: leaf.launchMAC, key: key)
    }

    /// The launch an unverified save may still run: a Claude launch rebuilt by the app as `claude` or
    /// `claude --resume <canonical id>` on the same login, nil for anything else.
    static func safeLaunch(_ launch: FloatLaunch) -> FloatLaunch? {
        guard launch.client == nil || launch.client == .claude,
              FloatClaudeCommand.isClaude(launch.command.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        // A canonical UUID is [0-9a-f-] only, so it needs no shell quoting.
        let command = FloatLayoutRules.resumeSessionID(in: launch.command).map { "claude --resume " + $0 } ?? "claude"
        return FloatLaunch(presetName: launch.presetName, command: command, profileID: launch.profileID,
                           homeProfileID: launch.homeProfileID, client: launch.client)
    }

    /// The launch to restore and, when it is not the saved one, why (nil = verified or nothing to run).
    static func checkedLaunch(paneID: String, cwd: String?, launch: FloatLaunch?, mac stamp: String?,
                              key: SymmetricKey?) -> (launch: FloatLaunch?, rejection: Rejection?) {
        let result = verdict(paneID: paneID, cwd: cwd, launch: launch, mac: stamp, key: key)
        guard let reason = result.reason, let launch else { return (launch, nil) }
        let safe = safeLaunch(launch)
        return (safe, Rejection(paneID: paneID, reason: reason, action: safe == nil ? "dropped" : "safe_shape"))
    }

    static func checkedLeaf(_ leaf: FloatLayoutSnapshot.Leaf, key: SymmetricKey?)
        -> (leaf: FloatLayoutSnapshot.Leaf, rejection: Rejection?) {
        let checked = checkedLaunch(paneID: leaf.paneID, cwd: leaf.cwd, launch: leaf.launch, mac: leaf.launchMAC, key: key)
        var result = leaf
        if checked.rejection != nil {
            result.launch = checked.launch
            result.launchMAC = nil
        }
        // The saved sessionID is not covered by the MAC: always derived from the launch actually used.
        result.sessionID = result.launch.flatMap { FloatLayoutRules.resumeSessionID(in: $0.command) }
        return (result, checked.rejection)
    }

    static func checkedLeaves(_ leaves: [FloatLayoutSnapshot.Leaf], key: SymmetricKey?)
        -> (leaves: [FloatLayoutSnapshot.Leaf], rejections: [Rejection]) {
        let results = leaves.map { checkedLeaf($0, key: key) }
        return (results.map(\.leaf), results.compactMap(\.rejection))
    }

    static func checked(_ snapshot: FloatLayoutSnapshot, key: SymmetricKey?)
        -> (snapshot: FloatLayoutSnapshot, rejections: [Rejection]) {
        var rejections: [Rejection] = []
        let result = mapLeaves(snapshot) { leaf in
            let checked = checkedLeaf(leaf, key: key)
            if let rejection = checked.rejection { rejections.append(rejection) }
            return checked.leaf
        }
        return (result, rejections)
    }

    /// Every leaf signed with `key`; with no key every leaf is left unsigned (and restores in the safe shape).
    static func signed(_ snapshot: FloatLayoutSnapshot, key: SymmetricKey?) -> FloatLayoutSnapshot {
        mapLeaves(snapshot) { leaf in
            var copy = leaf
            copy.launchMAC = key.map { mac(leaf, key: $0) }
            return copy
        }
    }

    private static func mapLeaves(_ snapshot: FloatLayoutSnapshot,
                                  _ transform: (FloatLayoutSnapshot.Leaf) -> FloatLayoutSnapshot.Leaf) -> FloatLayoutSnapshot {
        var result = snapshot
        for windowIndex in result.windows.indices {
            for tabIndex in result.windows[windowIndex].tabs.indices {
                let root = result.windows[windowIndex].tabs[tabIndex].root
                result.windows[windowIndex].tabs[tabIndex].root = mapNode(root, transform)
            }
        }
        return result
    }

    private static func mapNode(_ value: FloatLayoutSnapshot.Node,
                                _ transform: (FloatLayoutSnapshot.Leaf) -> FloatLayoutSnapshot.Leaf) -> FloatLayoutSnapshot.Node {
        switch value {
        case .leaf(let leaf):
            return .leaf(transform(leaf))
        case .split(let split):
            return .split(FloatLayoutSnapshot.Split(horizontal: split.horizontal, ratio: split.ratio,
                                                    left: mapNode(split.left, transform),
                                                    right: mapNode(split.right, transform)))
        }
    }

    // MARK: - App glue

    private static let keyLock = NSLock()
    private static var cachedKey: SymmetricKey?

    /// The controller-stamp key when it already exists (FloatControllerStamp.existingKey), cached once
    /// found. Never creates the key, so the stamp's first-launch adoption question stays with the stamp.
    /// nil in the unit-test host and until the key exists: saves are then unsigned and restore safely.
    static func currentKey() -> SymmetricKey? {
        keyLock.lock()
        defer { keyLock.unlock() }
        if let cachedKey { return cachedKey }
        cachedKey = FloatControllerStamp.existingKey()
        return cachedKey
    }

    /// One `layout_leaf_unverified` event per leaf not restored as saved.
    static func record(_ rejections: [Rejection], source: String) {
        guard !FloatTerm.isUnitTestHost else { return }
        for rejection in rejections {
            FloatEvents.record("layout_leaf_unverified", paneID: rejection.paneID, fields: [
                "reason": rejection.reason, "action": rejection.action, "source": source,
            ])
        }
    }
}
