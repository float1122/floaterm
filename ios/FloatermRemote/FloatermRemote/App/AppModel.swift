import Foundation
import LocalAuthentication
import OSLog
import SwiftUI

/// App state. Main actor; the protocol client does the networking.
@MainActor
final class AppModel: ObservableObject {
    enum Link: Equatable {
        case unpaired
        case connecting
        case connected
        case unreachable(String)
        /// The Mac said it no longer knows this phone. That answer is unauthenticated, so the keys stay
        /// until the user confirms (`forgetMac`).
        case needsRepair(String)
    }

    enum ChatMode: String { case talk, screens }

    @Published var mac: PairedMac?
    @Published var link: Link = .unpaired
    @Published var chatMode: ChatMode = .talk
    @Published var panes: [RemotePane] = []
    /// Logins a pane can switch to (stage 4).
    @Published var profiles: [RemoteProfile] = []
    /// The pane open in the detail view and its latest text (memory only, never stored).
    @Published var openPane: String?
    @Published var openText: RemotePaneText?
    @Published var locked = false
    // Stage 3: chat, cards, avatar.
    @Published var messages: [RemoteChatMessage] = []
    @Published var asks: [RemoteAsk] = []
    @Published var decisions: [RemoteDecision] = []
    /// 「알림」 tab rows, oldest first. Kept apart from `messages`.
    @Published var alerts: [RemoteAlert] = []
    /// The last alert the owner marked read on this phone (「모두 읽음」).
    @Published var alertsReadUpTo: String? {
        didSet { if !fakeData { UserDefaults.standard.set(alertsReadUpTo, forKey: "AlertsReadUpTo") } }
    }
    var alertsCursor = ""
    @Published var alertsProblem: String?
    /// The Mac answered `GET /v1/alerts` with 404 (older Mac): the room list shows only 컨트롤러.
    @Published var alertsUnsupported = false
    /// The rooms pushed in the 「대화」 tab; a chat push opens 컨트롤러 here.
    @Published var roomPath: [RoomID] = []
    /// GET /v1/hosts for the chat's top bar; nil = not loaded or failed (only this Mac shows).
    @Published var hosts: [RemoteHost]?
    @Published var selectedChatHost: String?
    @Published var hostChatMessages: [String: [RemoteChatMessage]] = [:]
    @Published var hostChatPending: [String: HostChatPending] = [:]
    @Published var hostChatProblems: [String: String] = [:]
    /// Sends one host chat message (host, text, clientID); replaced in tests. Nil: the client's `sendHostChat`.
    var sendHostChatItem: ((String, String, String) async throws -> RemoteChatMessage)?
    /// A host chat push that came before the hosts list; settled by `applyHosts`.
    var pendingHostNotification: RemoteNotificationRoute?
    /// 「세션끼리」: hub rows, newest first. Read only; replies go through `sendHubReply`.
    @Published var hubMessages: [RemoteHubMessage] = []
    @Published var hubMore = false
    /// Nil until the first read; false when the Mac has no GET /v1/hub (an older Mac): the segment is hidden.
    @Published var hubAvailable: Bool?
    @Published var hubProblem: String?
    @Published var avatar: RemoteAvatar?
    @Published var avatars: [RemoteAvatar] = []
    /// The controller role's practice stage and newest records (read only).
    @Published var practice: RemotePractice?
    @Published var collectorsDisabled: String?
    @Published var dashboardCards: [RemoteDashboardCard] = []
    @Published var dashboardProblem: String?
    @Published var dashboardLoading = false
    @Published var todos: [RemoteTodo] = []
    @Published var todosProblem: String?
    @Published var todosLoading = false
    var todosRefreshAgain = false
    @Published var selectedTab = ["profile": 2, "dashboard": 1][UserDefaults.standard.string(forKey: "Screen") ?? ""] ?? 0
    @Published var notificationRoute: RemoteNotificationRoute?
    @Published var pushPreview = UserDefaults.standard.bool(forKey: "PushPreview") {
        didSet {
            UserDefaults.standard.set(pushPreview, forKey: "PushPreview")
            Task { await self.registerPushIfNeeded() }
        }
    }
    @Published var pushProblem: String?
    var pushBook = RemotePushBook(registered: UserDefaults.standard.string(forKey: "PushRegistrationDigest"))
    var pushRegistering = false
    @Published var settings: RemoteSettings?
    @Published var settingsProblem: String?
    @Published var settingsLoading = false
    @Published var devices: [RemoteDevice] = []
    @Published var devicesProblem: String?
    @Published var devicesLoading = false
    private var devicesRefreshAgain = false
    private var settingsRefreshAgain = false
    @Published var queue = ChatQueue.load()
    @Published var chatProblem: String?
    /// The owner's own service and admin links (phone only).
    let links: OwnerLinkStore
    var chatCursor = ""
    var sending = false
    /// The clientID whose send request is running right now, if any (it cannot be deleted meanwhile).
    @Published var inFlight: String?
    /// Where the send queue is saved; replaced in tests.
    var queueFile = ChatQueue.file
    /// Sends one queued item (signed with the Face ID key); replaced in tests. Nil: the client's `sendChat`.
    var sendChatItem: ((ChatQueue.Item) async throws -> RemoteChatMessage)?

