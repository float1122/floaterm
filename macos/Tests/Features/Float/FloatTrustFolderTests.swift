import Foundation
import Testing
@testable import Ghostty

struct FloatTrustFolderTests {
    private let home = "/Users/me"

    @Test func onlyHomeAndOurWorkFoldersCount() {
        #expect(FloatTrustCarryOver.isOwnWorkFolder("/Users/me", home: home))
        #expect(FloatTrustCarryOver.isOwnWorkFolder("/Users/me/control-room/vendor/x", home: home))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Users/me/Library/Mail", home: home))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Users/me/.ssh", home: home))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Users/me/../other", home: home))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Users/meow/proj", home: home))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/tmp/x", home: home))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/", home: home))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("", home: home))
    }

    @Test func ensureTrustsOurFolderAndKeepsEveryOtherKey() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(".claude.json")
        let original = #"{"oauthAccount":{"emailAddress":"a@b.c"},"projects":{"/Users/me/old":{"hasTrustDialogAccepted":true,"x":1}}}"#
        try Data(original.utf8).write(to: file)

        // A folder no login ever trusted stays untrusted: FloatTerm never accepts it on its own.
        let other = dir.appendingPathComponent("other.json")
        try Data(#"{"projects":{}}"#.utf8).write(to: other)
        #expect(FloatTrustCarryOver.ensure(cwd: "/Users/me/proj", accountFile: file, home: home, loginFiles: [file, other]) == .sourceUntrusted)
        #expect(FloatTrustCarryOver.isTrusted(try Data(contentsOf: file), cwd: "/Users/me/proj") == false)
        // Another login trusts it: carried over.
        try Data(#"{"projects":{"/Users/me/proj":{"hasTrustDialogAccepted":true}}}"#.utf8).write(to: other)
        #expect(FloatTrustCarryOver.ensure(cwd: "/Users/me/proj", accountFile: file, home: home, loginFiles: [file, other]) == .carried)
        let data = try Data(contentsOf: file)
        #expect(FloatTrustCarryOver.isTrusted(data, cwd: "/Users/me/proj") == true)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((root["oauthAccount"] as? [String: Any])?["emailAddress"] as? String == "a@b.c")
        let old = (root["projects"] as? [String: Any])?["/Users/me/old"] as? [String: Any]
        #expect(old?["x"] as? Int == 1)
        #expect(FloatTrustCarryOver.ensure(cwd: "/Users/me/proj", accountFile: file, home: home, loginFiles: [other]) == .alreadyTrusted)

        // A folder outside our work folders is never trusted, even if another login does.
        #expect(FloatTrustCarryOver.ensure(cwd: "/tmp/x", accountFile: file, home: home, loginFiles: [other]) == .notWorkFolder)
        #expect(FloatTrustCarryOver.isTrusted(try Data(contentsOf: file), cwd: "/tmp/x") == false)
        // A missing login file is never created.
        let missing = dir.appendingPathComponent("none.json")
        #expect(FloatTrustCarryOver.ensure(cwd: "/Users/me/proj", accountFile: missing, home: home, loginFiles: [other]) == .unreadable)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test func theTrustDialogIsReadWithItsFolderAndYesOption() {
        let screen = """
        ╭──────────────────────────────────────────────╮
        │ Accessing workspace:                          │
        │                                               │
        │ /Users/me/control-room                           │
        │                                               │
        │ Quick safety check: Is this a project you created or one you trust?
        │ ❯ 1. Yes, I trust this folder                 │
        │   2. No, exit                                 │
        ╰──────────────────────────────────────────────╯
        """
        let dialog = FloatTrustDialog.parse(screen)
        #expect(dialog == FloatTrustDialog(folder: "/Users/me/control-room", yesOption: 1))
        #expect(FloatTrustDialog.mayAnswer(dialog, home: home, trustedElsewhere: true))
        // Never for a folder no login accepted.
        #expect(!FloatTrustDialog.mayAnswer(dialog, home: home, trustedElsewhere: false))

        let older = """
        Do you trust the files in this folder?

        /Users/me

        ❯ 1. Yes, proceed
          2. No, exit
        """
        #expect(FloatTrustDialog.parse(older) == FloatTrustDialog(folder: "/Users/me", yesOption: 1))
    }

    @Test func otherScreensAndForeignFoldersAreLeftAlone() {
        #expect(FloatTrustDialog.parse("$ ls\nREADME.md\n") == nil)
        #expect(FloatTrustDialog.parse("Accessing workspace:\n\n/Users/me/x\n\n  2. No, exit\n") == nil)
        let foreign = FloatTrustDialog.parse("Accessing workspace:\n\n/tmp/evil\n\n❯ 1. Yes, I trust this folder\n  2. No, exit\n")
        #expect(foreign?.folder == "/tmp/evil")
        #expect(!FloatTrustDialog.mayAnswer(foreign, home: home, trustedElsewhere: true))
        #expect(!FloatTrustDialog.mayAnswer(nil, home: home, trustedElsewhere: true))
    }
}
