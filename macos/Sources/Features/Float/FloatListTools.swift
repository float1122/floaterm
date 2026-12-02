import Foundation

/// lists_all / list_get / list_refresh / list_define for any pane's Claude, list_approve for the controller.
/// Reads never carry more than the stored (masked) rows; answers about failures name only the list, the row
/// count and a reason code.
enum FloatListTools {
    static let names: Set<String> = ["lists_all", "list_get", "list_refresh", "list_define", "list_approve"]
    static let defaultLimit = 100
    static let maxLimit = FloatListRules.maxRows

    static func handles(_ tool: String) -> Bool { names.contains(tool) }

    static func execute(tool: String, args: [String: Any], isController: Bool, caller: String,
                        refresher: FloatListRefresher) -> Result<String, FloatBrowserControl.ControlError> {
        let now = refresher.now()
        switch tool {
        case "lists_all":
            var object: [String: Any] = ["lists": refresher.store.all().map { $0.summary(now: now) }]
            if isController { object["pending"] = FloatListDefine.pending(folder: refresher.folder).compactMap { $0["name"] } }
            return .success(json(object))
        case "list_get":
            guard let name = args["name"] as? String, FloatListRules.isValidName(name) else { return refuse("name 이 올바르지 않아 ([a-z0-9-] 1~32자)") }
            guard let list = refresher.store.read(name) else { return refuse("\(name) 목록이 아직 없어. lists_all 로 이름을 확인해") }
            let limit = min(max((args["limit"] as? NSNumber)?.intValue ?? defaultLimit, 1), maxLimit)
            return .success(json(list.page(now: now, limit: limit)))
        case "list_refresh":
            guard let name = args["name"] as? String, FloatListRules.isValidName(name) else { return refuse("name 이 올바르지 않아") }
            let outcome = refresher.refresh(name, manual: true)
            let text = describe(outcome, name: name)
            if case .refreshed = outcome { return .success(text) }
            return refuse(text)
        case "list_define":
            guard let name = args["name"] as? String, let command = args["command"] as? String else {
                return refuse("name 과 command 가 필요해")
            }
            let ttl = (args["ttlSec"] as? NSNumber)?.intValue
            switch FloatListDefine.request(name: name, command: command, ttlSec: ttl, requestedBy: caller,
                                           folder: refresher.folder, now: now) {
            case .failure(let problem): return refuse("\(name) 요청을 받지 않았어 (\(problem.code))")
            case .success:
                return .success("\(name) 정의 요청을 큐에 넣었어. 컨트롤러가 list_approve 로 승인하면 설치되고, 그때부터 \(FloatListRules.clampTTL(ttl))초마다 갱신돼")
            }
        case "list_approve":
            guard isController else { return refuse("list_approve 는 컨트롤러 패널만 쓸 수 있어") }
            guard let name = args["name"] as? String, !name.isEmpty else {
                return .success(json(["pending": FloatListDefine.pending(folder: refresher.folder)]))
            }
            if args["reject"] as? Bool == true {
                switch FloatListDefine.reject(name: name, folder: refresher.folder) {
                case .failure(let problem): return refuse("\(name) 거절 못 했어 (\(problem.code))")
                case .success: return .success("\(name) 요청을 거절했어")
                }
            }
            switch FloatListDefine.approve(name: name, folder: refresher.folder) {
            case .failure(let problem): return refuse("\(name) 설치 못 했어 (\(problem.code))")
            case .success: return .success("\(name) 수집기를 설치했어. 다음 갱신(30초 안)부터 목록이 생겨")
            }
        default:
            return refuse("알 수 없는 목록 도구: \(tool)")
        }
    }

    /// Tool text for a refresh outcome: the list name, the row count or a reason code, nothing else.
    static func describe(_ outcome: FloatListRefresher.Outcome, name: String) -> String {
        switch outcome {
        case .refreshed(let rows): return "\(name) 갱신했어 (행 \(rows)개)"
        case .alreadyRunning: return "\(name) 은 지금 갱신 중이야"
        case .rateLimited(let seconds): return "\(name) 은 30초에 한 번만 갱신할 수 있어 (\(seconds)초 뒤 다시)"
        case .failed(let code): return "\(name) 갱신 실패 (\(code)). 이전 목록은 그대로야"
        case .unknown: return "\(name) 이라는 목록이 없어. lists_all 로 이름을 확인해"
        }
    }

    // MARK: Live

    static func run(tool: String, callerPaneID: String, args: [String: Any], completion: @escaping FloatBrowserControl.Completion) {
        let isController = FloatController.isController(callerPaneID)
        let caller = FloatPaneRoleStore.shared.role(of: callerPaneID) ?? "pane-" + String(callerPaneID.prefix(8))
        // Collectors may run for a while: never on the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            let result = execute(tool: tool, args: args, isController: isController, caller: caller, refresher: FloatListsLive.shared)
            DispatchQueue.main.async {
                if tool == "list_define", case .success = result {
                    FloatEvents.record("list_define_requested", paneID: callerPaneID, fields: ["name": args["name"] as? String ?? ""])
                }
                completion(result.map { .init(text: $0) })
            }
        }
    }

    private static func refuse(_ message: String) -> Result<String, FloatBrowserControl.ControlError> {
        .failure(.init(message: message))
    }

    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
