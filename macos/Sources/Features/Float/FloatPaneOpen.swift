import AppKit
import Darwin
import Foundation

/// Pure argument rules for pane_open and preset_create (unit-tested).
/// A new pane is described like a preset: name, folder, login and command.
enum FloatPaneOpenRules {
    static let defaultCommand = "claude"
    static let maxNameLength = 100
    static let maxCommandLength = 1000

    struct Refusal: Error, Equatable {
        let message: String
    }

    struct OpenRequest: Equatable {
        let preset: FloatPreset
        let target: FloatControllerLaunchTarget
        let savePreset: Bool
        var engineArgv: [String]? = nil
    }

    /// What the rules read from the app. Injected so the rules stay pure.
    struct Environment {
        var presets: [FloatPreset]
        var profileExists: (String) -> Bool
        var isDirectory: (String) -> Bool
        var home: String = NSHomeDirectory()
        var loadEngines: () throws -> [FloatAltEngine.Engine] = { [] }
        var confirmEngines: ([FloatAltEngine.Engine]) throws -> Void = { _ in
            throw FloatAltEngine.ConfigError.unconfirmed
        }
        var realDirectory: (String) -> String? = FloatPaneOpenRules.realDirectory
    }

    /// pane_open: folder and profileID are required; name defaults to the folder name, command to `claude`.
    /// With savePreset the name must not be taken by a stored preset.
    static func parseOpen(_ args: [String: Any], _ env: Environment) -> Result<OpenRequest, Refusal> {
        guard let target = FloatControllerLaunchTarget.parse(args["target"]) else {
            return .failure(.init(message: "target 은 tab, window, split_right, split_down 중 하나야"))
        }
        guard let savePreset = flag(args["savePreset"]) else {
            return .failure(.init(message: "savePreset 은 true 또는 false 야"))
        }
        if usesEngine(args) {
            if savePreset || (args["command"] != nil && !(args["command"] is NSNull)) {
                return .failure(.init(message: "engine_conflicts_with_command"))
            }
            guard let name = args["engine"] as? String else { return .failure(.init(message: "unknown_engine")) }
            return engineRequest(name: name, args: args, target: target, env: env)
        }
        let preset: FloatPreset
        switch spec(args, env, nameRequired: false) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let built): preset = built
        }
        if savePreset, let refusal = duplicate(preset.name, in: env.presets) { return .failure(refusal) }
        return .success(.init(preset: preset, target: target, savePreset: savePreset))
    }

    static func usesEngine(_ args: [String: Any]) -> Bool {
        guard let value = args["engine"] else { return false }
        return !(value is NSNull)
    }

    private static func engineRequest(name: String, args: [String: Any], target: FloatControllerLaunchTarget,
                                      env: Environment) -> Result<OpenRequest, Refusal> {
        do {
            let engines = try env.loadEngines()
            let matches = engines.filter { $0.enabled && $0.name.utf8.elementsEqual(name.utf8) }
            guard matches.count == 1, let engine = matches.first else {
                return .failure(.init(message: "unknown_engine"))
            }
            guard let argv = engine.attachArgv else { return .failure(.init(message: "engine_has_no_attach")) }
            guard let raw = text(args["folder"]), !raw.isEmpty else {
                return .failure(.init(message: "folder 가 필요해 (절대 경로 또는 ~/...)"))
            }
            guard !FloatPaneResume.hasControlCharacters(raw), let absolute = absoluteFolder(raw, home: env.home),
                  let folder = env.realDirectory(absolute) else {
                return .failure(.init(message: "folder 는 존재하는 절대 경로 또는 ~/... 로 줘"))
            }
            // As with a regular pane_open, callers supply a known profile ID. The custom launcher isolates it.
            let profileID = try profile(args, env).get()
            try env.confirmEngines(engines)
            let rendered = try FloatAltEngine.renderArgv(argv, folder: folder)
            // A caller-controlled folder may supply arguments, never select the executable.
            guard let executable = rendered.first, let configured = argv.first,
                  executable.utf8.elementsEqual(configured.utf8) else {
                throw FloatAltEngine.ConfigError.invalidExecutable
            }
            let command = FloatClientAdapters.LaunchAdapter.render(executable: executable, arguments: Array(rendered.dropFirst()))
            let preset = FloatPreset(name: engine.name, command: command, folder: folder, profileID: profileID, client: .custom)
            return .success(.init(preset: preset, target: target, savePreset: false, engineArgv: rendered))
        } catch let refusal as Refusal {
            return .failure(refusal)
        } catch {
            return .failure(.init(message: (error as? FloatAltEngine.ConfigError)?.localizedDescription
                                  ?? "alt_engine_invalid_config"))
        }
    }

    /// preset_create: name, folder and profileID are required; command defaults to `claude`. Names must be new.
    static func parseCreate(_ args: [String: Any], _ env: Environment) -> Result<FloatPreset, Refusal> {
        switch spec(args, env, nameRequired: true) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let preset):
            if let refusal = duplicate(preset.name, in: env.presets) { return .failure(refusal) }
            return .success(preset)
        }
    }

    /// The folder as stored in a preset: `~` expanded, standardized, then written `~/...` inside home.
    /// nil when it is not an absolute path.
    static func normalizedFolder(_ raw: String, home: String) -> String? {
        guard let expanded = absoluteFolder(raw, home: home) else { return nil }
        return FloatSessionPreset.tildePath((expanded as NSString).standardizingPath, home: home)
    }

    static func absoluteFolder(_ raw: String, home: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded: String
        if trimmed == "~" {
            expanded = home
        } else if trimmed.hasPrefix("~/") {
            expanded = home + trimmed.dropFirst(1)
        } else {
            expanded = trimmed
        }
        return expanded.hasPrefix("/") ? expanded : nil
    }

    static func realDirectory(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        var info = stat()
        guard stat(resolved, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return String(validatingCString: resolved)
    }

    // MARK: Private

    private static func spec(_ args: [String: Any], _ env: Environment, nameRequired: Bool) -> Result<FloatPreset, Refusal> {
        // Folder
        guard let rawFolder = text(args["folder"]), !rawFolder.isEmpty else {
            return .failure(.init(message: "folder 가 필요해 (절대 경로 또는 ~/...)"))
        }
        guard !FloatPaneResume.hasControlCharacters(rawFolder) else {
            return .failure(.init(message: "folder 에 제어 문자나 보이지 않는 문자가 있어"))
        }
        guard let folder = normalizedFolder(rawFolder, home: env.home) else {
            return .failure(.init(message: "folder 는 절대 경로나 ~/... 로 줘"))
        }
        let resolved = folder == "~" ? env.home : (folder.hasPrefix("~/") ? env.home + folder.dropFirst(1) : folder)
        guard env.isDirectory(resolved) else {
            return .failure(.init(message: "그 폴더가 없어: \(folder)"))
        }

        // Login
        let profileID: String
        switch profile(args, env) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let id): profileID = id
        }

        // Command
        if args["command"] != nil, !(args["command"] is NSNull), text(args["command"]) == nil {
            return .failure(.init(message: "command 는 문자열이야"))
        }
        let rawCommand = text(args["command"]) ?? ""
        guard rawCommand.unicodeScalars.count <= maxCommandLength else {
            return .failure(.init(message: "command 는 \(maxCommandLength)자 이하야"))
        }
        let command: String
        switch FloatPaneOpenCommand.validate(rawCommand.isEmpty ? defaultCommand : rawCommand) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let checked): command = checked
        }

        // Name
        if args["name"] != nil, !(args["name"] is NSNull), text(args["name"]) == nil {
            return .failure(.init(message: "name 은 문자열이야"))
        }
        let rawName = text(args["name"]) ?? ""
        if nameRequired, rawName.isEmpty {
            return .failure(.init(message: "name 이 필요해"))
        }
        let name = rawName.isEmpty ? FloatSessionPreset.folderName(folder) : rawName
        guard !FloatPaneResume.hasControlCharacters(name) else {
            return .failure(.init(message: "name 에 제어 문자나 보이지 않는 문자가 있어"))
        }
        guard name.count <= maxNameLength else {
            return .failure(.init(message: "name 은 \(maxNameLength)자 이하야"))
        }

        return .success(FloatPreset(name: name, command: command, folder: folder, profileID: profileID))
    }

    private static func profile(_ args: [String: Any], _ env: Environment) -> Result<String, Refusal> {
        guard let profileID = text(args["profileID"]), !profileID.isEmpty else {
            return .failure(.init(message: "profileID 가 필요해 (panes_list·presets_list 의 profileID)"))
        }
        guard env.profileExists(profileID) else {
            return .failure(.init(message: "그 계정을 찾을 수 없어 (profileID 확인)"))
        }
        return .success(profileID)
    }

    private static func duplicate(_ name: String, in presets: [FloatPreset]) -> Refusal? {
        guard presets.contains(where: { $0.name == name }) else { return nil }
        return .init(message: "같은 이름의 프리셋 '\(name)' 이 이미 있어 (presets_list 확인, 다른 name 으로)")
    }

    /// A trimmed string, or nil when the value is missing or not a string.
    private static func text(_ value: Any?) -> String? {
        (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Missing or null means false; nil for a value that is not a boolean.
    private static func flag(_ value: Any?) -> Bool? {
        guard let value, !(value is NSNull) else { return false }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

/// Caller-supplied commands in pane_open and preset_create must be `claude` with allow-listed flags.
/// An MCP caller must never get a shell, so anything else (scripts, pipes, other programs) is refused;
/// such presets are made by a person in the app's preset manager. Pure rule, unit-tested.
enum FloatPaneOpenCommand {
    /// No mode that turns permission checks off (bypassPermissions, dontAsk). Without the flag Claude follows
    /// the profile's settings.json defaultMode, so panes opened here behave like the ones the owner opens.
    static let permissionModes: Set<String> = ["default", "acceptEdits", "plan"]
    static let allowedFlags = "--resume <uuid>, --continue, --model <영숫자·-·.>, --permission-mode <\(permissionModes.sorted().joined(separator: "|"))>"
    private static let otherCommands = "MCP 로는 claude 실행만 열 수 있어. 다른 명령(스크립트 등)은 사람이 앱의 프리셋 관리에서 만들어"

    /// The command normalized to single spaces, or why it is refused.
    static func validate(_ command: String) -> Result<String, FloatPaneOpenRules.Refusal> {
        // Letters, digits, '-', '.' and plain spaces only: no shell metacharacter, quote, glob, tilde,
        // escape, control or invisible character can reach the shell line.
        if let bad = command.unicodeScalars.first(where: { !isAllowed($0) }) {
            return refuse("command 에 셸 특수문자나 허용 안 된 문자가 있어 (U+\(String(bad.value, radix: 16, uppercase: true))). 영문·숫자·-·. 와 공백만 돼")
        }
        let words = FloatClaudeCommand.words(command)
        guard words.first == "claude" else { return refuse(otherCommands) }
        var seen = Set<String>()
        var index = 1
        while index < words.count {
            let flag = words[index]
            guard ["--resume", "--continue", "--model", "--permission-mode"].contains(flag) else {
                return refuse("허용 안 된 인자: \(flag) (허용: \(allowedFlags))")
            }
            guard seen.insert(flag).inserted else { return refuse("\(flag) 를 두 번 줬어") }
            if flag == "--continue" {
                index += 1
                continue
            }
            guard index + 1 < words.count, !words[index + 1].hasPrefix("-") else {
                return refuse("\(flag) 뒤에 값이 필요해")
            }
            let value = words[index + 1]
            switch flag {
            case "--resume":
                guard FloatPaneResume.sessionID(value) != nil else { return refuse("--resume 값은 세션 UUID 여야 해: \(value)") }
            case "--model":
                guard value.unicodeScalars.allSatisfy({ isAlphanumeric($0) || $0 == "-" || $0 == "." }) else {
                    return refuse("--model 값은 영문·숫자·-·. 만 돼: \(value)")
                }
            default:
                guard permissionModes.contains(value) else {
                    return refuse("--permission-mode 값은 \(permissionModes.sorted().joined(separator: ", ")) 중 하나야: \(value)")
                }
            }
            index += 2
        }
        guard !(seen.contains("--resume") && seen.contains("--continue")) else {
            return refuse("--resume 과 --continue 는 같이 못 써")
        }
        return .success(words.joined(separator: " "))
    }

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        isAlphanumeric(scalar) || scalar == "-" || scalar == "." || scalar == " "
    }

    /// ASCII only: other scripts' letters and digits are not needed in a claude line.
    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9": true
        default: false
        }
    }

    private static func refuse(_ message: String) -> Result<String, FloatPaneOpenRules.Refusal> {
        .failure(.init(message: message))
    }
}

