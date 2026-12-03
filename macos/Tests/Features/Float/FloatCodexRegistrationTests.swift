import Foundation
import XCTest
@testable import Ghostty

final class FloatCodexRegistrationTests: XCTestCase {
    private var home: URL!
    private var config: URL { home.appendingPathComponent("config.toml") }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: home)
    }

    private func write(_ text: String) throws { try Data(text.utf8).write(to: config) }
    private func read() throws -> String { try String(contentsOf: config, encoding: .utf8) }
    private func apply(_ helper: String = "/fixture/Floaterm.app/Contents/MacOS/floatterm-mcp") throws -> Bool {
        try FloatCodexRegistration.apply(helperPath: helper, home: home)
    }

    func testMissingAndEmptyAndRollback() throws {
        XCTAssertTrue(try apply())
        XCTAssertTrue(try read().contains("[mcp_servers.floatterm-browser]"))
        XCTAssertTrue(try FloatCodexRegistration.rollback(home: home))
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
        try write("")
        XCTAssertTrue(try apply())
        XCTAssertTrue(try FloatCodexRegistration.rollback(home: home))
        XCTAssertEqual(try read(), "")
    }

    func testPreservesForeignBytesAndIdempotenceWithoutRewrite() throws {
        let original = "# keep\r\nmodel = \"fixture\"\r\n[profiles.work]\r\n# profile\r\nmodel = \"other\""
        try write(original)
        XCTAssertTrue(try apply())
        let installed = try read()
        XCTAssertTrue(installed.hasPrefix(original))
        let attributes = try FileManager.default.attributesOfItem(atPath: config.path)
        XCTAssertFalse(try apply())
        XCTAssertEqual(try read(), installed)
        let after = try FileManager.default.attributesOfItem(atPath: config.path)
        XCTAssertEqual(attributes[.systemFileNumber] as? NSNumber, after[.systemFileNumber] as? NSNumber)
        XCTAssertTrue(try FloatCodexRegistration.rollback(home: home))
        XCTAssertEqual(try read(), original)
    }

    func testUpdateSubtablesAndRemovePreserveUnrelatedBytes() throws {
        let prefix = "# foreign\n[profiles.work]\nmodel = \"fixture\"\n"
        let suffix = "[mcp_servers.other]\ncommand = \"other\"\n"
        try write(prefix + FloatCodexRegistration.marker + "\n[mcp_servers.floatterm-browser]\ncommand = \"old\"\n[mcp_servers.floatterm-browser.env]\nFIXTURE = \"value\"\n" + suffix)
        XCTAssertTrue(try apply("/fixture/new helper"))
        XCTAssertEqual(try read(), prefix + FloatCodexRegistration.marker + "\n[mcp_servers.floatterm-browser]\ncommand = \"/fixture/new helper\"\nargs = []\n" + suffix)
        XCTAssertTrue(try FloatCodexRegistration.remove(home: home))
        XCTAssertEqual(try read(), prefix + suffix)
        XCTAssertFalse(try FloatCodexRegistration.remove(home: home))
        XCTAssertTrue(try FloatCodexRegistration.rollback(home: home))
        XCTAssertTrue(try read().contains("/fixture/new helper"))
    }

    func testUnsafeInputRefusedWithoutChangingConfigOrBackup() throws {
        for text in [
            "mcp_servers = \"foreign\"\n",
            "[mcp_servers]\nfloatterm-browser = \"foreign\"\n",
            "# CRLF\r\n[mcp_servers.floatterm-browser]\r\ncommand = \"foreign\"\r\n",
            "[mcp_servers.floatterm-browser]\ncommand = \"foreign\"\n",
            FloatCodexRegistration.marker + "\n[mcp_servers.floatterm-browser]\ncommand = \"bad\n",
            FloatCodexRegistration.marker + "\n[mcp_servers.floatterm-browser]\ncommand = \"a\"\n[mcp_servers.floatterm-browser]\ncommand = \"b\"\n",
            "[mcp_servers.floatterm-browser\ncommand = \"a\"\n",
            "value = \"\"\"\n[mcp_servers.floatterm-browser]\n\"\"\"\n",
            "mcp_servers.floatterm-browser.command = \"collision\"\n"
        ] {
            try write(text)
            XCTAssertThrowsError(try apply())
            XCTAssertThrowsError(try FloatCodexRegistration.remove(home: home))
            XCTAssertEqual(try read(), text)
            XCTAssertFalse(try FloatCodexRegistration.rollback(home: home))
        }
    }

    func testModeAndAuthRemainUntouchedAndHelperEscapes() throws {
        try write("# fixture\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: config.path)
        let auth = home.appendingPathComponent("auth.json")
        let sentinel = Data("synthetic sentinel".utf8)
        try sentinel.write(to: auth)
        XCTAssertTrue(try apply("/fixture/a\"b\\c"))
        XCTAssertTrue(try read().contains(#"command = "/fixture/a\"b\\c""#))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? Int, 0o640)
        XCTAssertEqual(try Data(contentsOf: auth), sentinel)
        XCTAssertTrue(try FloatCodexRegistration.rollback(home: home))
        XCTAssertEqual(try read(), "# fixture\n")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? Int, 0o640)
        XCTAssertEqual(try Data(contentsOf: auth), sentinel)
    }

    func testRollbackRefusesExternalEditsAndSymlinks() throws {
        XCTAssertTrue(try apply())
        try write("# externally changed\n")
        XCTAssertThrowsError(try FloatCodexRegistration.rollback(home: home))
        let linkedHome = home.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linkedHome, withDestinationURL: home)
        XCTAssertThrowsError(try FloatCodexRegistration.apply(helperPath: "/fixture/helper", home: linkedHome))
    }
}
