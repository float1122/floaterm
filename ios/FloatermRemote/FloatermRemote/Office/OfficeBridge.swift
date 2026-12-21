import Foundation
import WebKit

/// Error codes the 3D office page sees through `window.__floatHost` (bridge spec v1, walk/BRIDGE.md).
/// Codes only, never text.
enum OfficeBridgeError: String, Error, Equatable, CaseIterable {
    case cancelled
    case denied
    case invalid
    case notFound = "not_found"
    case rateLimited = "rate_limited"
    case offline
    case tooLarge = "too_large"
    case failed
}

/// One checked `act(kind, payload)` from the page. Values are already trimmed.
enum OfficeAction: Equatable {
    case order(agentID: String, session: String, text: String)
    case todo(agentID: String, session: String, title: String)
    case decide(id: String, choice: String)
    /// Withdraw a decision request (`quests[]` id).
    case withdraw(id: String)
    /// A note on a decision request (`quests[]` id).
    case note(id: String, text: String)
    /// A note on a 막힘 entry (`blocked[]` id, uppercase UUID).
    case blockedNote(id: String, text: String)

    /// "order" | "todo" | "decide" | "withdraw" | "note" | "blocked_note".
    var kind: String {
        switch self {
        case .order: "order"
        case .todo: "todo"
        case .decide: "decide"
        case .withdraw: "withdraw"
        case .note: "note"
        case .blockedNote: "blocked_note"
        }
    }

    /// The payload sent to the Mac, with the page's field names.
    var payload: [String: String] {
        switch self {
        case .order(let agentID, let session, let text): ["agentId": agentID, "session": session, "text": text]
        case .todo(let agentID, let session, let title): ["agentId": agentID, "session": session, "title": title]
        case .decide(let id, let choice): ["id": id, "choice": choice]
        case .withdraw(let id): ["id": id]
        case .note(let id, let text), .blockedNote(let id, let text): ["id": id, "text": text]
        }
    }

    /// Headline of the confirm sheet.
    var confirmTitle: String {
        switch self {
        case .order: "이 지시를 보낼까?"
        case .todo: "이 할 일을 넣을까?"
        case .decide: "이렇게 결정할까?"
        case .withdraw: "이 결정 요청을 취소할까?"
        case .note: "이 의견을 보낼까?"
        case .blockedNote: "막힌 일에 의견 보낼까?"
        }
    }
}

/// What the confirm sheet shows for one action, taken from the office data the app itself fetched, never from
/// the page's payload: the agent's name for order/todo, the decision's title and chosen option for decide.
struct OfficeConfirmModel: Equatable {
    let action: OfficeAction
    /// The agent's name from the fetched office (order/todo); nil for decide.
    let target: String?
    /// From the fetched office: the decision's title (decide/withdraw/note) or the 막힘 entry's title
    /// (blocked_note); nil for order/todo.
    let decisionTitle: String?
    /// The chosen option's label from the fetched office (decide); nil otherwise.
    let choiceLabel: String?
    /// `generatedAt` of the fetched office this sheet was built from; sent with the act so the Mac can refuse a
    /// stale one.
    let generatedAt: String

    var headline: String { action.confirmTitle }

    /// What will be sent, shown whole.
    var preview: String {
        switch action {
        case .order(_, _, let text): text
        case .todo(_, _, let title): title
        case .decide: "\(decisionTitle ?? "")\n선택: \(choiceLabel ?? "")"
        case .withdraw: decisionTitle ?? ""
        case .note(_, let text), .blockedNote(_, let text): "\(decisionTitle ?? "")\n의견: \(text)"
        }
    }

    /// Longest decision title or option label shown.
    static let maxShown = 200

