import Foundation

/// Independent of WebSocket subscribers: watches existing append-only signals once per server tick.
final class FloatMobilePushMonitor {
    private let queue = DispatchQueue(label: "floaterm.mobile.push-signals", qos: .utility)
    private var chatIDs: Set<String>?
    private var askIDs: Set<String>?
    private var decisionIDs: Set<String>?
    private var cursor: UInt64?
    private let gate = NSLock()
    private var pending = false

    func schedule(environment: FloatMobileEnvironment, sender: FloatMobilePush, devices: @escaping () -> Set<String>) {
        gate.lock()
        guard !pending else { gate.unlock(); return }
        pending = true
        gate.unlock()
        queue.async {
            self.poll(environment: environment, sender: sender, devices: devices())
            self.gate.lock()
            self.pending = false
            self.gate.unlock()
        }
    }

    func poll(environment env: FloatMobileEnvironment, sender: FloatMobilePush, devices: Set<String>) {
        let messages = env.chat?.messages() ?? []
        let newChatIDs = Set(messages.map(\.id))
        if let previous = chatIDs {
            for message in messages where !previous.contains(message.id) && message.from == "controller" && message.source != "app" {
                sender.enqueue(.init(kind: "chat", id: message.id, level: .normal, preview: message.text), devices: devices)
            }
        }
        chatIDs = newChatIDs
        let asks = env.asks.list(now: env.now(), imageBudget: 0)
        let newAskIDs = Set(asks.compactMap { $0["id"] as? String })
        if let previous = askIDs {
            for id in newAskIDs.subtracting(previous) {
                // Card text can include a one-time code; only the generic body may leave in a push.
                sender.enqueue(.init(kind: "ask", id: id, level: .urgent), devices: devices)
            }
        }
        askIDs = newAskIDs
        let decisions = env.chat.map { FloatMobileDecisions.cards(file: $0.config.decisions) } ?? []
        let newDecisionIDs = Set(decisions.map(\.id))
        if let previous = decisionIDs {
            for card in decisions where !previous.contains(card.id) && card.answer == nil && card.source != "app" {
                sender.enqueue(.init(kind: "decision", id: card.id, level: card.quiet ? .normal : .urgent, preview: card.title),
                               devices: devices)
            }
        }
        decisionIDs = newDecisionIDs
        if let cursor {
            let page = env.events(cursor, 500)
            for line in page.lines {
                guard let event = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                      let type = event["type"] as? String, let pane = event["paneID"] as? String else { continue }
                let fields = event["fields"] as? [String: Any] ?? event
                guard fields["source"] as? String != "app" else { continue }
                if type == "claude_exited", fields["unexpected"] as? Bool == true {
                    sender.enqueue(.init(kind: "pane", id: pane, level: .urgent), devices: devices)
                } else if type == "turn_done" {
                    sender.enqueue(.init(kind: "pane", id: pane, level: .normal, passive: true), devices: devices)
                }
            }
            self.cursor = page.next
        } else { cursor = env.eventsEnd() }
    }
}