/// Keeps a preset saved by pane_open (savePreset) on the session its pane runs: once Claude reports a session,
/// the preset's command becomes `claude ... --resume <sid>`, so preset_launch brings that session back.
/// Main thread only. Links live until the app quits.
enum FloatPaneOpenPresetLink {
    private static var links: [String: UUID] = [:]

    static func link(paneID: String, presetID: UUID) {
        links[paneID.uppercased()] = presetID
    }

    /// Pure rule (unit-tested): the preset with its command resuming the launch's session,
    /// or nil when nothing should change (no session yet, not a claude preset, already on it).
    static func followed(_ preset: FloatPreset, launch: FloatLaunch?) -> FloatPreset? {
        guard let launch, let session = FloatLayoutRules.resumeSessionID(in: launch.command),
              FloatClaudeCommand.isClaude(preset.command),
              FloatLayoutRules.resumeSessionID(in: preset.command) != session else { return nil }
        var updated = preset
        updated.command = FloatClaudeCommand.resuming(session, from: preset.command)
        return updated
    }

    /// Called by FloatSessionTracker after it records a pane's launch.
    static func follow(paneID: String, launch: FloatLaunch?, store: FloatPresetStore = .shared) {
        let key = paneID.uppercased()
        guard let presetID = links[key] else { return }
        guard let preset = store.presets.first(where: { $0.id == presetID }) else {
            links[key] = nil
            return
        }
        guard let updated = followed(preset, launch: launch) else { return }
        store.update(updated)
        FloatEvents.record("preset_session_followed", paneID: paneID, fields: [
            "preset": updated.name,
            "sessionID": FloatLayoutRules.resumeSessionID(in: updated.command) ?? "",
        ])
    }
}

