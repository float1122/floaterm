import Foundation

/// Where the messenger keeps its files. Pins and the deny-list sit with the other user config
/// (~/.config/floaterm); queues and the inbox in Application Support (mode 600).
enum FloatPeerPaths {
    static var configDirectory: URL {
#if DEBUG
        // Isolated test apps (two installs on one Mac) each get their own config folder.
        if let override = ProcessInfo.processInfo.environment["FLOATTERM_PEER_CONFIG_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
#endif
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".config/floaterm", isDirectory: true)
    }

    static var pinsFile: URL { configDirectory.appendingPathComponent("peers.json") }
}

