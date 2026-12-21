import Foundation

struct HostChatPending {
    enum State: Equatable {
        case sending, failed

        var label: String { self == .sending ? "보내는 중" : "못 보냈어" }
    }

    let text: String
    let clientID: String
    var state: State = .sending
}

/// The chat's top bar and the conversations reached through the paired Mac's relay.
extension AppModel {
    var hostChips: [HostChip] { HostChips.chips(hosts, pairedName: mac?.name, selection: selectedChatHost) }

    func selectChatHost(_ chip: HostChip) {
        guard hostChips.contains(where: { $0.id == chip.id && $0.enabled }) else { return }
        selectedChatHost = chip.isSelf ? nil : chip.name
        pendingHostNotification = nil
        notificationRoute = nil
    }

    private func hasHostChat(_ name: String) -> Bool {
        hosts?.contains { !$0.isSelf && $0.name == name && $0.chat && $0.os != "windows" } == true
    }

    func loadHosts() async {
        guard let client, !locked else { return }
        do {
            let rows = try await client.hosts()
            guard !Task.isCancelled, self.client === client else { return }
            applyHosts(rows)
        } catch {
            guard !Task.isCancelled, self.client === client else { return }
            if hosts == nil { hostsFailed() }
        }
    }

    /// A hosts list from the Mac: drops a chosen host that can no longer chat and settles a push that came before
    /// the list did.
    func applyHosts(_ rows: [RemoteHost]) {
        hosts = rows
        if let selectedChatHost, !hasHostChat(selectedChatHost) { self.selectedChatHost = nil }
        if let route = pendingHostNotification {
            pendingHostNotification = nil
            if let host = route.host, hasHostChat(host) {
                selectedChatHost = host
                notificationRoute = route
            } else {
                // Not on the list: only the 컨트롤러 room stays open, as when the list was already there.
                selectedChatHost = nil
                notificationRoute = nil
            }
        }
    }

    func hostsFailed() {
        hosts = nil
        selectedChatHost = nil
    }

    func resetHostChats() {
        hostsFailed()
        pendingHostNotification = nil
        hostChatMessages = [:]
        hostChatPending = [:]
        hostChatProblems = [:]
    }

    func showHostNotification(_ route: RemoteNotificationRoute, host: String) {
        if hosts == nil {
            pendingHostNotification = route
        } else if hasHostChat(host) {
            selectedChatHost = host
            notificationRoute = route
        }
    }

    func loadHostChat(_ host: String) async {
        guard !locked, let client else { return }
        let before = Set(hostChatMessages[host, default: []].map(\.id))
        do {
            let rows = try await client.hostChat(host)
            guard !Task.isCancelled, self.client === client, selectedChatHost == host else { return }
            let ids = Set(rows.map(\.id))
            let arrived = hostChatMessages[host, default: []].filter { !before.contains($0.id) && !ids.contains($0.id) }
            hostChatMessages[host] = Array((rows + arrived).suffix(RemoteHostChat.maxMessages))
            hostChatProblems[host] = nil
        } catch {
            guard !Task.isCancelled, self.client === client, selectedChatHost == host else { return }
            hostChatProblems[host] = "대화를 불러오지 못했어"
        }
    }

    func sendHostChat(_ raw: String, to host: String, onStart: () -> Void = {}) async {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, hostChatPending[host] == nil, canSendHostChat(host) else { return }
        let item = HostChatPending(text: String(text.prefix(RemoteHostChat.maxText)), clientID: UUID().uuidString.lowercased())
        onStart()
        await deliverHostChat(item, to: host)
    }

    func retryHostChat(_ host: String) async {
        guard let item = hostChatPending[host], item.state == .failed, canSendHostChat(host) else { return }
        await deliverHostChat(item, to: host)
    }

    func discardHostChat(_ host: String) {
        if hostChatPending[host]?.state == .failed { hostChatPending[host] = nil }
    }

    private func canSendHostChat(_ host: String) -> Bool {
        !locked && selectedChatHost == host && hasHostChat(host) && link == .connected && (client != nil || sendHostChatItem != nil)
    }

    private func deliverHostChat(_ item: HostChatPending, to host: String) async {
        let target = mac
        let client = client
        let send = sendHostChatItem
        var pending = item
        pending.state = .sending
        hostChatPending[host] = pending
        do {
            let delivered: RemoteChatMessage
            if let send {
                delivered = try await send(host, item.text, item.clientID)
            } else if let client {
                delivered = try await client.sendHostChat(host, text: item.text, clientID: item.clientID)
            } else { throw RemoteClientError.notPaired }
            guard mac == target, hostChatPending[host]?.clientID == item.clientID else { return }
            var rows = hostChatMessages[host, default: []]
            if !rows.contains(where: { $0.id == delivered.id }) { rows.append(delivered) }
            hostChatMessages[host] = Array(rows.suffix(RemoteHostChat.maxMessages))
            hostChatPending[host] = nil
        } catch {
            guard mac == target, hostChatPending[host]?.clientID == item.clientID else { return }
            hostChatPending[host]?.state = .failed
        }
    }
}

/// 대화 검색: hidden until the top-right button is tapped; closing it hides the field and clears the query.
struct ChatSearchState: Equatable {
    private(set) var isPresented = false
    var query = ""

    /// The magnifying glass: opens the field, or closes it when it is already open.
    mutating func buttonTapped() {
        if isPresented { close() } else { isPresented = true }
    }

    mutating func close() {
        isPresented = false
        query = ""
    }
}
