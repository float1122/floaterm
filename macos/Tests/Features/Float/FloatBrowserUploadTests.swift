import Foundation
import Testing
@testable import Ghostty

/// A throwaway home with a work folder and ~/Downloads/FloatTerm-agent, so path checks run on real files.
private struct UploadHome {
    let home: URL
    var work: URL { home.appendingPathComponent("work", isDirectory: true) }
    var downloads: URL { home.appendingPathComponent("Downloads", isDirectory: true) }
    var agent: URL { downloads.appendingPathComponent("FloatTerm-agent/2026-10-28", isDirectory: true) }

    init() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("float-upload-\(UUID().uuidString)", isDirectory: true)
        for dir in [work, agent, home.appendingPathComponent(".ssh"), work.appendingPathComponent(".hidden")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    @discardableResult
    func write(_ url: URL, _ content: String = "%PDF-1.4 dummy") throws -> URL {
        try Data(content.utf8).write(to: url)
        return url
    }

    func check(_ path: String, cwd: String?) -> Result<URL, FloatUploadPolicy.Failure> {
        FloatUploadPolicy.check(path, cwd: cwd, home: home.path, downloads: downloads).map(\.url)
    }

    func remove() { try? FileManager.default.removeItem(at: home) }
}

struct FloatUploadPolicyTests {
    /// A session must be able to put a PDF into a web form's file input through Floaterm.
    @Test func aFileInTheWorkFolderOrTheAgentDownloadsGoesUp() throws {
        let home = try UploadHome()
        defer { home.remove() }
        let pdf = try home.write(home.work.appendingPathComponent("form.pdf"))
        let saved = try home.write(home.agent.appendingPathComponent("saved.pdf"))
        #expect((try? home.check(pdf.path, cwd: home.work.path).get())?.lastPathComponent == "form.pdf")
        #expect((try? home.check(saved.path, cwd: nil).get())?.lastPathComponent == "saved.pdf")
        #expect((try? home.check("~/work/form.pdf", cwd: home.work.path).get())?.lastPathComponent == "form.pdf")
    }

    @Test func anythingElseStaysDown() throws {
        let home = try UploadHome()
        defer { home.remove() }
        let outside = try home.write(home.home.appendingPathComponent("notes.pdf"))
        let key = try home.write(home.home.appendingPathComponent(".ssh/id_ed25519"))
        let hidden = try home.write(home.work.appendingPathComponent(".hidden/a.pdf"))
        let env = try home.write(home.work.appendingPathComponent("prod.env"))
        let pem = try home.write(home.work.appendingPathComponent("cert.pem"))
        let cwd = home.work.path
        for path in [outside.path, key.path, hidden.path, env.path, pem.path, home.work.path, "work/form.pdf",
                     home.work.appendingPathComponent("missing.pdf").path] {
            guard case .failure = home.check(path, cwd: cwd) else {
                Issue.record("should refuse \(path)")
                continue
            }
        }
    }

    @Test func aHomeOrRootWorkFolderOpensNothingButTheAgentDownloads() throws {
        let home = try UploadHome()
        defer { home.remove() }
        let notes = try home.write(home.home.appendingPathComponent("notes.pdf"))
        let saved = try home.write(home.agent.appendingPathComponent("saved.pdf"))
        for cwd in [home.home.path, "/"] {
            if case .success = home.check(notes.path, cwd: cwd) { Issue.record("home file went up with cwd \(cwd)") }
            #expect((try? home.check(saved.path, cwd: cwd).get()) != nil)
        }
    }

