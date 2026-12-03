import Foundation

/// One of the owner's own links (a service, an admin page). Name and address only: no passwords or tokens.
struct OwnerLink: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var url: URL
}

enum OwnerLinkProblem: Error, Equatable {
    case emptyName
    case longName
    case badURL
    /// Plain http outside the tailnet or this device.
    case insecure
    /// `user:password@` in the address: secrets are not kept here.
    case credentials
    case tooMany

    var message: String {
        switch self {
        case .emptyName: "이름을 적어 줘"
        case .longName: "이름은 \(OwnerLinks.maxName)자까지야"
        case .badURL: "주소를 읽지 못했어 (https://example.com 처럼)"
        case .insecure: "https 주소만 넣을 수 있어. http 는 Tailscale 주소(100.64.x.x, *.ts.net)와 localhost 만 돼"
        case .credentials: "주소에 아이디·비밀번호는 넣지 마"
        case .tooMany: "링크는 \(OwnerLinks.maxLinks)개까지야"
        }
    }
}

/// Rules for the owner's links. https everywhere; plain http only where the link itself is already private:
/// a tailnet address (WireGuard encrypts it) or this device. Anything else in http would send an admin
/// session in the clear, so it is refused.
enum OwnerLinks {
    static let maxName = 40
    static let maxLinks = 50
    static let maxURL = 2048

    /// The cleaned link, or why not. A bare host (`example.com/admin`) is read as https.
    static func validate(name: String, address: String) -> Result<(name: String, url: URL), OwnerLinkProblem> {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return .failure(.emptyName) }
        guard trimmedName.count <= maxName else { return .failure(.longName) }
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= maxURL, !text.contains(where: { $0.isWhitespace }) else { return .failure(.badURL) }
        if !text.contains("://") { text = "https://" + text }
        guard let components = URLComponents(string: text), let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty, let url = components.url else { return .failure(.badURL) }
        guard components.user == nil, components.password == nil else { return .failure(.credentials) }
        switch scheme {
        case "https": break
        case "http": guard isPrivateHost(host) else { return .failure(.insecure) }
        default: return .failure(.badURL)
        }
        return .success((trimmedName, url))
    }

    /// Links read back from storage, each checked again with `validate` (storage can be edited or come from an
    /// older build): a link that would not be accepted now is dropped, so the in-app browser only ever gets an
    /// http(s) address. The scheme is checked before `validate`, which would read a bare value as https.
    static func revalidated(_ links: [OwnerLink]) -> [OwnerLink] {
        var seen = Set<UUID>()
        return links.compactMap { link -> OwnerLink? in
            guard isOpenable(link.url), seen.insert(link.id).inserted,
                  case .success(let clean) = validate(name: link.name, address: link.url.absoluteString) else { return nil }
            return OwnerLink(id: link.id, name: clean.name, url: clean.url)
        }
        .prefix(maxLinks).map { $0 }
    }

    /// Only http(s) reaches SFSafariViewController (it raises on any other scheme).
    static func isOpenable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https" || scheme == "http"
    }

    /// localhost, loopback, a tailnet CGNAT address (100.64.0.0/10) or a MagicDNS name.
    static func isPrivateHost(_ host: String) -> Bool {
        if host == "localhost" || host == "::1" || host == "[::1]" { return true }
        if host.hasSuffix(".ts.net"), host.count > ".ts.net".count { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber)
                                                    && !($0.count > 1 && $0.hasPrefix("0")) }) else { return false }
        let octets = parts.compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ $0 <= 255 }) else { return false }
        if octets[0] == 127 { return true }
        return octets[0] == 100 && (64...127).contains(octets[1])
    }
}

/// The owner's links, kept on the phone in UserDefaults (no secrets, nothing sent to the Mac).
@MainActor
final class OwnerLinkStore: ObservableObject {
    static let key = "ownerLinks"
    @Published private(set) var links: [OwnerLink]
    private let defaults: UserDefaults?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([OwnerLink].self, from: $0) } ?? []
        links = OwnerLinks.revalidated(stored)
    }

    /// Memory only (fake data for screenshots): nothing is written.
    init(memory links: [OwnerLink]) {
        defaults = nil
        self.links = links
    }

    /// Adds a link, or replaces the one with `id`. Returns why not.
    @discardableResult
    func save(name: String, address: String, id: UUID? = nil) -> OwnerLinkProblem? {
        switch OwnerLinks.validate(name: name, address: address) {
        case .failure(let problem):
            return problem
        case .success(let clean):
            if let id, let index = links.firstIndex(where: { $0.id == id }) {
                links[index].name = clean.name
                links[index].url = clean.url
            } else {
                guard links.count < OwnerLinks.maxLinks else { return .tooMany }
                links.append(OwnerLink(name: clean.name, url: clean.url))
            }
            persist()
            return nil
        }
    }

    func delete(_ id: UUID) {
        links.removeAll { $0.id == id }
        persist()
    }

    func move(from source: IndexSet, to destination: Int) {
        links.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    private func persist() {
        defaults?.set(try? JSONEncoder().encode(links), forKey: Self.key)
    }
}