    private(set) var client: RemoteClient?
    /// Removes the stored pairing and keys; replaced in tests.
    var forgetStored: () -> Void = {
        PairedMac.forget()
        RemoteKeyStore.forget()
    }
    let fakeData: Bool
    private static let logger = Logger(subsystem: "floaterm-remote", category: "app")
    /// Lines of tail on each card of 화면으로 보기.
    static let cardLines = 12

    init(arguments: UserDefaults = .standard, client: RemoteClient? = nil) {
        #if DEBUG
        fakeData = arguments.bool(forKey: "FakeData") || ProcessInfo.processInfo.arguments.contains("-fake")
        #else
        // Release builds ignore both -fake and the FakeData preference.
        fakeData = false
        #endif
        links = fakeData ? OwnerLinkStore(memory: FakeData.links) : OwnerLinkStore()
        if let mode = arguments.string(forKey: "ChatMode").flatMap(ChatMode.init) { chatMode = mode }
        roomPath = RoomID.launchPath(screen: arguments.string(forKey: "Screen"))
        if fakeData {
            mac = FakeData.mac
            panes = FakeData.panes
            profiles = FakeData.profiles
            link = .connected
            messages = FakeData.messages
            asks = arguments.string(forKey: "Screen") == "request" ? FakeData.asks : []
            decisions = arguments.string(forKey: "Screen") == "chat" ? FakeData.decisions : []
            avatars = FakeData.avatars
            avatar = FakeData.avatars.first
            practice = FakeData.practice
            dashboardCards = FakeData.dashboard
            settings = FakeData.settings
            #if DEBUG
            devices = FakeData.devices
            #endif
            queue = ChatQueue()
            #if DEBUG
            // Screenshots only: `-FakeLink unpaired|unreachable|connecting` shows the composer's blocked state,
            // `-FakeFailed YES` adds one message whose send failed.
            switch arguments.string(forKey: "FakeLink") {
            case "unpaired": link = .unpaired
            case "unreachable": link = .unreachable("맥에 닿지 않아 (Tailscale 확인)")
            case "connecting": link = .connecting
            default: break
            }
            if arguments.bool(forKey: "FakeFailed") {
                let item = queue.add(text: "앱으로 왔다. 응답", replyTo: nil, now: Date().addingTimeInterval(-ChatQueue.sendTimeout))
                queue.fail(item.clientID, now: Date())
            }
            #endif
            if let pane = arguments.string(forKey: "OpenPane") {
                openPane = pane
                openText = FakeData.text(for: pane)
            }
        } else {
            mac = PairedMac.load()
            locked = mac != nil
            alertsReadUpTo = UserDefaults.standard.string(forKey: "AlertsReadUpTo")
        }
        self.client = client
    }

    func loadDevices() async {
        #if DEBUG
        if fakeData { return }
        #endif
        guard let client, !locked else { return }
        guard !devicesLoading else { devicesRefreshAgain = true; return }
        devicesLoading = true
        defer {
            devicesLoading = false
            if devicesRefreshAgain {
                devicesRefreshAgain = false
                Task { await self.loadDevices() }
            }
        }
        do {
            let latest = try await client.devices()
            guard self.client === client, !locked else { return }
            devices = latest
            devicesProblem = nil
        } catch {
            guard self.client === client, !locked else { return }
            devicesProblem = Self.describe(error)
        }
    }

    func installNotificationHandlers() {
        guard !fakeData else { return }
        MobileNotifications.shared.tokenChanged = { [weak self] _ in
            Task { @MainActor in await self?.registerPushIfNeeded() }
        }
        MobileNotifications.shared.registrationFailed = { [weak self] in
            Task { @MainActor in self?.pushProblem = "알림 토큰을 받지 못했어" }
        }
        MobileNotifications.shared.tapped = { [weak self] route in
            Task { @MainActor in self?.routeNotification(route) }
        }
        if let route = MobileNotifications.shared.route { routeNotification(route) }
    }

