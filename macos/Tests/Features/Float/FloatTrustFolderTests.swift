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

    // MARK: Configured work roots (outside home)

    @Test func onlyListedRootsOutsideHomeCount() {
        let roots = ["/Volumes/X/Dev"]
        // Listed root and its subfolders.
        #expect(FloatTrustCarryOver.isOwnWorkFolder("/Volumes/X/Dev", home: home, extraRoots: roots))
        #expect(FloatTrustCarryOver.isOwnWorkFolder("/Volumes/X/Dev/app", home: home, extraRoots: roots))
        #expect(FloatTrustCarryOver.isOwnWorkFolder("/Volumes/X/Dev/app/sub/dir", home: home, extraRoots: roots))
        // Nothing listed: an external volume is never a work folder (public default).
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Volumes/X/Dev/app", home: home, extraRoots: []))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Volumes/X/Dev/app", home: home))
        // Unlisted paths on the same or another volume, parents of the root, look-alike prefixes.
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Volumes/X", home: home, extraRoots: roots))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Volumes", home: home, extraRoots: roots))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Volumes/X/Other/app", home: home, extraRoots: roots))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Volumes/Y/Dev/app", home: home, extraRoots: roots))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Volumes/X/Devil/app", home: home, extraRoots: roots))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Volumes/X/Dev/../..", home: home, extraRoots: roots))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Volumes/X/Dev/.ssh", home: home, extraRoots: roots))
        // Home rules are unchanged.
        #expect(FloatTrustCarryOver.isOwnWorkFolder("/Users/me/proj", home: home, extraRoots: roots))
        #expect(!FloatTrustCarryOver.isOwnWorkFolder("/Users/me/Library/Mail", home: home, extraRoots: roots))
    }

    @Test func theRootListTakesOnlySpecificAbsoluteFolders() {
        let text = """
        # work roots
        /Volumes/X/Dev
          /Volumes/X/Dev/
        /Volumes/Y/Work/../Dev
        relative/path
        ~/Developer
        /
        /Volumes
        /tmp

        /srv/projects
        """
        #expect(FloatWorkRoots.roots(fromList: text) == ["/Volumes/X/Dev", "/srv/projects"])
    }

    @Test func theRootListFileIsReadFromHomeAndMustBePrivate() throws {
        let fakeHome = FileManager.default.temporaryDirectory.appendingPathComponent("roots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: fakeHome) }
        #expect(FloatWorkRoots.configured(home: fakeHome.path) == [])
        let file = fakeHome.appendingPathComponent(FloatWorkRoots.listFile)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("/Volumes/X/Dev\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(FloatWorkRoots.configured(home: fakeHome.path) == ["/Volumes/X/Dev"])
        #expect(FloatTrustCarryOver.isOwnWorkFolder("/Volumes/X/Dev/app", home: fakeHome.path))
        // Writable by others: ignored.
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        #expect(FloatWorkRoots.configured(home: fakeHome.path) == [])
    }

    @Test func aTrustedParentFolderCountsLikeClaudeDoes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("target.json")
        let other = dir.appendingPathComponent("other.json")
        try Data(#"{"projects":{}}"#.utf8).write(to: target)
        try Data(#"{"projects":{"/Volumes/X/Dev":{"hasTrustDialogAccepted":true}}}"#.utf8).write(to: other)
        let data = try Data(contentsOf: other)
        #expect(FloatTrustCarryOver.isTrusted(data, cwdOrAncestor: "/Volumes/X/Dev/app/sub") == true)
        #expect(FloatTrustCarryOver.isTrusted(data, cwdOrAncestor: "/Volumes/X/Devil") == false)
        #expect(FloatTrustCarryOver.isTrusted(data, cwdOrAncestor: "/Volumes/X") == false)
        #expect(FloatTrustCarryOver.trustedByAnyLogin("/Volumes/X/Dev/app", loginFiles: [target, other]))
        // Listed root: carried. Not listed: never, even though a login trusts the parent.
        #expect(FloatTrustCarryOver.ensure(cwd: "/Volumes/X/Dev/app", accountFile: target, home: home,
                                           extraRoots: [], loginFiles: [target, other]) == .notWorkFolder)
        #expect(FloatTrustCarryOver.ensure(cwd: "/Volumes/X/Dev/app", accountFile: target, home: home,
                                           extraRoots: ["/Volumes/X/Dev"], loginFiles: [target, other]) == .carried)
        #expect(FloatTrustCarryOver.isTrusted(try Data(contentsOf: target), cwd: "/Volumes/X/Dev/app") == true)
    }

    @Test func theTrustDialogIsAnsweredOnlyForListedRoots() {
        let dialog = FloatTrustDialog(folder: "/Volumes/X/Dev/app", yesOption: 1)
        #expect(!FloatTrustDialog.mayAnswer(dialog, home: home, extraRoots: [], trustedElsewhere: true))
        #expect(!FloatTrustDialog.mayAnswer(dialog, home: home, extraRoots: ["/Volumes/Y"], trustedElsewhere: true))
        #expect(FloatTrustDialog.mayAnswer(dialog, home: home, extraRoots: ["/Volumes/X/Dev"], trustedElsewhere: true))
        #expect(!FloatTrustDialog.mayAnswer(dialog, home: home, extraRoots: ["/Volumes/X/Dev"], trustedElsewhere: false))
    }

    // MARK: Concurrent writers

    @Test func concurrentReplacementsDoNotClobberEachOther() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(".claude.json")
        try Data("{}".utf8).write(to: file)
        let failures = ManagedAtomicCounter()
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            do {
                try FloatTrustCarryOver.replacePrivately(Data(String(repeating: "\(index % 10)", count: 4096).utf8), at: file)
            } catch {
                failures.increment()
            }
        }
        #expect(failures.value == 0)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tmp") }
        #expect(leftovers.isEmpty)
    }

    @Test func concurrentEnsuresKeepEveryFlag() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("target.json")
        let other = dir.appendingPathComponent("other.json")
        try Data(#"{"projects":{}}"#.utf8).write(to: target)
        try Data(#"{"projects":{"/Users/me":{"hasTrustDialogAccepted":true}}}"#.utf8).write(to: other)
        let folders = (0..<40).map { "/Users/me/p\($0)" }
        DispatchQueue.concurrentPerform(iterations: folders.count) { index in
            FloatTrustCarryOver.ensure(cwd: folders[index], accountFile: target, home: home, extraRoots: [], loginFiles: [target, other])
        }
        let data = try Data(contentsOf: target)
        #expect(folders.allSatisfy { FloatTrustCarryOver.isTrusted(data, cwd: $0) == true })
    }
}

private final class ManagedAtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}
