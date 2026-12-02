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
    }

    enum ChatMode: String { case talk, screens }

    @Published var mac: PairedMac?
    @Published var link: Link = .unpaired
    @Published var chatMode: ChatMode = .talk
    @Published var panes: [RemotePane] = []
    /// The pane open in the detail view and its latest text (memory only, never stored).
    @Published var openPane: String?
    @Published var openText: RemotePaneText?
    @Published var locked = false

    private(set) var client: RemoteClient?
    let fakeData: Bool
    private static let logger = Logger(subsystem: "floaterm-remote", category: "app")
    /// Lines of tail on each card of 화면으로 보기.
    static let cardLines = 12

    init(arguments: UserDefaults = .standard) {
        fakeData = arguments.bool(forKey: "FakeData")
        if let mode = arguments.string(forKey: "ChatMode").flatMap(ChatMode.init) { chatMode = mode }
        if fakeData {
            mac = FakeData.mac
            panes = FakeData.panes
            link = .connected
            if let pane = arguments.string(forKey: "OpenPane") {
                openPane = pane
                openText = FakeData.text(for: pane)
            }
        } else {
            mac = PairedMac.load()
            locked = mac != nil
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
                    let panes = try await client.panes()
                    self.panes = panes
                    try await client.openSocket(onMessage: { message in
                        Task { @MainActor in self.handle(message) }
                    }, onClose: {
                        Task { @MainActor in if self.link == .connected { self.link = .unreachable("연결이 끊겼어") } }
                    })
                    self.link = .connected
                    self.subscribe()
                } catch {
                    Self.logger.error("connect failed: \(String(describing: error), privacy: .public)")
                    self.link = .unreachable(Self.describe(error))
                    if case RemoteClientError.server(_, let code) = error, ["unknown_device", "device_expired"].contains(code) {
                        self.forgetMac()
                    }
                }
            }
        } catch {
            link = .unreachable("키를 열지 못했어")
        }
    }

    func disconnect() {
        client?.closeSocket()
        client = nil
        if mac != nil, !fakeData { link = .unreachable("앱이 뒤로 가서 연결을 닫았어") }
    }

    func forgetMac() {
        disconnect()
        PairedMac.forget()
        RemoteKeyStore.forget()
        mac = nil
        panes = []
        link = .unpaired
    }

    func paired(_ mac: PairedMac) {
        try? mac.save()
        self.mac = mac
        locked = false
        connect()
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case RemoteTransportError.unreachable: "맥에 닿지 않아 (Tailscale 확인)"
        case RemoteClientError.wrongMac: "맥 확인값이 안 맞아. 다시 연결해"
        case RemoteClientError.server(_, let code): "맥이 거절했어 (\(code))"
        default: "연결하지 못했어"
        }
    }

    // MARK: Subscriptions (§7)

    private func subscribe() {
        client?.wsSend(["t": "sub", "topic": "panes", "tail": Self.cardLines])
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
        default:
            break
        }
    }
}
