import Foundation
import Testing
@testable import Ghostty

/// "Ask to contribute" guidance for the controller: which text goes into the MCP instructions.
struct FloatContributeTests {
    @Test func defaultsToAskWhenMissingOrUnknown() {
        #expect(FloatContribute.mode(fromConfig: nil) == .ask)
        #expect(FloatContribute.mode(fromConfig: "") == .ask)
        #expect(FloatContribute.mode(fromConfig: "sometimes\n") == .ask)
    }

    @Test func readsTheFirstNonCommentWord() {
        #expect(FloatContribute.mode(fromConfig: "# how to treat my fixes\n  AUTO \n") == .auto)
        #expect(FloatContribute.mode(fromConfig: "off") == .off)
        #expect(FloatContribute.mode(fromConfig: "ask\noff") == .ask)
    }

    @Test func askTextAlwaysAsksAndScrubsFirst() {
        let text = FloatContribute.instructions(for: .ask)
        #expect(text.contains("github.com/float1122/floaterm"))
        #expect(text.contains("ALWAYS ask"))
        #expect(text.contains("secrets"))
        #expect(text.contains("fork"))
    }

    @Test func autoCommitsLocallyButStillAsksBeforeAnUpstreamPR() {
        let text = FloatContribute.instructions(for: .auto)
        #expect(text.contains("without asking"))
        #expect(text.contains("never open an upstream PR without"))
    }

    @Test func offDoesNotAskButNeverOpensAPRUninvited() {
        let text = FloatContribute.instructions(for: .off)
        #expect(!text.contains("ALWAYS ask"))
        #expect(text.contains("only when the user asks"))
    }

    @Test func configuredReadsOnlyAPrivateFile() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("floatterm-contrib-\(UUID().uuidString)")
        let dir = home.appendingPathComponent(".config/floaterm")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(FloatContribute.configured(home: home.path) == .ask)

        let file = dir.appendingPathComponent("contribute")
        try "off\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(FloatContribute.configured(home: home.path) == .off)

        // Writable by others: ignored, back to the default.
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        #expect(FloatContribute.configured(home: home.path) == .ask)
    }
}
