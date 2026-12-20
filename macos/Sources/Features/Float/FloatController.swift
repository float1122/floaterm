import AppKit
import CryptoKit
import Foundation

/// The controller pane: the one Claude session allowed to drive the other FloatTerm
/// panes through the controller tools. Persisted as UserDefaults "controllerPaneID".
///
/// Any process of the user can `defaults write` those keys, so they are never read live:
/// the designation is held in memory while the app runs, and at launch the stored pair counts
/// only when its MAC (keyed by a self-only Keychain secret) matches. A pane cannot make
/// itself the controller by editing the defaults.
enum FloatController {
    static let defaultsKey = "controllerPaneID"
    /// The controller's Claude session. Pane IDs change on every relaunch, so this is what finds the pane again.
    static let sessionDefaultsKey = "controllerSessionID"
    /// Hex HMAC-SHA256 over the pane and session IDs (FloatControllerStamp).
    static let stampDefaultsKey = "controllerStamp"
    static let notDesignated = "이 패널은 컨트롤러가 아니야. ⋯ 메뉴 ▸ 이 창을 컨트롤러로 지정을 먼저 해줘."

    private struct Designation { var pane: String?; var session: String? }
    private static let lock = NSLock()
    /// nil until first read; then the in-memory designation (never re-read from the defaults).
    private static var current: Designation?

    private static func read() -> Designation {
        lock.lock(); defer { lock.unlock() }
        if let current { return current }
        let loaded = FloatControllerStamp.load(UserDefaults.standard)
        current = loaded.map { Designation(pane: $0.pane, session: $0.session) } ?? Designation()
        return current!
    }

    private static func write(_ change: (inout Designation) -> Void) {
        lock.lock()
        var value = current ?? FloatControllerStamp.load(UserDefaults.standard).map { Designation(pane: $0.pane, session: $0.session) } ?? Designation()
        change(&value)
        current = value
        lock.unlock()
        FloatControllerStamp.save(pane: value.pane, session: value.session, to: UserDefaults.standard)
    }

    static var paneID: String? { read().pane }

    /// Canonical lowercase session ID of the controller's Claude, when known.
    static var sessionID: String? { read().session }

    /// Designates `id` as controller, or clears the designation when `id` already is.
    static func toggle(paneID id: String) {
        if isController(id) {
            clear()
        } else {
            designate(paneID: id, sessionID: FloatUsageMonitor.shared.byPane[id]?.sessionID.flatMap(FloatPaneResume.sessionID))
        }
    }

    /// Makes `id` the controller, remembering the Claude session it runs (nil = none known yet).
    static func designate(paneID id: String, sessionID session: String?) {
        write { $0.pane = id.isEmpty ? nil : id; $0.session = session.flatMap { $0.isEmpty ? nil : $0 } }
        if !FloatTerm.isUnitTestHost { FloatAvatarStore.refreshHint(controllerPaneID: id) }
    }

    static func clear() {
        write { $0 = Designation() }
        if !FloatTerm.isUnitTestHost { FloatAvatarStore.refreshHint(controllerPaneID: nil) }
    }

    /// Stores the controller's session ID; nil removes it.
    static func storeSessionID(_ session: String?) {
        write { $0.session = session.flatMap { $0.isEmpty ? nil : $0 } }
    }

    static func isController(_ id: String) -> Bool {
        isAuthorized(caller: id, controller: paneID)
    }

    /// Pure rule (unit-tested): only the designated controller pane may use the controller tools.
    static func isAuthorized(caller: String, controller: String?) -> Bool {
        guard let controller, !caller.isEmpty else { return false }
        return caller.caseInsensitiveCompare(controller) == .orderedSame
    }
}

/// Pure gates for pane_send_text. A nudge is typed into a shell prompt and executed on Enter,
/// so it may only go where Claude is provably waiting for input right now.
enum FloatNudgeGate {
    static let maxLength = 500

    static func allows(_ phase: FloatPaneState.Phase?) -> Bool {
        phase == .done || phase == .idle
    }

    /// nil when the pane may take input now; otherwise the reason in Korean.
    /// `claudeStartedAt` is the start of the pane's live top-level Claude process (nil when none runs).
    /// The hook state must be idle/done and written after that process started, so a state file
    /// left by an earlier session never licenses a send.
    static func refusal(state: FloatPaneState?, claudeStartedAt: Date?, subagents: Int, backgroundBusy: Bool) -> String? {
        guard let claudeStartedAt else { return "이 패널에서 Claude가 지금 안 돌고 있어서 안 보냈어" }
        guard let state else { return "Claude 상태를 아직 못 읽어서 안 보냈어" }
        guard state.phase != .off else {
            return "Claude 프로세스는 떠 있는데 상태가 off 야 (아직 시작 중이거나 상태 기록이 끊겼어). 잠시 뒤 다시 해 봐"
        }
        guard allows(state.phase) else {
            return "Claude가 아직 작업 중이거나 답을 기다리는 중이라 안 보냈어 (state: \(state.phase.rawValue))"
        }
        // The hook writes whole seconds (`date +%s`), so compare at that precision: a record written
        // after this Claude started never has a second before the start's second.
        guard writtenAfter(state.at, claudeStartedAt) else {
            return "상태 기록이 이 Claude 실행보다 오래돼서 (이전 세션 것일 수 있어) 안 보냈어"
        }
        guard subagents == 0 else { return "서브에이전트가 돌고 있어서 안 보냈어" }
        guard !backgroundBusy else { return "백그라운드 작업이 돌고 있어서 안 보냈어" }
        return nil
    }

    /// Whether background shells hold this input back. A message (pane_send_text, schedule, to-do, phone)
    /// waits only for Claude itself: a Monitor or run_in_background shell can live for the whole session,
    /// so counting it refused those forever. Restart and resume nudges still wait for them.
    /// `probe` (the process scan) runs only when the shells count.
    static func backgroundBusy(ignoreBackgroundShells: Bool, probe: () -> Bool) -> Bool {
        ignoreBackgroundShells ? false : probe()
    }

    /// nil when Claude's process group is the terminal's foreground job; otherwise the reason in Korean.
    /// Typed text goes to the foreground job: a stopped Claude (Ctrl-Z) leaves the login shell there, which
    /// would run the text as a command, and a prompt that took the terminal would eat it. Unreadable refuses.
    static func foregroundRefusal(claudeGroup: Int32?, terminalForeground: Int32?) -> String? {
        guard let claudeGroup, let terminalForeground, claudeGroup > 0 else {
            return "Claude가 터미널 앞에 있는지 못 읽어서 안 보냈어"
        }
        guard claudeGroup == terminalForeground else {
            return "Claude가 터미널 앞에 없어서 안 보냈어 (멈췄거나 다른 프로그램이 터미널을 잡고 있어)"
        }
        return nil
    }

    static func foregroundRefusal(snapshot: FloatShellSnapshot?, claudeStart: Int64?, paneTTY: Int32?) -> String? {
        guard let snapshot, let claudeStart, snapshot.startTime == claudeStart,
              snapshot.controllingTTY.map({ $0 == paneTTY }) ?? true else {
            return foregroundRefusal(claudeGroup: nil, terminalForeground: nil)
        }
        return foregroundRefusal(claudeGroup: snapshot.processGroup, terminalForeground: snapshot.foregroundGroup)
    }

    /// True when a hook state stamped `stateAt` (whole seconds) was written at or after `moment`.
    static func writtenAfter(_ stateAt: Date, _ moment: Date) -> Bool {
        stateAt.timeIntervalSince1970 >= moment.timeIntervalSince1970.rounded(.down)
    }

    /// nil when the text may be sent; otherwise the reason in Korean.
    /// Plain printable text on one line only: no C0/C1 controls (ESC, CR, LF, TAB, CSI, ...),
    /// no zero-width or bidi controls. Ghostty only frames bracketed paste when the app enabled it,
    /// so the text itself must never carry control bytes.
    static func validate(_ text: String) -> String? {
        if text.allSatisfy({ $0 == " " }) { return "보낼 내용이 비어 있어" }
        if text.unicodeScalars.count > maxLength { return "\(maxLength)자를 넘으면 안 돼" }
        if hasUnsafe(text) {
            return "제어 문자, 줄바꿈, 보이지 않는 문자나 방향 제어 문자는 못 보내. 평문 한 줄만 보내줘"
        }
        if startsShellMode(text) {
            return "!로 시작하는 줄은 셸 명령으로 바로 돌아서 못 보내. 그 칸에 할 일을 글로 부탁해줘"
        }
        if carriesPeerText(text) {
            return "다른 플로텀이 보낸 메시지(peer)는 패널에 넣지 않아. 받은 요청은 할 일로만 남아 있어"
        }
        return nil
    }

    /// A line whose first visible character is `!` runs as a shell command in Claude Code / Codex
    /// (bash mode), skipping the tool-call permission checks and PreToolUse hooks. Typed text
    /// must stay a prompt, so it never starts that way (leading spaces included).
    static func startsShellMode(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first(where: { !CharacterSet.whitespaces.contains($0) }) else { return false }
        return first == "!" || first == "\u{FF01}"
    }

