import XCTest
@testable import FloatermRemote

/// Stage 3b on the phone: the practice page model (read only, no ranking).
final class RemotePracticeTests: XCTestCase {
    func testPageParsesAndRefsShowAsPlainShortText() throws {
        let page = try XCTUnwrap(RemotePractice([
            "stage": 2, "stageName": "익힘", "nextAt": 41,
            "records": [
                ["id": "p0a1b2c3d4e5f", "kind": "done", "title": "shipped", "ts": "2027-01-15T09:00:00Z", "session": "worker-a",
                 "evidence": [["type": "todo", "ref": "AB12CD34-0000-4000-8000-000000000001"],
                              ["type": "commit", "ref": "1a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d"]]],
                ["id": "p1", "kind": "done", "title": "no evidence", "evidence": []],
                ["id": "p2", "kind": "boast", "title": "bad kind", "evidence": [["type": "mem", "ref": "1"]]],
            ],
        ]))
        XCTAssertEqual(page.stage, 2)
        XCTAssertEqual(page.nextText, "다음 단계까지 41건")
        XCTAssertEqual(page.records.count, 1)
        XCTAssertEqual(page.records[0].refsText, "todo:ab12cd34  commit:1a2b3c4")
        XCTAssertEqual(page.records[0].kindLabel, "한 일")
    }

    func testTopStageAndBadPages() {
        XCTAssertEqual(RemotePractice(["stage": 5, "stageName": "두루", "nextAt": NSNull(), "records": []])?.nextText, "마지막 단계야")
        XCTAssertNil(RemotePractice(["stage": 9, "stageName": "x"]))
        XCTAssertNil(RemotePractice(["stageName": "x"]))
    }

    func testFakePracticeHasADoneRecordWithTodoAndCommitRefs() {
        let done = FakeData.practice.records.first { $0.kind == "done" }
        XCTAssertEqual(done?.evidence.map(\.label), ["todo:ab12cd34", "commit:1a2b3c4"])
    }
}
