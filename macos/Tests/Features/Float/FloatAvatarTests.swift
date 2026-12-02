import Foundation
import Testing
@testable import Ghostty

/// Fake drawings only: no real generation is ever written outside a temp folder.
enum FakeAvatar {
    static let face: [String: Any] = [
        "v": 1, "viewBox": [0, 0, 64, 64],
        "background": ["linear": ["x1": 0, "y1": 0, "x2": 64, "y2": 64,
                                  "stops": [["offset": 0, "color": "#203040"], ["offset": 1, "color": "#405060"]]]],
        "elements": [
            ["type": "circle", "cx": 32, "cy": 32, "r": 24, "fill": "#FFCC88", "stroke": ["color": "#000000", "width": 2]],
            ["type": "ellipse", "cx": 24, "cy": 28, "rx": 3, "ry": 4, "fill": "#000000"],
            ["type": "roundrect", "x": 20, "y": 40, "w": 24, "h": 6, "r": 3, "fill": "#AA3344", "opacity": 0.8],
            ["type": "path", "d": [["M", 10, 10], ["L", 20, 10], ["Q", 25, 5, 30, 10], ["C", 35, 15, 40, 5, 45, 10], ["Z"]], "fill": "#FFFFFF80"],
        ],
    ]

    static func temp() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("avatar-test-\(UUID().uuidString)/avatars", isDirectory: true)
    }
}

struct FloatAvatarShapeTests {
    private func problem(_ object: Any) -> String? {
        if case .failure(let p) = FloatAvatarShape.validate(object: object) { return p.message }
        return nil
    }

    @Test func aValidDrawingRoundTripsThroughItsCanonicalJSON() throws {
        let drawing = try FloatAvatarShape.validate(object: FakeAvatar.face).get()
        #expect(drawing.elements.count == 4)
        let again = try FloatAvatarShape.validate(object: FloatAvatarShape.json(drawing)).get()
        #expect(again == drawing)
        let summary = FloatAvatarShape.summary(drawing)
        #expect(summary["elements"] as? Int == 4)
        #expect(summary["pathCommands"] as? Int == 5)
    }

    @Test func unknownKeysWrongTypesAndBadCommandsAreRefused() {
        var extra = FakeAvatar.face; extra["script"] = "x"
        #expect(problem(extra)?.contains("unknown key") == true)
        var badElement = FakeAvatar.face
        badElement["elements"] = [["type": "circle", "cx": 1, "cy": 1, "r": 1, "onclick": "x"]]
        #expect(problem(badElement)?.contains("unknown key") == true)
        var boolNumber = FakeAvatar.face
        boolNumber["elements"] = [["type": "circle", "cx": true, "cy": 1, "r": 1]]
        #expect(problem(boolNumber)?.contains("numbers only") == true)
        var arc = FakeAvatar.face
        arc["elements"] = [["type": "path", "d": [["M", 1, 1], ["A", 1, 1, 0, 0, 1, 2, 2]]]]
        #expect(problem(arc) != nil)
        var noMove = FakeAvatar.face
        noMove["elements"] = [["type": "path", "d": [["L", 1, 1]]]]
        #expect(problem(noMove)?.contains("start with M") == true)
        var image = FakeAvatar.face
        image["elements"] = [["type": "image", "href": "https://example.invalid/x.png"]]
        #expect(problem(image) != nil)
        var color = FakeAvatar.face
        color["elements"] = [["type": "circle", "cx": 1, "cy": 1, "r": 1, "fill": "url(#x)"]]
        #expect(problem(color)?.contains("color") == true)
        var version = FakeAvatar.face; version["v"] = 2
        #expect(problem(version) != nil)
        var box = FakeAvatar.face; box["viewBox"] = [0, 0, 4096, 64]
        #expect(problem(box) != nil)
    }

    @Test func limitsOnElementsBytesAndStops() {
        var many = FakeAvatar.face
        many["elements"] = Array(repeating: ["type": "circle", "cx": 1, "cy": 1, "r": 1] as [String: Any], count: FloatAvatarShape.maxElements + 1)
        #expect(problem(many)?.contains("at most") == true)
        var long = FakeAvatar.face
        long["elements"] = [["type": "path", "d": [["M", 0, 0]] + Array(repeating: ["L", 1, 1] as [Any], count: FloatAvatarShape.maxPathCommands)]]
        #expect(problem(long) != nil)
        let big = Data(repeating: 0x20, count: FloatAvatarShape.maxBytes + 1)
        if case .success = FloatAvatarShape.validate(data: big) { Issue.record("over-size data passed") }
        var stops = FakeAvatar.face
        stops["background"] = ["linear": ["x1": 0, "y1": 0, "x2": 1, "y2": 1, "stops": [["offset": 0, "color": "#000000"]]]]
        #expect(problem(stops)?.contains("stops") == true)
    }

    @Test func numbersAreClampedIntoTheViewBox() throws {
        var wild = FakeAvatar.face
        wild["elements"] = [["type": "circle", "cx": 1e9, "cy": -50, "r": 99999, "stroke": ["color": "#000000", "width": 1000], "opacity": 7]]
        let drawing = try FloatAvatarShape.validate(object: wild).get()
        let element = try #require(drawing.elements.first)
        guard case .circle(let cx, let cy, let r) = element.geometry else { Issue.record("not a circle"); return }
        #expect(cx == 64 && cy == 0 && r <= 64)
        #expect(element.stroke?.width == FloatAvatarShape.maxStrokeWidth)
        #expect(element.opacity == 1)
    }
}