    /// Received peer text is untrusted: it never travels into a pane, even quoted by the controller.
    static func carriesPeerText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("<peer-message") || lower.contains("trust=\"untrusted\"") || text.contains("peer 메시지는 다른 플로텀이")
    }

    /// Scalars that can change terminal or shell behaviour or hide what is typed.
    static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F: true       // C0 (ESC, CR, LF, TAB, ^C ...), DEL, C1 (U+009B CSI ...)
        case 0x061C, 0x180E: true                 // Arabic letter mark, Mongolian vowel separator
        case 0x200B...0x200F: true                // zero-width space/joiners, LRM, RLM
        case 0x2028...0x202E: true                // line/paragraph separators, bidi embeddings and overrides (U+202A-202E)
        case 0x2060...0x206F: true                // word joiner, invisible operators, bidi isolates (U+2066-2069)
        case 0xFEFF, 0xFFF9...0xFFFB: true        // BOM, interlinear annotation marks
        case 0xE0000...0xE007F: true              // tag characters (invisible ASCII smuggling)
        default: FloatInvisibleScalars.contains(scalar)
        }
    }

    /// `isUnsafe` in context: U+FE0F right after an emoji base (❤️, ✔️) is the emoji look of a visible character
    /// and passes; every other variation selector, and U+FE0F anywhere else, stays unsafe.
    static func isUnsafe(_ scalar: Unicode.Scalar, after previous: Unicode.Scalar?) -> Bool {
        !FloatInvisibleScalars.isEmojiPresentation(scalar, after: previous) && isUnsafe(scalar)
    }

    /// True when any scalar of `text` is unsafe in context (see `isUnsafe(_:after:)`).
    static func hasUnsafe(_ text: String) -> Bool {
        FloatInvisibleScalars.withPrevious(text).contains { isUnsafe($0.scalar, after: $0.previous) }
    }
}

/// One list of scalars that render as nothing or hide data next to visible text: Hangul fillers, the braille
/// blank, the combining grapheme joiner, zero-width marks and variation selectors (which can also carry hidden
/// bytes after a visible character). Used by the pane input gate (FloatNudgeGate), the connected-app question
/// (FloatAPIOwnerAsk.hides), proxy decision cards and the peer text rule.
enum FloatInvisibleScalars {
    /// Fillers, blanks and joiners (variation selectors are separate, below).
    static let blanks: Set<UInt32> = [0x034F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180E, 0x2800, 0x3164, 0xFEFF, 0xFFA0,
                                      0x200B, 0x200C, 0x200D, 0x2060, 0x2061, 0x2062, 0x2063, 0x2064]

    /// U+FE00-FE0F and U+E0100-E01EF.
    static func isVariationSelector(_ value: UInt32) -> Bool {
        (0xFE00...0xFE0F).contains(value) || (0xE0100...0xE01EF).contains(value)
    }

    /// The scalar alone, without context: every variation selector counts (see `isEmojiPresentation`).
    static func contains(_ scalar: Unicode.Scalar) -> Bool {
        blanks.contains(scalar.value) || isVariationSelector(scalar.value)
    }

    /// A visible emoji a U+FE0F may follow: a non-ASCII scalar with the Unicode Emoji property. ASCII keycap
    /// bases (digits, # and *) never count, and neither does a variation selector or a blank.
    static func isEmojiBase(_ scalar: Unicode.Scalar?) -> Bool {
        guard let scalar, !scalar.isASCII, !contains(scalar) else { return false }
        return scalar.properties.isEmoji
    }

    /// True only for U+FE0F directly after an emoji base (❤️, ✔️): the one variation selector the callers let
    /// through. Standalone, after a letter, after another selector, or U+FE00-FE0E: false (still refused).
    static func isEmojiPresentation(_ scalar: Unicode.Scalar, after previous: Unicode.Scalar?) -> Bool {
        scalar.value == 0xFE0F && isEmojiBase(previous)
    }

    /// True when `text` carries a listed scalar in context (U+FE0F after an emoji base excepted).
    static func hidesIn(_ text: String) -> Bool {
        withPrevious(text).contains { contains($0.scalar) && !isEmojiPresentation($0.scalar, after: $0.previous) }
    }

    /// Each scalar of `text` with the scalar right before it (nil for the first).
    static func withPrevious(_ text: String) -> [(previous: Unicode.Scalar?, scalar: Unicode.Scalar)] {
        var previous: Unicode.Scalar?
        return text.unicodeScalars.map { scalar in
            defer { previous = scalar }
            return (previous, scalar)
        }
    }
}

/// Where a controller-launched preset opens. Parsed from the `target` argument of preset_launch.
enum FloatControllerLaunchTarget: String, Equatable {
    case tab
    case window
    case splitRight = "split_right"
    case splitDown = "split_down"

