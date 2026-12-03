import XCTest
import Speech
@testable import FloatermRemote

final class RemoteDashboardTests: XCTestCase {
    private var object: [String: Any] {
        ["key": "example", "title": "Example", "rows": [
            ["label": "items", "today": 12.5, "yesterday": NSNull(), "d7": 70, "total": 900]
        ], "now": 3, "note": "Preview", "updatedAt": "2026-01-31T12:00:00Z"]
    }

    func testDecodeNumericAndNullValues() throws {
        let bytes = try JSONSerialization.data(withJSONObject: object)
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let card = try XCTUnwrap(RemoteDashboardCard(decoded))
        XCTAssertEqual(card.key, "example")
        XCTAssertEqual(card.rows.first?.values, [12.5, nil, 70, 900])
        XCTAssertEqual(card.now, 3)
        XCTAssertEqual(card.note, "Preview")
        XCTAssertEqual(card.updatedAt, "2026-01-31T12:00:00Z")
        XCTAssertNil(card.errorText)
        XCTAssertEqual(RemoteDashboardCard.display(nil), "—")
    }

    func testErrorCardsShowFixedTextAndIgnoreUntrustedContent() throws {
        for code in ["collector_failed", "timeout", "invalid_output"] {
            let card = try XCTUnwrap(RemoteDashboardCard(["key": "example", "error": code, "note": "do not show"]))
            XCTAssertEqual(card.error, code)
            XCTAssertNotNil(card.errorText)
            XCTAssertTrue(card.rows.isEmpty)
            XCTAssertNil(card.note)
            XCTAssertNil(card.updatedAt)
        }
        XCTAssertNil(RemoteDashboardCard(["key": "example", "error": "untrusted text"]))
    }

    func testMalformedCardsAndBooleanNumericFieldsAreRejected() {
        for (field, value) in [("key", "../bad" as Any), ("now", true as Any), ("now", "12" as Any),
                               ("title", String(repeating: "x", count: 81) as Any), ("updatedAt", "bad" as Any)] {
            var bad = object
            bad[field] = value
            XCTAssertNil(RemoteDashboardCard(bad))
        }
        var bad = object
        bad["rows"] = [["label": "items", "today": true, "yesterday": 0, "d7": 0, "total": 0]]
        XCTAssertNil(RemoteDashboardCard(bad))
        bad = object
        bad.removeValue(forKey: "now")
        XCTAssertNil(RemoteDashboardCard(bad))
    }

    func testDashboardTransportWaitsForCollectorDeadlineOnlyOnDashboardReads() {
        for path in ["/v1/dashboard", "/v1/dashboard/example", "/v1/dashboard?refresh=1"] {
            XCTAssertEqual(RemoteHTTP.responseTimeout(for: Data("GET \(path) HTTP/1.1\r\n".utf8)), 35)
        }
        for request in ["GET /v1/panes HTTP/1.1\r\n", "GET /v1/dashboard-other HTTP/1.1\r\n",
                        "POST /v1/dashboard HTTP/1.1\r\n"] {
            XCTAssertEqual(RemoteHTTP.responseTimeout(for: Data(request.utf8)), 15)
        }
    }

    @MainActor func testFakeDashboardLoadsWithoutClient() async {
        let defaults = UserDefaults(suiteName: "RemoteDashboardTests.\(UUID().uuidString)")!
        defaults.set(true, forKey: "FakeData")
        let model = AppModel(arguments: defaults)
        await model.loadDashboard()
        XCTAssertEqual(model.dashboardCards, FakeData.dashboard)
        XCTAssertNotNil(model.dashboardCards.first?.rows.first)
        XCTAssertTrue(model.dashboardCards.contains { $0.error == "timeout" })
    }
    func testCollectorsDisabledDecodesOnlyFixedReason() {
        XCTAssertEqual(RemoteDashboard.disabledReason(["collectorsDisabled": "folder_not_private"]), "folder_not_private")
        XCTAssertNil(RemoteDashboard.disabledReason([:]))
        XCTAssertNil(RemoteDashboard.disabledReason(["collectorsDisabled": "untrusted text"]))
    }

    @MainActor func testDictationRequestRequiresOnDeviceRecognition() {
        let dictation = Dictation(deviceSupport: { false })
        XCTAssertFalse(dictation.supportsOnDevice)
        dictation.start()
        XCTAssertEqual(dictation.problem, Dictation.unsupportedNote)
        XCTAssertFalse(dictation.listening)
        XCTAssertTrue(Dictation.onDeviceRequest().requiresOnDeviceRecognition)
        XCTAssertEqual(Dictation.unsupportedNote, "이 기기는 기기 안 받아쓰기를 지원 안 해")
    }

}
