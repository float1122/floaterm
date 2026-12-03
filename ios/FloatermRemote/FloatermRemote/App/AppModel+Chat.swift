import Foundation

/// Chat, owner-hand requests, decisions and the avatar (stage 3).
extension AppModel {
    func loadChat() async {
        guard let client else { return }
        do {
            let page = try await client.chat()
            messages = page.messages
            chatCursor = page.cursor
            client.wsSend(["t": "sub", "topic": "chat", "cursor": page.cursor])
            let avatar = try await client.avatar()
            self.avatar = avatar.current
            avatars = avatar.generations
            await loadPractice()
            await flushQueue()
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
        if let index = messages.firstIndex(where: { $0.id == message.id }) {
            messages[index] = message
        } else {
            messages.append(message)
        }
        if message.isController {
            messages = messages.map { item in
                var item = item
                if !item.isController { item.state = "read" }
                return item
            }
            ackShown()
        }
    }

    func ackShown() {
        guard let last = messages.last(where: { $0.isController }), let client else { return }
        Task { try? await client.ackChat(upTo: last.id) }
    }

    /// Queues the text with a fresh clientID and sends what is due, in order.
    func send(_ text: String, replyTo: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = queue.add(text: String(trimmed.prefix(4000)), replyTo: replyTo, now: Date())
        if !fakeData { queue.save() }
        Task { await flushQueue() }
    }

    func sendFile(name: String, type: String, data: Data, caption: String) -> Bool {
        guard RemoteAttachment.accepts(size: data.count) else { chatProblem = "파일은 50 MiB까지 보낼 수 있어"; return false }
        guard queue.addFile(name: name, type: type, data: data, text: caption, now: Date()) else {
            chatProblem = "대기 파일은 200 MiB까지야. 글은 4000자까지 써 줘"; return false
        }
        if !fakeData { queue.save() }
        Task { await flushQueue() }
        return true
    }

    func flushQueue() async {
        queue.expireFiles(now: Date())
        if !fakeData { queue.save() }
        guard !fakeData, !sending, let client, link == .connected else { return }
        sending = true
        defer { sending = false }
        for item in queue.due(now: Date()) {
            do {
                let stored = try await client.sendChat(item)
                queue.sent(item.clientID)
                queue.save()
                received(stored, cursor: nil)
            } catch {
                chatProblem = Self.describe(error)
                return
            }
        }
    }

    func resend(_ clientID: String) {
        queue.renew(clientID, now: Date())
        queue.save()
        Task { await flushQueue() }
    }

    func drop(_ clientID: String) {
        queue.sent(clientID)
        queue.save()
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