    func loadDashboard() async {
        if fakeData { dashboardCards = FakeData.dashboard; return }
        guard !dashboardLoading, let client, !locked else { return }
        dashboardLoading = true
        defer { dashboardLoading = false }
        do {
            let cards = try await client.dashboard()
            guard self.client === client, !locked else { return }
            dashboardCards = cards.cards
            collectorsDisabled = cards.collectorsDisabled
            dashboardProblem = nil
        } catch {
            guard self.client === client else { return }
            dashboardProblem = Self.describe(error)
        }
    }

    func loadSettings() async {
        if fakeData { if settings == nil { settings = FakeData.settings }; return }
        guard let client, !locked else { return }
        guard !settingsLoading else { settingsRefreshAgain = true; return }
        settingsLoading = true
        defer {
            settingsLoading = false
            if settingsRefreshAgain {
                settingsRefreshAgain = false
                Task { await self.loadSettings() }
            }
        }
        do {
            let latest = try await client.settings()
            guard self.client === client, !locked else { return }
            if settings == nil || latest.revision >= (settings?.revision ?? 0) { settings = latest }
        } catch {
            guard self.client === client else { return }
            settingsProblem = Self.describe(error)
        }
    }

    /// Conflict snapshots are already authenticated and decoded by RemoteClient.
    func settingsConflicted(_ latest: RemoteSettings) {
        if settings == nil || latest.revision >= (settings?.revision ?? 0) { settings = latest }
        settingsProblem = RemoteSettings.conflictMessage
    }

    func saveSettings(revision: Int, changes: [String: RemoteSettingValue], target: PairedMac? = nil) async -> String? {
        guard target == nil || target == mac else { return "맥 연결이 바뀌었어, 다시 확인해 줘" }
        guard !changes.isEmpty, changes.count <= 32, !locked else { return "설정 변경을 다시 확인해 줘" }
        if fakeData {
            guard var next = settings, next.revision == revision else {
                settingsProblem = RemoteSettings.conflictMessage
                return RemoteSettings.conflictMessage
            }
            for group in next.groups.indices {
                for item in next.groups[group].items.indices {
                    let setting = next.groups[group].items[item]
                    if setting.writable, let value = changes[setting.key] { next.groups[group].items[item].value = value }
                }
            }
            next.revision += 1
            settings = next
            settingsProblem = nil
            return nil
        }
        guard let client, link == .connected else { return "맥에 연결돼 있지 않아" }
        do {
            _ = try await client.patchSettings(revision: revision, changes: changes)
            guard self.client === client, !locked else { return "연결이 바뀌었어, 다시 확인해 줘" }
            settingsProblem = nil
            await loadSettings()
            return nil
        } catch RemoteClientError.settingsConflict(let latest) {
            guard self.client === client, !locked else { return "연결이 바뀌었어, 다시 확인해 줘" }
            settingsConflicted(latest)
            return RemoteSettings.conflictMessage
        } catch { return Self.describeCommand(error) }
    }

    // MARK: Lock (Face ID or passcode each time the app opens, §2)

    private var backgroundedAt: Date?

    func didEnterBackground() {
        backgroundedAt = Date()
        disconnect()
    }

    func didBecomeActive() {
        guard !fakeData, mac != nil else { return }
        if let at = backgroundedAt, Date().timeIntervalSince(at) < 300, !locked {
            connect()
            return
        }
        locked = true
    }