    /// nil = the agent or decision/option is not (exactly once) in `office`, or `office` has no valid `generatedAt`
    /// (`OfficeBridge.isGeneratedAt`): the act is invalid, no sheet.
    /// order/todo: exactly one `offices[].agents[]` entry with this id and a clean `name`. decide: exactly one
    /// `quests[]` entry with this id and a clean `title`; `choice` is one letter a–z found exactly once in its
    /// `optionIds`, and the option at that index is a clean label. withdraw/note: exactly one `quests[]` entry
    /// with this id and a clean `title`. blocked_note: exactly one `blocked[]` entry with this id and a clean
    /// `title`. The page's `session` text is never used.
    static func make(act: OfficeAction, office: [String: Any]?) -> OfficeConfirmModel? {
        guard let office, OfficeBridge.isGeneratedAt(office["generatedAt"]),
              let generatedAt = office["generatedAt"] as? String else { return nil }
        switch act {
        case .order(let agentID, _, _), .todo(let agentID, _, _):
            let rooms = (office["offices"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
            let matches = rooms.flatMap { room in
                (room["agents"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }.filter { $0["id"] as? String == agentID }
            }
            guard matches.count == 1,
                  let name = OfficeBridge.cleanLine(matches[0]["name"] as? String, max: OfficeBridge.maxSession, allowEmpty: false)
            else { return nil }
            return OfficeConfirmModel(action: act, target: name, decisionTitle: nil, choiceLabel: nil, generatedAt: generatedAt)
        case .decide(let id, let choice):
            let quests = (office["quests"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }.filter { $0["id"] as? String == id }
            guard quests.count == 1 else { return nil }
            let quest = quests[0]
            let scalars = Array(choice.unicodeScalars)
            guard scalars.count == 1, (0x61...0x7A).contains(scalars[0].value),
                  let title = OfficeBridge.cleanLine(quest["title"] as? String, max: maxShown, allowEmpty: false),
                  let optionIDs = quest["optionIds"] as? [Any], let options = quest["options"] as? [Any] else { return nil }
            let hits = optionIDs.indices.filter { optionIDs[$0] as? String == choice }
            guard hits.count == 1, hits[0] < options.count,
                  let label = OfficeBridge.cleanLine(options[hits[0]] as? String, max: maxShown, allowEmpty: false) else { return nil }
            return OfficeConfirmModel(action: act, target: nil, decisionTitle: title, choiceLabel: label, generatedAt: generatedAt)
        case .withdraw(let id), .note(let id, _):
            guard let title = uniqueTitle(office["quests"], id: id) else { return nil }
            return OfficeConfirmModel(action: act, target: nil, decisionTitle: title, choiceLabel: nil, generatedAt: generatedAt)
        case .blockedNote(let id, _):
            guard let title = uniqueTitle(office["blocked"], id: id) else { return nil }
            return OfficeConfirmModel(action: act, target: nil, decisionTitle: title, choiceLabel: nil, generatedAt: generatedAt)
        }
    }

    /// The clean `title` (at most `maxShown`) of the one entry of `list` (an array) whose `id` is exactly `id`.
    private static func uniqueTitle(_ list: Any?, id: String) -> String? {
        let matches = (list as? [Any] ?? []).compactMap { $0 as? [String: Any] }.filter { $0["id"] as? String == id }
        guard matches.count == 1 else { return nil }
        return OfficeBridge.cleanLine(matches[0]["title"] as? String, max: maxShown, allowEmpty: false)
    }
}

/// What actually goes to the Mac after the owner confirmed: the page's action plus, from the app's own fetched
/// office (never from the page), the option label the sheet showed (decide) and the office's `generatedAt`.
struct OfficeSignedAct: Equatable {
    let action: OfficeAction
    /// The sheet's `choiceLabel` for decide; nil for order/todo.
    let label: String?
    let generatedAt: String
    /// Kept with the signed act through retries of the request.
    let clientId: String?

    init(action: OfficeAction, label: String?, generatedAt: String, clientId: String = UUID().uuidString) {
        self.action = action
        self.label = label
        self.generatedAt = generatedAt
        switch action {
        case .order, .todo: self.clientId = clientId
        default: self.clientId = nil
        }
    }

    /// The act for exactly what `model`'s sheet showed.
    init(model: OfficeConfirmModel, clientId: String = UUID().uuidString) {
        self.init(action: model.action, label: model.choiceLabel, generatedAt: model.generatedAt, clientId: clientId)
    }
}

/// A message posted by the injected script.
enum OfficeBridgeRequest: Equatable {
    case getOffice
    case pageRendered
    case pageFailed
    case fetchTimedOut
    case act(OfficeAction)
}

/// A signed request to the Mac, before signing/sealing (RemoteClient.request does that).
struct OfficeHTTPRequest {
    let method: String
    let path: String
    let body: [String: Any]?
    /// true = bio key (Face ID).
    let write: Bool
}

enum OfficeBridge {
    /// `window.webkit.messageHandlers.<handlerName>` (reply handler, page content world).
    static let handlerName = "floatHost"
    static let maxText = 500
    /// The Mac's to-do store keeps titles up to 200 characters.
    static let maxTitle = 200
    static let maxChoice = 30
    static let maxSession = 100
    static let maxDecisionID = 8
    /// Longest office `generatedAt` accepted (same cap as the Mac).
    static let maxGeneratedAt = 40
    /// Shown natively to the owner when the Mac answers `stale` (the page itself only gets `invalid`).
    static let staleNotice = "사무실을 새로고침한 뒤 다시 해줘."

    /// A usable office `generatedAt`: a clean line of at most `maxGeneratedAt` that parses as ISO 8601 (with or
    /// without fractional seconds).
    static func isGeneratedAt(_ value: Any?) -> Bool {
        guard let text = value as? String, cleanLine(text, max: maxGeneratedAt, allowEmpty: false) == text else { return false }
        return isoDate(text) != nil
    }

    /// ISO 8601 internet date-time, with or without fractional seconds.
    static func isoDate(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }

    /// Injected at document start in the page world: defines `window.__floatHost = { version: 1, getOffice(), act(kind, payload) }`.
    /// The handler is captured once, so later changes to `window.webkit` by the page do not redirect it.
    static let userScriptSource = """
    (() => {
      'use strict';
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(handlerName);
      if (!handler) { return; }
      const post = (message) => handler.postMessage(message);
      const host = Object.freeze({
        version: 1,
        getOffice: () => post({ op: 'getOffice' }),
        report: (op) => post({ op }).catch(() => {}),
        act: (kind, payload) => post({ op: 'act', kind: kind, payload: payload }),
      });
      Object.defineProperty(window, '__floatHost', { value: host, writable: false, configurable: false, enumerable: false });
      window.addEventListener('error', (event) => {
        if (event.target === window || event.target instanceof HTMLScriptElement ||
            (event.target instanceof HTMLLinkElement && event.target.rel === 'stylesheet')) host.report('pageFailed');
      }, true);
      window.addEventListener('unhandledrejection', () => host.report('pageFailed'));
      window.addEventListener('webglcontextlost', () => host.report('pageFailed'), true);
    })();
    """

    /// Body of a script message: `{ op: "getOffice" }` or `{ op: "act", kind, payload }`.
    static func parseMessage(_ body: Any) -> Result<OfficeBridgeRequest, OfficeBridgeError> {
        guard let object = body as? [String: Any], let op = object["op"] as? String else { return .failure(.invalid) }
        switch op {
        case "getOffice": return .success(.getOffice)
        case "pageRendered" where object.count == 1: return .success(.pageRendered)
        case "pageFailed" where object.count == 1: return .success(.pageFailed)
        case "fetchTimedOut" where object.count == 1: return .success(.fetchTimedOut)
        case "act": return parseAction(kind: object["kind"], payload: object["payload"]).map(OfficeBridgeRequest.act)
        default: return .failure(.invalid)
        }
    }

    /// App-side pre-check of `act(kind, payload)`; anything off is `.invalid` and never reaches the Mac.
    static func parseAction(kind: Any?, payload: Any?) -> Result<OfficeAction, OfficeBridgeError> {
        guard let kind = kind as? String, let object = payload as? [String: Any] else { return .failure(.invalid) }
        let expected: Set<String>
        switch kind {
        case "order": expected = ["agentId", "session", "text"]
        case "todo": expected = ["agentId", "session", "title"]
        case "decide": expected = ["id", "choice"]
        case "withdraw": expected = ["id"]
        case "note", "blocked_note": expected = ["id", "text"]
        default: return .failure(.invalid)
        }
        guard Set(object.keys) == expected else { return .failure(.invalid) }
        var fields: [String: String] = [:]
        for key in expected {
            guard let value = object[key] as? String else { return .failure(.invalid) }
            fields[key] = value
        }
        switch kind {
        case "decide":
            guard let id = fields["id"], isDecisionID(id), let choice = cleanLine(fields["choice"], max: maxChoice, allowEmpty: false) else {
                return .failure(.invalid)
            }
            return .success(.decide(id: id, choice: choice))
        case "withdraw":
            guard let id = fields["id"], isDecisionID(id) else { return .failure(.invalid) }
            return .success(.withdraw(id: id))
        case "note", "blocked_note":
            guard let id = fields["id"], kind == "note" ? isDecisionID(id) : isBlockedID(id),
                  let text = cleanLine(fields["text"], max: maxText, allowEmpty: false) else { return .failure(.invalid) }
            return .success(kind == "note" ? .note(id: id, text: text) : .blockedNote(id: id, text: text))
        default:
            guard let agentID = fields["agentId"], isAgentID(agentID),
                  let session = cleanLine(fields["session"], max: maxSession, allowEmpty: true) else { return .failure(.invalid) }
            if kind == "order" {
                guard let text = cleanLine(fields["text"], max: maxText, allowEmpty: false) else { return .failure(.invalid) }
                return .success(.order(agentID: agentID, session: session, text: text))
            }
            guard let title = cleanLine(fields["title"], max: maxTitle, allowEmpty: false) else { return .failure(.invalid) }
            return .success(.todo(agentID: agentID, session: session, title: title))
        }
    }

    /// `^mac-[0-9a-f]{8}$`.
    static func isAgentID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 12, value.hasPrefix("mac-") else { return false }
        return bytes[4...].allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// 1–8 of `[0-9A-Za-z-]`, not starting with `-` (same rule as the Mac).
    static func isDecisionID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...maxDecisionID).contains(bytes.count), bytes.first != 0x2D else { return false }
        return bytes.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D }
    }

    /// An uppercase UUID, exactly `XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX` of `[0-9A-F]` (the Mac's todo id).
    static func isBlockedID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 36 else { return false }
        return bytes.indices.allSatisfy { index in
            [8, 13, 18, 23].contains(index) ? bytes[index] == 0x2D : (0x30...0x39).contains(bytes[index]) || (0x41...0x46).contains(bytes[index])
        }
    }

