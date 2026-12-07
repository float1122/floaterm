import Darwin
import Foundation
import Testing
@testable import Ghostty

struct FloatRPGToolsTests {
    private static let fixture = """
    {
      "schema": 1, "as_of": "2000-01-01",
      "level": 2, "exp_total": 125, "exp_into_level": 25, "exp_next": 100,
      "stats": [{"axis":"스탯A","grade":"B","exp_30d":25,"exp":125,"secret":"x"}],
      "recent": [{"date":"01-01","delta":25,"stat":"스탯A","reason":"이유A","count":1,"secret":"x"}],
      "missions": {
        "today": [{
          "id":"M-A","title":"미션A","milestone":null,"total":1,"active":1,"blocked":0,"time":null,
          "reward":{"owner":10,"guild":20,"party":30,"secret":"x"},
          "quests":[{"id8":"aaaaaaaa","title":"퀘스트A","status":"in_progress","secret":"x"}],
          "more":0,"secret":"x"
        }],
        "tomorrow": [{
          "id":"M-B","title":"미션B","milestone":"목표B","total":2,"active":0,"blocked":1,
          "time":{"date":"01-02","clock":null,"label":"일정B","secret":"x"},
          "reward":{"owner":20,"guild":30,"party":50},
          "quests":[{"id8":"bbbbbbbb","title":"퀘스트B","status":"blocked"}],
          "more":1,"secret":"x"
        }],
        "secret":"x"
      },
      "cleared": {"total":5,"d7":2,"secret":"x"},
      "party": {"exp_total":250,"level":3,"secret":"x"},
      "secret": "x"
    }
    """

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    private func file(_ contents: String = Self.fixture) throws -> URL {
        let url = temporaryURL()
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func object(_ tool: String, args: [String: Any] = [:], file: URL) throws -> [String: Any] {
        let text = try FloatRPGTools.execute(tool: tool, args: args, fileURL: file).get()
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func refusal(_ tool: String = "rpg_sheet", args: [String: Any] = [:], file: URL,
                         message: String) {
        switch FloatRPGTools.execute(tool: tool, args: args, fileURL: file) {
        case .failure(let error):
            #expect(error.message == message)
        case .success:
            Issue.record("Expected a refusal")
        }
    }

    @Test func sheetReturnsOnlyCharacterFields() throws {
        let sheet = try object("rpg_sheet", file: file())
        #expect(Set(sheet.keys) == ["as_of", "level", "exp_total", "exp_into_level", "exp_next", "stats", "recent",
                                    "cleared", "party"])
        #expect(sheet["as_of"] as? String == "2000-01-01")
        #expect(sheet["level"] as? Int == 2)
        #expect(sheet["exp_total"] as? Int == 125)
        #expect(sheet["exp_into_level"] as? Int == 25)
        #expect(sheet["exp_next"] as? Int == 100)
        let stats = try #require(sheet["stats"] as? [[String: Any]])
        let recent = try #require(sheet["recent"] as? [[String: Any]])
        #expect(stats.map { NSDictionary(dictionary: $0) } == [["axis":"스탯A","grade":"B","exp_30d":25,"exp":125]])
        #expect(recent.map { NSDictionary(dictionary: $0) } == [
            ["date":"01-01","delta":25,"stat":"스탯A","reason":"이유A","count":1],
        ])
        #expect(sheet["cleared"] as? [String: Int] == ["total": 5, "d7": 2])
        #expect(sheet["party"] as? [String: Int] == ["exp_total": 250, "level": 3])
    }

    @Test func questsSelectTheRequestedDayOrBoth() throws {
        let url = try file()
        let both = try object("rpg_quests", file: url)
        #expect(Set(both.keys) == ["as_of", "today", "tomorrow", "held"])
        #expect(both["as_of"] as? String == "2000-01-01")
        for (day, id) in [("today", "M-A"), ("tomorrow", "M-B")] {
            let single = try object("rpg_quests", args: ["day": day], file: url)
            #expect(Set(single.keys) == ["as_of", "day", "missions", "held"])
            #expect(single["as_of"] as? String == "2000-01-01")
            #expect(single["day"] as? String == day)
            let missions = try #require(single["missions"] as? [[String: Any]])
            #expect(missions.compactMap { $0["id"] as? String } == [id])
            #expect(single["missions"] as? NSArray == both[day] as? NSArray)
        }
        let today = try #require((both["today"] as? [[String: Any]])?.first)
        #expect(today["time"] is NSNull)
        #expect(today["milestone"] is NSNull)
        let tomorrow = try #require((both["tomorrow"] as? [[String: Any]])?.first)
        #expect(tomorrow["time"] as? NSDictionary == ["date": "01-02", "clock": NSNull(), "label": "일정B"])
    }

    @Test func questsReturnFocusAndHeldItemsByDay() throws {
        let url = try file("""
        {
          "schema": 1,
          "missions": {
            "today": [{"id":"M-A","focus_reason":"마감"}],
            "tomorrow": [{"id":"M-B","focus_reason":"출장"}]
          },
          "held": {
            "today": [{"id":"H-A","title":"보류A","milestone":null,"total":1,"blocked":1,"time":null}],
            "tomorrow": [{
              "id":"H-B","title":"보류B","milestone":"목표B","total":2,"blocked":2,"secret":"x",
              "time":{"date":"01-02","clock":null,"label":"일정B","secret":"x"}
            }],
            "secret":"x"
          }
        }
        """)
        let both = try object("rpg_quests", file: url)
        let today = try #require((both["today"] as? [[String: Any]])?.first)
        let tomorrow = try #require((both["tomorrow"] as? [[String: Any]])?.first)
        #expect(today["focus_reason"] as? String == "마감")
        #expect(tomorrow["focus_reason"] == nil)

        let held = try #require(both["held"] as? [String: [NSDictionary]])
        #expect(Set(held.keys) == ["today", "tomorrow"])
        #expect(held["today"] == [
            ["id": "H-A", "title": "보류A", "milestone": NSNull(), "total": 1, "blocked": 1, "time": NSNull()],
        ])
        #expect(held["tomorrow"] == [
            ["id": "H-B", "title": "보류B", "milestone": "목표B", "total": 2, "blocked": 2,
             "time": ["date": "01-02", "clock": NSNull(), "label": "일정B"]],
        ])
        let single = try object("rpg_quests", args: ["day": "tomorrow"], file: url)
        #expect(single["held"] as? [NSDictionary] == held["tomorrow"])
    }

    @Test(arguments: [Self.fixture, #"{"schema":1,"held":null}"#, #"{"schema":1,"held":{"today":{},"tomorrow":[1]}}"#])
    func questsDefaultMissingOrInvalidHeldToEmpty(_ contents: String) throws {
        let url = try file(contents)
        let both = try object("rpg_quests", file: url)
        #expect(both["held"] as? [String: [NSDictionary]] == ["today": [], "tomorrow": []])
        for day in ["today", "tomorrow"] {
            let single = try object("rpg_quests", args: ["day": day], file: url)
            #expect(single["held"] as? [NSDictionary] == [])
        }
    }

    @Test(arguments: [50, 120], [50, 120])
    func questsLimitHeldItemsPerDayInFileOrder(_ todayCount: Int, _ tomorrowCount: Int) throws {
        let today = (0..<todayCount).reversed().map { ["id": "H-\($0)"] }
        let tomorrow = (0..<tomorrowCount).reversed().map { ["id": "T-\($0)"] }
        let data = try JSONSerialization.data(withJSONObject: [
            "schema": 1,
            "held": ["today": today, "tomorrow": tomorrow],
        ])
        let url = try file(String(decoding: data, as: UTF8.self))
        let both = try object("rpg_quests", file: url)
        let held = try #require(both["held"] as? [String: [[String: String]]])
        let expectedToday = Array(today.prefix(50))
        let expectedTomorrow = Array(tomorrow.prefix(50))
        let todayMore = todayCount - expectedToday.count
        let tomorrowMore = tomorrowCount - expectedTomorrow.count
        #expect(held["today"] == expectedToday)
        #expect(held["tomorrow"] == expectedTomorrow)
        if todayMore == 0 && tomorrowMore == 0 {
            #expect(both["held_more"] == nil)
        } else {
            #expect(both["held_more"] as? [String: Int] == ["today": todayMore, "tomorrow": tomorrowMore])
        }

        for (day, expected, more) in [("today", expectedToday, todayMore), ("tomorrow", expectedTomorrow, tomorrowMore)] {
            let single = try object("rpg_quests", args: ["day": day], file: url)
            #expect(single["held"] as? [[String: String]] == expected)
            if more == 0 {
                #expect(single["held_more"] == nil)
            } else {
                #expect(single["held_more"] as? Int == more)
            }
        }
    }

    @Test func questsShortenOnlyHeldTitlesByCharacterCount() throws {
        let limitTitle = String(repeating: "👩🏽‍💻", count: 80)
        let longTitle = limitTitle + String(repeating: "Z", count: 120)
        let data = try JSONSerialization.data(withJSONObject: [
            "schema": 1,
            "missions": ["today": [["title": longTitle, "quests": [["title": longTitle]]]]],
            "held": ["today": [["title": longTitle], ["title": limitTitle]]],
        ])
        let url = try file(String(decoding: data, as: UTF8.self))
        let result = try object("rpg_quests", args: ["day": "today"], file: url)
        let held = try #require(result["held"] as? [[String: String]])
        let shortenedTitle = try #require(held.first?["title"])
        #expect(shortenedTitle.count == 81)
        #expect(shortenedTitle == limitTitle + "…")
        #expect(held.last?["title"] == limitTitle)
        #expect(result["held_more"] == nil)

        let mission = try #require((result["missions"] as? [[String: Any]])?.first)
        #expect(mission["title"] as? String == longTitle)
        #expect(mission["quests"] as? [[String: String]] == [["title": longTitle]])
    }

    @Test func questsDropUnknownKeysAtEveryLevel() throws {
        let url = try file()
        let result = try object("rpg_quests", args: ["day": "today"], file: url)
        let mission = try #require((result["missions"] as? [[String: Any]])?.first)
        #expect(Set(mission.keys) == ["id", "title", "milestone", "total", "active", "blocked", "time", "reward",
                                      "quests", "more"])
        #expect(mission["reward"] as? [String: Int] == ["owner": 10, "guild": 20, "party": 30])
        #expect(mission["quests"] as? [[String: String]] == [
            ["id8": "aaaaaaaa", "title": "퀘스트A", "status": "in_progress"],
        ])
    }

    @Test func missingFileIsRefused() {
        refusal(file: temporaryURL(), message: "인생은RPG 시트가 아직 없어")
    }

    @Test func symlinkAndDirectoryAreRefused() throws {
        let target = try file()
        let link = temporaryURL()
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        refusal(file: link, message: "인생은RPG 시트를 읽지 못했어 (not_regular)")
        let directory = temporaryURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        refusal(file: directory, message: "인생은RPG 시트를 읽지 못했어 (not_regular)")
    }

    @Test func sizeLimitAccepts256KiBAndRefuses300KiB() throws {
        let bytes = Self.fixture.utf8.count
        let maximum = Self.fixture + String(repeating: " ", count: 256 * 1024 - bytes)
        #expect(try object("rpg_sheet", file: file(maximum))["level"] as? Int == 2)
        let oversized = Self.fixture + String(repeating: " ", count: 300 * 1024 - bytes)
        refusal(file: try file(oversized), message: "인생은RPG 시트를 읽지 못했어 (too_large)")
    }

    @Test(arguments: ["[1,2]", #"{"reason":"이유A""#])
    func nonObjectOrBrokenJSONIsRefused(_ contents: String) throws {
        refusal(file: try file(contents), message: "인생은RPG 시트를 읽지 못했어 (bad_json)")
    }

    @Test(arguments: ["2", "true", #""1""#, "null"])
    func unsupportedSchemaIsRefused(_ schema: String) throws {
        let contents = Self.fixture.replacingOccurrences(of: #""schema": 1"#, with: "\"schema\": \(schema)")
        refusal(file: try file(contents), message: "인생은RPG 시트를 읽지 못했어 (bad_schema)")
    }

    @Test func badDayIsRefused() throws {
        let url = try file()
        for day in ["이유A", 1, NSNull()] as [Any] {
            refusal("rpg_quests", args: ["day": day], file: url, message: "day는 today 또는 tomorrow만 쓸 수 있어")
        }
    }

    @Test func bothToolsAreRegisteredForReadsAndMCP() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        let names: Set<String> = ["rpg_sheet", "rpg_quests"]
        #expect(FloatRPGTools.names == names)
        for name in names {
            let tool = try #require(registry.tool(named: name))
            #expect(tool.scope == "read")
            #expect(tool.mcp)
            #expect(FloatAPIDispatch.handles(name))
            #expect(!FloatControllerTools.handles(name))
            #expect(FloatAPITimeouts.cap(name) == FloatAPITimeouts.cap("list_get"))
        }
    }
}