    func unlock() {
        let context = LAContext()
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "맥에 연결하려면 잠금을 풀어") { ok, _ in
            Task { @MainActor in
                guard ok else { return }
                self.locked = false
                self.connect()
            }
        }
    }

    // MARK: Connection

    func connect() {
        guard !fakeData, let mac, !locked else { return }
        do {
            guard let keys = try RemoteKeyStore.load() else { return forgetMac() }
            let client = RemoteClient(mac: mac, keys: keys)
            self.client = client
            link = .connecting
            Task {
                do {
                    let (panes, profiles) = try await client.panesAndProfiles()
                    self.panes = panes
                    self.profiles = profiles
                    try await client.openSocket(onMessage: { message in
                        Task { @MainActor in self.handle(message) }
                    }, onClose: {
                        Task { @MainActor in if self.link == .connected { self.link = .unreachable("연결이 끊겼어") } }
                    })
                    self.link = .connected
                    self.subscribe()
                    Task { await self.loadDashboard() }
                    Task { await self.loadTodos() }
                    Task { await self.loadAlerts() }
                    Task {
                        await self.loadHosts()
                        await self.loadHub()
                    }
                    Task { await self.restoreNotifications(); await self.registerPushIfNeeded() }
                    await self.loadChat()
                } catch {
                    self.connectFailed(error)
                }
            }
        } catch {
            link = .unreachable("키를 열지 못했어")
        }
    }

    /// Public log metadata contains only the numeric error code.
    static func connectionFailureCode(_ error: Error) -> Int { (error as NSError).code }

    /// Never deletes anything: an unknown or expired device only asks the user to pair again.
    func connectFailed(_ error: Error) {
        Self.logger.error("connect failed: code=\(Self.connectionFailureCode(error), privacy: .public) detail=\(String(describing: error), privacy: .private)")
        if case RemoteClientError.server(_, let code) = error, ["unknown_device", "device_expired"].contains(code) {
            link = .needsRepair(code == "device_expired" ? "이 폰의 연결이 만료됐대. 다시 연결해야 해" : "맥이 이 폰을 모른대. 다시 연결해야 해")
        } else {
            link = .unreachable(Self.describe(error))
        }
    }

    func disconnect() {
        client?.closeSocket()
        client = nil
        if mac != nil, !fakeData, !isNeedsRepair { link = .unreachable("앱이 뒤로 가서 연결을 닫았어") }
    }

    func forgetMac() {
        disconnect()
        forgetStored()
        mac = nil
        panes = []
        hubMessages = []
        hubMore = false
        hubAvailable = nil
        hubProblem = nil
        collectorsDisabled = nil
        dashboardCards = []
        dashboardProblem = nil
        todos = []
        todosProblem = nil
        notificationRoute = nil
        alertsUnsupported = false
        pushBook = RemotePushBook()
        UserDefaults.standard.removeObject(forKey: "PushRegistrationDigest")
        settings = nil
        settingsProblem = nil
        devices = []
        devicesProblem = nil
        resetHostChats()
        link = .unpaired
    }

    func paired(_ mac: PairedMac) {
        if self.mac != mac {
            todos = []
            todosProblem = nil
            notificationRoute = nil
            alertsUnsupported = false
            pushBook = RemotePushBook()
            settings = nil
            settingsProblem = nil
            devices = []
            devicesProblem = nil
            resetHostChats()
        }
        self.mac = mac
        locked = false
        connect()
    }

    var isNeedsRepair: Bool {
        if case .needsRepair = link { return true }
        return false
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case RemoteTransportError.unreachable: "맥에 닿지 않아 (Tailscale 확인)"
        case RemoteClientError.wrongMac: "맥 확인값이 안 맞아. 다시 연결해"
        case RemoteClientError.server(_, let code): "맥이 거절했어 (\(code))"
        case RemoteClientError.refused(_, _, let reason): reason
        default: "연결하지 못했어"
        }
    }

    // MARK: Subscriptions (§7)

    private func subscribe() {
        client?.wsSend(["t": "sub", "topic": "panes", "tail": Self.cardLines])
        client?.wsSend(["t": "sub", "topic": "asks"])
        if let openPane { client?.wsSend(["t": "sub", "topic": "pane", "pane": openPane, "scope": "visible"]) }
    }

    func open(pane: String?) {
        openPane = pane
        openText = nil
        if fakeData {
            openText = pane.flatMap(FakeData.text)
            return
        }
        if let pane {
            client?.wsSend(["t": "sub", "topic": "pane", "pane": pane, "scope": "visible"])
        } else {
            client?.wsSend(["t": "unsub", "topic": "pane"])
        }
    }

    private func handle(_ message: [String: Any]) {
        switch message["t"] as? String {
        case "panes":
            panes = (message["panes"] as? [[String: Any]] ?? []).compactMap(RemotePane.init)
        case "pane":
            if let text = RemotePaneText(message), text.pane == openPane { openText = text }
        case "chat":
            if let object = message["message"] as? [String: Any], let item = RemoteChatMessage(object) {
                received(item, cursor: message["cursor"] as? String)
            }
        case "alert":
            if let object = message["alert"] as? [String: Any], let item = RemoteAlert(object) {
                receivedAlert(item, cursor: message["cursor"] as? String)
            }
        case "asks":
            asks = (message["asks"] as? [[String: Any]] ?? []).compactMap(RemoteAsk.init)
            decisions = (message["decisions"] as? [[String: Any]] ?? []).compactMap(RemoteDecision.init)
        case "todos_changed":
            Task { await self.loadTodos() }
        case "settings_changed":
            if let revision = RemoteSetting.integer(message["revision"]), revision > (settings?.revision ?? -1) {
                Task { await self.loadSettings() }
            }
        default:
            break
        }
    }
}
