import XCTest
@testable import FloatermRemote

/// The owner's own links: address rules and the phone-only store.
final class OwnerLinkTests: XCTestCase {
    func url(_ name: String, _ address: String) -> String? {
        try? OwnerLinks.validate(name: name, address: address).get().url.absoluteString
    }

    func problem(_ name: String, _ address: String) -> OwnerLinkProblem? {
        if case .failure(let problem) = OwnerLinks.validate(name: name, address: address) { return problem }
        return nil
    }

    func testHTTPSIsAcceptedAndABareHostBecomesHTTPS() {
        XCTAssertEqual(url("Admin", "https://example.com/admin?tab=1"), "https://example.com/admin?tab=1")
        XCTAssertEqual(url("Admin", "  example.com/admin  "), "https://example.com/admin")
        XCTAssertNotNil(url("Admin", "HTTPS://Example.com"))
        XCTAssertEqual(try? OwnerLinks.validate(name: "  Admin  ", address: "https://example.com").get().name, "Admin")
    }

    func testPlainHTTPOnlyInsideTheTailnetOrThisDevice() {
        for ok in ["http://100.64.0.10:3000", "http://100.127.255.255", "http://mac.example-tailnet.ts.net:8080/admin",
                   "http://localhost:5173", "http://127.0.0.1:8000"] {
            XCTAssertNotNil(url("Local", ok), ok)
        }
        for bad in ["http://example.com", "http://100.128.0.1", "http://100.63.0.1", "http://192.168.0.10", "http://10.0.0.1",
                    "http://ts.net", "http://example.com.ts.net.example.com", "http://100.064.0.1"] {
            XCTAssertEqual(problem("Public", bad), .insecure, bad)
        }
    }

    func testOtherSchemesNamesAndCredentialsAreRefused() {
        for bad in ["javascript:alert(1)", "file:///etc/hosts", "ftp://example.com", "floaterm://pair?p=x", "https://", "https://exa mple.com", ""] {
            XCTAssertEqual(problem("x", bad), .badURL, bad)
        }
        XCTAssertEqual(problem("x", "https://user:secret@example.com"), .credentials)
        XCTAssertEqual(problem("x", "https://user@example.com"), .credentials)
        XCTAssertEqual(problem("   ", "https://example.com"), .emptyName)
        XCTAssertEqual(problem(String(repeating: "a", count: OwnerLinks.maxName + 1), "https://example.com"), .longName)
        XCTAssertNil(problem(String(repeating: "가", count: OwnerLinks.maxName), "https://example.com"))
    }

    @MainActor
    func testLinksLoadedFromStorageAreCheckedAgainAndBadOnesDropped() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "owner-links-\(UUID().uuidString)"))
        let good = OwnerLink(name: "Admin", url: try XCTUnwrap(URL(string: "https://example.com/admin")))
        let tailnet = OwnerLink(name: "Local", url: try XCTUnwrap(URL(string: "http://100.64.0.10:3000")))
        let stored = [
            good,
            OwnerLink(name: "Script", url: try XCTUnwrap(URL(string: "javascript:alert(1)"))),
            OwnerLink(name: "File", url: try XCTUnwrap(URL(string: "file:///etc/hosts"))),
            OwnerLink(name: "App", url: try XCTUnwrap(URL(string: "floaterm://pair?p=x"))),
            OwnerLink(name: "Data", url: try XCTUnwrap(URL(string: "data:text/html,hi"))),
            OwnerLink(name: "Mail", url: try XCTUnwrap(URL(string: "mailto:a@example.com"))),
            OwnerLink(name: "Plain", url: try XCTUnwrap(URL(string: "http://example.com"))),
            OwnerLink(name: "Creds", url: try XCTUnwrap(URL(string: "https://user:secret@example.com"))),
            OwnerLink(name: "  ", url: try XCTUnwrap(URL(string: "https://example.com"))),
            OwnerLink(id: good.id, name: "Same id", url: try XCTUnwrap(URL(string: "https://example.com/other"))),
            tailnet,
        ]
        defaults.set(try JSONEncoder().encode(stored), forKey: OwnerLinkStore.key)
        let store = OwnerLinkStore(defaults: defaults)
        XCTAssertEqual(store.links, [good, tailnet])
        XCTAssertTrue(store.links.allSatisfy { OwnerLinks.isOpenable($0.url) })
        // Too many stored links are cut to the limit.
        let many = (0..<(OwnerLinks.maxLinks + 5)).map { OwnerLink(name: "L\($0)", url: URL(string: "https://example.com/\($0)")!) }
        XCTAssertEqual(OwnerLinks.revalidated(many).count, OwnerLinks.maxLinks)
        XCTAssertFalse(OwnerLinks.isOpenable(try XCTUnwrap(URL(string: "javascript:alert(1)"))))
        XCTAssertTrue(OwnerLinks.isOpenable(try XCTUnwrap(URL(string: "HTTPS://example.com"))))
    }

    @MainActor
    func testStoreAddsEditsDeletesAndPersists() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "owner-links-\(UUID().uuidString)"))
        let store = OwnerLinkStore(defaults: defaults)
        XCTAssertTrue(store.links.isEmpty)
        XCTAssertNil(store.save(name: "Admin", address: "https://example.com/admin"))
        XCTAssertNil(store.save(name: "Shop", address: "shop.example.com"))
        XCTAssertEqual(store.save(name: "Bad", address: "http://example.com"), .insecure)
        XCTAssertEqual(store.links.map(\.name), ["Admin", "Shop"])
        let id = try XCTUnwrap(store.links.first?.id)
        XCTAssertNil(store.save(name: "Admin 2", address: "https://example.com/admin2", id: id))
        XCTAssertEqual(store.links.first?.url.absoluteString, "https://example.com/admin2")
        XCTAssertEqual(store.links.count, 2)
        // A failed edit changes nothing.
        XCTAssertEqual(store.save(name: "", address: "https://example.com", id: id), .emptyName)
        XCTAssertEqual(store.links.first?.name, "Admin 2")
        store.move(from: IndexSet(integer: 1), to: 0)
        XCTAssertEqual(store.links.map(\.name), ["Shop", "Admin 2"])
        // Another store on the same defaults reads the same list back.
        XCTAssertEqual(OwnerLinkStore(defaults: defaults).links, store.links)
        store.delete(id)
        XCTAssertEqual(OwnerLinkStore(defaults: defaults).links.map(\.name), ["Shop"])
    }

    @MainActor
    func testStoreStopsAtTheLimitAndMemoryStoreWritesNothing() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "owner-links-\(UUID().uuidString)"))
        let store = OwnerLinkStore(defaults: defaults)
        for index in 0..<OwnerLinks.maxLinks { XCTAssertNil(store.save(name: "L\(index)", address: "https://example.com/\(index)")) }
        XCTAssertEqual(store.save(name: "one more", address: "https://example.com/x"), .tooMany)
        let memory = OwnerLinkStore(memory: FakeData.links)
        XCTAssertNil(memory.save(name: "Docs", address: "https://example.com/docs"))
        XCTAssertEqual(memory.links.count, 2)
        XCTAssertEqual(FakeData.links.map(\.url.absoluteString), ["https://example.com"])
    }
}
