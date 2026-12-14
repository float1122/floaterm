import CryptoKit
import Foundation

/// Integrity of presets.json.
///
/// presets.json is a plain file any process of the user can write, and sessions_restore_all, preset_launch
/// and the preset menu re-type a preset's saved command. Each preset the app saves is therefore signed with
/// the controller-stamp key (same key as FloatLayoutIntegrity) over its launch-relevant fields. A preset
/// from the file whose MAC does not verify (unsigned old save, tampered, or no key) is launched only in the
/// shape the app builds itself (`claude` / `claude --resume <canonical id>`, else a plain shell), without
/// folder auto-trust, and never gets signed by a later save. Pure except `record`.
enum FloatPresetIntegrity {
    static let domain = "floaterm-preset-v1"

    /// Pure: the bytes the MAC covers. Length-prefixed; a missing value is "-".
    static func message(_ preset: FloatPreset) -> Data {
        let parts: [String?] = [
            domain, preset.id.uuidString, preset.name, preset.command, preset.folder,
            preset.client?.rawValue, preset.profileID,
        ]
        return Data(parts.map { $0.map { "\($0.utf8.count):\($0)" } ?? "-" }.joined(separator: "\n").utf8)
    }

    static func mac(_ preset: FloatPreset, key: SymmetricKey) -> String {
        FloatAPIAppStore.hex(Data(HMAC<SHA256>.authenticationCode(for: message(preset), using: key)))
    }

    /// Never `.noLaunch`: every preset runs something.
    static func verdict(_ preset: FloatPreset, mac stamp: String?, key: SymmetricKey?) -> FloatLayoutIntegrity.Verdict {
        guard let key else { return .noKey }
        guard let stamp, !stamp.isEmpty else { return .unsigned }
        guard let stored = FloatAPIAppStore.unhex(stamp), stored.count == 32,
              HMAC<SHA256>.isValidAuthenticationCode(stored, authenticating: message(preset), using: key)
        else { return .badMAC }
        return .verified
    }

    /// The preset an unverified one may still run: FloatLayoutIntegrity.safeLaunch's shape on the same login
    /// and folder, else a plain shell (empty command, no client).
    static func safePreset(_ preset: FloatPreset) -> FloatPreset {
        var result = preset
        let launch = FloatLaunch(presetName: preset.name, command: preset.command, profileID: preset.profileID,
                                 homeProfileID: preset.profileID, client: preset.client)
        if let safe = FloatLayoutIntegrity.safeLaunch(launch) {
            result.command = safe.command
        } else {
            result.command = ""
            result.client = nil
        }
        return result
    }

    /// One `preset_unverified` event for a preset launched in the safe shape. Logs no command.
    static func record(_ preset: FloatPreset, reason: String, source: String, paneID: String = "") {
        guard !FloatTerm.isUnitTestHost else { return }
        FloatEvents.record("preset_unverified", paneID: paneID, fields: [
            "preset": preset.name, "reason": reason, "source": source,
            "action": safePreset(preset).command.isEmpty ? "plain_shell" : "safe_shape",
        ])
    }
}