    /// A missing or null value means `tab`. Returns nil for anything else that is not a known target.
    static func parse(_ value: Any?) -> FloatControllerLaunchTarget? {
        guard let value, !(value is NSNull) else { return .tab }
        guard let text = value as? String else { return nil }
        return FloatControllerLaunchTarget(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    var launcherTarget: FloatPresetLauncher.Target {
        switch self {
        case .tab: .tab
        case .window: .window
        case .splitRight: .split(.right)
        case .splitDown: .split(.down)
        }
    }
}

/// Pure argument rules for preset_launch and the preset rows for presets_list.
enum FloatControllerPresets {
    struct LaunchRequest: Equatable {
        let preset: FloatPreset
        let target: FloatControllerLaunchTarget
    }

    /// Why a preset_launch request was refused. The message is shown to the controller as-is.
    struct Refusal: Error, Equatable {
        let message: String
    }

    /// Validates `preset` (id or exact name) and `target`, and resolves the preset.
    static func parseLaunch(_ args: [String: Any], presets: [FloatPreset]) -> Result<LaunchRequest, Refusal> {
        let key = (args["preset"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .failure(.init(message: "preset 이 필요해 (프리셋 id 또는 정확한 이름)")) }
        guard let target = FloatControllerLaunchTarget.parse(args["target"]) else {
            return .failure(.init(message: "target 은 tab, window, split_right, split_down 중 하나야"))
        }
        switch resolve(key, in: presets) {
        case .success(let preset):
            return .success(.init(preset: preset, target: target))
        case .failure(.notFound):
            return .failure(.init(message: "그 이름/id 의 프리셋이 없어 (presets_list 로 확인)"))
        case .failure(.ambiguous):
            return .failure(.init(message: "같은 이름의 프리셋이 여러 개라 id 로 지정해줘 (presets_list)"))
        }
    }

    enum ResolveFailure: Error, Equatable {
        case notFound
        case ambiguous
    }

    /// An id (case-insensitive UUID) wins; otherwise the name must match exactly and uniquely.
    static func resolve(_ key: String, in presets: [FloatPreset]) -> Result<FloatPreset, ResolveFailure> {
        if let byID = presets.first(where: { $0.id.uuidString.caseInsensitiveCompare(key) == .orderedSame }) {
            return .success(byID)
        }
        let named = presets.filter { $0.name == key }
        switch named.count {
        case 0: return .failure(.notFound)
        case 1: return .success(named[0])
        default: return .failure(.ambiguous)
        }
    }

    /// presets_list rows. `profile` maps a profile ID (nil = designated login) to its id and name.
    static func rows(_ presets: [FloatPreset], profile: (String?) -> FloatProfile) -> [[String: Any]] {
        presets.map { preset -> [String: Any] in
            let owner = profile(preset.profileID)
            return [
                "id": preset.id.uuidString,
                "name": preset.name,
                "command": preset.command,
                "folder": preset.resolvedFolder,
                "profileID": owner.id,
                "profileName": owner.name,
            ]
        }
    }
}

/// How a resume attempt ended. `refused` means nothing was typed.
enum FloatResumeOutcome: Equatable {
    case resumed(pid: Int32)
    case launched
    case refused(String)
}

/// A scheduled update apply that finds panes busy (busy panes used to end it for good). It tries again
/// every minute; from `forceAfterMinutes` past the set time it applies anyway, and without one it gives up after two
/// hours. Pure rule, unit-tested.
enum FloatScheduledApply {
    static let retryInterval: TimeInterval = 60
    static let giveUpAfter: TimeInterval = 2 * 3600

    enum Step: Equatable {
        case apply(force: Bool)
        case retry
        case giveUp
    }

    /// `held`: the controller marked a moment that must not be cut (app_apply_update hold, e.g. a live deploy):
    /// nothing is forced then, and an idle moment still applies.
    static func step(busy: Bool, force: Bool, scheduledAt: Date, forceAfterMinutes: Int?, held: Bool = false, now: Date) -> Step {
        if !busy { return .apply(force: false) }
        let late = now.timeIntervalSince(scheduledAt)
        if !held {
            if force { return .apply(force: true) }
            if let forceAfterMinutes, late >= TimeInterval(forceAfterMinutes) * 60 { return .apply(force: true) }
        }
        return late >= giveUpAfter ? .giveUp : .retry
    }
}

/// Controller-only tools. Dispatched by FloatBrowserControl with the caller's pane ID.
enum FloatControllerTools {
    static let names: Set<String> = Set(["panes_list", "events_since", "pane_send_text", "presets_list", "preset_launch", "sessions_restore_all", "pane_resume", "app_apply_update", "pane_answer_prompt", "pane_prompt_ask_owner"])
        .union(FloatClientJobs.names)
        .union(FloatTodoTools.names)
        .union(FloatPaneOpenTools.names)
        .union(FloatPaneCloseTools.names)
        .union(FloatPaneRoleTools.names)
        .union(FloatRemoteTools.names)
        .union(FloatPeerTools.names)
        .union(FloatMobileTools.names)
        .union(FloatAPIIssueTool.names)
        .union(FloatPresetSignTools.names)
        .union(FloatApprovedScriptTools.names)

    static func handles(_ tool: String) -> Bool {
        names.contains(tool)
    }

    static func run(tool: String, callerPaneID: String, args: [String: Any],
                    controllerPaneID: () -> String? = { FloatController.paneID },
                    recordDenied: FloatEvents.Recorder = { FloatEvents.record($0, paneID: $1, fields: $2) },
                    completion: @escaping FloatBrowserControl.Completion) {
        guard FloatController.isAuthorized(caller: callerPaneID, controller: controllerPaneID()) else {
            recordDenied("controller_denied", callerPaneID, ["tool": tool, "reason": "not_controller"])
            return completion(.failure(.init(message: FloatController.notDesignated)))
        }
        perform(tool: tool, callerPaneID: callerPaneID, args: args, completion: completion)
    }

    /// The tools themselves, without the controller check. Reached only through `run` (controller pane) and the
    /// local API (FloatAPIDispatch), which checks the app's scope instead; `callerPaneID` is then `api:<id>`.
    static func perform(tool: String, callerPaneID: String, args: [String: Any],
                        presetStore: () -> FloatPresetStore = { .shared }, completion: @escaping FloatBrowserControl.Completion) {
        switch tool {
        case _ where FloatClientJobs.names.contains(tool):
            completion(FloatClientExecTools.run(tool: tool, args: args, caller: callerPaneID))
        case "panes_list":
            completion(.success(.init(text: json(panesList()))))
        case "events_since":
            completion(.success(.init(text: eventsSince(args))))
        case "pane_send_text":
            sendText(args, callerPaneID: callerPaneID, completion: completion)
        case "presets_list":
            let store = FloatProfileStore.shared
            let rows = FloatControllerPresets.rows(FloatPresetStore.shared.presets) { store.profile(id: $0) }
            completion(.success(.init(text: json(rows))))
        case "preset_launch":
            completion(launchPreset(args, callerPaneID: callerPaneID))
        case "pane_open", "preset_create", "presets_reload":
            completion(FloatPaneOpenTools.run(tool: tool, callerPaneID: callerPaneID, args: args))
        case "pane_close":
            completion(FloatPaneCloseTools.run(args, callerPaneID: callerPaneID))
        case "pane_set_role":
            completion(FloatPaneRoleTools.run(args, callerPaneID: callerPaneID))
        case "sessions_restore_all":
            completion(.success(.init(text: FloatSessionsRestoreTool.run())))
        case "pane_resume":
            resumePane(args, completion: completion)
        case "pane_answer_prompt", "pane_prompt_ask_owner":
            answerPrompt(tool: tool, callerPaneID: callerPaneID, args: args, by: .controller, appID: nil, completion: completion)
        case "app_apply_update":
            completion(.success(.init(text: applyUpdate(callerPaneID: callerPaneID, args: args))))
        case "todo_list", "todo_done_list", "todo_add", "todo_update", "todo_delete", "todo_restore":
            completion(FloatTodoTools.run(tool: tool, args: args).map { FloatBrowserControl.Output(text: $0) })
        case "hosts_list", "remote_send", "remote_replies", "remote_cdp":
            FloatRemoteTools.run(tool: tool, args: args, completion: completion)
        case _ where FloatPeerTools.names.contains(tool):
            FloatPeerTools.run(tool: tool, args: args, completion: completion)
        case _ where FloatMobileTools.names.contains(tool):
            FloatMobileTools.run(tool: tool, args: args, completion: completion)
        case FloatAPIIssueTool.name:
            // Never an API route (scope never): only the controller pane connects apps this way.
            guard !FloatAPIDispatch.isAPICaller(callerPaneID) else {
                return completion(.failure(.init(message: "앱은 다른 앱을 연결할 수 없어")))
            }
            completion(FloatAPIIssueTool.run(args))
        case _ where FloatPresetSignTools.names.contains(tool):
            guard !FloatAPIDispatch.isAPICaller(callerPaneID) else {
                return completion(.failure(.init(message: "앱은 프리셋 서명 도구를 쓸 수 없어")))
            }
            completion(FloatPresetSignTools.run(tool: tool, callerPaneID: callerPaneID, args: args, store: presetStore()))
        case _ where FloatApprovedScriptTools.names.contains(tool):
            // Never an API route (scope never): only the controller pane approves and runs scripts.
            guard !FloatAPIDispatch.isAPICaller(callerPaneID) else {
                return completion(.failure(.init(message: "앱은 승인 스크립트 도구를 쓸 수 없어")))
            }
            FloatApprovedScriptTools.run(tool: tool, args: args,
                                         config: { FloatApprovedScriptTools.liveConfig(callerPaneID: callerPaneID) },
                                         completion: completion)
        default:
            completion(.failure(.init(message: "알 수 없는 컨트롤러 도구: \(tool)")))
        }
    }

    // MARK: Tools

    /// pane_answer_prompt / pane_prompt_ask_owner. `by` is .controller for the controller pane and .app (with the
    /// app's id, recorded in permission_answered) for the local API.
    static func answerPrompt(tool: String, callerPaneID: String, args: [String: Any], by: FloatPromptAnswer.Answerer,
                             appID: String?, completion: @escaping FloatBrowserControl.Completion) {
        guard let paneID = args["paneID"] as? String, let hash = args["hash"] as? String, !hash.isEmpty else {
            return completion(.failure(.init(message: "paneID 와 hash (permission_prompt 이벤트의 값) 가 필요해")))
        }
        // Never the controller's own dialog, and only a pane Claude Code says is asking.
        guard paneID.caseInsensitiveCompare(callerPaneID) != .orderedSame else {
            return completion(.failure(.init(message: "컨트롤러 자기 패널의 권한 창은 대신 답할 수 없어")))
        }
        guard let state = FloatUsageMonitor.shared.states[paneID], FloatPermissionWatch.isPermissionWait(state) else {
            return completion(.failure(.init(message: "그 패널은 지금 권한 확인을 기다리는 상태가 아니야")))
        }
        if tool == "pane_prompt_ask_owner" {
            return FloatPromptAnswer.askOwner(paneID: paneID, hash: hash, note: args["note"] as? String, completion: completion)
        }
        guard let choice = (args["choice"] as? NSNumber)?.intValue else { return completion(.failure(.init(message: "choice (번호) 필요"))) }
        completion(FloatPromptAnswer.answer(paneID: paneID, choice: choice, hash: hash, by: by, appID: appID).map { .init(text: $0) })
    }

    static func panesList(now: Date = Date()) -> [[String: Any]] {
        let monitor = FloatUsageMonitor.shared
        let store = FloatProfileStore.shared
        let health = FloatAuthHealthStore.shared
        let panes = allPanes()
        // One process-table scan serves Claude liveness and supervised client state.
        let candidates = FloatProcessTable.candidates()
        let live = FloatClaudeLiveness.livePIDs(
            FloatClaudeLiveness.roots(for: panes.map { $0.pane.id.uuidString }),
            trusted: FloatPeerAuth.trustedClaudeExecutables(),
            candidates: candidates)
        FloatClientState.shared.prune { surface($0) != nil }
        return panes.map { entry -> [String: Any] in
            let pane = entry.pane
            let window = entry.window
            let id = pane.id.uuidString
            let status = monitor.byPane[id]
            let profile = status.map { store.profile(configDirectory: $0.configDirectory) }
                ?? store.profile(id: pane.floatLaunch?.profileID)
            let quota = store.quota(for: profile, paneLive: status, now: now)
            let subagents = monitor.runningSubagents(paneID: id, now: now)
            let supervised = FloatClientAdapters.supervisedProgram(pane.floatLaunch) != nil
            var row: [String: Any] = [
                "paneID": id,
                "windowTitle": window.window?.title ?? "",
                "title": pane.title,
                "isController": FloatController.isController(id),
                "role": FloatPaneRoleStore.shared.role(of: id).map { $0 as Any } ?? NSNull(),
                "sessionID": status?.sessionID ?? NSNull(),
                "session_id": status?.sessionID ?? NSNull(),
                "claude_running": live[id] != nil,
                "crashed": monitor.states[id]?.phase == .crashed,
                "sessionName": status?.sessionName ?? NSNull(),
                "cwd": status?.cwd ?? pane.pwd ?? NSNull(),
                "profileID": profile.id,
                "profileName": profile.name,
                "email": store.accounts[profile.id]?.email ?? NSNull(),
                "quota": quota.map { FloatEvents.quotaFields($0, now: now) as Any } ?? NSNull(),
                "state": supervised
                    ? FloatClientState.shared.phase(paneID: id, client: pane.floatLaunch?.client,
                                                    candidates: candidates)
                    : FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client)
                        ?? monitor.states[id]?.phase.rawValue ?? "unknown",
                "subagents": subagents,
                "busy": subagents > 0 || FloatBackgroundWork.paneHasBackgroundShells(paneID: id),
                "authFailing": health.isFailing(profileID: profile.id),
                "tokens1h": FloatTokenBurnMonitor.shared.tokens1h[id].map { $0 as Any } ?? NSNull(),
            ]
            if FloatClientAdapters.isNonClaude(pane.floatLaunch?.client) {
                if supervised {
                    row["client"] = pane.floatLaunch?.client?.rawValue
                    row["client_running"] = FloatClientState.shared.records[id.uppercased()]?.process.map {
                        FloatClientState.alive($0, in: candidates)
                    } ?? false
                    row["sessionID"] = NSNull()
                    row["session_id"] = NSNull()
                    row["claude_running"] = false
                }
                // This is a Floaterm to-do assignee, never a provider conversation ID.
                row["todoOwnerID"] = FloatTodoMineTools.ownershipID(client: pane.floatLaunch?.client,
                    paneID: id, claudeSession: nil) ?? NSNull()
            }
            return row
        }
    }

    /// Restarts into a staged update without the confirmation dialog.
    /// Status: applying | none | busy (paneIDs listed) | refused.
    /// An apply scheduled with inMinutes (after the tidy-up notices went out). Main thread only.
    private static var scheduledApply: (work: DispatchWorkItem, at: Date)?
    /// Until when a scheduled apply must not force (app_apply_update hold). Main thread only.
    private static var applyHeldUntil: Date?
    /// The quiet-pane check in flight (allowQuietRunning); cleared by a cancel or a new schedule. Main thread only.
    private static var quietCheck: UUID?

    static func applyUpdate(callerPaneID: String, args: [String: Any], now: Date = Date()) -> String {
        if let hold = args["hold"] as? Bool {
            let minutes = min(max((args["holdMinutes"] as? NSNumber)?.intValue ?? 60, 1), 240)
            applyHeldUntil = hold ? now.addingTimeInterval(TimeInterval(minutes) * 60) : nil
            FloatEvents.record("controller_apply_update", paneID: callerPaneID, fields: [
                "outcome": hold ? "held" : "released",
                "until": applyHeldUntil.map { ISO8601DateFormatter().string(from: $0) as Any } ?? NSNull(),
            ], now: now)
            return json(["status": hold ? "held" : "released",
                         "until": applyHeldUntil.map { ISO8601DateFormatter().string(from: $0) as Any } ?? NSNull(),
                         "note": hold ? "이 시각까지 예약 적용은 force 없이 쉬는 틈만 기다려" : "보류 풀림"])
        }
        if args["cancel"] as? Bool == true {
            guard scheduledApply != nil || quietCheck != nil else { return json(["status": "none"]) }
            scheduledApply?.work.cancel()
            scheduledApply = nil
            quietCheck = nil
            FloatEvents.record("controller_apply_update", paneID: callerPaneID, fields: ["outcome": "cancelled"])
            return json(["status": "cancelled"])
        }
        guard FloatUpdater.shared.hasStagedUpdate() else { return json(["status": "none"]) }
        if let minutes = (args["inMinutes"] as? NSNumber)?.intValue, minutes > 0 {
            let forceAfter = (args["forceAfterMinutes"] as? NSNumber).map { min(max($0.intValue, 0), 120) }
            return scheduleApply(callerPaneID: callerPaneID, minutes: min(minutes, 120), force: args["force"] as? Bool == true,
                                 forceAfterMinutes: forceAfter, allowQuiet: args["allowQuietRunning"] as? Bool == true, now: now)
        }
        let busy = FloatUpdateBusyRules.busyPanes(phases: openPanePhases(except: callerPaneID), callerPaneID: callerPaneID)
        guard FloatUpdateBusyRules.mayRestart(busy: busy, force: args["force"] as? Bool == true) else {
            FloatEvents.record("controller_apply_update", paneID: callerPaneID, fields: ["outcome": "busy", "count": busy.count])
            return json(["status": "busy", "paneIDs": busy,
                         "reason": "다른 패널이 작업 중이거나 질문을 기다리고 있어서 재시작 안 했어. 끝난 뒤 다시 부르거나 force=true 로 강행해 (돌고 있는 작업은 중단돼)"])
        }
        switch FloatUpdater.shared.applyStagedUnattended() {
        case .applying:
            FloatEvents.record("controller_apply_update", paneID: callerPaneID, fields: ["outcome": "applying"])
            return json(["status": "applying"])
        case .nothingStaged:
            return json(["status": "none"])
        case .failed(let reason):
            FloatEvents.record("controller_apply_update", paneID: callerPaneID, fields: ["outcome": "failed"])
            return verdict("refused", reason)
        }
    }

    /// Sends every other open Claude pane a tidy-up notice now (FloatPreNotice .update) and applies after `minutes`.
    /// At that point it applies like a direct call: busy panes refuse it unless force.
    private static func scheduleApply(callerPaneID: String, minutes: Int, force: Bool, forceAfterMinutes: Int?, allowQuiet: Bool,
                                      now: Date) -> String {
        scheduledApply?.work.cancel()
        quietCheck = nil
        let at = now.addingTimeInterval(TimeInterval(minutes) * 60)
        let key = "update-\(Int(at.timeIntervalSince1970))"
        let text = FloatPreNotice.text(.update, at: at, name: "")
        var noticed: [String] = []
        for entry in allPanes() {
            let id = entry.pane.id.uuidString
            guard id.caseInsensitiveCompare(callerPaneID) != .orderedSame,
                  FloatUsageMonitor.shared.byPane[id]?.sessionID != nil else { continue }
            if FloatPreNotice.deliver(paneID: id, kind: .update, key: key, text: text, now: now) { noticed.append(id) }
        }
        scheduleAttempt(callerPaneID: callerPaneID, at: at, force: force, forceAfterMinutes: forceAfterMinutes,
                        allowQuiet: allowQuiet, delay: TimeInterval(minutes) * 60)
        FloatEvents.record("controller_apply_update", paneID: callerPaneID, fields: [
            "outcome": "scheduled", "at": ISO8601DateFormatter().string(from: at), "noticed": noticed.count,
            "allowQuietRunning": allowQuiet,
        ], now: now)
        var after = forceAfterMinutes.map { "그 뒤 \($0)분이 지나면 작업 중이어도 force 로 적용해" } ?? "force 없이 최대 2시간 기다려"
        if allowQuiet {
            after += ". \(Int(FloatQuietRunning.waitBeforeQuiet / 60))분 기다린 뒤에는 조용한 작업 중 패널(서브에이전트·도구 호출·새 자식 프로세스 없음)은 끊고 적용해"
        }
        return json(["status": "scheduled", "at": ISO8601DateFormatter().string(from: at), "noticed": noticed,
                     "note": "\(minutes)분 뒤 적용해. 그때 작업 중인 패널이 있으면 1분마다 다시 시도하고, \(after) (events 의 controller_apply_update)"])
    }

    /// One try of a scheduled apply (FloatScheduledApply): applies, or tries again a minute later while panes are busy.
    private static func scheduleAttempt(callerPaneID: String, at: Date, force: Bool, forceAfterMinutes: Int?, allowQuiet: Bool,
                                        delay: TimeInterval) {
        let work = DispatchWorkItem {
            scheduledApply = nil
            let busy = FloatUpdateBusyRules.busyPanes(phases: openPanePhases(except: callerPaneID), callerPaneID: callerPaneID)
            let now = Date()
            let held = applyHeldUntil.map { $0 > now } ?? false
            if !busy.isEmpty, allowQuiet, !held, now.timeIntervalSince(at) >= FloatQuietRunning.waitBeforeQuiet {
                return tryQuietApply(callerPaneID: callerPaneID, at: at, force: force, forceAfterMinutes: forceAfterMinutes,
                                     busy: busy, rechecked: false)
            }
            switch FloatScheduledApply.step(busy: !busy.isEmpty, force: force, scheduledAt: at, forceAfterMinutes: forceAfterMinutes,
                                            held: held, now: now) {
            case .apply(let forced):
                // The outcome lands in the event feed (controller_apply_update).
                _ = applyUpdate(callerPaneID: callerPaneID, args: ["force": forced])
            case .retry:
                FloatEvents.record("controller_apply_update", paneID: callerPaneID, fields: ["outcome": "waiting", "count": busy.count])
                scheduleAttempt(callerPaneID: callerPaneID, at: at, force: force, forceAfterMinutes: forceAfterMinutes,
                                allowQuiet: allowQuiet, delay: FloatScheduledApply.retryInterval)
            case .giveUp:
                FloatEvents.record("controller_apply_update", paneID: callerPaneID, fields: ["outcome": "gave_up", "count": busy.count])
            }
        }
        scheduledApply = (work, at)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// allowQuietRunning, after FloatQuietRunning.waitBeforeQuiet: restarts when every busy pane is quiet, checked twice
    /// (`rescanDelay` apart, so a call that just began still blocks). Otherwise the scheduled apply goes on as before.
    private static func tryQuietApply(callerPaneID: String, at: Date, force: Bool, forceAfterMinutes: Int?,
                                      busy: [String], rechecked: Bool) {
        let phases = openPanePhases(except: callerPaneID)
        let subagents = Dictionary(uniqueKeysWithValues: busy.map { ($0, FloatUsageMonitor.shared.runningSubagents(paneID: $0)) })
        let token = UUID()
        quietCheck = token
        DispatchQueue.global(qos: .utility).async {
            let quiet = FloatQuietRunning.quietPanes(busy, phases: phases, subagents: subagents)
            DispatchQueue.main.async {
                // A cancel or a new schedule in the meantime wins.
                guard quietCheck == token else { return }
                quietCheck = nil
                // A pane that turned into a question (or ended) during the scan is not cut.
                let phasesNow = openPanePhases(except: callerPaneID)
                let quiet = quiet.filter { pane in
                    phasesNow.first { $0.key.caseInsensitiveCompare(pane) == .orderedSame }?.value == .running
                }
                let blocking = FloatQuietRunning.blocking(busy: busy, quiet: quiet, allowed: true,
                                                          waited: FloatQuietRunning.waitBeforeQuiet)
                if !blocking.isEmpty {
                    let now = Date()
                    switch FloatScheduledApply.step(busy: true, force: force, scheduledAt: at, forceAfterMinutes: forceAfterMinutes,
                                                    held: applyHeldUntil.map { $0 > now } ?? false, now: now) {
                    case .apply(let forced):
                        _ = applyUpdate(callerPaneID: callerPaneID, args: ["force": forced])
                    case .retry:
                        FloatEvents.record("controller_apply_update", paneID: callerPaneID, fields: [
                            "outcome": "waiting", "count": blocking.count, "quiet": busy.count - blocking.count,
                        ])
                        scheduleAttempt(callerPaneID: callerPaneID, at: at, force: force, forceAfterMinutes: forceAfterMinutes,
                                        allowQuiet: true, delay: FloatScheduledApply.retryInterval)
                    case .giveUp:
                        FloatEvents.record("controller_apply_update", paneID: callerPaneID, fields: ["outcome": "gave_up", "count": blocking.count])
                    }
                    return
                }
                guard rechecked else {
                    let pending = UUID()
                    quietCheck = pending
                    DispatchQueue.main.asyncAfter(deadline: .now() + FloatQuietRunning.rescanDelay) {
                        guard quietCheck == pending else { return }
                        quietCheck = nil
                        let again = FloatUpdateBusyRules.busyPanes(phases: openPanePhases(except: callerPaneID), callerPaneID: callerPaneID)
                        guard !again.isEmpty else {
                            _ = applyUpdate(callerPaneID: callerPaneID, args: ["force": false])
                            return
                        }
                        tryQuietApply(callerPaneID: callerPaneID, at: at, force: force, forceAfterMinutes: forceAfterMinutes,
                                      busy: again, rechecked: true)
                    }
                    return
                }
                // A hold set during the check means a live deploy: no restart of running panes now.
                if applyHeldUntil.map({ $0 > Date() }) ?? false {
                    FloatEvents.record("controller_apply_update", paneID: callerPaneID, fields: ["outcome": "waiting", "count": busy.count])
                    return scheduleAttempt(callerPaneID: callerPaneID, at: at, force: force, forceAfterMinutes: forceAfterMinutes,
                                           allowQuiet: true, delay: FloatScheduledApply.retryInterval)
                }
                for paneID in busy {
                    FloatEvents.record("quiet_running_restarted", paneID: paneID, fields: ["count": busy.count])
                }
                _ = applyUpdate(callerPaneID: callerPaneID, args: ["force": true])
            }
        }
    }

    /// Phase of every open pane that has a known state, except the caller. Main thread only.
    private static func openPanePhases(except callerPaneID: String) -> [String: FloatPaneState.Phase] {
        let states = FloatUsageMonitor.shared.states
        return allPanes().reduce(into: [String: FloatPaneState.Phase]()) { result, entry in
            let id = entry.pane.id.uuidString
            guard id.caseInsensitiveCompare(callerPaneID) != .orderedSame, let phase = states[id]?.phase else { return }
            result[id] = phase
        }
    }

    /// Lines from the event feed as a JSON object: {events, next, rotated}.
    static func eventsSince(_ args: [String: Any]) -> String {
        let cursor = UInt64(max(0, args["cursor"] as? Int ?? 0))
        let limit = min(max(args["limit"] as? Int ?? 100, 1), 500)
        let page = FloatEventLog.shared.read(since: cursor, limit: limit)
        let events = page.lines.joined(separator: ",")
        return "{\"events\":[\(events)],\"next\":\(page.next),\"rotated\":\(page.rotated)}"
    }

    /// Main thread only. Pane IDs and session IDs with a resume in flight.
    private static var resumeGuard = FloatResumeGuard()

    /// True while a pane_resume is typing or verifying in this pane. Main thread only.
    static func isResumeInFlight(_ paneID: String) -> Bool {
        resumeGuard.active.contains("pane:" + paneID.uppercased())
    }

    /// pane_resume: brings a dead pane's Claude session back in that same pane. Reply is JSON.
    static func resumePane(_ args: [String: Any], completion: @escaping FloatBrowserControl.Completion) {
        guard let paneID = args["pane"] as? String else {
            return completion(.success(.init(text: verdict("refused", "패널을 찾을 수 없어 (pane 확인)"))))
        }
        performResume(paneID: paneID) { outcome in
            if case .refused(let reason) = outcome {
                FloatEvents.record("resume_refused", paneID: paneID,
                                   fields: FloatPaneEvidence.fields(paneID: paneID).merging(["reason": reason]) { $1 })
            }
            completion(.success(.init(text: render(outcome))))
        }
    }

    /// Shared by pane_resume and the auto-resume watchdog: judged in the background, judged again on main
    /// right before typing. Only a fully fresh pass may type. Calls back on main, exactly once.
    static func performResume(paneID: String, completion: @escaping (FloatResumeOutcome) -> Void) {
        guard let pane = surface(paneID) else {
            return completion(.refused("패널을 찾을 수 없어 (pane 확인)"))
        }
        if let reason = FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client) {
            return completion(.refused(reason))
        }
        guard let root = FloatPaneRoots.shared.root(for: paneID) else {
            return completion(.refused("패널 셸을 확인 못 해서 안 보냈어"))
        }
        guard !FloatAccountSwitcher.isSwitchInFlight(paneID) else {
            return completion(.refused("이 패널은 계정 전환 중이라 안 보냈어"))
        }
        let request = resumeRequest(paneID: paneID, root: root, pane: pane)
        guard let sessionID = request.sessionID else {
            return completion(.refused("이 패널의 세션 ID를 아직 몰라서 안 보냈어"))
        }
        guard resumeGuard.begin(paneID: paneID, sessionID: sessionID) else {
            return completion(.refused("이 패널 또는 이 세션의 재개가 이미 진행 중이라 안 보냈어"))
        }
        let finish: (FloatResumeOutcome) -> Void = { outcome in
            resumeGuard.finish(paneID: paneID, sessionID: sessionID)
            completion(outcome)
        }
        DispatchQueue.global(qos: .utility).async {
            let decision = FloatPaneResume.check(resumeFacts(request))
            DispatchQueue.main.async {
                if case .failure(let refusal) = decision {
                    return finish(.refused(refusal.message))
                }
                typeResume(paneID: paneID, pane: pane, root: root, sessionID: sessionID, finish: finish)
            }
        }
    }

    private static func render(_ outcome: FloatResumeOutcome) -> String {
        switch outcome {
        case .resumed(let pid): return json(["status": "resumed", "pid": Int(pid)])
        case .launched: return json(["status": "launched", "pid": NSNull()])
        case .refused(let reason): return verdict("refused", reason)
        }
    }

    /// Main thread. Re-judges everything from live state right before typing.
    private static func typeResume(paneID: String, pane: Ghostty.SurfaceView, root: FloatPaneRoot, sessionID: String,
                                   finish: @escaping (FloatResumeOutcome) -> Void) {
        if let reason = FloatClientAdapters.readinessRefusal(for: pane.floatLaunch?.client) {
            return finish(.refused(reason))
        }
        let fresh = resumeRequest(paneID: paneID, root: root, pane: pane)
        let facts = resumeFacts(fresh)
        let recheck = FloatPaneResume.check(facts)
        guard case .success(let confirmed) = recheck, confirmed == sessionID, let folder = facts.folder else {
            let reason: String
            if case .failure(let refusal) = recheck { reason = refusal.message } else { reason = "재확인 중에 세션이 바뀌어서 안 보냈어" }
            return finish(.refused(reason))
        }
        guard pane.surfaceModel != nil else {
            return finish(.refused("패널을 준비하지 못했어"))
        }
        let typed = FloatPaneResume.typedLaunch(sessionID: sessionID, folder: folder,
                                                command: pane.floatLaunch?.command, profile: fresh.profile)
        let line = typed.line
        // Last guard before typing: never send a line the shell's line editor could act on.
        guard !FloatPaneResume.hasControlCharacters(line) else {
            return finish(.refused("보낼 명령에 제어 문자가 있어서 안 보냈어"))
        }
        // The resumed login must trust the folder, or Claude stops at the trust dialog.
        FloatTrustCarryOver.ensure(cwd: folder, accountFile: fresh.profile.accountFile)
        FloatAccountSwitcher.sendLine(line, to: pane)
        // A later 401 must know whether this Claude runs on the token (FloatClaudeTokenPreference.shouldMark).
        pane.floatLaunch?.tokenCarried = typed.carriesToken
        pane.floatLaunch?.tokenInjected = typed.carriesToken
        FloatEvents.record("controller_resume", paneID: paneID, fields: ["profileID": fresh.profile.id])
        awaitClaude(paneID: paneID, root: root, attemptsLeft: resumeVerifyAttempts) { pid in
            if let pid {
                finish(.resumed(pid: pid))
            } else {
                finish(.launched)
            }
        }
    }

    /// Main thread. Everything the resume decision reads, captured from the UI and monitor state.
    private static func resumeRequest(paneID: String, root: FloatPaneRoot, pane: Ghostty.SurfaceView) -> FloatPaneResume.Request {
        let monitor = FloatUsageMonitor.shared
        let status = monitor.byPane[paneID]
        let profile = FloatProfileStore.shared.profile(configDirectory: status?.configDirectory)
        let otherSessions = monitor.byPane.reduce(into: [String: String]()) { result, entry in
            guard entry.key != paneID, let raw = FloatPaneResume.sessionID(entry.value.sessionID) else { return }
            result[entry.key] = raw
        }
        let roots = FloatClaudeLiveness.roots(for: otherSessions.keys).merging([paneID: root]) { own, _ in own }
        // A recent crash, or a failure the watchdog is tracking (unexpected exit, failed switch).
        let exitEvidence = FloatClaudeExitRule.hasRecentCrash(
            phase: monitor.states[paneID]?.phase,
            lastExit: FloatClaudeWatch.shared.lastExit(paneID: paneID),
            now: Date()) || FloatAutoResume.shared.hasFailureCause(paneID: paneID)
        return FloatPaneResume.Request(
            paneID: paneID, root: root, profile: profile,
            paneCwd: pane.pwd, statusCwd: status?.cwd, sessionRaw: status?.sessionID,
            configDirectory: profile.configDirectory?.path ?? NSHomeDirectory() + "/.claude",
            exitEvidence: exitEvidence, home: NSHomeDirectory(),
            otherSessions: otherSessions, roots: roots)
    }

    /// Reads the live process table and shell. Safe on any thread: no UI state is touched.
    private static func resumeFacts(_ request: FloatPaneResume.Request) -> FloatPaneResume.Facts {
        #if DEBUG
        if let automationResumeFacts { return automationResumeFacts(request) }
        #endif
        return FloatPaneResume.gather(request, candidates: FloatProcessTable.candidates(),
                               shell: FloatProcessTable.shellSnapshot(pid: request.root.pid),
                               trusted: FloatPeerAuth.trustedClaudeExecutables())
    }

    private static let resumeVerifyInterval: TimeInterval = 0.5
    private static let resumeVerifyAttempts = 10

    /// Background polls for a top-level Claude in the pane; calls back on main with its PID, or nil on timeout.
    private static func awaitClaude(paneID: String, root: FloatPaneRoot, attemptsLeft: Int, _ done: @escaping (Int32?) -> Void) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + resumeVerifyInterval) {
            let pid = FloatClaudeLiveness.livePIDs([paneID: root], trusted: FloatPeerAuth.trustedClaudeExecutables(),
                                                   candidates: FloatProcessTable.candidates())[paneID]
            if pid != nil || attemptsLeft <= 1 {
                DispatchQueue.main.async { done(pid) }
            } else {
                awaitClaude(paneID: paneID, root: root, attemptsLeft: attemptsLeft - 1, done)
            }
        }
    }

