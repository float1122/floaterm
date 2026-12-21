import Foundation

/// The mini apps' reads, over the paired, signed channel. Like the office: nothing goes out while the app is
/// locked, and an answer that arrives after the app locked or the client changed is dropped (reads as offline).
extension AppModel {
    func miniFetch(_ request: MiniRequest) async throws -> [String: Any] {
        guard !fakeData, !locked, let client, link == .connected else { throw RemoteClientError.notPaired }
        let answer = try await client.mini(request)
        guard self.client === client, !locked else { throw RemoteClientError.notPaired }
        return answer
    }
}