    /// Trimmed one-line text within `max` scalars and without control/format characters, or nil.
    static func cleanLine(_ value: String?, max: Int, allowEmpty: Bool) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard allowEmpty || !trimmed.isEmpty, trimmed.unicodeScalars.count <= max,
              !trimmed.unicodeScalars.contains(where: RemoteCommand.isUnsafe) else { return nil }
        return trimmed
    }

    /// Signed `GET /v1/office`.
    static let officeRequest = OfficeHTTPRequest(method: "GET", path: "/v1/office", body: nil, write: false)

    /// Bio-signed `POST /v1/office/act`. The app adds `generatedAt`, `clientId` for order/todo and `label` for decide.
    static func actRequest(_ act: OfficeSignedAct) -> OfficeHTTPRequest {
        var payload = act.action.payload
        if case .decide = act.action, let label = act.label { payload["label"] = label }
        var body: [String: Any] = ["kind": act.action.kind, "payload": payload, "generatedAt": act.generatedAt]
        if let clientId = act.clientId { body["clientId"] = clientId }
        return OfficeHTTPRequest(method: "POST", path: "/v1/office/act", body: body, write: true)
    }

    /// getOffice failure → offline | denied | too_large | failed.
    static func officeError(_ error: Error) -> OfficeBridgeError {
        switch error {
        case RemoteTransportError.unreachable, RemoteClientError.notPaired, OfficePageFailure.locked:
            return .offline
        case RemoteClientError.server(let status, let code), RemoteClientError.refused(let status, let code, _):
            if code == "too_large" || status == 413 { return .tooLarge }
            if code == "denied" || status == 401 || status == 403 { return .denied }
            return .failed
        default:
            return .failed
        }
    }

    /// Shown natively instead of an error when the Mac has no office.json yet (no collector connected).
    static let notConnectedNotice = "수집기를 연결하면 사무실이 보여요"
    /// The public docs section that explains office.json and agent-map.json.
    static let collectorDocsURL = URL(string: "https://github.com/float1122/floaterm/blob/main/docs/floaterm/MOBILE-PROTOCOL.md#connecting-a-collector")!

    /// The Mac answered `GET /v1/office` with `not_connected`: no collector has written office.json yet.
    /// The page still gets `failed`; the app shows `notConnectedNotice` over it.
    static func isNotConnected(_ error: Error) -> Bool {
        switch error {
        case RemoteClientError.server(_, let code), RemoteClientError.refused(_, let code, _):
            code == "not_connected"
        default:
            false
        }
    }

    /// Specific owner messages for stale acts and relay refusals. The page still receives its bridge error code.
    static func ownerNotice(_ error: Error) -> String? {
        switch error {
        case RemoteClientError.server(_, let code), RemoteClientError.refused(_, let code, _):
            switch code {
            case "stale": return staleNotice
            case "remote_host_unknown": return "이 사무실의 맥 미니 역할을 찾지 못했어."
            case "remote_unreachable": return "맥 미니에 지시를 전달하지 못했어. 연결을 확인해줘."
            case "secret_like": return "비밀번호나 토큰 같은 값이 들어 있어서 보내지 않았어."
            default: return nil
            }
        default:
            return nil
        }
    }

    /// act failure → cancelled | denied | invalid | not_found | rate_limited | offline | failed.
    /// An error that is not the protocol's own came from signing with the bio key: Face ID declined or cancelled.
    /// The Mac's `stale` reaches the page as `invalid` (see `ownerNotice`).
    static func actError(_ error: Error) -> OfficeBridgeError {
        switch error {
        case RemoteTransportError.unreachable, RemoteClientError.notPaired:
            return .offline
        case RemoteClientError.server(let status, let code), RemoteClientError.refused(let status, let code, _):
            switch code {
            case "invalid", "stale", "secret_like": return .invalid
            case "not_found", "remote_host_unknown": return .notFound
            case "remote_unreachable": return .offline
            case "rate_limited": return .rateLimited
            case "denied": return .denied
            default: break
            }
            switch status {
            case 400, 422: return .invalid
            case 404: return .notFound
            case 429: return .rateLimited
            case 401, 403: return .denied
            default: return .failed
            }
        case is RemoteClientError, is RemoteTransportError:
            return .failed
        default:
            return .cancelled
        }
    }

    /// `{ ok: true, data }` or `{ ok: false, error }`.
    static func officeReply(_ result: Result<[String: Any], OfficeBridgeError>) -> [String: Any] {
        switch result {
        case .success(let data): ["ok": true, "data": data]
        case .failure(let error): ["ok": false, "error": error.rawValue]
        }
    }

    /// `{ ok: true }`, `{ ok: true, held: true }` (the Mac kept the act as a to-do) or `{ ok: false, error }`.
    static func actReply(_ result: Result<Void, OfficeBridgeError>, held: Bool = false) -> [String: Any] {
        switch result {
        case .success: held ? ["ok": true, "held": true] : ["ok": true]
        case .failure(let error): ["ok": false, "error": error.rawValue]
        }
    }

    /// true only for a JSON `true` (not 1, not "true").
    static func isJSONTrue(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    /// Bridge messages are taken only from the main frame showing `floaterm-office://walk/...`.
    static func acceptsSender(isMainFrame: Bool, url: URL?) -> Bool {
        isMainFrame && OfficeScheme.isPageURL(url)
    }
}

