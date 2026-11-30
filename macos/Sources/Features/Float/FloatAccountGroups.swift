import Foundation

/// Pure rules about logins that share an account, and what happens when a
/// login's account changes. The store applies them; they are unit-tested here.

/// Which login becomes the default when the designated one loses its account.
enum FloatDefaultSuccession {
    struct Candidate: Equatable {
        let id: String
        let loggedIn: Bool
        /// Remaining % of the login's quota; nil when unknown.
        let remaining: Int?
        /// Same account as the login that just logged out: never a successor.
        var sameAccount: Bool = false
    }

    /// Most remaining quota wins (list order on ties). Logins with no known
    /// quota (or none left) come after; among those, list order decides.
    static func pick(candidates: [Candidate]) -> String? {
        let usable = candidates.filter { $0.loggedIn && !$0.sameAccount }
        var best: (candidate: Candidate, index: Int)?
        for (index, candidate) in usable.enumerated() {
            guard let remaining = candidate.remaining, remaining > 0 else { continue }
            if let current = best, let currentRemaining = current.candidate.remaining, currentRemaining >= remaining { continue }
            best = (candidate, index)
        }
        return best?.candidate.id ?? usable.first?.id
    }
}

/// Logins that share an account are grouped, so their quota is shown as one account.
enum FloatAccountGroup {
    /// IDs of every login (including `id`) whose account is the same as `id`'s.
    /// A login that is logged out is only grouped with itself.
    static func ids(of id: String, in logins: [(id: String, account: FloatAccount?)]) -> [String] {
        guard let mine = logins.first(where: { $0.id == id })?.account else { return [id] }
        return logins.filter { $0.id == id || $0.account?.isSameAccount(as: mine) == true }.map(\.id)
    }

    /// One quota for a group: the newest live status (or the newest saved entry when none is live).
    static func quota(live: [FloatClaudeStatus], saved: [FloatStoredLimit], now: Date = Date()) -> FloatQuota? {
        FloatQuota.resolve(
            live: live.max { $0.updatedAt < $1.updatedAt },
            saved: saved.max { $0.updatedAt < $1.updatedAt },
            now: now)
    }
}

/// Login change detection: the account a profile was last seen with.
enum FloatLoginChange {
    /// True when a profile that had an account now has a different one.
    static func isChange(from known: FloatAccount, to current: FloatAccount) -> Bool {
        !known.isSameAccount(as: current)
    }

    enum Observation: Equatable {
        /// No account was known for this profile yet.
        case first
        /// Same account, same details.
        case unchanged
        /// Same account, details updated (e.g. UUID learned).
        case refreshed
        /// A different account: the login changed.
        case changed
    }

    static func observe(known: FloatAccount?, current: FloatAccount) -> Observation {
        guard let known else { return .first }
        if isChange(from: known, to: current) { return .changed }
        return known == current ? .unchanged : .refreshed
    }

    /// Name a profile gets when it is renamed to follow its login: the part before "@".
    static func suggestedName(for email: String) -> String {
        FloatAccount(email: email, organization: nil).shortLabel
    }
}
