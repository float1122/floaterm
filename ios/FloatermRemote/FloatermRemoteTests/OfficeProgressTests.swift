import WebKit
import XCTest
@testable import FloatermRemote

/// office.json text → the dictionary the app gets from `GET /v1/office` (JSONSerialization, like RemoteClient).
private func office(_ json: String) -> [String: Any] {
    let object = try? JSONSerialization.jsonObject(with: Data(json.utf8))
    return object as? [String: Any] ?? [:]
}

/// Sample: two rooms, three agents; `taskProjects` parallel to `tasks`, top-level `projects`.
private let sampleJSON = """
{"schemaVersion":1,"generatedAt":"2026-12-20T10:00:00Z",
 "offices":[
  {"id":"main","agents":[
   {"id":"mac-0123abcd","name":"그림","tasks":["컷 그리기","대사 다듬기"],
    "taskProjects":[{"project":{"id":"picturetalk","name":"그림톡","pct":42},"share":5},{}]},
   {"id":"mac-99887766","name":"docs","tasks":["정리"],"taskProjects":[{}]}]},
  {"id":"win","agents":[
   {"id":"mac-0000aaaa","name":"윈도우","tasks":["빌드"],
    "taskProjects":[{"project":{"id":"demo-app","name":"데모 앱","pct":80},"share":12}]}]}],
 "projects":[
  {"id":"picturetalk","name":"그림톡","pct":42,"done":5,"total":12,"sessions":["그림"]},
  {"id":"demo-app","name":"데모 앱","pct":80,"done":8,"total":10,"sessions":["윈도우"]}]}
"""

/// The same office without project progress: no `projects`, no `taskProjects`.
private let oldJSON = """
{"schemaVersion":1,"generatedAt":"2026-12-20T10:00:00Z",
 "offices":[{"id":"main","agents":[{"id":"mac-0123abcd","name":"그림","tasks":["컷 그리기"]}]}]}
"""

/// One agent in room "main" with the given `tasks` / `taskProjects` JSON, plus a top-level `projects` JSON.
private func oneAgent(tasks: String = #"["일"]"#, taskProjects: String, projects: String = "[]") -> [String: Any] {
    office("""
    {"offices":[{"id":"main","agents":[{"id":"mac-0123abcd","name":"그림","tasks":\(tasks),"taskProjects":\(taskProjects)}]}],
     "projects":\(projects)}
    """)
}

/// Decoding, old office.json, wrong types, caps.
final class OfficeProgressDecodeTests: XCTestCase {
    func testDecodesProjectsAndTaskProjects() {
        let progress = OfficeProgress(office: office(sampleJSON))
        XCTAssertEqual(progress.projects, [
            OfficeProject(id: "picturetalk", name: "그림톡", pct: 42, sessions: ["그림"]),
            OfficeProject(id: "demo-app", name: "데모 앱", pct: 80, sessions: ["윈도우"]),
        ])
        XCTAssertEqual(progress.taskRows(agentID: "mac-0000aaaa"), [
            OfficeTaskRow(title: "빌드", bars: [OfficeProgressBar(label: "데모 앱 80%", pct: 80), OfficeProgressBar(label: "이 일 12%", pct: 12)]),
        ])
    }

    func testOldOfficeWithoutKeysStillDecodesWithNoBars() {
        let progress = OfficeProgress(office: office(oldJSON))
        XCTAssertEqual(progress.projects, [])
        XCTAssertEqual(progress.taskRows(agentID: "mac-0123abcd"), [OfficeTaskRow(title: "컷 그리기", bars: [])])
        XCTAssertEqual(OfficeProgress(office: nil).projects, [])
        XCTAssertEqual(OfficeProgress(office: [:]).projects, [])
    }

    func testEmptyArraysReadLikeAbsentKeys() {
        let progress = OfficeProgress(office: oneAgent(taskProjects: "[]", projects: "[]"))
        XCTAssertEqual(progress.projects, [])
        // [] has a different length from tasks: ignored, so no bars.
        XCTAssertEqual(progress.taskRows(agentID: "mac-0123abcd"), [OfficeTaskRow(title: "일", bars: [])])
    }