enum OfficeNavigationDecision: Equatable {
    case allow
    case cancel
}

/// The page is served by `OfficeSchemeHandler` at `floaterm-office://walk/...`, never from file://.
enum OfficeScheme {
    static let scheme = "floaterm-office"
    static let host = "walk"
    static let indexURL = URL(string: "floaterm-office://walk/index.html")!

    /// true only for `floaterm-office://walk/...` (no port, no user info).
    static func isPageURL(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == scheme, url.host == host else { return false }
        return url.port == nil && url.user == nil && url.password == nil
    }
}

/// Only `floaterm-office://walk/...` loads, and only in the main frame; everything else (file://, web, other
/// schemes, other hosts, subframes, new windows) is cancelled.
enum OfficeNavigationPolicy {
    static func decide(url: URL?, isMainFrame: Bool) -> OfficeNavigationDecision {
        isMainFrame && OfficeScheme.isPageURL(url) ? .allow : .cancel
    }
}

/// What the scheme handler answers for one request.
enum OfficeSchemeResponse: Equatable {
    /// A regular file inside the folder (symlinks resolved) and its Content-Type.
    case file(URL, mimeType: String)
    case notFound
}

/// Maps `floaterm-office://walk/<path>` to a file in the bundled folder. The resolved path must stay inside the
/// folder: `..`, encoded dots, symlinks out, directories, unknown types, other hosts/schemes are `.notFound`.
/// Query and fragment are ignored.
enum OfficeSchemeResolver {
    static func resolve(_ url: URL, folder: URL) -> OfficeSchemeResponse {
        guard OfficeScheme.isPageURL(url) else { return .notFound }
        return resolvePath(of: url, in: folder)
    }

