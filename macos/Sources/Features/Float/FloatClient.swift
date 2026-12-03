import Foundation

/// Unknown wire values survive saves, but never select Claude integrations.
enum FloatClient: Hashable, Codable {
    case claude
    case codex
    case gemini
    case custom
    case unknown(String)

    var rawValue: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .gemini: return "gemini"
        case .custom: return "custom"
        case .unknown(let value): return value
        }
    }

    var effectiveClient: FloatClient {
        if case .unknown = self { return .custom }
        return self
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        switch value {
        case "claude": self = .claude
        case "codex": self = .codex
        case "gemini": self = .gemini
        case "custom": self = .custom
        default: self = .unknown(value)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Describes one independently verified integration, not overall client readiness.
struct FloatClientCapability: Equatable {
    enum Availability: Equatable {
        case supported
        case unavailable(reason: String)
    }

    var availability: Availability
    var version: String?
}

/// Only Claude is implemented in this increment. Nil is the unmodified legacy path,
/// including human-created arbitrary commands; it is not command auto-detection.
enum FloatClientAdapters {
    enum LaunchAdapter {
        case claude

        func initialInput(command: String, profile: FloatProfile, designated: FloatProfile,
                          tokenFile: URL?, autoMemoryOff: Bool) -> String? {
            FloatPresetLauncher.initialInput(for: command, profile: profile, designated: designated,
                                             tokenFile: tokenFile, autoMemoryOff: autoMemoryOff)
        }

        func applyProfile(_ profileID: String?, store: FloatProfileStore,
                          to config: inout Ghostty.SurfaceConfiguration) {
            FloatPresetLauncher.applyProfile(profileID, store: store, to: &config)
        }
    }

    static func launch(for client: FloatClient?) -> LaunchAdapter? {
        switch client?.effectiveClient {
        case nil, .claude: return .claude
        default: return nil
        }
    }

    static func launchCapability(for client: FloatClient?) -> FloatClientCapability {
        FloatClientCapability(
            availability: launch(for: client) == nil
                ? .unavailable(reason: "Launch adapter not implemented") : .supported,
            version: nil)
    }
}
