import Foundation

/// Chat, owner-hand requests, decisions and the avatar (stage 3).
extension AppModel {
    func loadChat() async {
        guard let client else { return }
        do {
            let page = try await client.chat()
            messages = page.messages
            dropDelivered(page.messages)
            chatCursor = page.cursor
            client.wsSend(["t": "sub", "topic": "chat", "cursor": page.cursor])
            let avatar = try await client.avatar()
            self.avatar = avatar.current
            avatars = avatar.generations
            await loadPractice()
            await resumeQueueAfterReconnect()
            ackShown()
        } catch {
            chatProblem = Self.describe(error)
        }
    }

    /// The controller pane's role: its practice stage and newest records. Nothing when the controller has no role.
    func loadPractice() async {
        guard let client, let role = panes.first(where: \.isController)?.role, !role.isEmpty else { return }
        practice = try? await client.practice(session: role)
    }

    /// A message from the chat topic. An owner message replaces its queued copy; a controller message marks
    /// the earlier owner messages read.
    func received(_ message: RemoteChatMessage, cursor: String?) {
        if let cursor { chatCursor = cursor }
        dropDelivered([message])
        if let index = messages.firstIndex(where: { $0.id == message.id }) {
            messages[index] = message
        } else {
            messages.append(message)
        }
        // Only the controller reading marks owner messages read; an app's message says nothing about that.
        if message.isController {
            messages = messages.map { item in
                var item = item
                if !item.isIncoming { item.state = "read" }
                return item
            }
            ackShown()
        }
    }

    /// Owner messages the Mac already stored replace their queued copies (e.g. the reply to the send was lost).
    func dropDelivered(_ delivered: [RemoteChatMessage]) {
        let ids = Set(delivered.filter { $0.from == "owner" }.compactMap(\.clientID))
        guard queue.items.contains(where: { ids.contains($0.clientID) }) else { return }
        for id in ids { queue.sent(id) }
        saveQueue()
    }

    func ackShown() {
        guard let last = messages.last(where: { $0.isController }), let client else { return }
        Task { try? await client.ackChat(upTo: last.id) }
    }

    /// Why the composer cannot send right now, or nil when it can. Sending needs a connected Mac, so a
    /// message never waits in "sending" with nowhere to go.
    var sendBlock: SendBlock? {
        switch link {
        case .connected: return nil
        case .connecting: return .connecting
        case .unreachable: return .unreachable
        case .unpaired: return .unpaired
        case .needsRepair: return .needsRepair
        }
    }

    enum SendBlock: Equatable {
        case unpaired, needsRepair, connecting, unreachable

        var hint: String {
            switch self {
            case .unpaired: "맥 연결해야 보낼 수 있어"
            case .needsRepair: "이 폰을 맥에 다시 연결해야 보낼 수 있어"
            case .connecting: "맥에 연결하는 중이야. 연결되면 보낼 수 있어"
            case .unreachable: "맥에 닿지 않아서 지금은 못 보내"
            }
        }
    }

