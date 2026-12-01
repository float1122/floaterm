import Foundation
import Testing

/// The repository root for tests that read the source tree (float/mcp/main.swift, macos/Sources, ...).
///
/// float/xctest.sh mirrors the files these tests read to the internal disk and passes the mirror as
/// FLOAT_SOURCE_ROOT (TEST_RUNNER_FLOAT_SOURCE_ROOT via xcodebuild), so the test host never reads the
/// checkout itself. Without it, the checkout next to this file is used, unless it sits under /Volumes/:
/// reading a removable volume makes macOS ask the test app for access, so those tests skip instead.
enum FloatTestSource {
    static let root: URL? = resolve(environment: ProcessInfo.processInfo.environment, filePath: #filePath)

    /// Pure: the mirror from the environment, else the checkout derived from `filePath`
    /// (macos/Tests/Helpers/FloatTestSource.swift) when it is not on a mounted volume.
    static func resolve(environment: [String: String], filePath: String) -> URL? {
        if let mirror = environment["FLOAT_SOURCE_ROOT"], !mirror.isEmpty {
            return URL(fileURLWithPath: mirror, isDirectory: true)
        }
        let checkout = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .standardizedFileURL
        return checkout.path.hasPrefix("/Volumes/") ? nil : checkout
    }

    /// A file or folder in the source tree, relative to the repository root.
    static func url(_ relativePath: String) throws -> URL {
        let root = try #require(root, "no source tree: run through float/xctest.sh, or set FLOAT_SOURCE_ROOT")
        return root.appendingPathComponent(relativePath)
    }
}

extension Trait where Self == ConditionTrait {
    /// For tests that read the source tree: skips them when only a removable-volume checkout is available.
    static var needsSourceTree: Self {
        .enabled(if: FloatTestSource.root != nil,
                 "source checkout is on /Volumes/ and FLOAT_SOURCE_ROOT is not set; run through float/xctest.sh")
    }
}

struct FloatTestSourceTests {
    @Test func mirrorFromTheEnvironmentWins() {
        let root = FloatTestSource.resolve(environment: ["FLOAT_SOURCE_ROOT": "/tmp/mirror"],
                                           filePath: "/Volumes/X/repo/macos/Tests/Helpers/FloatTestSource.swift")
        #expect(root?.path == "/tmp/mirror")
    }

    @Test func checkoutOnAVolumeIsNeverUsed() {
        #expect(FloatTestSource.resolve(environment: [:], filePath: "/Volumes/X/repo/macos/Tests/Helpers/FloatTestSource.swift") == nil)
        #expect(FloatTestSource.resolve(environment: ["FLOAT_SOURCE_ROOT": ""],
                                        filePath: "/Volumes/X/repo/macos/Tests/Helpers/FloatTestSource.swift") == nil)
    }

    @Test func internalCheckoutIsUsedDirectly() {
        let root = FloatTestSource.resolve(environment: [:], filePath: "/Users/me/repo/macos/Tests/Helpers/FloatTestSource.swift")
        #expect(root?.path == "/Users/me/repo")
    }
}