    /// Types one line + Enter into a pane whose Claude is verifiably idle, or into a supervised Codex pane that
    /// is verified `done` (or `running` with `force: true`) and whose fresh screen shows Codex at an empty input
    /// line; there the Enter waits until the pasted text is seen in the input line (`sendCodex`), and the pane
    /// becomes `running`. agy panes are refused. `force` is ignored for every other pane. Logs only the length.
    /// Calls back on main, exactly once (Claude panes synchronously, Codex panes after the paste is confirmed).
    static func sendText(_ args: [String: Any], callerPaneID: String? = nil,
                         completion: @escaping FloatBrowserControl.Completion) {
        guard let paneID = args["paneID"] as? String, let pane = surface(paneID) else {
            return completion(.failure(.init(message: "패널을 찾을 수 없어 (paneID 확인)")))
        }
        let text = args["text"] as? String ?? ""
        if let problem = FloatNudgeGate.validate(text) {
            return completion(.success(.init(text: verdict("refused", problem))))
        }
        // Supervised Codex/agy panes use their own verified lifecycle; every other pane
        // (Claude, legacy, custom, standalone gemini) keeps the unchanged live nudge gate.
        if let program = FloatClientAdapters.supervisedProgram(pane.floatLaunch) {
            return sendCodex(text, program: program, force: (args["force"] as? Bool) == true, paneID: paneID,
                             pane: pane, callerPaneID: callerPaneID, completion: completion)
        }
        if let refusal = liveNudgeRefusal(paneID: paneID, ignoreBackgroundShells: true) {
            return completion(refuse(paneID: paneID, refusal))
        }
        guard typeAndSubmit(text, to: pane) else {
            FloatEvents.record("nudge_failed", paneID: paneID, fields: ["kind": "no_surface", "length": text.count])
            return completion(.success(.init(text: verdict("failed", "패널에 입력할 터미널이 없어서 못 보냈어. 텍스트는 안 들어갔어"))))
        }
        completion(sent(text, paneID: paneID, callerPaneID: callerPaneID, forced: false))
    }

