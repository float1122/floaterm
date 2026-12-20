import Foundation

/// 「세션끼리」: what sessions send each other, by pair, and the owner's 「끼어들기」 reply.
extension AppModel {
    /// The 「컨트롤러 | 세션끼리」 switch shows unless the Mac answered 404 (an older Mac without the hub).
    var showsHubSegment: Bool { hubAvailable != false }

    var hubThreads: [RemoteHubThread] { RemoteHub.threads(hubMessages) }

    /// The newest page again (pull to refresh, opening the view). A 404 hides the segment.
    func loadHub() async {
        guard let client else { return }
        do {
            let page = try await client.hub()
            guard self.client === client else { return }
            hubMessages = RemoteHub.merged([], page.messages)
            hubMore = page.more
            hubAvailable = true
            hubProblem = nil
        } catch {
            guard self.client === client else { return }
            if case RemoteClientError.server(404, _) = error {
                hubAvailable = false
                return
            }
            hubProblem = Self.describe(error)
        }
    }

    /// The page older than the oldest row shown.
    func loadOlderHub() async {
        guard let client, hubMore, let oldest = hubMessages.last?.ts else { return }
        do {
            let page = try await client.hub(before: oldest)
            guard self.client === client else { return }
            hubMessages = RemoteHub.merged(hubMessages, page.messages)
            hubMore = page.more
        } catch {
            guard self.client === client else { return }
            hubProblem = Self.describe(error)
        }
    }

    struct HubReplyOutcome: Equatable {
        /// What to show; nil when every name got it.
        let problem: String?
        /// At least one name got it: the typed text is cleared (sending it again would repeat it there).
        let deliveredAny: Bool
    }

    /// Sends the owner's text to the thread's names (Face ID key, like a chat send).
    /// `clientID` stays the same while the owner re-sends the same text to the same thread, so a reply whose answer
    /// was lost is not delivered twice (the Mac remembers it for 7 days).
    func hubReply(_ thread: RemoteHubThread, text: String, clientID: String = UUID().uuidString.lowercased()) async -> HubReplyOutcome {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .init(problem: "보낼 내용이 비었어", deliveredAny: false)
        }
        guard let client else { return .init(problem: "맥에 연결돼 있지 않아", deliveredAny: false) }
        let names = thread.replyTargets
        do {
            let result = try await client.hubReply(to: names, text: text, clientID: clientID)
            if !result.delivered.isEmpty { await loadHub() }
            return .init(problem: result.failed.isEmpty ? nil : Self.hubFailure(result.failed), deliveredAny: !result.delivered.isEmpty)
        } catch RemoteClientError.server(503, _) {
            return .init(problem: Self.hubFailure(names), deliveredAny: false)
        } catch RemoteClientError.server(400, "secret_like") {
            return .init(problem: "비밀값처럼 보이는 글이 있어서 안 보냈어", deliveredAny: false)
        } catch {
            return .init(problem: Self.describe(error), deliveredAny: false)
        }
    }

    /// Nil when every name got it; otherwise what to show, naming who did not get it.
    func sendHubReply(_ thread: RemoteHubThread, text: String) async -> String? {
        await hubReply(thread, text: text).problem
    }

    static func hubFailure(_ names: [String]) -> String {
        "못 받은 곳: " + names.joined(separator: ", ")
    }
}
