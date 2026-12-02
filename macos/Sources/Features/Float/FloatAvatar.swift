import Foundation

/// The controller's avatar generations: `~/.config/floaterm/avatars/gen-N.json` (folder 700, files 600).
/// Each new model that runs the controller draws itself once (FloatAvatarShape) and appends a generation;
/// older generations stay for reference. Nothing here draws a first generation on its own.
struct FloatAvatarGeneration: Equatable {
    var gen: Int
    var modelID: String
    var createdAt: Date
    var note: String
    var drawing: FloatAvatarShape.Drawing
    /// The controller's practice stage (1-5) when this generation was drawn; nil for older generations.
    var stage: Int? = nil
    /// Practice record ids this generation drew on (at most `FloatAvatarStore.maxPracticeRefs`).
    var practiceRefs: [String] = []

    func json(includeShape: Bool = true) -> [String: Any] {
        var out: [String: Any] = ["gen": gen, "modelID": modelID, "createdAt": FloatMobileProtocol.timestamp(createdAt), "note": note,
                                  "summary": FloatAvatarShape.summary(drawing)]
        out["shape"] = includeShape ? FloatAvatarShape.json(drawing) : NSNull()
        if let stage { out["stage"] = stage }
        if !practiceRefs.isEmpty { out["practiceRefs"] = practiceRefs }
        return out
    }
}

struct FloatAvatarStore {
    static let maxNote = 500
    static let maxModelID = 100
    static let maxPracticeRefs = 10
    static var defaultDirectory: URL { FloatPeerPaths.configDirectory.appendingPathComponent("avatars", isDirectory: true) }

    let directory: URL
    var now: () -> Date = { Date() }

    init(directory: URL = Self.defaultDirectory, now: @escaping () -> Date = { Date() }) {
        self.directory = directory
        self.now = now
    }

    static func isValidModelID(_ id: String) -> Bool {
        guard (1...maxModelID).contains(id.count) else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "._:@/[]-".unicodeScalars.contains(scalar))
        }
    }

    /// `stage` (nil or 1...5) and `practiceRefs` (nil or at most 10 practice record ids), checked.
    static func practiceFields(stage: Any?, refs: Any?) -> Result<(Int?, [String]), FloatAvatarShape.Problem> {
        var outStage: Int?
        if let stage, !(stage is NSNull) {
            guard let number = stage as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue == Double(number.intValue),
                  (1...FloatPracticeRules.stageNames.count).contains(number.intValue) else {
                return .failure(.init("stage: 1-\(FloatPracticeRules.stageNames.count)"))
            }
            outStage = number.intValue
        }
        var outRefs: [String] = []
        if let refs, !(refs is NSNull) {
            guard let list = refs as? [Any], list.count <= maxPracticeRefs,
                  let ids = list as? [String], ids.allSatisfy(FloatPracticeRules.isValidID), Set(ids).count == ids.count else {
                return .failure(.init("practiceRefs: at most \(maxPracticeRefs) distinct practice record ids (p + 12 hex)"))
            }
            outRefs = ids
        }
        return .success((outStage, outRefs))
    }

    static func isValidNote(_ note: String) -> Bool {
        note.count <= maxNote && !note.unicodeScalars.contains { $0 != "\n" && CharacterSet.controlCharacters.contains($0) }
    }

    /// Every valid generation, oldest first. Files that fail the strict check are skipped, never drawn.
    func list() -> [FloatAvatarGeneration] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.compactMap(Self.number(fileName:)).sorted().compactMap(load)
    }

    var latest: FloatAvatarGeneration? { list().last }

    func load(_ gen: Int) -> FloatAvatarGeneration? {
        let url = file(gen)
        guard let data = try? Data(contentsOf: url), data.count <= FloatAvatarShape.maxBytes + 4096,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(object.keys).isSubset(of: ["gen", "modelID", "createdAt", "note", "shape", "stage", "practiceRefs"]),
              (object["gen"] as? NSNumber)?.intValue == gen,
              let modelID = object["modelID"] as? String, Self.isValidModelID(modelID),
              let note = object["note"] as? String, Self.isValidNote(note),
              let created = (object["createdAt"] as? String).flatMap(Self.date),
              let shape = object["shape"], case .success(let drawing) = FloatAvatarShape.validate(object: shape),
              case .success(let practice) = Self.practiceFields(stage: object["stage"], refs: object["practiceRefs"]) else { return nil }
        return FloatAvatarGeneration(gen: gen, modelID: modelID, createdAt: created, note: note, drawing: drawing,
                                     stage: practice.0, practiceRefs: practice.1)
    }

    /// Validates and appends the next generation.
    func save(modelID: String, note: String, shape: Any, stage: Any? = nil,
              practiceRefs: Any? = nil) -> Result<FloatAvatarGeneration, FloatAvatarShape.Problem> {
        guard Self.isValidModelID(modelID) else { return .failure(.init("modelID: 1-\(Self.maxModelID) letters, digits or ._:@/[]-")) }
        guard Self.isValidNote(note) else { return .failure(.init("note: at most \(Self.maxNote) characters, no control characters")) }
        let practice: (Int?, [String])
        switch Self.practiceFields(stage: stage, refs: practiceRefs) {
        case .failure(let problem): return .failure(problem)
        case .success(let fields): practice = fields
        }
        let parsed: Result<FloatAvatarShape.Drawing, FloatAvatarShape.Problem>
        if let text = shape as? String {
            parsed = FloatAvatarShape.validate(data: Data(text.utf8))
        } else {
            parsed = FloatAvatarShape.validate(object: shape)
        }
        guard case .success(let drawing) = parsed else {
            if case .failure(let problem) = parsed { return .failure(problem) }
            return .failure(.init("shape is not valid"))
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let gen = (names.compactMap(Self.number(fileName:)).max() ?? 0) + 1
        let generation = FloatAvatarGeneration(gen: gen, modelID: modelID, createdAt: now(), note: note, drawing: drawing,
                                               stage: practice.0, practiceRefs: practice.1)
        var object = generation.json()
        object["summary"] = nil
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return .failure(.init("could not encode")) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            chmod(directory.path, 0o700)
            let url = file(gen)
            // A new file only: an existing generation is never overwritten.
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                  let handle = try? FileHandle(forWritingTo: url) else { return .failure(.init("could not write the generation")) }
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            chmod(url.path, 0o600)
        } catch {
            return .failure(.init("could not write the generation"))
        }
        return .success(generation)
    }

    func file(_ gen: Int) -> URL { directory.appendingPathComponent("gen-\(gen).json") }

    static func number(fileName: String) -> Int? {
        guard fileName.hasPrefix("gen-"), fileName.hasSuffix(".json") else { return nil }
        let digits = fileName.dropFirst(4).dropLast(5)
        guard !digits.isEmpty, digits.count <= 6, digits.allSatisfy({ ("0"..."9").contains($0) }), let n = Int(digits), n >= 1 else { return nil }
        return n
    }

    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    // MARK: Session-start hint

    /// Two lines the memory hook's SessionStart reads (FloatMemoryBridge): the controller pane id and the
    /// latest generation's model id (empty when there is none). The hook tells the controller to draw a
    /// new generation when its model differs.
    static var hintFile: URL { FloatPaths.supportDirectory.appendingPathComponent("avatar-hint") }

    /// A third line names the controller's practice stage when it is above the latest generation's stage.
    static func hintText(controllerPaneID: String?, latestModelID: String?, practiceStage: (stage: Int, name: String)? = nil) -> String {
        (controllerPaneID ?? "") + "\n" + (latestModelID ?? "") + "\n" + (practiceStage.map { "\($0.stage) \($0.name)\n" } ?? "")
    }

    static func refreshHint(store: FloatAvatarStore = FloatAvatarStore(), controllerPaneID: String? = FloatController.paneID,
                            practice: ((Int?) -> (stage: Int, name: String)?)? = nil, to url: URL = hintFile) {
        let latest = store.latest
        let pending = (practice ?? { FloatTerm.isUnitTestHost ? nil : FloatPracticeHint.live(latestAvatarStage: $0) })(latest?.stage)
        let text = hintText(controllerPaneID: controllerPaneID, latestModelID: latest?.modelID, practiceStage: pending)
        try? FloatPeerFiles.writePrivate(Data(text.utf8), to: url)
    }
}