    /// The URL's path as a regular file inside `folder` (the scheme/host check is the caller's). Shared with the
    /// mini apps' `floaterm-mini://` handler.
    static func resolvePath(of url: URL, in folder: URL) -> OfficeSchemeResponse {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let path = components.percentEncodedPath.removingPercentEncoding,
              path.hasPrefix("/"), !path.contains("\0"), !path.contains("\\") else { return .notFound }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        guard !segments.isEmpty, segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let last = segments.last, let mime = mimeType(forPathExtension: (last as NSString).pathExtension) else { return .notFound }
        let base = folder.standardizedFileURL.resolvingSymlinksInPath()
        let file = segments.reduce(base) { $0.appendingPathComponent($1) }.resolvingSymlinksInPath()
        guard file.path.hasPrefix(base.path + "/") else { return .notFound }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return .notFound }
        return .file(file, mimeType: mime)
    }

    /// html, js, css, png, json, svg; nil for anything else.
    static func mimeType(forPathExtension ext: String) -> String? {
        switch ext.lowercased() {
        case "html": "text/html"
        case "js": "text/javascript"
        case "css": "text/css"
        case "png": "image/png"
        case "json": "application/json"
        case "svg": "image/svg+xml"
        default: nil
        }
    }
}

/// Serves the bundled `walk/` folder for `floaterm-office://` (200 with Content-Type, or 404). Local files only.
final class OfficeSchemeHandler: NSObject, WKURLSchemeHandler {
    let folder: URL

