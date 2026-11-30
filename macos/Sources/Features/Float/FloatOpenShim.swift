import Foundation

/// An `open` that does nothing. Put first on PATH for a `claude` login step, so the CLI
/// never opens the system browser; the authorize URL is read from its output instead.
enum FloatOpenShim {
    static let script = "#!/bin/sh\n# FloatTerm: the login URL is read from claude's output, nothing opens here.\nexit 0\n"

    /// Writes the shim (or repairs it) and returns its directory. Throws when it cannot be applied,
    /// so the caller never starts a login that would open the system browser.
    static func ensure(in directory: URL? = nil) throws -> URL {
        let folder = directory ?? FloatPaths.supportDirectory.appendingPathComponent("login-bin", isDirectory: true)
        let shim = folder.appendingPathComponent("open")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if (try? String(contentsOf: shim, encoding: .utf8)) != script {
            try script.write(to: shim, atomically: true, encoding: .utf8)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.path)
        guard FileManager.default.isExecutableFile(atPath: shim.path) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        return folder
    }
}
