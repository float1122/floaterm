import Foundation

/// Pure rules for login windows: which OAuth consent page belongs to the request our own CLI
/// printed. No I/O here, so every safety rule is unit-tested in FloatTests.
enum FloatMagicLink {
    /// Hosts a login link may point at: claude.ai and its subdomains, anthropic.com and its subdomains.
    static func isAllowedLinkHost(_ host: String) -> Bool {
        let host = host.lowercased()
        return host == "claude.ai" || host.hasSuffix(".claude.ai")
            || host == "anthropic.com" || host.hasSuffix(".anthropic.com")
    }

    /// OAuth params that identify one consent request. The consent page is only
    /// auto-approved when all of them match the URL our own CLI printed, so a
    /// consent page for any other client or redirect is never approved for the user.
    static let authorizeIdentityParams = ["client_id", "redirect_uri", "state", "code_challenge"]

    static func isSameAuthorizeRequest(_ page: URL?, expected: URL) -> Bool {
        guard let page,
              let pageParts = URLComponents(url: page, resolvingAgainstBaseURL: false),
              let expectedParts = URLComponents(url: expected, resolvingAgainstBaseURL: false),
              pageParts.scheme == "https",
              let host = pageParts.host?.lowercased(),
              isAllowedLinkHost(host) || host == "claude.com" || host.hasSuffix(".claude.com"),
              pageParts.path.contains("/oauth/authorize") else { return false }
        func params(_ parts: URLComponents) -> [String: String] {
            var result: [String: String] = [:]
            for item in parts.queryItems ?? [] where authorizeIdentityParams.contains(item.name) {
                // A repeated identity param is ambiguous: treat as no match.
                guard result[item.name] == nil else { return [:] }
                result[item.name] = item.value ?? ""
            }
            return result
        }
        let want = params(expectedParts)
        guard want.count == authorizeIdentityParams.count,
              let redirect = want["redirect_uri"].flatMap(URL.init(string:)),
              let redirectHost = redirect.host?.lowercased(),
              redirectHost == "localhost" || redirectHost == "127.0.0.1" else { return false }
        return params(pageParts) == want
    }
}
