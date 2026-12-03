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
    @Published var avatar: RemoteAvatar?
    @Published var avatars: [RemoteAvatar] = []
    /// The controller role's practice stage and newest records (read only).
    @Published var practice: RemotePractice?
    @Published var dashboardCards: [RemoteDashboardCard] = []
    @Published var dashboardProblem: String?
    @Published var dashboardLoading = false
    @Published var queue = ChatQueue.load()
    @Published var chatProblem: String?
    /// The owner's own service and admin links (phone only).
    let links: OwnerLinkStore
    var chatCursor = ""
    var sending = false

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

    init(arguments: UserDefaults = .standard) {
        fakeData = arguments.bool(forKey: "FakeData")
        links = fakeData ? OwnerLinkStore(memory: FakeData.links) : OwnerLinkStore()
        if let mode = arguments.string(forKey: "ChatMode").flatMap(ChatMode.init) { chatMode = mode }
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
            queue = ChatQueue()
            if let pane = arguments.string(forKey: "OpenPane") {
                openPane = pane
                openText = FakeData.text(for: pane)
            }
        } else {
            mac = PairedMac.load()
            locked = mac != nil
        }
    }

    func loadDashboard() async {
        if fakeData { dashboardCards = FakeData.dashboard; return }
        guard !dashboardLoading, let client, !locked else { return }
        dashboardLoading = true
        defer { dashboardLoading = false }
        do {
            let cards = try await client.dashboard()
            guard self.client === client, !locked else { return }
            dashboardCards = cards
            dashboardProblem = nil
        } catch {
            guard self.client === client else { return }
            dashboardProblem = Self.describe(error)
        }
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
                    await self.loadChat()
                } catch {
                    self.connectFailed(error)
                }
            }
        } catch {
            link = .unreachable("키를 열지 못했어")
        }
    }

    /// Never deletes anything: an unknown or expired device only asks the user to pair again.
    func connectFailed(_ error: Error) {
        Self.logger.error("connect failed: \(String(describing: error), privacy: .public)")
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
        dashboardCards = []
        dashboardProblem = nil
        link = .unpaired
    }

    func paired(_ mac: PairedMac) {
        try? mac.save()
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
        case "asks":
            asks = (message["asks"] as? [[String: Any]] ?? []).compactMap(RemoteAsk.init)
            decisions = (message["decisions"] as? [[String: Any]] ?? []).compactMap(RemoteDecision.init)
        default:
            break
        }
    }
}
