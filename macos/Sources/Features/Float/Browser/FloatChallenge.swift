import Foundation

/// Detects a bot or human check on a login page (Cloudflare Turnstile / challenge,
/// hCaptcha, reCAPTCHA). Read-only: the page is inspected, never clicked or typed into.
enum FloatChallenge {
    /// Challenge frames: a host (or a subdomain of it) and, when given, a path prefix.
    static let frameRules: [(host: String, pathPrefix: String)] = [
        ("challenges.cloudflare.com", ""),
        ("hcaptcha.com", ""),
        ("google.com", "/recaptcha"),
        ("recaptcha.net", "/recaptcha"),
    ]

    /// Markers of challenge widgets in the page itself (CSS selectors).
    static let domSelectors = [
        ".cf-turnstile",
        ".h-captcha",
        ".g-recaptcha",
        "#challenge-form",
        "#challenge-stage",
        "[id^=cf-chl-]",
    ]

    /// Matches the parsed host, never a substring, so a look-alike in a query string does not count.
    static func isChallengeFrame(source: String) -> Bool {
        guard let url = URL(string: source), let host = url.host?.lowercased() else { return false }
        let path = url.path.lowercased()
        return frameRules.contains { rule in
            (host == rule.host || host.hasSuffix("." + rule.host)) && path.hasPrefix(rule.pathPrefix)
        }
    }

    /// True when a challenge frame is present or a challenge widget was found in the page.
    static func isChallenge(frameSources: [String], domHit: Bool) -> Bool {
        domHit || frameSources.contains(where: isChallengeFrame)
    }

    /// JavaScript boolean expression for the page: a challenge frame or widget is present.
    static var pageCheckScript: String {
        let rules = frameRules.map { "['\($0.host)', '\($0.pathPrefix)']" }.joined(separator: ", ")
        let selectors = domSelectors.map { "'\($0)'" }.joined(separator: ", ")
        return """
        (() => {
          const rules = [\(rules)];
          const challengeFrame = (src) => {
            let url;
            try { url = new URL(src, location.href); } catch (e) { return false; }
            const host = url.hostname.toLowerCase();
            return rules.some(([ruleHost, pathPrefix]) =>
              (host === ruleHost || host.endsWith('.' + ruleHost)) && url.pathname.toLowerCase().startsWith(pathPrefix));
          };
          const frames = Array.from(document.querySelectorAll('iframe[src]')).map((f) => f.getAttribute('src') || '');
          if (frames.some(challengeFrame)) return true;
          return [\(selectors)].some((selector) => document.querySelector(selector) !== null);
        })()
        """
    }
}