    @Test func aSymlinkOutOfTheWorkFolderIsRefused() throws {
        let home = try UploadHome()
        defer { home.remove() }
        let secret = try home.write(home.home.appendingPathComponent(".ssh/id_ed25519"))
        let plain = try home.write(home.home.appendingPathComponent("notes.pdf"))
        let link = home.work.appendingPathComponent("innocent.pdf")
        let link2 = home.work.appendingPathComponent("notes-link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)
        try FileManager.default.createSymbolicLink(at: link2, withDestinationURL: plain)
        if case .success = home.check(link.path, cwd: home.work.path) { Issue.record("followed a link to ~/.ssh") }
        if case .success = home.check(link2.path, cwd: home.work.path) { Issue.record("followed a link out of the work folder") }
    }

    /// Security: a working folder in a hidden folder, ~/Library or above home opened secrets.
    @Test func aWorkFolderOutsideHomeOrInAHiddenFolderOpensNothing() throws {
        let home = try UploadHome()
        defer { home.remove() }
        let hiddenDir = home.home.appendingPathComponent(".ssh")
        let key = try home.write(hiddenDir.appendingPathComponent("config.pdf"))
        let library = home.home.appendingPathComponent("Library/Mail")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let mail = try home.write(library.appendingPathComponent("a.pdf"))
        if case .success = home.check(key.path, cwd: hiddenDir.path) { Issue.record("cwd in a hidden folder") }
        if case .success = home.check(mail.path, cwd: library.path) { Issue.record("cwd in ~/Library") }
        let above = home.home.deletingLastPathComponent()
        let x = try home.write(home.work.appendingPathComponent("x.pdf"))
        if case .success = home.check(x.path, cwd: above.path) { Issue.record("cwd above home") }
        // Another letter case of the home folder is still the home folder.
        let notes = try home.write(home.home.appendingPathComponent("notes.pdf"))
        if case .success = home.check(notes.path, cwd: home.home.path.uppercased()) { Issue.record("home in other case") }
    }

    @Test func keyNamesAndHardLinksStayDown() throws {
        let home = try UploadHome()
        defer { home.remove() }
        let rsa = try home.write(home.work.appendingPathComponent("id_rsa"))
        let creds = try home.write(home.work.appendingPathComponent("credentials.json"))
        let vault = try home.write(home.work.appendingPathComponent("v.kdbx"))
        let original = try home.write(home.home.appendingPathComponent("orig.pdf"))
        let hard = home.work.appendingPathComponent("hard.pdf")
        try FileManager.default.linkItem(at: original, to: hard)
        for url in [rsa, creds, vault, hard] {
            if case .success = home.check(url.path, cwd: home.work.path) { Issue.record("should refuse \(url.lastPathComponent)") }
        }
    }

    @MainActor
    @Test func anArmedFileGoesOnlyToItsOwnPageOnceBeforeItsDeadline() throws {
        let home = try UploadHome()
        defer { home.remove() }
        let pdf = try home.write(home.work.appendingPathComponent("form.pdf"))
        let checked = try FloatUploadPolicy.check(pdf.path, cwd: home.work.path, home: home.home.path, downloads: home.downloads).get()
        let slot = FloatBrowserSlot(paneID: "upload-arm-test")
        let model = FloatBrowserModel(paneID: "upload-arm-test", slot: slot, owner: .claude)
        let page = "https://docs.google.com"
        let token = model.armUpload(checked, origin: page, for: 30)
        #expect(model.takeArmedUpload(pageOrigin: page, chooserOrigin: page) == checked.url)
        #expect(model.usedUpload?.token == token)
        #expect(model.takeArmedUpload(pageOrigin: page, chooserOrigin: page) == nil)
        // Past the deadline, after a move to another site, or a chooser in another site's frame.
        model.armUpload(checked, origin: page, for: 30)
        #expect(model.takeArmedUpload(pageOrigin: page, chooserOrigin: page, now: Date().addingTimeInterval(31)) == nil)
        model.armUpload(checked, origin: page, for: 30)
        #expect(model.takeArmedUpload(pageOrigin: "https://evil.test", chooserOrigin: "https://evil.test") == nil)
        model.armUpload(checked, origin: page, for: 30)
        #expect(model.takeArmedUpload(pageOrigin: page, chooserOrigin: "https://widget.test") == nil)
        model.armUpload(checked, origin: page, for: 30, otherFrames: true)
        #expect(model.takeArmedUpload(pageOrigin: page, chooserOrigin: "https://widget.test") == checked.url)
        // The file was swapped for a link after the check.
        model.armUpload(checked, origin: page, for: 30)
        try FileManager.default.removeItem(at: pdf)
        try FileManager.default.createSymbolicLink(at: pdf, withDestinationURL: home.home.appendingPathComponent(".ssh"))
        #expect(model.takeArmedUpload(pageOrigin: page, chooserOrigin: page) == nil)
        model.tearDown()
        withExtendedLifetime(slot) {}
    }
}