    /// Queues the text with a fresh clientID and sends what is due, in order. Returns false (and keeps nothing)
    /// when sending is blocked, so the caller can keep the draft.
    @discardableResult
    func send(_ text: String, replyTo: String? = nil) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, sendBlock == nil else { return false }
        _ = queue.add(text: String(trimmed.prefix(4000)), replyTo: replyTo, now: Date())
        saveQueue()
        Task { await flushQueue() }
        return true
    }

    func sendFile(name: String, type: String, data: Data, caption: String) -> Bool {
        guard sendBlock == nil else { return false }
        guard RemoteAttachment.accepts(size: data.count) else { chatProblem = "파일은 50 MiB까지 보낼 수 있어"; return false }
        guard queue.addFile(name: name, type: type, data: data, text: caption, now: Date()) else {
            chatProblem = "대기 파일은 200 MiB까지야. 글은 4000자까지 써 줘"; return false
        }
        saveQueue()
        Task { await flushQueue() }
        return true
    }

    /// On (re)connect: sends only what is still pending. Failed items, timed out or not, stay failed: every
    /// send asks for Face ID, so they wait for the owner's tap (「다시 보내기」 or 재시도).
    func resumeQueueAfterReconnect() async {
        await flushQueue()
    }

    /// 「못 보낸 글 N개 — 다시 보내기」: the owner's one tap renews every timed-out item under 24 h and sends them.
    func resendTimedOut() async {
        guard sendBlock == nil, queue.renewTimedOut(now: Date()) else { return }
        saveQueue()
        await flushQueue()
    }

    /// How a queued item goes out: the injected sender in tests, otherwise the client's signed send.
    private func chatSender() -> ((ChatQueue.Item) async throws -> RemoteChatMessage)? {
        if let sendChatItem { return sendChatItem }
        guard let client else { return nil }
        return { item in try await client.sendChat(item) }
    }

    func flushQueue() async {
        queue.expireFiles(now: Date())
        queue.failTimedOut(now: Date())
        saveQueue()
        guard !fakeData, !sending, chatSender() != nil, link == .connected else { return }
        sending = true
        defer { sending = false }
        // Re-read the queue (and the client) each turn so a message added while an earlier one is in flight
        // still goes out. A failed item waits for the owner and does not hold back the ones after it; stop
        // when the link drops. Each attempt is bounded, so one that never ends cannot hold the queue.
        while link == .connected, let send = chatSender(), let item = queue.due(now: Date()).first,
              let attempt = queue.begin(item.clientID, now: Date()) {
            inFlight = item.clientID
            saveQueue()
            do {
                _ = try await ChatQueue.withDeadline(ChatQueue.timeout(for: item)) { [weak self] in
                    let stored = try await send(item)
                    // Recorded here so a success that arrives after the deadline still counts:
                    // delivered is delivered, even if the attempt was already marked timed out.
                    self?.delivered(stored, clientID: item.clientID)
                    return stored
                }
                chatProblem = nil
            } catch {
                // Only this attempt's own result counts: a retry started meanwhile is left alone.
                queue.fail(item.clientID, attempt: attempt, reason: ChatQueue.failReason(error), now: Date())
                saveQueue()
                chatProblem = Self.describe(error)
            }
            if inFlight == item.clientID { inFlight = nil }
        }
    }

    private func delivered(_ stored: RemoteChatMessage, clientID: String) {
        if inFlight == clientID { inFlight = nil }
        queue.sent(clientID)
        saveQueue()
        received(stored, cursor: nil)
    }

    /// Writes the queue off the main actor (it can hold hundreds of MB of attachments). Nothing in fake mode.
    func saveQueue() {
        if !fakeData { queue.saveInBackground(to: queueFile) }
    }

    /// Marks pending messages that ran past the send timeout as failed (called by the chat screen's timer).
    func checkSendTimeouts(now: Date = Date()) {
        if queue.failTimedOut(now: now) { saveQueue() }
    }

    /// 재시도: the same clientID goes out again, so the Mac keeps one copy even if the first try arrived.
    func resend(_ clientID: String) {
        guard sendBlock == nil else { return }
        queue.renew(clientID, now: Date())
        saveQueue()
        Task { await flushQueue() }
    }

    /// A message whose send request is still running cannot be deleted until that request ends.
    func canDrop(_ clientID: String) -> Bool { inFlight != clientID }

    /// 삭제: removes the message from this phone only.
    func drop(_ clientID: String) {
        guard canDrop(clientID) else { return }
        queue.sent(clientID)
        saveQueue()
    }

    func search(_ query: String) async -> [RemoteChatMessage] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if fakeData { return messages.filter { $0.text.localizedCaseInsensitiveContains(trimmed) }.reversed() }
        return (try? await client?.searchChat(String(trimmed.prefix(100)))) ?? []
    }

    /// The code goes to the Mac once; nothing keeps it here.
    func answer(_ ask: RemoteAsk, code: String? = nil, choice: Int? = nil, cancel: Bool = false) {
        let body: [String: Any]
        if let code { body = ["code": code] } else if let choice { body = ["choice": choice] } else if cancel { body = ["cancel": true] } else { return }
        asks.removeAll { $0.id == ask.id }
        guard !fakeData, let client else { return }
        Task {
            do { try await client.answerAsk(ask.id, body: body) } catch { chatProblem = Self.describe(error) }
        }
    }

    func answer(_ decision: RemoteDecision, option: String, note: String? = nil) {
        decisions.removeAll { $0.id == decision.id }
        guard !fakeData, let client else { return }
        Task {
            do { try await client.answerDecision(decision.id, option: option, note: note) } catch { chatProblem = Self.describe(error) }
        }
    }
}