struct FloatAvatarStoreTests {
    @Test func savesGenerationsInOrderWithPrivatePermissions() throws {
        let dir = FakeAvatar.temp()
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = FloatAvatarStore(directory: dir, now: { clock })
        #expect(store.list().isEmpty)
        let first = try store.save(modelID: "model-a", note: "첫 세대", shape: FakeAvatar.face).get()
        let second = try store.save(modelID: "model-b", note: "", shape: FakeAvatar.face).get()
        #expect(first.gen == 1 && second.gen == 2)
        #expect(store.list().map(\.modelID) == ["model-a", "model-b"])
        #expect(store.latest?.gen == 2)
        let dirMode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
        let fileMode = try FileManager.default.attributesOfItem(atPath: store.file(1).path)[.posixPermissions] as? Int
        #expect(dirMode == 0o700)
        #expect(fileMode == 0o600)
        let loaded = try #require(store.load(1))
        #expect(loaded.note == "첫 세대")
        #expect(loaded.createdAt == clock)
    }

    @Test func badInputIsRefusedAndNothingIsWritten() {
        let dir = FakeAvatar.temp()
        let store = FloatAvatarStore(directory: dir)
        if case .success = store.save(modelID: "bad id with spaces", note: "", shape: FakeAvatar.face) { Issue.record("bad model id saved") }
        if case .success = store.save(modelID: "m", note: "a\u{0007}b", shape: FakeAvatar.face) { Issue.record("control note saved") }
        if case .success = store.save(modelID: "m", note: "", shape: ["v": 1]) { Issue.record("bad shape saved") }
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func aTamperedFileIsSkippedOnLoad() throws {
        let dir = FakeAvatar.temp()
        let store = FloatAvatarStore(directory: dir)
        _ = try store.save(modelID: "model-a", note: "", shape: FakeAvatar.face).get()
        // A hand-edited generation with a forbidden element is not drawn.
        var object = try #require((try JSONSerialization.jsonObject(with: Data(contentsOf: store.file(1)))) as? [String: Any])
        object["shape"] = ["v": 1, "viewBox": [0, 0, 64, 64], "elements": [["type": "image", "href": "x"]]]
        let bad = try JSONSerialization.data(withJSONObject: object)
        FileManager.default.createFile(atPath: store.file(2).path, contents: bad)
        // A file whose gen field lies about its name is skipped too.
        var liar = try #require((try JSONSerialization.jsonObject(with: Data(contentsOf: store.file(1)))) as? [String: Any])
        liar["gen"] = 9
        FileManager.default.createFile(atPath: store.file(3).path, contents: try JSONSerialization.data(withJSONObject: liar))
        #expect(store.list().map(\.gen) == [1])
        #expect(store.load(2) == nil)
    }

    @Test func fileNamesOutsideThePatternAreIgnored() {
        #expect(FloatAvatarStore.number(fileName: "gen-3.json") == 3)
        #expect(FloatAvatarStore.number(fileName: "gen-0.json") == nil)
        #expect(FloatAvatarStore.number(fileName: "gen-x.json") == nil)
        #expect(FloatAvatarStore.number(fileName: "gen-3.json.bak") == nil)
        #expect(FloatAvatarStore.number(fileName: "gen-1234567.json") == nil)
    }

    @Test func hintNamesTheControllerAndTheLatestModel() throws {
        let dir = FakeAvatar.temp()
        let store = FloatAvatarStore(directory: dir)
        let hint = dir.deletingLastPathComponent().appendingPathComponent("avatar-hint")
        FloatAvatarStore.refreshHint(store: store, controllerPaneID: "PANE-1", to: hint)
        #expect(try String(contentsOf: hint, encoding: .utf8) == "PANE-1\n\n")
        _ = try store.save(modelID: "model-a", note: "", shape: FakeAvatar.face).get()
        FloatAvatarStore.refreshHint(store: store, controllerPaneID: "PANE-1", to: hint)
        #expect(try String(contentsOf: hint, encoding: .utf8) == "PANE-1\nmodel-a\n")
        let mode = try FileManager.default.attributesOfItem(atPath: hint.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }
}

struct FloatAvatarToolsTests {
    @Test func onlyTheControllerSaves() throws {
        let store = FloatAvatarStore(directory: FakeAvatar.temp())
        let args: [String: Any] = ["modelID": "model-a", "note": "n", "shape": FakeAvatar.face]
        if case .success = FloatAvatarTools.reply(tool: "avatar_save", args: args, isController: false, store: store) {
            Issue.record("a non-controller pane saved an avatar")
        }
        #expect(store.list().isEmpty)
        let saved = try FloatAvatarTools.reply(tool: "avatar_save", args: args, isController: true, store: store).get()
        #expect(saved.text.contains("gen 1"))
    }

    @Test func listAndGetReadAnyPane() throws {
        let store = FloatAvatarStore(directory: FakeAvatar.temp())
        #expect(try FloatAvatarTools.reply(tool: "avatar_get", args: [:], isController: false, store: store).get().text.contains("아직"))
        // A shape sent as a JSON string is accepted too.
        let text = String(decoding: try JSONSerialization.data(withJSONObject: FakeAvatar.face), as: UTF8.self)
        _ = try FloatAvatarTools.reply(tool: "avatar_save", args: ["modelID": "model-a", "shape": text], isController: true, store: store).get()
        let list = try FloatAvatarTools.reply(tool: "avatar_list", args: [:], isController: false, store: store).get().text
        #expect(list.contains("model-a"))
        #expect(!list.contains("\"elements\":[{"))
        let got = try FloatAvatarTools.reply(tool: "avatar_get", args: ["gen": 1], isController: false, store: store).get().text
        #expect(got.contains("\"shape\""))
        if case .success = FloatAvatarTools.reply(tool: "avatar_get", args: ["gen": 7], isController: false, store: store) {
            Issue.record("a missing generation came back")
        }
    }
}
