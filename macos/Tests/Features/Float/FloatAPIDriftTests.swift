import Foundation
import XCTest
@testable import Ghostty

/// float/api/tools.json is the one source of tool names, schemas and scopes. These tests keep the handlers, the
/// API routes, the generated MCP table, the embedded copy and the published OpenAPI file in step with it.
final class FloatAPIDriftTests: XCTestCase {
    private var base: FloatAPIRegistry {
        get throws { try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8)) }
    }

    /// Every tool name some handler answers to (MCP side).
    private var handlerNames: Set<String> {
        FloatControllerTools.names
            .union(FloatAvatarTools.names)
            .union(FloatPracticeTools.names)
            .union(FloatListTools.names)
            .union(FloatRPGTools.names)
            .union(FloatNoteTools.names)
            .union(FloatScheduleTools.names)
            .union(FloatTodoMineTools.names)
            .union(FloatChoiceTools.names)
            .union(FloatAssistantTools.names)
            .union(FloatProxyDecisionTools.names)
            .union(["chat_send", "alt_engine_info"])
    }

    private func sourceRoot() throws -> URL {
        guard let root = FloatTestSource.root else { throw XCTSkip("Run through float/xctest.sh for source mirror") }
        return root
    }

    private func jsonObject(_ data: Data) throws -> NSDictionary {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    func testHandlerNameSetsMatchTheMcpToolsOfToolsJSON() throws {
        let mcp = Set(try base.mcpTools.map(\.name))
        let handled = handlerNames
        XCTAssertEqual(handled.subtracting(mcp), [], "handlers without a tools.json entry")
        let unhandled = mcp.subtracting(handled).filter { !$0.hasPrefix("browser_") && $0 != "preset_save_session" }
        XCTAssertEqual(unhandled, [], "tools.json entries without a handler")
    }

    func testBrowserToolsMatchTheBrowserControlCases() throws {
        let root = try sourceRoot()
        let text = try String(contentsOf: root.appendingPathComponent("macos/Sources/Features/Float/Browser/FloatBrowserControl.swift"),
                              encoding: .utf8)
        var cases = Set<String>()
        for line in text.components(separatedBy: "\n") where line.trimmingCharacters(in: .whitespaces).hasPrefix("case \"") {
            for part in line.components(separatedBy: "\"").enumerated() where part.offset % 2 == 1 {
                if part.element.hasPrefix("browser_") || part.element == "preset_save_session" { cases.insert(part.element) }
            }
        }
        let mcp = Set(try base.mcpTools.map(\.name)).filter { $0.hasPrefix("browser_") || $0 == "preset_save_session" }
        XCTAssertFalse(cases.isEmpty)
        XCTAssertEqual(cases, mcp)
    }

    func testEveryApiToolHasARouteOrIsReserved() throws {
        let registry = try base
        let api = Set(registry.apiTools.map(\.name))
        let reserved = Set(registry.apiTools.filter { $0.scope.hasPrefix("messenger:") }.map(\.name))
        XCTAssertFalse(reserved.isEmpty)
        XCTAssertEqual(FloatAPIDispatch.routes.union(reserved), api)
        XCTAssertTrue(FloatAPIDispatch.routes.isDisjoint(with: reserved))
        XCTAssertTrue(FloatAPIDispatch.controllerRoutes.isSubset(of: FloatControllerTools.names))
        XCTAssertTrue(FloatAPIDispatch.controllerRoutes.isDisjoint(with: FloatAPIDispatch.ownRoutes))
    }

    func testPaneWakeIsAPIOnlyAndUsesASafeScope() throws {
        let registry = try base
        let wake = try XCTUnwrap(registry.tool(named: "pane_wake"))
        XCTAssertEqual(wake.scope, "pane:wake")
        XCTAssertEqual(registry.scope(named: wake.scope)?.label, "패널 깨우기 (정해진 문구만)")
        XCTAssertFalse(registry.isDangerous(scope: wake.scope))
        XCTAssertFalse(FloatAPIRegistry.isForcedAsk(tool: wake.name, scope: wake.scope, args: [:]))
        XCTAssertTrue(registry.isExposed(wake))
        XCTAssertFalse(registry.mcpTools.contains { $0.name == wake.name })
        let scheduleAdd = try XCTUnwrap(registry.tool(named: "schedule_add"))
        XCTAssertTrue(scheduleAdd.mcp)
        XCTAssertFalse(registry.isExposed(scheduleAdd))
    }

    func testEmbeddedCopyMatchesToolsJSON() throws {
        let root = try sourceRoot()
        let file = try Data(contentsOf: root.appendingPathComponent("float/api/tools.json"))
        XCTAssertEqual(try jsonObject(file), try jsonObject(Data(FloatAPIToolsData.json.utf8)),
                       "run float/api/generate.sh")
    }

    func testGeneratedMcpTableMatchesToolsJSON() throws {
        let root = try sourceRoot()
        let base = try Data(contentsOf: root.appendingPathComponent("float/api/tools.json"))
        let overlay = try? Data(contentsOf: root.appendingPathComponent("float/api/tools.private.json"))
        // The tracked helper source holds the public table only; private builds read the overlay at launch.
        let registry = try FloatAPIRegistry.load(base: base, overlay: overlay).publicOnly
        let main = try String(contentsOf: root.appendingPathComponent("float/mcp/main.swift"), encoding: .utf8)
        XCTAssertTrue(main.contains("forResource: \"tools\", withExtension: \"private.json\""),
                      "the helper must still list the overlay's MCP tools in private builds")
        let begin = try XCTUnwrap(main.range(of: FloatAPIRegistry.beginMarker))
        let end = try XCTUnwrap(main.range(of: FloatAPIRegistry.endMarker, range: begin.upperBound..<main.endIndex))
        let lineStart = main[..<begin.lowerBound].lastIndex(of: "\n").map { main.index(after: $0) } ?? main.startIndex
        let lineEnd = main[end.upperBound...].firstIndex(of: "\n").map { main.index(after: $0) } ?? main.endIndex
        XCTAssertEqual(String(main[lineStart..<lineEnd]), FloatAPIRegistry.swiftTable(registry.mcpTools), "run float/api/generate.sh")
    }

    func testPublishedOpenAPIMatchesToolsJSON() throws {
        let root = try sourceRoot()
        let published = try Data(contentsOf: root.appendingPathComponent("docs/floaterm/api/openapi.json"))
        let expected = try JSONSerialization.data(withJSONObject: try base.publicOnly.openAPI())
        XCTAssertEqual(try jsonObject(published), try jsonObject(expected), "run float/api/generate.sh")
        let paths = try XCTUnwrap(try jsonObject(published)["paths"] as? [String: Any])
        for tool in try base.apiTools {
            XCTAssertNotNil(paths["/v1/tools/\(tool.name)"], tool.name)
        }
        XCTAssertFalse(paths.keys.contains { $0.hasPrefix("/v1/tools/browser_") })
    }

    func testDocsScopeTableNamesRealTools() throws {
        let root = try sourceRoot()
        let registry = try base
        let doc = try String(contentsOf: root.appendingPathComponent("docs/floaterm/API.md"), encoding: .utf8)
        var rows = 0
        for line in doc.components(separatedBy: "\n") where line.hasPrefix("| `") {
            let cells = line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard cells.count >= 4, let scope = cells[1].components(separatedBy: "`").dropFirst().first,
                  registry.scope(named: scope) != nil else { continue }
            rows += 1
            let names = cells[2].components(separatedBy: CharacterSet(charactersIn: ", ()"))
                .filter { !$0.isEmpty && $0.contains("_") && $0.allSatisfy { $0.isLowercase || $0 == "_" } }
            for name in names {
                XCTAssertEqual(registry.tool(named: name)?.scope, scope, "API.md lists \(name) under \(scope)")
            }
            XCTAssertEqual(Set(names), Set(registry.tools(granted: [scope]).map(\.name)), "API.md row for \(scope)")
        }
        XCTAssertEqual(rows, registry.scopes.filter { !$0.isPrivate }.count, "one API.md row per public scope")
    }
}

