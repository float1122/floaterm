import Foundation

/// Keeps a preset's login in step with the session it resumes. When a session moves to another
/// account, the preset that resumes it is retargeted, so preset_launch opens it on the right login.
enum FloatPresetProfileSync {
    /// Presets whose command resumes `sessionID` and whose login differs from `profileID`, with the login set.
    /// Pure: unchanged presets are left out.
    static func retargeted(_ presets: [FloatPreset], sessionID: String, profileID: String) -> [FloatPreset] {
        guard let session = FloatPaneResume.sessionID(sessionID) else { return [] }
        return presets.compactMap { preset -> FloatPreset? in
            guard FloatLayoutRules.resumeSessionID(in: preset.command) == session,
                  preset.profileID != profileID else { return nil }
            var updated = preset
            updated.profileID = profileID
            return updated
        }
    }

    /// Writes the retargeted presets to the store and records one event per preset. Main thread only.
    static func apply(sessionID: String, profileID: String, store: FloatPresetStore = .shared) {
        for preset in retargeted(store.presets, sessionID: sessionID, profileID: profileID) {
            store.update(preset)
            FloatEvents.record("preset_profile_synced", paneID: "", fields: [
                "preset": preset.name, "sessionID": sessionID, "profileID": profileID,
            ])
        }
    }
}