    func testWrongTypedValueDropsOnlyThatKey() {
        let projects = """
        [{"id":"a","name":"에이","pct":"42","sessions":["그림"]},
         {"id":"b","name":"비","pct":true,"sessions":"그림"},
         {"id":"c","name":"씨","pct":7,"sessions":["그림",3,null]},
         "not an object", 12, null,
         {"id":7,"name":"디","pct":9,"sessions":[]},
         {"id":"e","name":5,"pct":9,"sessions":[]}]
        """
        let taskProjects = """
        [{"project":{"id":"a","name":"에이","pct":30},"share":"5"},
         {"project":"a","share":5},
         {"project":{"id":"c","name":"씨","pct":"x"},"share":9},
         "x"]
        """
        let progress = OfficeProgress(office: oneAgent(tasks: #"["t1","t2","t3","t4"]"#, taskProjects: taskProjects, projects: projects))
        XCTAssertEqual(progress.projects, [
            OfficeProject(id: "a", name: "에이", pct: nil, sessions: ["그림"]),
            OfficeProject(id: "b", name: "비", pct: nil, sessions: []),
            OfficeProject(id: "c", name: "씨", pct: 7, sessions: ["그림"]),
            OfficeProject(id: nil, name: "디", pct: 9, sessions: []),
        ])
        XCTAssertEqual(progress.projects.map(\.pctText), ["–", "–", "7%", "9%"])
        XCTAssertEqual(progress.taskRows(agentID: "mac-0123abcd"), [
            OfficeTaskRow(title: "t1", bars: [OfficeProgressBar(label: "에이 30%", pct: 30)]),
            OfficeTaskRow(title: "t2", bars: []),
            OfficeTaskRow(title: "t3", bars: [OfficeProgressBar(label: "이 일 9%", pct: 9)]),
            OfficeTaskRow(title: "t4", bars: []),
        ])
    }

    func testTopLevelKeysOfWrongTypeReadAsEmpty() {
        for value in [#""projects""#, "42", "true", #"{"id":"a"}"#, "null"] {
            let progress = OfficeProgress(office: office(#"{"projects":\#(value),"offices":"x"}"#))
            XCTAssertEqual(progress.projects, [], value)
            XCTAssertEqual(progress.taskRows(agentID: "mac-0123abcd"), [], value)
        }
        let progress = OfficeProgress(office: oneAgent(taskProjects: #"{"project":{"id":"a","name":"에이","pct":3}}"#))
        XCTAssertEqual(progress.taskRows(agentID: "mac-0123abcd"), [OfficeTaskRow(title: "일", bars: [])])
    }

    /// pct and share are clamped to 0…100 on decode.
    func testPctAndShareAreClamped() {
        let projects = """
        [{"id":"hi","name":"높음","pct":150,"sessions":[]},{"id":"lo","name":"낮음","pct":-5,"sessions":[]},
         {"id":"huge","name":"큼","pct":1e300,"sessions":[]},{"id":"frac","name":"소수","pct":42.9,"sessions":[]}]
        """
        let taskProjects = """
        [{"project":{"id":"hi","name":"높음","pct":150},"share":150},{"project":{"id":"lo","name":"낮음","pct":-5},"share":-5}]
        """
        let progress = OfficeProgress(office: oneAgent(tasks: #"["a","b"]"#, taskProjects: taskProjects, projects: projects))
        XCTAssertEqual(progress.projects.map(\.pct), [100, 0, 100, 42])
        XCTAssertEqual(progress.projects.map(\.fraction), [1, 0, 1, 0.42])
        XCTAssertEqual(progress.taskRows(agentID: "mac-0123abcd"), [
            OfficeTaskRow(title: "a", bars: [OfficeProgressBar(label: "높음 100%", pct: 100), OfficeProgressBar(label: "이 일 100%", pct: 100)]),
            OfficeTaskRow(title: "b", bars: [OfficeProgressBar(label: "낮음 0%", pct: 0), OfficeProgressBar(label: "이 일 0%", pct: 0)]),
        ])
    }

    /// Control and bidi characters are stripped from names; at most 40 characters.
    func testNamesAreCleaned() {
        let long = String(repeating: "가", count: 60)
        let projects = """
        [{"id":"a","name":"\\u202E그림\\u0007톡\\n","pct":1,"sessions":[]},
         {"id":"b","name":"\\u2066데모\\u2069 앱\\u200F","pct":2,"sessions":[]},
         {"id":"c","name":"\(long)","pct":3,"sessions":[]},
         {"id":"d","name":"\\u202E\\u0000 ","pct":4,"sessions":[]}]
        """
        let taskProjects = #"[{"project":{"id":"a","name":"\u202E그림\u0007톡","pct":1},"share":1}]"#
        let progress = OfficeProgress(office: oneAgent(taskProjects: taskProjects, projects: projects))
        XCTAssertEqual(progress.projects.map(\.name), ["그림톡", "데모 앱", String(repeating: "가", count: 40)])
        XCTAssertEqual(progress.taskRows(agentID: "mac-0123abcd").first?.bars.first?.label, "그림톡 1%")
    }

    func testAtMostThirtyProjects() {
        let items = (0..<35).map { #"{"id":"p\#($0)","name":"프로젝트\#($0)","pct":\#($0),"sessions":[]}"# }
        let progress = OfficeProgress(office: office(#"{"projects":[\#(items.joined(separator: ","))]}"#))
        XCTAssertEqual(progress.projects.count, OfficeProgress.maxProjects)
        XCTAssertEqual(progress.projects.last?.name, "프로젝트29")
    }

    /// taskProjects whose length differs from tasks → that agent's taskProjects are ignored.
    func testLengthMismatchIgnoresOnlyThatAgent() {
        let json = """
        {"offices":[{"id":"main","agents":[
          {"id":"mac-0123abcd","name":"그림","tasks":["a","b"],
           "taskProjects":[{"project":{"id":"w","name":"그림톡","pct":42},"share":5}]},
          {"id":"mac-99887766","name":"docs","tasks":["c"],
           "taskProjects":[{"project":{"id":"w","name":"그림톡","pct":42},"share":5},{}]},
          {"id":"mac-0000aaaa","name":"윈도우","tasks":["d"],
           "taskProjects":[{"project":{"id":"w","name":"그림톡","pct":42},"share":5}]}]}]}
        """
        let progress = OfficeProgress(office: office(json))
        XCTAssertEqual(progress.taskRows(agentID: "mac-0123abcd"), [OfficeTaskRow(title: "a", bars: []), OfficeTaskRow(title: "b", bars: [])])
        XCTAssertEqual(progress.taskRows(agentID: "mac-99887766"), [OfficeTaskRow(title: "c", bars: [])])
        XCTAssertEqual(progress.taskRows(agentID: "mac-0000aaaa"), [
            OfficeTaskRow(title: "d", bars: [OfficeProgressBar(label: "그림톡 42%", pct: 42), OfficeProgressBar(label: "이 일 5%", pct: 5)]),
        ])
    }
}

/// What the bundled 3D office page (walk/scene.js + walk/progress.js) draws from the data the bridge hands it:
/// per agent the 「지금 맡은 일」 list with its bars, per room the project strip. `app` = the page's host path
/// (app.js passes `numbers: true` for data from the app); false = the public browser fetch path.
@MainActor
private enum WalkPage {
    struct Bar: Decodable, Equatable {
        let label: String
        let width: String
    }

    struct Todo: Decodable, Equatable {
        let title: String
        let bars: [Bar]
    }

    struct Strip: Decodable, Equatable {
        let hidden: Bool
        let items: [String]
    }

    struct Drawn: Decodable {
        let todos: [String: [Todo]]
        let strips: [String: Strip]
        /// Elements that only HTML parsing could have made (img, script, b): must stay 0.
        let markup: Int
    }

    private final class LoadWaiter: NSObject, WKNavigationDelegate {
        let done: () -> Void
        init(done: @escaping () -> Void) { self.done = done }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done() }
    }

    static func draw(_ data: [String: Any], app: Bool = true, in test: XCTestCase) async throws -> Drawn {
        let folder = try XCTUnwrap(OfficePage.folderURL(in: Bundle(for: OfficeBridgeHandler.self)))
        let config = OfficeWebViewFactory.configuration(replyHandler: nil, folder: folder)
        let webView = OfficeWebViewFactory.webView(configuration: config)
        let loaded = test.expectation(description: "page loaded")
        let waiter = LoadWaiter { loaded.fulfill() }
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<!DOCTYPE html><html><body></body></html>", baseURL: OfficeScheme.indexURL)
        await test.fulfillment(of: [loaded], timeout: 10)
        let json = try JSONSerialization.data(withJSONObject: data)
        let script = """
        const S = await import('./scene.js');
        const P = await import('./progress.js');
        const s = S.createScene();
        S.applyData(s, JSON.parse(data), { numbers: !!app });
        const bad = (node) => node.querySelectorAll('img,script,b').length;
        let markup = 0;
        const todos = {};
        s.agents.forEach((ag, id) => {
          const ul = P.buildTaskList(ag.taskRows || []);
          markup += bad(ul);
          todos[id] = [...ul.querySelectorAll('li:not(.none)')].map((li) => ({
            title: li.querySelector('.t-title').textContent,
            bars: [...li.querySelectorAll('.pbar')].map((b) => ({
              label: b.querySelector('.pbar-label').textContent,
              width: b.querySelector('.pbar-track i').style.width,
            })),
          }));
        });
        const strips = {};
        s.rooms.forEach((r) => {
          const box = document.createElement('div');
          P.fillProjectStrip(box, P.roomProjects(s, r.id));
          markup += bad(box);
          strips[r.id] = {
            hidden: box.hidden,
            items: [...box.querySelectorAll('.proj')].map((c) =>
              c.querySelector('.proj-name').textContent + ' ' + c.querySelector('.proj-pct').textContent),
          };
        });
        return JSON.stringify({ todos, strips, markup });
        """
        let result = try await webView.callAsyncJavaScript(script, arguments: ["data": String(decoding: json, as: UTF8.self), "app": app],
                                                           in: nil, contentWorld: .page)
        withExtendedLifetime(waiter) {}
        let text = try XCTUnwrap(result as? String)
        return try JSONDecoder().decode(Drawn.self, from: Data(text.utf8))
    }
}

private func bar(_ label: String, _ pct: Int) -> WalkPage.Bar {
    WalkPage.Bar(label: label, width: "\(pct)%")
}

/// Three rooms; 공통 has sessions in two of them, 혼자's room has none.
private let roomsJSON = """
{"schemaVersion":1,"generatedAt":"2026-12-20T10:00:00Z",
 "offices":[
  {"id":"main","agents":[{"id":"mac-0123abcd","name":"그림","tasks":["컷"]},{"id":"mac-99887766","name":"docs","tasks":["정리"]}]},
  {"id":"win","agents":[{"id":"mac-0000aaaa","name":"윈도우","tasks":["빌드"]}]},
  {"id":"mini","agents":[{"id":"mac-0000bbbb","name":"혼자","tasks":["쉬기"]}]}],
 "projects":[
  {"id":"picturetalk","name":"그림톡","pct":42,"done":5,"total":12,"sessions":["그림"]},
  {"id":"demo-app","name":"데모 앱","pct":80,"done":8,"total":10,"sessions":["윈도우"]},
  {"id":"common","name":"공통","pct":7,"done":1,"total":14,"sessions":["docs","윈도우"]}]}
"""

/// The office top bar and a room's projects.
@MainActor
final class OfficeProgressTopBarTests: XCTestCase {
    func testTopBarShowsNamesBarsAndPct() {
        let projects = OfficeProgress(office: office(sampleJSON)).projects
        XCTAssertEqual(projects.map(\.name), ["그림톡", "데모 앱"])
        XCTAssertEqual(projects.map(\.pctText), ["42%", "80%"])
        XCTAssertEqual(projects.map(\.fraction), [0.42, 0.8])
    }

    /// On screen: each room of the office page shows only the projects of its own sessions; a room without any
    /// is hidden. The native top bar keeps every project.
    func testRoomShowsOnlyItsSessionsProjects() async throws {
        let raw = office(roomsJSON)
        let drawn = try await WalkPage.draw(OfficeProgress.pageData(raw), in: self)
        XCTAssertEqual(drawn.strips["main"], WalkPage.Strip(hidden: false, items: ["그림톡 42%", "공통 7%"]))
        XCTAssertEqual(drawn.strips["win"], WalkPage.Strip(hidden: false, items: ["데모 앱 80%", "공통 7%"]))
        XCTAssertEqual(drawn.strips["mini"], WalkPage.Strip(hidden: true, items: []))
        XCTAssertEqual(drawn.markup, 0)

        let progress = OfficeProgress(office: raw)
        XCTAssertEqual(progress.projects.map(\.name), ["그림톡", "데모 앱", "공통"])
        XCTAssertEqual(progress.projects(inRoom: "main").map(\.name), ["그림톡", "공통"])
        XCTAssertEqual(progress.projects(inRoom: "win").map(\.name), ["데모 앱", "공통"])
        XCTAssertEqual(progress.projects(inRoom: "mini"), [])
        XCTAssertEqual(progress.projects(inRoom: "nowhere"), [])
        XCTAssertEqual(progress.projects(forSession: "윈도우").map(\.name), ["데모 앱", "공통"])
        XCTAssertEqual(progress.projects(forSession: "혼자"), [])
    }

    func testOldOfficeHasNoTopBarRows() {
        let progress = OfficeProgress(office: office(oldJSON))
        XCTAssertEqual(progress.projects, [])
        XCTAssertEqual(progress.projects(inRoom: "main"), [])
    }
}

/// The agent todo view: two bars under the current todo, none for a todo without a project.
@MainActor
final class OfficeProgressTodoBarsTests: XCTestCase {
    /// On screen: in the agent panel of the office page, under each current todo, ① 「<project> NN%」 and
    /// ② 「이 일 NN%」 as bars filled to NN%; a todo without a project has none.
    func testCurrentTodoHasProjectAndShareBars() async throws {
        let drawn = try await WalkPage.draw(OfficeProgress.pageData(office(sampleJSON)), in: self)
        XCTAssertEqual(drawn.todos["mac-0123abcd"], [
            WalkPage.Todo(title: "컷 그리기", bars: [bar("그림톡 42%", 42), bar("이 일 5%", 5)]),
            WalkPage.Todo(title: "대사 다듬기", bars: []),
        ])
        XCTAssertEqual(drawn.todos["mac-99887766"], [WalkPage.Todo(title: "정리", bars: [])])
        XCTAssertEqual(drawn.todos["mac-0000aaaa"], [
            WalkPage.Todo(title: "빌드", bars: [bar("데모 앱 80%", 80), bar("이 일 12%", 12)]),
        ])
        XCTAssertEqual(drawn.markup, 0)

        let rows = OfficeProgress(office: office(sampleJSON)).taskRows(agentID: "mac-0123abcd")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].title, "컷 그리기")
        XCTAssertEqual(rows[0].bars, [OfficeProgressBar(label: "그림톡 42%", pct: 42), OfficeProgressBar(label: "이 일 5%", pct: 5)])
    }

    /// The public browser fetch path (not the app): todos without bars and no room strip, even with projects.
    func testPublicPathDrawsNoBarsAndNoStrip() async throws {
        let drawn = try await WalkPage.draw(office(sampleJSON), app: false, in: self)
        XCTAssertEqual(drawn.todos["mac-0123abcd"], [
            WalkPage.Todo(title: "컷 그리기", bars: []),
            WalkPage.Todo(title: "대사 다듬기", bars: []),
        ])
        XCTAssertFalse(drawn.strips.isEmpty)
        for (room, strip) in drawn.strips {
            XCTAssertEqual(strip, WalkPage.Strip(hidden: true, items: []), room)
        }
    }

    /// The old office.json (no progress keys) draws the todos as before, with no bars and no room strip.
    func testOldOfficeDrawsTodosWithoutBars() async throws {
        let drawn = try await WalkPage.draw(OfficeProgress.pageData(office(oldJSON)), in: self)
        XCTAssertEqual(drawn.todos["mac-0123abcd"], [WalkPage.Todo(title: "컷 그리기", bars: [])])
        XCTAssertEqual(drawn.strips["main"], WalkPage.Strip(hidden: true, items: []))
    }

    func testTodoWithoutProjectHasNoBars() {
        let progress = OfficeProgress(office: office(sampleJSON))
        XCTAssertEqual(progress.taskRows(agentID: "mac-0123abcd")[1], OfficeTaskRow(title: "대사 다듬기", bars: []))
        XCTAssertEqual(progress.taskRows(agentID: "mac-99887766"), [OfficeTaskRow(title: "정리", bars: [])])
        XCTAssertEqual(progress.taskRows(agentID: "mac-ffffffff"), [])
    }
}

/// The bridge hands the page only values OfficeProgress checked (`projects`, `taskProjects`);
/// everything else reaches the page as the Mac sent it.
@MainActor
final class OfficeProgressPageDataTests: XCTestCase {
    private let dirtyJSON = """
    {"generatedAt":"2026-12-20T10:00:00Z","quests":[{"id":"q1"}],
     "offices":[{"id":"main","name":"메인","agents":[
       {"id":"mac-0123abcd","name":"그림","state":"busy","tasks":["컷","대사"],
        "taskProjects":[{"project":{"id":"w","name":"\\u202E그림톡\\u0007","pct":150,"evil":"x"},"share":"5","extra":1},
                        {"project":{"id":"w","name":"그림톡","pct":true},"share":-3}]},
       {"id":"mac-99887766","name":"docs","tasks":["정리"]}]}],
     "projects":[{"id":"w","name":"\\u2066그림톡\\u2069","pct":-5,"done":1,"total":2,"sessions":["그림",7],"evil":"x"},"junk"]}
    """

    func testPageGetsOnlyCheckedProgressValues() async throws {
        let raw = office(dirtyJSON)
        let page = OfficeProgress.pageData(raw)
        let project: [String: Any] = ["name": "그림톡", "pct": 0, "sessions": ["그림"]]
        XCTAssertEqual(page["projects"] as? NSArray, [project] as NSArray)
        let rooms = try XCTUnwrap(page["offices"] as? [[String: Any]])
        let agents = try XCTUnwrap(rooms.first?["agents"] as? [[String: Any]])
        let links: [[String: Any]] = [["project": ["name": "그림톡", "pct": 100]], ["project": ["name": "그림톡"], "share": 0]]
        XCTAssertEqual(agents[0]["taskProjects"] as? NSArray, links as NSArray)
        XCTAssertEqual(agents[0]["tasks"] as? [String], ["컷", "대사"])
        XCTAssertEqual(agents[0]["state"] as? String, "busy")
        let rawAgents = try XCTUnwrap((raw["offices"] as? [[String: Any]])?.first?["agents"] as? [[String: Any]])
        XCTAssertEqual(agents[1] as NSDictionary, rawAgents[1] as NSDictionary)
        XCTAssertEqual(rooms[0]["name"] as? String, "메인")
        XCTAssertEqual(page["generatedAt"] as? String, "2026-12-20T10:00:00Z")
        XCTAssertEqual(page["quests"] as? NSArray, raw["quests"] as? NSArray)

        let drawn = try await WalkPage.draw(page, in: self)
        XCTAssertEqual(drawn.todos["mac-0123abcd"], [
            WalkPage.Todo(title: "컷", bars: [bar("그림톡 100%", 100)]),
            WalkPage.Todo(title: "대사", bars: [bar("이 일 0%", 0)]),
        ])
        XCTAssertEqual(drawn.strips["main"], WalkPage.Strip(hidden: false, items: ["그림톡 0%"]))
    }

    func testPageDataWithoutProgressKeysIsUnchanged() {
        XCTAssertEqual(OfficeProgress.pageData(office(oldJSON)) as NSDictionary, office(oldJSON) as NSDictionary)
        XCTAssertEqual(OfficeProgress.pageData([:]) as NSDictionary, [:] as NSDictionary)
    }

    /// A length mismatch, a duplicate agent id or a wrong type → that agent's `taskProjects` never reach the page.
    func testUnusableTaskProjectsDoNotReachThePage() throws {
        let link = #"{"project":{"id":"w","name":"그림톡","pct":42},"share":5}"#
        let raw = office("""
        {"offices":[{"id":"main","agents":[
          {"id":"mac-0123abcd","name":"그림","tasks":["a","b"],"taskProjects":[\(link)]},
          {"id":"mac-99887766","name":"docs","tasks":["c"],"taskProjects":[\(link)]},
          {"id":"mac-99887766","name":"docs2","tasks":["d"],"taskProjects":[\(link)]},
          {"id":"mac-0000aaaa","name":"윈도우","tasks":["e"],"taskProjects":{"0":\(link)}},
          {"id":"mac-0000bbbb","name":"혼자","tasks":["f"],"taskProjects":[{}]}]}]}
        """)
        let page = OfficeProgress.pageData(raw)
        let agents = try XCTUnwrap((page["offices"] as? [[String: Any]])?.first?["agents"] as? [[String: Any]])
        XCTAssertEqual(agents.count, 5)
        for agent in agents {
            XCTAssertNil(agent["taskProjects"], "\(agent["name"] ?? "")")
        }
        XCTAssertEqual(agents.map { $0["tasks"] as? [String] ?? [] }, [["a", "b"], ["c"], ["d"], ["e"], ["f"]])
    }

    /// The bridge's getOffice reply carries the checked page data, not the raw office.json.
    func testBridgeHandsThePageCheckedValues() async {
        let raw = office(dirtyJSON)
        let handler = OfficeBridgeHandler(fetchOffice: { raw }, confirm: { _ in false }, sendAct: { _ in })
        let reply = await handler.handle(["op": "getOffice"], isMainFrame: true, frameURL: OfficeScheme.indexURL)
        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual(reply["data"] as? NSDictionary, OfficeProgress.pageData(raw) as NSDictionary)
        XCTAssertNotEqual(reply["data"] as? NSDictionary, raw as NSDictionary)
    }
}

/// Count caps on agents, tasks, taskProjects and sessions before drawing.
final class OfficeProgressCapTests: XCTestCase {
    private func link(_ n: Int) -> String {
        #"{"project":{"id":"p\#(n)","name":"P\#(n)","pct":\#(n)},"share":1}"#
    }

    private func agentID(_ n: Int) -> String {
        "mac-" + String(format: "%08x", n)
    }

    func testCapValues() {
        XCTAssertEqual(OfficeProgress.maxAgents, 100)
        XCTAssertEqual(OfficeProgress.maxTasks, 20)
        XCTAssertEqual(OfficeProgress.maxTaskProjects, 20)
        XCTAssertEqual(OfficeProgress.maxSessions, 50)
        XCTAssertEqual(OfficeProgress.maxProjects, 30)
    }

    /// Two rooms of 60 agents: agents 0…99 are read, 100…119 are not (no rows, no page bars, no room sessions).
    func testAtMostMaxAgentsAreRead() throws {
        func room(_ id: String, _ range: Range<Int>) -> String {
            let agents = range.map { #"{"id":"\#(agentID($0))","name":"s\#($0)","tasks":["t"],"taskProjects":[\#(link(1))]}"# }
            return #"{"id":"\#(id)","agents":[\#(agents.joined(separator: ","))]}"#
        }
        let projects = #"[{"id":"x","name":"엑스","pct":1,"sessions":["s110"]},{"id":"y","name":"와이","pct":2,"sessions":["s99"]}]"#
        let raw = office(#"{"offices":[\#(room("main", 0..<60)),\#(room("win", 60..<120))],"projects":\#(projects)}"#)
        let progress = OfficeProgress(office: raw)
        XCTAssertEqual(progress.taskRows(agentID: agentID(99)).first?.bars.count, 2)
        XCTAssertEqual(progress.taskRows(agentID: agentID(100)), [])
        XCTAssertEqual(progress.taskRows(agentID: agentID(119)), [])
        XCTAssertEqual(progress.projects(inRoom: "win").map(\.name), ["와이"])

        let page = OfficeProgress.pageData(raw)
        let rooms = try XCTUnwrap(page["offices"] as? [[String: Any]])
        let win = try XCTUnwrap(rooms[1]["agents"] as? [[String: Any]])
        XCTAssertEqual(win.count, 60, "the page still gets every agent")
        XCTAssertNotNil(win[39]["taskProjects"])
        XCTAssertNil(win[40]["taskProjects"])
    }

    /// 25 tasks with 25 taskProjects: the first 20 of each are read, still pairwise aligned.
    func testAtMostMaxTasksAndTaskProjectsAreRead() throws {
        let tasks = (0..<25).map { #""t\#($0)""# }.joined(separator: ",")
        let links = (0..<25).map(link).joined(separator: ",")
        let raw = office(#"{"offices":[{"id":"main","agents":[{"id":"mac-0123abcd","name":"그림","tasks":[\#(tasks)],"taskProjects":[\#(links)]}]}]}"#)
        let rows = OfficeProgress(office: raw).taskRows(agentID: "mac-0123abcd")
        XCTAssertEqual(rows.count, OfficeProgress.maxTasks)
        XCTAssertEqual(rows.last, OfficeTaskRow(title: "t19", bars: [OfficeProgressBar(label: "P19 19%", pct: 19), OfficeProgressBar(label: "이 일 1%", pct: 1)]))

        let page = OfficeProgress.pageData(raw)
        let agent = try XCTUnwrap((page["offices"] as? [[String: Any]])?.first?["agents"] as? [[String: Any]]).first
        let pageTasks = try XCTUnwrap(agent?["tasks"] as? [Any])
        let pageLinks = try XCTUnwrap(agent?["taskProjects"] as? [[String: Any]])
        XCTAssertEqual(pageTasks.count, OfficeProgress.maxTasks)
        XCTAssertEqual(pageLinks.count, pageTasks.count)
        XCTAssertEqual(pageLinks.last as NSDictionary?, ["project": ["name": "P19", "pct": 19], "share": 1] as NSDictionary)
    }

    func testAtMostMaxSessionsPerProject() throws {
        let sessions = (0..<60).map { #""s\#($0)""# }.joined(separator: ",")
        let raw = office(#"{"projects":[{"id":"x","name":"엑스","pct":1,"sessions":[\#(sessions)]}],"#
                         + #""offices":[{"id":"main","agents":[{"id":"mac-0123abcd","name":"s55","tasks":["t"]}]}]}"#)
        let progress = OfficeProgress(office: raw)
        XCTAssertEqual(progress.projects.first?.sessions.count, OfficeProgress.maxSessions)
        XCTAssertEqual(progress.projects.first?.sessions.last, "s49")
        XCTAssertEqual(progress.projects(inRoom: "main"), [])
        let pageProject = try XCTUnwrap((OfficeProgress.pageData(raw)["projects"] as? [[String: Any]])?.first)
        XCTAssertEqual((pageProject["sessions"] as? [String])?.count, OfficeProgress.maxSessions)
    }
}

/// Index guard and text-only drawing on the page, for the bridge's data and for raw office.json (the page checks
/// the app's data again; its public same-origin fetch path draws no bars at all).
@MainActor
final class OfficeProgressPageGuardTests: XCTestCase {
    /// Session names longer than 40 characters, and U+2028 in them: the page cuts and cleans them like the app
    /// (OfficeBridge.maxSession, RemoteCommand.isUnsafe), so both pick the same room projects.
    func testLongSessionNamesMatchRoomsLikeTheApp() async throws {
        let head = String(repeating: "a", count: 40)
        let raw = office("""
        {"offices":[{"id":"main","agents":[{"id":"mac-0123abcd","name":"\(head)X\\u2028","tasks":["t"]}]}],
         "projects":[{"id":"x","name":"엑스","pct":3,"sessions":["\(head)Y"]},{"id":"z","name":"제트","pct":4,"sessions":["\(head)X"]}]}
        """)
        XCTAssertEqual(OfficeProgress(office: raw).projects(inRoom: "main").map(\.name), ["제트"])
        let drawn = try await WalkPage.draw(OfficeProgress.pageData(raw), in: self)
        XCTAssertEqual(drawn.strips["main"], WalkPage.Strip(hidden: false, items: ["제트 4%"]))
    }

    /// Empty titles are dropped and the list is cut to 3: each bar stays with its own todo.
    func testBarsStayWithTheirTodoAfterEmptyTitlesAreDropped() async throws {
        let links = (0..<6).map { #"{"project":{"id":"p\#($0)","name":"P\#($0)","pct":\#($0 * 10)},"share":\#($0)}"# }
        let raw = office("""
        {"offices":[{"id":"main","agents":[{"id":"mac-0123abcd","name":"그림",
          "tasks":["","a","  ","b","c","d"],"taskProjects":[\(links.joined(separator: ","))]}]}]}
        """)
        for (label, data) in [("bridge", OfficeProgress.pageData(raw)), ("raw", raw)] {
            let drawn = try await WalkPage.draw(data, in: self)
            XCTAssertEqual(drawn.todos["mac-0123abcd"], [
                WalkPage.Todo(title: "a", bars: [bar("P1 10%", 10), bar("이 일 1%", 1)]),
                WalkPage.Todo(title: "b", bars: [bar("P3 30%", 30), bar("이 일 3%", 3)]),
                WalkPage.Todo(title: "c", bars: [bar("P4 40%", 40), bar("이 일 4%", 4)]),
            ], label)
        }
    }

    /// Raw office.json straight into the page: wrong types, out-of-range numbers, control/bidi characters and
    /// markup in names are checked by the page itself; at most 30 projects in a room strip.
    func testRawMacDataIsCheckedOnThePageToo() async throws {
        let more = (2..<35).map { #"{"id":"p\#($0)","name":"p\#($0)","pct":2,"sessions":["그림"]}"# }
        let raw = office("""
        {"offices":[{"id":"main","agents":[
          {"id":"mac-0123abcd","name":"그림","tasks":["컷","대사","정리"],"taskProjects":[
            {"project":{"name":"<img src=x onerror=alert(1)>","pct":150},"share":-5},
            {"project":{"name":"\\u202E그림\\u0007톡","pct":42.9},"share":"5"},
            {"project":"x","share":5}]},
          {"id":"mac-99887766","name":"docs","tasks":["a","b"],"taskProjects":[{"project":{"name":"P","pct":5},"share":5}]},
          {"id":"mac-0000aaaa","name":"윈도우","tasks":["c"],"taskProjects":{"0":{"project":{"name":"P","pct":5},"share":5}}},
          {"id":"mac-0000bbbb","name":"혼자","tasks":["d"],"taskProjects":[null]},
          {"id":"mac-0000cccc","name":"둘","tasks":"e","taskProjects":[{"project":{"name":"P","pct":5},"share":5}]}]}],
         "projects":[{"id":"b","name":"<b>굵게</b>","pct":1e300,"sessions":["그림"]},
                     {"id":"x","name":"x","pct":true,"sessions":["그림"]},
                     "junk", null, {"id":"n","pct":3,"sessions":["그림"]},
                     \(more.joined(separator: ","))]}
        """)
        let drawn = try await WalkPage.draw(raw, in: self)
        XCTAssertEqual(drawn.todos["mac-0123abcd"], [
            WalkPage.Todo(title: "컷", bars: [bar("<img src=x onerror=alert(1)> 100%", 100), bar("이 일 0%", 0)]),
            WalkPage.Todo(title: "대사", bars: [bar("그림톡 42%", 42)]),
            WalkPage.Todo(title: "정리", bars: []),
        ])
        XCTAssertEqual(drawn.todos["mac-99887766"], [WalkPage.Todo(title: "a", bars: []), WalkPage.Todo(title: "b", bars: [])])
        XCTAssertEqual(drawn.todos["mac-0000aaaa"], [WalkPage.Todo(title: "c", bars: [])])
        XCTAssertEqual(drawn.todos["mac-0000bbbb"], [WalkPage.Todo(title: "d", bars: [])])
        XCTAssertEqual(drawn.todos["mac-0000cccc"], [])
        let strip = try XCTUnwrap(drawn.strips["main"])
        XCTAssertEqual(strip.items.count, OfficeProgress.maxProjects)
        XCTAssertEqual(Array(strip.items.prefix(3)), ["<b>굵게</b> 100%", "x –", "p2 2%"])
        XCTAssertEqual(drawn.markup, 0)
    }

    /// The page code never parses data as HTML.
    func testPageCodeBuildsTextOnly() throws {
        let folder = try XCTUnwrap(OfficePage.folderURL(in: Bundle(for: OfficeBridgeHandler.self)))
        for file in ["progress.js", "scene.js", "app.js"] {
            let source = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            for api in ["innerHTML", "outerHTML", "insertAdjacentHTML", "document.write", "DOMParser", "createContextualFragment"] {
                XCTAssertFalse(source.contains(api), "\(file) uses \(api)")
            }
        }
    }
}
