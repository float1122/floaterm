// Generator for everything derived from float/api/tools.json (run through float/api/generate.sh).
//
//   generate.sh          rewrite the derived files
//   generate.sh --check  exit 1 (and name the files) when a derived file is out of date
//
// Derived files:
//   float/mcp/main.swift                                    the MCP helper's tool table (base only, never the overlay)
//   macos/Sources/Features/Float/FloatAPIToolsData.swift    the base file embedded in the app
//   docs/floaterm/api/openapi.json                          the public OpenAPI export (base only, never the overlay)
//
// float/api/tools.private.json (optional, private builds only) adds tools and scopes. It never reaches a tracked
// derived file; the app and the MCP helper read it from the app's Resources at launch.
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
guard let rootPath = arguments.first else {
    FileHandle.standardError.write(Data("usage: generator <repo root> [--check]\n".utf8))
    exit(2)
}
let check = arguments.contains("--check")
let root = URL(fileURLWithPath: rootPath, isDirectory: true)

func path(_ relative: String) -> URL { root.appendingPathComponent(relative) }

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

guard let base = FileManager.default.contents(atPath: path("float/api/tools.json").path) else { fail("float/api/tools.json not found") }
let overlay = FileManager.default.contents(atPath: path("float/api/tools.private.json").path)

let registry: FloatAPIRegistry
do {
    registry = try FloatAPIRegistry.load(base: base, overlay: overlay)
} catch {
    fail("\(error)")
}

let mainURL = path("float/mcp/main.swift")
guard let mainSource = try? String(contentsOf: mainURL, encoding: .utf8) else { fail("float/mcp/main.swift not found") }
guard let newMain = FloatAPIRegistry.replacingTable(in: mainSource, with: FloatAPIRegistry.swiftTable(registry.publicOnly.mcpTools)) else {
    fail("float/mcp/main.swift has no \(FloatAPIRegistry.beginMarker) … \(FloatAPIRegistry.endMarker) block")
}

let outputs: [(String, String)] = [
    ("float/mcp/main.swift", newMain),
    ("macos/Sources/Features/Float/FloatAPIToolsData.swift", FloatAPIRegistry.embeddedSource(json: String(decoding: base, as: UTF8.self))),
    ("docs/floaterm/api/openapi.json", FloatAPIRegistry.jsonText(registry.publicOnly.openAPI())),
]

var stale: [String] = []
for (relative, text) in outputs {
    let url = path(relative)
    let current = try? String(contentsOf: url, encoding: .utf8)
    guard current != text else { continue }
    stale.append(relative)
    if !check {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try text.write(to: url, atomically: true, encoding: .utf8) } catch { fail("could not write \(relative): \(error)") }
    }
}

if check {
    guard stale.isEmpty else {
        fail("out of date with float/api/tools.json (run float/api/generate.sh): " + stale.joined(separator: ", "))
    }
    print("float/api: derived files are up to date")
} else {
    print(stale.isEmpty ? "float/api: nothing to change" : "float/api: wrote " + stale.joined(separator: ", "))
}
