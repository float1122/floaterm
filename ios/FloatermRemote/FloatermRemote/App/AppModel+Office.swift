import Foundation

extension AppModel {
    /// Reads are useful only for the connection that started them.
    func officeFetch() async throws -> [String: Any] {
        guard !locked else { throw OfficePageFailure.locked }
        guard !fakeData, let client, link == .connected else { throw RemoteClientError.notPaired }
        let office = try await client.office()
        guard !locked else { throw OfficePageFailure.locked }
        guard self.client === client else { throw RemoteClientError.notPaired }
        return office
    }

    /// Once sent, the Mac's reply still applies if the lock or connection changed.
    @discardableResult
    func officeSend(_ act: OfficeSignedAct, isCancelled: @escaping @MainActor () -> Bool = { false }) async throws -> Bool {
        guard !isCancelled() else { throw CancellationError() }
        guard !fakeData, !locked, let client, link == .connected else { throw RemoteClientError.notPaired }
        return try await client.officeAct(act, beforeSend: {
            guard !isCancelled() else { throw CancellationError() }
            guard !self.locked, self.client === client, self.link == .connected else { throw RemoteClientError.notPaired }
        })
    }
}