    /// Codex sends whose paste is still being confirmed (main thread). A second send waits for the first.
    private static var codexSendsInFlight: Set<String> = []
    /// Post-paste screen reads: every `codexConfirmInterval` seconds, `codexConfirmAttempts` times (~1.5 s).
    /// Codex redraws its composer within a frame or two of a bracketed paste; longer means something else
    /// happened, and Enter stays unpressed.
    static let codexConfirmAttempts = 30
    static let codexConfirmInterval = 0.05

    /// Every Codex send, `done` included (MED-4): the state gate, the forced-send rate limit, a fresh screen
    /// showing Codex at an empty input line with no approval prompt; then paste only; then fresh re-reads until
    /// the pasted text shows in the input line with no approval prompt, the state gate again, and only then Enter.
    /// Anything else returns a refusal and presses nothing (the pasted text may stay in the input line, which
    /// makes the next send's screen check refuse until someone clears it).
    private static func sendCodex(_ text: String, program: String, force: Bool, paneID: String,
                                  pane: Ghostty.SurfaceView, callerPaneID: String?,
                                  completion: @escaping FloatBrowserControl.Completion) {
        let state = FloatClientState.shared
        let client = pane.floatLaunch?.client
        let plain = state.sendRefusal(paneID: paneID, client: client, program: program, candidates: clientCandidates())
        // `force` only means something for supervised Codex in `running`; everywhere else it is ignored.
        let forced = plain != nil && force
            && state.sendRefusal(paneID: paneID, client: client, program: program,
                                 candidates: clientCandidates(), force: true) == nil
        if let refusal = forced ? nil : plain { return completion(refuse(paneID: paneID, refusal)) }
        let key = paneID.uppercased()
        guard !codexSendsInFlight.contains(key) else {
            return completion(refuse(paneID: paneID, FloatClientState.codexSendInFlightRefusal))
        }
        if forced, let limited = state.forcedSendRateRefusal(paneID: paneID) {
            return completion(refuse(paneID: paneID, limited))
        }
        // The paste ends with Enter, which would answer whatever Codex is asking. Fail-closed: the screen is
        // read now (no cache) and must show Codex at an empty input line, at the bottom.
        let fresh = freshScreens(pane)
        if let screenRefusal = FloatClientState.forcedSendRefusal(viewport: fresh?.viewport, active: fresh?.active) {
            return completion(refuse(paneID: paneID, screenRefusal))
        }
        // Codex 0.173.0 enables bracketed paste (mode 2004): the text lands in the composer, nothing submits.
        guard paste(text, to: pane) else {
            FloatEvents.record("nudge_failed", paneID: paneID, fields: ["kind": "no_surface", "length": text.count])
            return completion(.success(.init(text: verdict("failed", "패널에 입력할 터미널이 없어서 못 보냈어. 텍스트는 안 들어갔어"))))
        }
        if forced { state.noteForcedSend(paneID: paneID) }
        codexSendsInFlight.insert(key)
        confirmPaste(text, pane: pane, attemptsLeft: codexConfirmAttempts) { screenRefusal in
            codexSendsInFlight.remove(key)
            // The lifecycle may have moved while we waited (exit, a forged or real notify): judge it again.
            let again = state.sendRefusal(paneID: paneID, client: pane.floatLaunch?.client, program: program,
                                          candidates: clientCandidates(), force: forced)
            if let refusal = screenRefusal ?? again { return completion(refuse(paneID: paneID, refusal)) }
            pressEnter(pane)
            state.noteSent(paneID: paneID, text: text, forced: forced)
            completion(sent(text, paneID: paneID, callerPaneID: callerPaneID, forced: forced))
        }
    }