    init(folder: URL) {
        self.folder = folder
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let request = urlSchemeTask.request
        let url = request.url ?? OfficeScheme.indexURL
        let method = request.httpMethod ?? "GET"
        Self.answer(urlSchemeTask, url: url, resolved: method == "GET" ? OfficeSchemeResolver.resolve(url, folder: folder) : .notFound)
    }

    /// 200 with the file and its Content-Type, or an empty 404. Shared with the mini apps' handler.
    static func answer(_ urlSchemeTask: any WKURLSchemeTask, url: URL, resolved: OfficeSchemeResponse) {
        guard case .file(let file, let mime) = resolved, let data = try? Data(contentsOf: file) else {
            let headers = ["Content-Type": "text/plain; charset=utf-8", "Content-Length": "0", "Cache-Control": "no-store"]
            if let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: headers) {
                urlSchemeTask.didReceive(response)
            }
            urlSchemeTask.didReceive(Data())
            urlSchemeTask.didFinish()
            return
        }
        let isText = mime.hasPrefix("text/") || mime == "application/json" || mime == "image/svg+xml"
        let headers = ["Content-Type": isText ? "\(mime); charset=utf-8" : mime, "Content-Length": String(data.count),
                       "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            urlSchemeTask.didFailWithError(URLError(.cannotParseResponse))
            return
        }
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    /// Answers are sent synchronously in `start`, so there is nothing to stop.
    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
}

/// The bundled page (folder reference `walk/` at the bundle root).
enum OfficePage {
    static let folderName = "walk"
    static func folderURL(in bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: folderName, withExtension: nil)
    }
}

/// WKWebView setup: `floaterm-office` scheme handler for `folder`, non-persistent store, no automatic windows,
/// no link previews, bridge script at document start.
@MainActor
enum OfficeWebViewFactory {
    static func configuration(replyHandler: (any WKScriptMessageHandlerWithReply)?, folder: URL) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.setURLSchemeHandler(OfficeSchemeHandler(folder: folder), forURLScheme: OfficeScheme.scheme)
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: OfficeBridge.userScriptSource, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: .page))
        if let replyHandler {
            controller.addScriptMessageHandler(replyHandler, contentWorld: .page, name: OfficeBridge.handlerName)
        }
        config.userContentController = controller
        return config
    }

    static func webView(configuration: WKWebViewConfiguration) -> WKWebView {
        let webView = OfficeZoomLockedWebView(frame: .zero, configuration: configuration)
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = false
        // No pinch zoom. WebKit resets the zoom limits from each page's viewport, so the scroll view
        // delegate keeps them at 1 and offers nothing to zoom; scrolling and bounce are left as they are.
        webView.scrollView.delegate = OfficeZoomLock.shared
        OfficeZoomLock.lock(webView.scrollView)
        return webView
    }
}

/// Web view that puts its zoom limits back to 1 whenever WebKit changes them (viewport commits do).
final class OfficeZoomLockedWebView: WKWebView {
    private var zoomObservations: [NSKeyValueObservation] = []

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        let scroll = scrollView
        zoomObservations = [
            scroll.observe(\.minimumZoomScale) { view, _ in OfficeZoomLock.lock(view) },
            scroll.observe(\.maximumZoomScale) { view, _ in OfficeZoomLock.lock(view) },
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { zoomObservations.forEach { $0.invalidate() } }
}

/// Scroll view delegate that keeps the office web view at zoom 1. Stateless, so one shared instance
/// (the scroll view holds its delegate weakly).
final class OfficeZoomLock: NSObject, UIScrollViewDelegate {
    static let shared = OfficeZoomLock()

    static func lock(_ scrollView: UIScrollView) {
        if scrollView.minimumZoomScale != 1 { scrollView.minimumZoomScale = 1 }
        if scrollView.maximumZoomScale != 1 { scrollView.maximumZoomScale = 1 }
        if scrollView.zoomScale != 1 { scrollView.zoomScale = 1 }
        if scrollView.pinchGestureRecognizer?.isEnabled == true { scrollView.pinchGestureRecognizer?.isEnabled = false }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { nil }
    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) { Self.lock(scrollView) }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { Self.lock(scrollView) }
    func scrollViewDidScroll(_ scrollView: UIScrollView) { Self.lock(scrollView) }
}

enum OfficePageFailure: Error, Equatable {
    case missingPage, locked, offline, denied, tooLarge, unavailable, stale, badSnapshot, pageFailed, timedOut

