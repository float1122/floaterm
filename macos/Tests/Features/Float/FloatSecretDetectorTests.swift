import Foundation
import Testing
@testable import Ghostty

/// The Swift detector against the corpus the Python one is tested with (float/mem/tests/fixtures/secret_corpus.json),
/// plus the redaction and remote_send paths that use it. Fake values are joined at runtime.
struct FloatSecretDetectorTests {
    struct Case {
        let text: String
        let secrets: [String]
        let rule: String?
    }

    static func corpus() throws -> [Case] {
        let url = try FloatTestSource.url("float/mem/tests/fixtures/secret_corpus.json")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let cases = try #require(root["cases"] as? [[String: Any]])
        return cases.map { item in
            Case(text: (item["parts"] as? [String] ?? []).joined(),
                 secrets: item["secrets"] as? [String] ?? [],
                 rule: item["rule"] as? String)
        }
    }

    @Test(.needsSourceTree) func everyCorpusCaseHitsTheSameRuleAsPython() throws {
        let cases = try Self.corpus()
        #expect(cases.count >= 30)
        for item in cases {
            #expect(FloatSecretDetector.rule(item.text, secrets: item.secrets) == item.rule, "\(item.rule ?? "nil")")
        }
    }

    @Test(.needsSourceTree) func corpusCoversEveryRule() throws {
        let covered = Set(try Self.corpus().compactMap(\.rule))
        let all = Set(FloatSecretDetector.rules.map(\.id)).union(["card", "blob", "filled"])
        #expect(covered == all)
    }

    @Test(.needsSourceTree) func redactMasksEveryKeyShapedCorpusValue() throws {
        for item in try Self.corpus() where item.rule != nil && item.rule != "filled" {
            let out = FloatRedact.redact(item.text)
            #expect(out != item.text, "\(item.rule ?? "")")
            #expect(out.contains(FloatRedact.mask), "\(item.rule ?? "")")
        }
    }

    // Rules Swift lacked before (parity with memcore/redact.py), one regression test each.

    @Test func koreanPasswordFormsAreFlaggedAndMasked() {
        for text in ["비번은 " + "fake2222x", "비밀번호=" + "fake1234", "패스워드: " + "fakepass9", "보안키 " + "fake99999"] {
            #expect(FloatSecretDetector.rule(text) == "kv_secret", "\(text.prefix(4))")
            #expect(FloatRedact.redact(text).contains(FloatRedact.mask))
        }
        #expect(FloatSecretDetector.rule("비번 바꾸는 법 알려 줘") == nil)
    }

    @Test func luhnValidCardsOnly() {
        #expect(FloatSecretDetector.rule("카드 4111 1111 1111 1111") == "card")
        #expect(FloatSecretDetector.rule("카드 4111-1111-1111-1111") == "card")
        #expect(FloatSecretDetector.rule("주문 4111 1111 1111 1112") == nil)
        #expect(FloatSecretDetector.rule("0000 0000 0000 0000") == nil)
        let paid = FloatRedact.redact("pay 4111 1111 1111 1111 now")
        #expect(paid.contains(FloatRedact.mask) && !paid.contains("1111") && paid.hasPrefix("pay "))
        #expect(FloatRedact.redact("order 4111 1111 1111 1112") == "order 4111 1111 1111 1112")
    }

    @Test func basicAuthAndSlackAppTokens() {
        let basic = "Authorization: Bas" + "ic " + "ZmFrZTpmYWtlZmFrZQ=="
        #expect(FloatSecretDetector.rule(basic) == "basic_auth")
        #expect(!FloatRedact.redact(basic).contains("ZmFrZTpm"))
        let app = "xa" + "pp-" + "1-Ab1Cd2Ef3Gh4Ij5"
        #expect(FloatSecretDetector.rule(app) == "slack")
        #expect(!FloatRedact.redact("token " + app).contains("Ab1Cd2"))
        let refresh = "xo" + "xe-" + "1234567890-Ab1Cd2"
        #expect(FloatSecretDetector.rule(refresh) == "slack")
    }

    @Test func telegramTokenGluedToBotInAURL() {
        let token = "1234567890:" + "Ab1Cd2Ef3Gh4Ij5Kl6Mn7Op8Qr9St0UvW"
        let url = "https://api.telegram.org/bot" + token + "/getMe"
        #expect(FloatSecretDetector.rule(url) == "telegram_bot")
        #expect(!FloatRedact.redact(url).contains("Ab1Cd2"))
    }

    @Test func blobNeedsMixedCaseAndDigitsSoHashesPass() {
        #expect(FloatSecretDetector.rule("Ab1Cd2Ef3Gh4Ij5" + "Kl6Mn7Op8Qr9St0Uv") == "blob")
        #expect(FloatSecretDetector.rule("a94a8fe5ccb19ba61c4c0873d391e987982fbbd3") == nil)
    }

    @Test func filledValuesLongAnywhereShortAsWords() {
        #expect(FloatSecretDetector.rule("value s3cretvalue9 here", secrets: ["s3cretvalue9"]) == "filled")
        #expect(FloatSecretDetector.rule("pin 4821 ok", secrets: ["4821"]) == "filled")
        #expect(FloatSecretDetector.rule("order 148213", secrets: ["4821"]) == nil)
        #expect(FloatSecretDetector.rule("carrier SKT", secrets: ["SKT"]) == nil)
    }

    @Test func commandLinePasswordsStayMasked() {
        #expect(!FloatRedact.redact("deploy --password=abc123").contains("abc123"))
        #expect(!FloatRedact.redact("mysql -u root -pabc123 db").contains("abc123"))
    }

    // remote_send now refuses key shapes (REMOTE.md: "비밀값이 들어 있으면 거부"), not only filled values.

    @Test func remoteSendRefusesEveryKeyShape() {
        let config = FloatRemoteHosts.parse(Data(#"[{"name": "studio", "ssh": "studio-box", "os": "macos", "roles": ["builder"]}]"#.utf8))
        let shapes = [
            "sk-" + "ant-" + "api03-Ab1Cd2Ef3Gh4Ij5Kl6Mn7Op8",
            "gh" + "p_" + "Ab1Cd2Ef3Gh4Ij5Kl6Mn7Op8Qr9St0Uv",
            "DB_PASS" + "WORD=" + "fakefake9",
            "비번은 " + "fake2222x",
            "카드 4111 1111 " + "1111 1111",
            "Authorization: Bas" + "ic " + "ZmFrZTpmYWtlZmFrZQ==",
            "Ab1Cd2Ef3Gh4Ij5" + "Kl6Mn7Op8Qr9St0Uv",
        ]
        let runner = FakeRemoteRunner()
        for shape in shapes {
            let result = FloatRemoteTools.send(["role": "builder", "msg": "deploy with " + shape], config: config, runner: runner,
                                               secrets: [], now: Date())
            guard case .failure(let error) = result else {
                Issue.record("sent a key shape: \(shape.prefix(4))")
                continue
            }
            #expect(!error.message.contains(String(shape.suffix(6))))
        }
        #expect(runner.calls.isEmpty)
        let ok = FloatRemoteTools.send(["role": "builder", "msg": "merge a94a8fe5ccb19ba61c4c0873d391e987982fbbd3 please"],
                                       config: config, runner: runner, secrets: [], now: Date())
        if case .failure = ok { Issue.record("a plain git SHA was refused") }
        #expect(runner.calls.count == 1)
    }
}