    /// Re-reads the screen fresh until `pastedSubmitRefusal` passes, an approval prompt shows (stop at once),
    /// or the attempts run out (the last refusal). Main thread; the verdict and the Enter run in the same
    /// main-queue turn, so nothing drawn after this read is acted on blindly by a later block.
    private static func confirmPaste(_ text: String, pane: Ghostty.SurfaceView, attemptsLeft: Int,
                                     done: @escaping (String?) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + codexConfirmInterval) {
            let fresh = freshScreens(pane)
            let refusal = FloatClientState.pastedSubmitRefusal(viewport: fresh?.viewport, active: fresh?.active, text: text)
            if refusal == nil || refusal == FloatClientState.codexApprovalAfterPasteRefusal || attemptsLeft <= 1 {
                return done(refusal)
            }
            confirmPaste(text, pane: pane, attemptsLeft: attemptsLeft - 1, done: done)
        }
    }

    private static func refuse(paneID: String, _ refusal: String) -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        FloatEvents.record("nudge_refused", paneID: paneID,
                           fields: FloatPaneEvidence.fields(paneID: paneID).merging(["reason": refusal]) { $1 })
        return .success(.init(text: verdict("refused", refusal)))
    }

    private static func sent(_ text: String, paneID: String, callerPaneID: String?, forced: Bool) -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        FloatEvents.record("controller_nudge", paneID: paneID, fields: nudgeFields(length: text.count, forced: forced))
        // Text from a local-API app (caller "api:<id>") is not a pane's words: it stays out of memory.
        if let callerPaneID, !FloatAPIDispatch.isAPICaller(callerPaneID) {
            MainActor.assumeIsolated { FloatMemory.shared.recordPeer(fromPaneID: callerPaneID, toPaneID: paneID, text: text) }
        }
        recordHub(text: text, toPaneID: paneID, callerPaneID: callerPaneID)
        return .success(.init(text: verdict("sent")))
    }

    /// One hub line (messages.jsonl) for a delivered pane_send_text. Main thread (names come from pane state).
    static func recordHub(text: String, toPaneID: String, callerPaneID: String?, hub: FloatHubLog = .shared,
                          scrub: (String) -> String = { FloatSecretRegistry.shared.scrub($0) },
                          name: (String) -> String = FloatHubLog.paneName) {
        // A local-API app is named by its caller id ("api:<id>"), never as a pane.
        let from = callerPaneID.map { paneID in
            if FloatAPIDispatch.isAPICaller(paneID) { return paneID }
            let sender = name(paneID)
            // A user-assigned Claude session name can contain reserved address separators.
            return sender.contains(":") ? FloatHubLog.shortPaneName(paneID) : sender
        } ?? FloatHubLog.controllerName()
        hub.record(from: from, to: name(toPaneID), text: text, via: .pane, scrub: scrub)
    }

    /// The viewport and active screen read right now (no cache); a test seam in DEBUG.
    static func freshScreens(_ pane: Ghostty.SurfaceView) -> (viewport: String, active: String)? {
        #if DEBUG
        if let automationScreens { return automationScreens(pane) }
        #endif
        return pane.floatFreshScreens()
    }

    /// The text only (bracketed paste when the terminal enabled mode 2004), no Enter. False when the pane has
    /// no terminal surface to type into (nothing was sent).
    static func paste(_ text: String, to pane: Ghostty.SurfaceView) -> Bool {
        #if DEBUG
        if let automationPaste { return automationPaste(text, pane) }
        #endif
        guard let model = pane.surfaceModel else { return false }
        MainActor.assumeIsolated { model.sendText(text) }
        return true
    }

    /// Exactly one Enter key press.
    static func pressEnter(_ pane: Ghostty.SurfaceView) {
        #if DEBUG
        if let automationEnter { return automationEnter(pane) }
        #endif
        guard let model = pane.surfaceModel else { return }
        MainActor.assumeIsolated {
            model.sendKeyEvent(.init(key: .enter, action: .press, mods: []))
            model.sendKeyEvent(.init(key: .enter, action: .release, mods: []))
        }
    }

    /// `controller_nudge` fields: the length only (unchanged for unforced sends), plus `forced` for a
    /// Codex send forced out of `running`.
    static func nudgeFields(length: Int, forced: Bool) -> [String: Any] {
        forced ? ["length": length, "forced": true] : ["length": length]
    }

    /// The live gate every nudge passes (pane_send_text and the update resume nudge). Main thread only.
    /// nil when the pane may take input right now; otherwise the reason in Korean.
    /// `ignoreBackgroundShells`: true for messages (see `FloatNudgeGate.backgroundBusy`).
    static func liveNudgeRefusal(paneID: String, ignoreBackgroundShells: Bool = false) -> String? {
        if let reason = FloatClientAdapters.readinessRefusal(for: surface(paneID)?.floatLaunch?.client) {
            return reason
        }
        // Live checks, not the cached state alone: the Claude process must exist right now.
        // Claude must be a real, pane-rooted process right now (not inferred from env or a stale file).
        let root = FloatPaneRoots.shared.root(for: paneID)
        let trusted = FloatPeerAuth.trustedClaudeExecutables()
        let candidates = root == nil ? [] : FloatProcessTable.candidates()
        let claudeStart = root.flatMap { root in
            FloatPeerAuth.liveClaudeStartMicros(paneID: paneID, root: root, trusted: trusted, in: candidates)
        }.map { Date(timeIntervalSince1970: TimeInterval($0) / 1_000_000) }
        let monitor = FloatUsageMonitor.shared
        if let refusal = FloatNudgeGate.refusal(
            state: monitor.states[paneID],
            claudeStartedAt: claudeStart,
            subagents: monitor.runningSubagents(paneID: paneID),
            backgroundBusy: FloatNudgeGate.backgroundBusy(ignoreBackgroundShells: ignoreBackgroundShells) {
                FloatBackgroundWork.paneHasBackgroundShells(paneID: paneID)
            }) {
            return refusal
        }
        // The text goes to the terminal's foreground job: it must be the newest top-level Claude's group.
        let newest = root.flatMap { root in
            FloatPeerAuth.paneTopClaudes(paneID: paneID, root: root, trusted: trusted, in: candidates)
                .max { ($0.startTime ?? 0) < ($1.startTime ?? 0) }
        }
        let snapshot = newest.map { FloatProcessTable.shellSnapshot(pid: $0.pid) }
        let paneTTY = root.flatMap { root in
            candidates.first { $0.pid == root.pid && $0.startTime == root.startTime }?.controllingTTY
        }
        return FloatNudgeGate.foregroundRefusal(snapshot: snapshot, claudeStart: newest?.startTime, paneTTY: paneTTY)
    }

    /// Paste semantics: Ghostty wraps the text in bracketed paste when the terminal enabled mode 2004.
    /// Then exactly one Enter key press. Callers must pass `liveNudgeRefusal` first.
    /// False when the pane has no terminal surface to type into (nothing was sent).
    @discardableResult
    static func typeAndSubmit(_ text: String, to pane: Ghostty.SurfaceView) -> Bool {
        #if DEBUG
        if let automationSubmit { return automationSubmit(text, pane) }
        #endif
        guard let model = pane.surfaceModel else { return false }
        MainActor.assumeIsolated {
            model.sendText(text)
            model.sendKeyEvent(.init(key: .enter, action: .press, mods: []))
            model.sendKeyEvent(.init(key: .enter, action: .release, mods: []))
        }
        return true
    }

    /// Opens a preset in a new pane. Runs on the main thread (FloatBrowserControl.run is main-only).
    /// Logs the preset name and target only, never the command.
    static func launchPreset(_ args: [String: Any], callerPaneID: String) -> Result<FloatBrowserControl.Output, FloatBrowserControl.ControlError> {
        switch FloatControllerPresets.parseLaunch(args, presets: FloatPresetStore.shared.presets) {
        case .failure(let refusal):
            return .success(.init(text: verdict("refused", refusal.message)))
        case .success(let request):
            let created = FloatPresetLauncher.launch(request.preset, target: request.target.launcherTarget)
            FloatEvents.record("controller_launch", paneID: callerPaneID,
                               fields: ["preset": request.preset.name, "target": request.target.rawValue])
            return .success(.init(text: created.map { $0.id.uuidString } ?? "launched"))
        }
    }

    // MARK: Helpers

    /// Process table for supervised client state (a test seam in DEBUG).
    static func clientCandidates() -> [FloatProcessCandidate] {
        #if DEBUG
        if let automationCandidates { return automationCandidates() }
        #endif
        return FloatProcessTable.candidates()
    }

    #if DEBUG
    static var automationCandidates: (() -> [FloatProcessCandidate])?
    /// Scoped by the test fixture; nil preserves the live resolver.
    static var automationResumeFacts: ((FloatPaneResume.Request) -> FloatPaneResume.Facts)?
    static var automationSubmit: ((String, Ghostty.SurfaceView) -> Bool)?
    /// Codex send seams: the paste alone, the Enter alone, and the fresh screen read.
    static var automationPaste: ((String, Ghostty.SurfaceView) -> Bool)?
    static var automationEnter: ((Ghostty.SurfaceView) -> Void)?
    static var automationScreens: ((Ghostty.SurfaceView) -> (viewport: String, active: String)?)?
    static var automationSurface: ((String) -> Ghostty.SurfaceView?)?
    static var automationPanes: (() -> [(pane: Ghostty.SurfaceView, window: TerminalController)])?

    static func automationTypeResume(paneID: String, pane: Ghostty.SurfaceView,
                                     root: FloatPaneRoot, sessionID: String,
                                     finish: @escaping (FloatResumeOutcome) -> Void) {
        typeResume(paneID: paneID, pane: pane, root: root, sessionID: sessionID, finish: finish)
    }
    #endif


    static func allPanes() -> [(pane: Ghostty.SurfaceView, window: TerminalController)] {
        #if DEBUG
        if let automationPanes { return automationPanes() }
        #endif
        return TerminalController.all.flatMap { controller in
            controller.surfaceTree.map { (pane: $0, window: controller) }
        }
    }

    static func surface(_ paneID: String) -> Ghostty.SurfaceView? {
        #if DEBUG
        if let automationSurface { return automationSurface(paneID) }
        #endif
        return UUID(uuidString: paneID).flatMap { (NSApp.delegate as? AppDelegate)?.findSurface(forUUID: $0) }
    }

    private static func verdict(_ status: String, _ reason: String? = nil) -> String {
        let object: [String: Any] = ["status": status, "reason": reason.map { $0 as Any } ?? NSNull()]
        return json(object)
    }

    static func json(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])) ?? Data("null".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// The integrity stamp of the stored controller designation (audit 12/11): the pane and session IDs
/// plus a hex HMAC-SHA256 keyed by 32 random bytes in a self-only login Keychain item. A pair
/// written by another process has no valid stamp and loads as "no controller".
enum FloatControllerStamp {
    static let keyLength = 32

    static var service: String { (Bundle.main.bundleIdentifier ?? "do.float.term") + ".controller" }

    static func store() -> FloatSecretStore {
        FloatKeychainSecretStore(service: service, account: "hmac", label: "Floaterm controller designation key")
    }

    /// The key, created on first use; nil in the unit-test host or when the Keychain refuses
    /// (then nothing is trusted from the defaults and the owner designates again after a relaunch).
    static func key(store: FloatSecretStore = store(),
                    selfApp: String? = FloatKeychainAccessCheck.selfApp) -> SymmetricKey? {
        keyMaybeNew(store: store, selfApp: selfApp)?.key
    }

    /// The key and whether this call created it. Created = the first launch of a build with stamps
    /// (or the item was lost): the designation stored before then is adopted only after the owner
    /// confirms it in the app with Touch ID (`load` / `LoadDecision.askAdopt`), never silently.
    static func keyMaybeNew(store: FloatSecretStore = store(),
                            selfApp: String? = FloatKeychainAccessCheck.selfApp) -> (key: SymmetricKey, created: Bool)? {
        guard !FloatTerm.isUnitTestHost else { return nil }
        switch store.trustedRead(selfApp: selfApp) {
        case .found(let data):
            return data.count == keyLength ? (SymmetricKey(data: data), false) : nil
        case .missing:
            let bytes = FloatAPIAppStore.secureRandom(keyLength)
            return store.replace(with: bytes) == .added ? (SymmetricKey(data: bytes), true) : nil
        case .failed:
            return nil
        }
    }

    /// The key only when it already exists; never creates one, so the `created` signal behind
    /// `LoadDecision.askAdopt` stays with `load`. Used to sign the saved layout (FloatLayoutIntegrity).
    static func existingKey(store: FloatSecretStore = store(),
                            selfApp: String? = FloatKeychainAccessCheck.selfApp) -> SymmetricKey? {
        guard !FloatTerm.isUnitTestHost else { return nil }
        guard case .found(let data) = store.trustedRead(selfApp: selfApp), data.count == keyLength else { return nil }
        return SymmetricKey(data: data)
    }

    /// Pure: the bytes the MAC covers. Length-prefixed so pane and session can't be re-split.
    static func message(pane: String?, session: String?) -> Data {
        let parts = ["floaterm-controller-v1", pane ?? "", session ?? ""]
        return Data(parts.map { "\($0.utf8.count):\($0)" }.joined(separator: "\n").utf8)
    }

    static func mac(pane: String?, session: String?, key: SymmetricKey) -> String {
        FloatAPIAppStore.hex(Data(HMAC<SHA256>.authenticationCode(for: message(pane: pane, session: session), using: key)))
    }

    /// Pure: the stored pair when its stamp verifies; nil otherwise (or when nothing is stored).
    static func verified(pane: String?, session: String?, stamp: String?, key: SymmetricKey?) -> (pane: String?, session: String?)? {
        let pane = pane.flatMap { $0.isEmpty ? nil : $0 }, session = session.flatMap { $0.isEmpty ? nil : $0 }
        guard pane != nil || session != nil else { return nil }
        guard let key, let stored = stamp.flatMap(FloatAPIAppStore.unhex), stored.count == 32,
              HMAC<SHA256>.isValidAuthenticationCode(stored, authenticating: message(pane: pane, session: session), using: key)
        else { return nil }
        return (pane, session)
    }

    /// What `load` does with the stored pair (audit 12/11 M1). A pair that does not verify is never
    /// adopted silently: with a freshly created key (first launch with stamps, or the Keychain item was
    /// lost, so an old stamp can no longer verify) the owner is asked in the app; otherwise it is rejected.
    enum LoadDecision: Equatable {
        /// Nothing stored.
        case none
        case trust(pane: String?, session: String?)
        case reject(reason: String)
        /// Rejected for now (`reason`: missing_stamp or bad_stamp); adopted only after the owner
        /// confirms with Touch ID.
        case askAdopt(pane: String?, session: String?, reason: String)

        /// The `controller_stamp_rejected` reason, nil when nothing is rejected.
        var rejectReason: String? {
            switch self {
            case .none, .trust: return nil
            case .reject(let reason): return reason
            case .askAdopt(_, _, let reason): return reason
            }
        }
    }

    /// Pure decision behind `load`.
    static func loadDecision(pane: String?, session: String?, stamp: String?, key: SymmetricKey,
                             keyCreated: Bool) -> LoadDecision {
        let pane = pane.flatMap { $0.isEmpty ? nil : $0 }, session = session.flatMap { $0.isEmpty ? nil : $0 }
        guard pane != nil || session != nil else { return .none }
        if let trusted = verified(pane: pane, session: session, stamp: stamp, key: key) {
            return .trust(pane: trusted.pane, session: trusted.session)
        }
        let reason = (stamp?.isEmpty ?? true) ? "missing_stamp" : "bad_stamp"
        return keyCreated ? .askAdopt(pane: pane, session: session, reason: reason) : .reject(reason: reason)
    }

    /// Called under FloatController's lock: never shows UI here. The owner question runs later on main.
    static func load(_ defaults: UserDefaults) -> (pane: String?, session: String?)? {
        guard let found = keyMaybeNew() else { return nil }
        let decision = loadDecision(pane: defaults.string(forKey: FloatController.defaultsKey),
                                    session: defaults.string(forKey: FloatController.sessionDefaultsKey),
                                    stamp: defaults.string(forKey: FloatController.stampDefaultsKey),
                                    key: found.key, keyCreated: found.created)
        if let reason = decision.rejectReason, !FloatTerm.isUnitTestHost {
            FloatEvents.record("controller_stamp_rejected", paneID: "", fields: ["reason": reason])
        }
        switch decision {
        case .trust(let pane, let session):
            return (pane, session)
        case .askAdopt(let pane, let session, _):
            if !FloatTerm.isUnitTestHost {
                DispatchQueue.main.async { askToAdopt(pane: pane, session: session) }
            }
            return nil
        case .none, .reject:
            return nil
        }
    }

    /// Adopts the unstamped pair only on the owner's in-app yes (Touch ID), and only while nothing
    /// was designated in the meantime. Without that yes the designation stays empty.
    private static func askToAdopt(pane: String?, session: String?) {
        FloatControllerOwnerAsk.ask(.adopt(pane: pane, session: session)) { yes in
            FloatEvents.record("controller_stamp_adopt", paneID: pane ?? "", fields: ["granted": yes])
            guard yes, FloatController.paneID == nil, FloatController.sessionID == nil else { return }
            FloatController.designate(paneID: pane ?? "", sessionID: session)
        }
    }

    static func save(pane: String?, session: String?, to defaults: UserDefaults, key: SymmetricKey? = key()) {
        func set(_ value: String?, _ name: String) {
            if let value, !value.isEmpty { defaults.set(value, forKey: name) } else { defaults.removeObject(forKey: name) }
        }
        set(pane, FloatController.defaultsKey)
        set(session, FloatController.sessionDefaultsKey)
        set(key.map { mac(pane: pane, session: session, key: $0) }, FloatController.stampDefaultsKey)
    }
}