/// Controller-only tools: open a new pane from scratch, create a preset, re-read presets.json.
/// Dispatched from FloatControllerTools.run after the controller check. Main thread only.
enum FloatPaneOpenTools {
    static let names: Set<String> = ["pane_open", "preset_create", "presets_reload"]

    static func run(tool: String, callerPaneID: String, args: [String: Any]) -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        switch tool {
        case "pane_open": return .success(.init(text: open(args, callerPaneID: callerPaneID)))
        case "preset_create": return .success(.init(text: create(args, callerPaneID: callerPaneID)))
        case "presets_reload": return .success(.init(text: reload(callerPaneID: callerPaneID)))
        default: return .failure(.init(message: "알 수 없는 컨트롤러 도구: \(tool)"))
        }
    }

    static func environment(store: FloatPresetStore = .shared) -> FloatPaneOpenRules.Environment {
        let profiles = FloatProfileStore.shared
        return .init(
            presets: store.presets,
            profileExists: { profiles.exactProfile(id: $0) != nil },
            isDirectory: { path in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
            },
            loadEngines: { try FloatAltEngine.loadChecked() },
            confirmEngines: { try FloatAltEngine.requireConfirmation($0) })
    }

    /// Opens the pane like preset_launch, then saves it as a preset when asked. Logs no command.
    static func open(_ args: [String: Any], callerPaneID: String) -> String {
        switch FloatPaneOpenRules.parseOpen(args, environment()) {
        case .failure(let refusal): return verdict("refused", refusal.message)
        case .success(let request): return open(request, callerPaneID: callerPaneID)
        }
    }

    static func open(_ request: FloatPaneOpenRules.OpenRequest, callerPaneID: String) -> String {
        let created = FloatPresetLauncher.launch(request.preset, target: request.target.launcherTarget,
                                                 transient: request.engineArgv != nil)
        let paneID = created?.id.uuidString
        if request.savePreset {
            FloatPresetStore.shared.add(request.preset)
            if let paneID { FloatPaneOpenPresetLink.link(paneID: paneID, presetID: request.preset.id) }
        }
        FloatEvents.record("controller_pane_open", paneID: callerPaneID, fields: [
            "name": request.preset.name, "target": request.target.rawValue,
            "profileID": orNull(request.preset.profileID), "savePreset": request.savePreset,
            "newPaneID": orNull(paneID),
        ])
        return FloatControllerTools.json([
            "status": paneID == nil ? "launched" : "opened",
            "paneID": orNull(paneID),
            "name": request.preset.name,
            "folder": request.preset.folder,
            "profileID": orNull(request.preset.profileID),
            "presetID": orNull(request.savePreset ? request.preset.id.uuidString : nil),
        ])
    }

    /// Adds a preset through the store's own save path (memory and presets.json together).
    static func create(_ args: [String: Any], callerPaneID: String) -> String {
        let store = FloatPresetStore.shared
        switch FloatPaneOpenRules.parseCreate(args, environment(store: store)) {
        case .failure(let refusal):
            return verdict("refused", refusal.message)
        case .success(let preset):
            store.add(preset)
            FloatEvents.record("controller_preset_create", paneID: callerPaneID, fields: [
                "preset": preset.name, "profileID": orNull(preset.profileID),
            ])
            return FloatControllerTools.json([
                "status": "created", "id": preset.id.uuidString, "name": preset.name,
                "command": preset.command, "folder": preset.folder, "profileID": orNull(preset.profileID),
            ])
        }
    }

    /// Re-reads presets.json. A missing or broken file leaves the presets as they were.
    static func reload(callerPaneID: String) -> String {
        do {
            let count = try FloatPresetStore.shared.reload()
            // Asks only if this launch has not asked yet.
            FloatPresetStore.shared.askAdoptionIfNeeded()
            FloatPresetStore.shared.notifyKeyMissingWhenAWindowExists()
            FloatEvents.record("controller_presets_reload", paneID: callerPaneID, fields: ["count": count])
            return FloatControllerTools.json(["status": "reloaded", "count": count])
        } catch {
            // Fixed text: the error's description can carry file paths.
            return verdict("refused", "presets.json 을 못 읽어서 그대로 뒀어 (파일이 없거나 형식이 맞지 않아)")
        }
    }

    private static func orNull(_ value: String?) -> Any {
        value.map { $0 as Any } ?? NSNull()
    }

    private static func verdict(_ status: String, _ reason: String) -> String {
        FloatControllerTools.json(["status": status, "reason": reason])
    }
}