    var message: String {
        switch self {
        case .missingPage: "3D 사무실 페이지를 찾지 못했어."
        case .locked: "앱 잠금을 풀고 다시 시도해줘."
        case .offline: "맥에 연결한 뒤 다시 시도해줘."
        case .denied: "사무실을 읽을 권한이 없어. 맥과 연결을 확인해줘."
        case .tooLarge: "맥이 보낸 사무실 데이터가 너무 커."
        case .unavailable: "맥에서 사무실 데이터를 읽지 못했어."
        case .stale: "맥의 사무실 데이터가 오래됐어. 수집이 끝나면 다시 시도해줘."
        case .badSnapshot: "맥에서 받은 사무실 데이터 형식을 확인할 수 없어."
        case .pageFailed: "3D 사무실 화면을 그리지 못했어."
        case .timedOut: "3D 사무실을 불러오는 데 너무 오래 걸려."
        }
    }

    static func snapshot(_ office: [String: Any], now: Date = Date()) throws {
        let schema = (office["schema"] ?? office["schemaVersion"]) as? NSNumber
        guard let schema, CFGetTypeID(schema) != CFBooleanGetTypeID(), schema.doubleValue == 1,
              office["offices"] is [[String: Any]], OfficeBridge.isGeneratedAt(office["generatedAt"]),
              let stamp = office["generatedAt"] as? String, let date = OfficeBridge.isoDate(stamp) else { throw Self.badSnapshot }
        guard (-60...600).contains(now.timeIntervalSince(date)) else { throw Self.stale }
    }

    static func from(_ error: Error) -> Self {
        if let failure = error as? Self { return failure }
        switch OfficeBridge.officeError(error) {
        case .offline: return .offline
        case .denied: return .denied
        case .tooLarge: return .tooLarge
        default: return .unavailable
        }
    }
}

enum OfficePageState: Equatable {
    case loading, ready, failed(OfficePageFailure)
}

/// Bridge logic without WebKit: sender check → parse → (confirm) → Mac → reply. The WK reply handler forwards
/// to `handle` with the message's frame.
@MainActor
final class OfficeBridgeHandler {
    let fetchOffice: () async throws -> [String: Any]
    /// The app's confirm sheet, showing the model built from the app's own fetched office; false = the owner declined.
    let confirm: (OfficeConfirmModel) async -> Bool
    /// Signed write to the Mac (Face ID happens here), carrying the confirmed sheet's label and office generatedAt.
    /// Answers the Mac's `held` (true = kept as a to-do).
    let sendActHeld: (OfficeSignedAct) async throws -> Bool
    /// Native message for the owner (`OfficeBridge.ownerNotice`), e.g. after the Mac's `stale`.
    let notice: @MainActor (String) -> Void
    /// An act is between its confirm sheet and the Mac's answer.
    private var acting = false
    private(set) var isCancelled = false
    private var fetchID: UInt = 0
    private var retryAfter: ContinuousClock.Instant?
    private var pendingRetry: (action: OfficeAction, clientId: String, until: ContinuousClock.Instant)?
    private let now: () -> ContinuousClock.Instant
    private let pageState: (OfficePageState) -> Void
    /// The latest office the app fetched for this page; acts are checked against it (nil until the first fetch).
    private var lastOffice: [String: Any]?

    /// `sendActHeld` answers true when the Mac kept the act as a to-do (`{ok:true, held:true}`).
    init(fetchOffice: @escaping () async throws -> [String: Any], confirm: @escaping (OfficeConfirmModel) async -> Bool,
         sendActHeld: @escaping (OfficeSignedAct) async throws -> Bool, notice: @escaping @MainActor (String) -> Void = { _ in },
         now: @escaping () -> ContinuousClock.Instant = { .now }, pageState: @escaping (OfficePageState) -> Void = { _ in }) {
        self.fetchOffice = fetchOffice
        self.confirm = confirm
        self.sendActHeld = sendActHeld
        self.notice = notice
        self.now = now
        self.pageState = pageState
    }

    /// A sender without `held` (never held).
    convenience init(fetchOffice: @escaping () async throws -> [String: Any], confirm: @escaping (OfficeConfirmModel) async -> Bool,
                     sendAct: @escaping (OfficeSignedAct) async throws -> Void, notice: @escaping @MainActor (String) -> Void = { _ in }) {
        self.init(fetchOffice: fetchOffice, confirm: confirm, sendActHeld: { try await sendAct($0); return false }, notice: notice)
    }

    func cancel() {
        isCancelled = true
        lastOffice = nil
    }

    private func pageFailure(_ failure: OfficePageFailure) -> [String: Any] {
        fetchID &+= 1
        lastOffice = nil
        pageState(.failed(failure))
        return OfficeBridge.actReply(.success(()))
    }