/// avatar_save / avatar_list / avatar_get for the pane's Claude (floatterm-mcp).
enum FloatAvatarTools {
    static let names: Set<String> = ["avatar_save", "avatar_list", "avatar_get"]

    static func handles(_ tool: String) -> Bool { names.contains(tool) }

    /// Pure apart from the store's files.
    static func reply(tool: String, args: [String: Any], isController: Bool,
                      store: FloatAvatarStore) -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        switch tool {
        case "avatar_save":
            guard isController else { return .failure(.init(message: "avatar_save 는 컨트롤러 패널만 쓸 수 있어")) }
            guard let modelID = args["modelID"] as? String, let shape = args["shape"] else {
                return .failure(.init(message: "modelID 와 shape 가 필요해"))
            }
            switch store.save(modelID: modelID, note: args["note"] as? String ?? "", shape: shape,
                              stage: args["stage"], practiceRefs: args["practiceRefs"]) {
            case .success(let generation):
                return .success(.init(text: "저장했어: gen \(generation.gen) (\(generation.modelID), 요소 \(generation.drawing.elements.count)개)"))
            case .failure(let problem):
                return .failure(.init(message: "거부됐어: " + problem.message))
            }
        case "avatar_list":
            let rows = store.list().map { $0.json(includeShape: false) }
            return .success(.init(text: text(["generations": rows])))
        case "avatar_get":
            guard let gen = (args["gen"] as? NSNumber)?.intValue ?? store.latest?.gen else { return .success(.init(text: "아직 아바타가 없어")) }
            guard let generation = store.load(gen) else { return .failure(.init(message: "gen \(gen) 이 없어 (또는 검사에서 거부됐어)")) }
            return .success(.init(text: text(generation.json())))
        default:
            return .failure(.init(message: "알 수 없는 도구: \(tool)"))
        }
    }

    static func run(tool: String, callerPaneID: String, args: [String: Any], completion: @escaping FloatBrowserControl.Completion) {
        let store = FloatAvatarStore()
        let result = reply(tool: tool, args: args, isController: FloatController.isController(callerPaneID), store: store)
        if tool == "avatar_save", case .success = result { FloatAvatarStore.refreshHint(store: store) }
        completion(result)
    }

    private static func text(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
