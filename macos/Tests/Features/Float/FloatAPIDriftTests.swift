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

    func testMcpOverlayValidationTablesMatchAppRegistry() throws {
        let root = try sourceRoot()
        let source = try String(contentsOf: root.appendingPathComponent("float/mcp/main.swift"), encoding: .utf8)
        let registry = try base

        func entries(_ name: String) throws -> Set<String> {
            let declaration = try XCTUnwrap(source.range(of: "private let \(name)"))
            let fields = source[declaration.upperBound...].prefix { $0 != "]" }.split(separator: "\"")
            return Set(fields.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? nil : String($0.element) })
        }

        XCTAssertEqual(try entries("overlayBaseScopes"), Set(registry.scopes.map(\.name)))
        XCTAssertEqual(try entries("overlayBaseAPIOnlyTools"), Set(registry.tools.filter { !$0.mcp }.map(\.name)))
        XCTAssertEqual(try entries("overlayAlwaysDangerous"), FloatAPIRegistry.alwaysDangerous)
        XCTAssertEqual(try entries("overlayNeverPrefixes"), Set(FloatAPIRegistry.neverPrefixes))
        XCTAssertEqual(try entries("overlayNeverWords"), Set(FloatAPIRegistry.neverWords))
        XCTAssertEqual(try entries("overlayNeverNames"), FloatAPIRegistry.neverNames)
    }

    func testMcpOverlayPublishesToolsOnlyWhenEveryRowIsValid() throws {
        let root = try sourceRoot()
        let source = try String(contentsOf: root.appendingPathComponent("float/mcp/main.swift"), encoding: .utf8)
        let server = try XCTUnwrap(source.range(of: "\nlet allTools ="))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("Overlay.swift")
        // Execute the helper's definitions without starting the MCP server.
        try (String(source[..<server.lowerBound]) + #"""

        func entry(_ name: String, _ scope: String, mcp: Bool = true) -> [String: Any] {
            ["name": name, "scope": scope, "mcp": mcp, "description": "Test", "inputSchema": schema()]
        }
        func published(_ list: [[String: Any]], scopes: [[String: String]] = [["name": "sample:read"]]) throws -> [String] {
            let data = try JSONSerialization.data(withJSONObject: ["scopes": scopes, "tools": list])
            return overlayTools(data, after: tools).compactMap { $0["name"] as? String }
        }
        let valid = entry("sample_status", "sample:read")
        let names = try published([valid, entry("sample_api", "read", mcp: false), entry("browser_sample", "never")])
        precondition(names == ["sample_status", "browser_sample"], "Valid overlay tools should be published")
        for invalid in [entry("sample_wrong_scope", "missing"), entry("browser_sample", "pane"),
                        entry("sample_token", "read", mcp: false), entry("pane_wake", "pane:wake"), valid] {
            let names = try published([valid, invalid])
            precondition(names.isEmpty, "An invalid tool should reject the whole overlay: \(invalid)")
        }
        let duplicateScope = try published([entry("sample_status", "read")], scopes: [["name": "read"]])
        precondition(duplicateScope.isEmpty, "A duplicate scope should reject the whole overlay")
        """#).write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        process.arguments = ["-module-cache-path", folder.path, script.path]
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: diagnostics, as: UTF8.self))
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

    func testOverlayRejectsInvalidEntriesEvenWhenTheyAreAPIOnly() throws {
        let embedded = Data(FloatAPIToolsData.json.utf8)
        let valid = tool("x_status", "read")
        let invalid: [[String: Any]] = [
            tool("pane_wake", "pane:wake"),
            tool("x_status", "read"),
            tool("x_unknown_scope", "unknown"),
            tool("browser_peek", "pane"),
            tool("x_token_peek", "read"),
            tool("Invalid", "read"),
            ["name": "x_incomplete", "description": "d", "scope": "read"],
        ]
        for spec in invalid {
            let hidden = spec.merging(["mcp": false]) { _, new in new }
            XCTAssertThrowsError(try FloatAPIRegistry.load(base: embedded, overlay: try overlay([valid, hidden])),
                                 "\(spec)")
        }
        let invalidScopes: [[String: Any]] = [["name": "pane"], ["name": "never"], ["name": "Invalid"],
                                              ["name": "accounts", "danger": false]]
        for scope in invalidScopes {
            XCTAssertThrowsError(try FloatAPIRegistry.load(base: embedded, overlay: try overlay([valid], scopes: [scope])),
                                 "\(scope)")
        }
    }

    func testOverlayRejectsMalformedScopeRows() throws {
        let embedded = Data(FloatAPIToolsData.json.utf8)
        let tools = [tool("x_status", "read")]
        let omitted = try JSONSerialization.data(withJSONObject: ["tools": tools])
        XCTAssertNotNil(try FloatAPIRegistry.load(base: embedded, overlay: omitted).tool(named: "x_status"))
        let malformed: [Any] = [NSNull(), ["name": "x:private"], [["name": "x:private"], "invalid"]]
        for scopes in malformed {
            let overlay = try JSONSerialization.data(withJSONObject: ["scopes": scopes, "tools": tools])
            XCTAssertThrowsError(try FloatAPIRegistry.load(base: embedded, overlay: overlay)) {
                XCTAssertEqual($0 as? FloatAPIRegistry.LoadError, .malformed("scopes"))
            }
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