    /// Messages only from the main frame at `floaterm-office://walk/...`; others → `denied` (nothing fetched,
    /// confirmed or sent). A second act while a confirm is open → `rate_limited` at once, no second confirm.
    /// An act whose agent or decision/option is not in the last fetched office → `invalid`, no confirm.
    func handle(_ body: Any, isMainFrame: Bool, frameURL: URL?) async -> [String: Any] {
        guard OfficeBridge.acceptsSender(isMainFrame: isMainFrame, url: frameURL) else {
            return OfficeBridge.actReply(.failure(.denied))
        }
        guard !isCancelled else { return OfficeBridge.actReply(.failure(.cancelled)) }
        switch OfficeBridge.parseMessage(body) {
        case .failure(let error):
            return OfficeBridge.actReply(.failure(error))
        case .success(.getOffice):
            fetchID &+= 1
            let current = fetchID
            do {
                let office = try await fetchOffice()
                guard !isCancelled, current == fetchID else { return OfficeBridge.officeReply(.failure(.offline)) }
                lastOffice = office
                // Project progress reaches the page only as values OfficeProgress checked.
                return OfficeBridge.officeReply(.success(OfficeProgress.pageData(office)))
            } catch {
                if !isCancelled, current == fetchID {
                    lastOffice = nil
                    pageState(.failed(.from(error)))
                }
                return OfficeBridge.officeReply(.failure(OfficeBridge.officeError(error)))
            }
        case .success(.pageRendered):
            if lastOffice != nil { pageState(.ready) }
            return OfficeBridge.actReply(.success(()))
        case .success(.pageFailed):
            return pageFailure(.pageFailed)
        case .success(.fetchTimedOut):
            return pageFailure(.timedOut)
        case .success(.act(let action)):
            guard !acting, retryAfter.map({ now() >= $0 }) ?? true else {
                return OfficeBridge.actReply(.failure(.rateLimited))
            }
            guard let model = OfficeConfirmModel.make(act: action, office: lastOffice) else {
                return OfficeBridge.actReply(.failure(.invalid))
            }
            acting = true
            defer { acting = false }
            guard await confirm(model), !isCancelled else {
                retryAfter = now().advanced(by: .seconds(1))
                return OfficeBridge.actReply(.failure(.cancelled))
            }
            let retry = pendingRetry.flatMap { $0.action == action && now() < $0.until ? $0.clientId : nil }
            let signed = OfficeSignedAct(model: model, clientId: retry ?? UUID().uuidString)
            do {
                let held = try await sendActHeld(signed)
                if pendingRetry?.action == action { pendingRetry = nil }
                return OfficeBridge.actReply(.success(()), held: held)
            } catch {
                let code = OfficeBridge.actError(error)
                if code == .cancelled { retryAfter = now().advanced(by: .seconds(1)) }
                if let clientId = signed.clientId, error is RemoteTransportError {
                    pendingRetry = (action, clientId, now().advanced(by: .seconds(540)))
                }
                if !isCancelled, let text = OfficeBridge.ownerNotice(error) { notice(text) }
                return OfficeBridge.actReply(.failure(code))
            }
        }
    }
}

/// The WebKit end of the bridge: hands each message with its frame to `OfficeBridgeHandler` and replies.
final class OfficeScriptHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var bridge: OfficeBridgeHandler?

    init(bridge: OfficeBridgeHandler) {
        self.bridge = bridge
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let body = message.body
        let isMainFrame = message.frameInfo.isMainFrame
        let frameURL = message.frameInfo.request.url
        Task { @MainActor [weak self] in
            guard let bridge = self?.bridge else {
                replyHandler(OfficeBridge.actReply(.failure(.denied)), nil)
                return
            }
            replyHandler(await bridge.handle(body, isMainFrame: isMainFrame, frameURL: frameURL), nil)
        }
    }
}

extension RemoteClient {
    /// Signed `GET /v1/office`: office.json as the Mac sent it.
    func office() async throws -> [String: Any] {
        let office = OfficeBridge.officeRequest
        return try await request(office.method, office.path, json: office.body, write: office.write)
    }

    /// Signed `POST /v1/office/act` (bio key). Returns true only when the Mac answered `held` as a JSON true.
    @discardableResult
    func officeAct(_ signed: OfficeSignedAct, beforeSend: (@MainActor () throws -> Void)? = nil) async throws -> Bool {
        let act = OfficeBridge.actRequest(signed)
        let answer = try await request(act.method, act.path, json: act.body, write: act.write, beforeSend: beforeSend)
        return OfficeBridge.isJSONTrue(answer["held"])
    }
}