/// The optional private overlay (float/api/tools.private.json) adds tools to a build without reaching the public
/// files: the embedded base copy, openapi.json and API.md are generated from tools.json alone.
final class FloatAPIOverlayTests: XCTestCase {
    private func overlay(_ tools: [[String: Any]], scopes: [[String: Any]] = []) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "scopes": scopes, "tools": tools])
    }

    private func tool(_ name: String, _ scope: String) -> [String: Any] {
        ["name": name, "scope": scope, "description": "d", "inputSchema": ["type": "object", "properties": [String: Any]()]]
    }

    func testOverlayToolsArePrivateAndStayOutOfPublicExports() throws {
        let data = try overlay([tool("x_status", "x:read"), tool("x_here", "pane")],
                               scopes: [["name": "x:read", "danger": false, "label": "x"]])
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8), overlay: data)
        let added = try XCTUnwrap(registry.tool(named: "x_status"))
        XCTAssertTrue(added.isPrivate)
        XCTAssertTrue(registry.mcpTools.contains { $0.name == "x_status" })
        XCTAssertTrue(registry.mcpTools.contains { $0.name == "x_here" })
        XCTAssertTrue(registry.tools(granted: ["x:read"]).contains { $0.name == "x_status" })
        let exported = registry.publicOnly
        XCTAssertNil(exported.tool(named: "x_status"))
        XCTAssertNil(exported.scope(named: "x:read"))
        let paths = try XCTUnwrap(exported.openAPI()["paths"] as? [String: Any])
        XCTAssertNil(paths["/v1/tools/x_status"])
        XCTAssertFalse(FloatAPIRegistry.jsonText(exported.openAPI()).contains("x_status"))
    }

    func testOverlayCanOnlyAdd() throws {
        let embedded = Data(FloatAPIToolsData.json.utf8)
        XCTAssertThrowsError(try FloatAPIRegistry.load(base: embedded, overlay: try overlay([tool("panes_list", "read")]))) {
            XCTAssertEqual($0 as? FloatAPIRegistry.LoadError, .duplicateTool("panes_list"))
        }
        XCTAssertThrowsError(try FloatAPIRegistry.load(base: embedded, overlay: try overlay([], scopes: [["name": "read", "danger": false]]))) {
            XCTAssertEqual($0 as? FloatAPIRegistry.LoadError, .duplicateScope("read"))
        }
        XCTAssertThrowsError(try FloatAPIRegistry.load(base: embedded, overlay: try overlay([tool("browser_peek", "read")]))) {
            XCTAssertEqual($0 as? FloatAPIRegistry.LoadError, .neverExposed("browser_peek"))
        }
    }

    /// Only meaningful in a checkout that has an overlay; the public repository has none.
    func testPublicFilesNameNoPrivateTool() throws {
        guard let root = FloatTestSource.root else { throw XCTSkip("Run through float/xctest.sh for source mirror") }
        guard let data = try? Data(contentsOf: root.appendingPathComponent("float/api/tools.private.json")) else {
            throw XCTSkip("no private overlay in this checkout")
        }
        let parsed = try FloatAPIRegistry.parse(data, isPrivate: true)
        let publicFiles = ["float/api/tools.json", "docs/floaterm/api/openapi.json", "docs/floaterm/API.md",
                           "macos/Sources/Features/Float/FloatAPIToolsData.swift", "float/mcp/main.swift"]
        for path in publicFiles {
            let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            for tool in parsed.tools {
                XCTAssertFalse(text.contains("\"\(tool.name)\"") || text.contains("`\(tool.name)`") || text.contains(" \(tool.name),"),
                               "\(path) names private tool \(tool.name)")
            }
        }
    }
}
