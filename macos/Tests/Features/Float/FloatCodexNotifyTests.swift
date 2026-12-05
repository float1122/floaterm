import XCTest
@testable import Ghostty

final class FloatCodexNotifyTests: XCTestCase {
    private let helper = "/Applications/Float 'fixture'.app/Contents/MacOS/floatterm-mcp"

    /// Fixed environment, working directory and file-existence answers: never the test host's own.
    private func launch(_ arguments: [String], helper: String, environment: [String: String] = [:],
                        cwd: String = "/fixture/work", exists: (String) -> Bool = { _ in false },
                        read: (URL) throws -> String?) throws -> [String] {
        try FloatCodexNotify.launchArguments(arguments, helper: helper, environment: environment,
                                             cwd: cwd, exists: exists, read: read)
    }

    private func supervised(_ arguments: [String], helper: String, environment: [String: String] = [:],
                            cwd: String = "/fixture/work", exists: (String) -> Bool = { _ in false },
                            read: (URL) throws -> String?) -> [String]? {
        FloatCodexNotify.supervisedArguments(arguments, helper: helper, environment: environment,
                                             cwd: cwd, exists: exists, read: read)
    }

    func testArgvGoldenWithoutUserNotifier() throws {
        let args = try launch(["--no-daemon", "resume", "session id"], helper: helper,
                                                        environment: [:], read: { _ in nil })
        XCTAssertEqual(args, ["-c", #"notify=["/Applications/Float 'fixture'.app/Contents/MacOS/floatterm-mcp","--client-notify","[]"]"#,
                              "--no-daemon", "resume", "session id"])
        // A config without a root notify (table-scoped ones are not the user's notifier) is the same.
        let tableOnly = try launch([], helper: "/h", environment: [:],
                                                             read: { _ in "model = 'x'\n[profiles.a]\nnotify = ['no']\n" })
        XCTAssertEqual(tableOnly, ["-c", #"notify=["/h","--client-notify","[]"]"#])
    }

    func testArgvGoldenWithUserNotifierAndQuoting() throws {
        let original = ["/tmp/a b'c", "--title", "$(touch never) # \\ \"q\" 한"]
        let config = "notify = " + (try FloatCodexNotify.json(original)) + "\n"
        let args = try launch(["--no-daemon"], helper: "/h", environment: [:], read: { _ in config })
        XCTAssertEqual(args, ["-c",
            #"notify=["/h","--client-notify","[\"/tmp/a b'c\",\"--title\",\"$(touch never) # \\\\ \\\"q\\\" 한\"]"]"#,
            "--no-daemon"])
        // The override is one TOML array; element 3 decodes back to the user's argv exactly.
        let chain = try FloatCodexNotify.array(String(args[1].dropFirst("notify=".count)))
        XCTAssertEqual(chain, ["/h", FloatCodexNotify.flag, try FloatCodexNotify.json(original)])
        let payload = #"{"type":"agent-turn-complete","input-messages":["private"]}"#
        XCTAssertEqual(try FloatCodexNotify.chainedArguments(encoded: chain[2], payload: payload), original + [payload])
        XCTAssertEqual(try FloatCodexNotify.chainedArguments(encoded: "[]", payload: payload), [])
        // The supervisor spawns argv directly (no shell); quoting survives a shell round trip too.
        let rendered = FloatClientAdapters.LaunchAdapter.render(executable: "codex", arguments: args)
        XCTAssertEqual(try FloatClientAdapters.LaunchAdapter.arguments(command: rendered, program: "codex"), args)
    }

    func testTOMLCommentsQuotedKeyMultilineCRLFAndTableScopes() throws {
        XCTAssertEqual(try FloatCodexNotify.notify(in: "# notify = ['fake']\n'notify' = [\n '/tmp/a b', # comment\n \"quote\\\"\\\\\\uD55C\",\n]\n[other]\nnotify = ['ignore']"),
                       ["/tmp/a b", "quote\"\\한"])
        XCTAssertEqual(try FloatCodexNotify.notify(in: "description = '''\nnotify = ['fake']\n'''\n[other]\nnotify = ['ignore']"), [])
        XCTAssertEqual(try FloatCodexNotify.notify(in: "# c\r\nnotify = [\"a\", \"b\"] # x\r\n[other]\r\nnotify = ['no']\r\n"), ["a", "b"])
        XCTAssertThrowsError(try FloatCodexNotify.notify(in: "notify = [123]"))
        XCTAssertThrowsError(try FloatCodexNotify.notify(in: "notify = ['a']\nnotify = ['b']"))
        XCTAssertThrowsError(try FloatCodexNotify.notify(in: "notify = [\"\\u0000\"]"))
        XCTAssertThrowsError(try FloatCodexNotify.notify(in: "\"a\".b = 1\nnotify = ['x']"))
    }

    func testProfileAndExplicitNotifyOverrideAreChainedRatherThanLost() throws {
        var reads: [String] = []
        let args = try launch(["-p", "work", "-c", "notify=['cli', 'arg']", "--model", "x"],
            helper: "/fixture/helper", environment: ["CODEX_HOME": "/fixture/home"], read: {
                reads.append($0.path)
                return $0.lastPathComponent == "config.toml" ? "notify=['base']" : "notify=['profile']"
            })
        XCTAssertEqual(reads, ["/fixture/home/config.toml", "/fixture/home/work.config.toml"])
        XCTAssertEqual(args, try FloatCodexNotify.override(helper: "/fixture/helper", previous: ["cli", "arg"])
                       + ["-p", "work", "--model", "x"])
        let profile = try launch(["--profile=work"], helper: "/fixture/helper",
            environment: ["CODEX_HOME": "/fixture/home"], read: {
                $0.lastPathComponent == "config.toml" ? "notify=['base']" : "notify=['profile']"
            })
        XCTAssertEqual(profile, try FloatCodexNotify.override(helper: "/fixture/helper", previous: ["profile"]) + ["--profile=work"])
    }

    /// Unreadable or unparsable user config: nothing is added, so the user's notify keeps working natively.
    func testUnreadableOrMalformedNotifierAddsNoOverride() throws {
        XCTAssertNil(supervised([], helper: "/helper", read: { _ in "notify = 42" }))
        XCTAssertNil(supervised([], helper: "/helper", read: { _ in throw CocoaError(.fileReadNoPermission) }))
        XCTAssertNil(supervised(["-c", "notify=oops"], helper: "/helper", read: { _ in nil }))
        XCTAssertNil(supervised(["-p", "../x"], helper: "/helper", read: { _ in nil }))
        XCTAssertThrowsError(try FloatCodexNotify.chainedArguments(encoded: "[42]", payload: "{}"))
        XCTAssertThrowsError(try FloatCodexNotify.chainedArguments(encoded: "[\"\"]", payload: "{}"))
    }

    func testTurnDigestsCarryNoTextOrPayloadIdentity() {
        let payload = #"{"type":"agent-turn-complete","thread-id":"t","turn-id":"u","cwd":"/x","input-messages":[" hi\n","second"],"last-assistant-message":"secret"}"#
        let digests = FloatCodexNotify.turnDigests(payload: payload)
        XCTAssertEqual(digests, [FloatCodexNotify.digest("hi"), FloatCodexNotify.digest("second")])
        XCTAssertTrue(digests?.allSatisfy(FloatCodexNotify.isDigest) == true)
        XCTAssertFalse(digests?.joined().contains("secret") ?? true)
        XCTAssertNil(FloatCodexNotify.turnDigests(payload: #"{"type":"approval-requested"}"#))
        XCTAssertNil(FloatCodexNotify.turnDigests(payload: "not json"))
        XCTAssertEqual(FloatCodexNotify.turnDigests(payload: #"{"type":"agent-turn-complete"}"#), [])
    }

    func testEmptyCodexHomeIsUnsetAndRelativeIsRefused() throws {
        var reads: [String] = []
        _ = try launch([], helper: "/h", environment: ["CODEX_HOME": ""], read: { reads.append($0.path); return nil })
        XCTAssertEqual(reads, [FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/config.toml").path])
        XCTAssertFalse(reads.first?.hasPrefix("/fixture/work") ?? true)
        // A relative CODEX_HOME would resolve against the (possibly repo-controlled) cwd.
        XCTAssertNil(supervised([], helper: "/h", environment: ["CODEX_HOME": "rel"],
                                read: { _ in XCTFail("relative home must not be read"); return nil }))
        XCTAssertNil(supervised([], helper: "/h", environment: ["CODEX_HOME": "./.codex"], read: { _ in nil }))
    }

    func testRootProfileKeyWithoutProfileFlagAddsNoOverride() throws {
        let config = "profile = 'legacy'\nnotify = ['base']\n"
        XCTAssertNil(supervised([], helper: "/h", environment: ["CODEX_HOME": "/home"], read: { _ in config }))
        XCTAssertNil(supervised(["-c", "profile=\"x\""], helper: "/h", environment: ["CODEX_HOME": "/home"],
                                read: { _ in "notify = ['base']" }))
        XCTAssertNil(supervised(["-c", " 'profile' = 'x'"], helper: "/h", environment: ["CODEX_HOME": "/home"],
                                read: { _ in nil }))
        // With an explicit -p the layer is resolved the documented way.
        let args = try launch(["-p", "work"], helper: "/h", environment: ["CODEX_HOME": "/home"], read: {
            $0.lastPathComponent == "config.toml" ? config : "notify = ['profile']"
        })
        XCTAssertEqual(args, try FloatCodexNotify.override(helper: "/h", previous: ["profile"]) + ["-p", "work"])
        // A table-scoped `profile` key is not the root key.
        XCTAssertNotNil(supervised([], helper: "/h", read: { _ in "[tui]\nprofile = 'x'\n" }))
    }

    func testProjectCodexConfigInCwdOrAncestorAddsNoOverride() throws {
        var checked: [String] = []
        let project: (String) -> Bool = { checked.append($0); return $0 == "/repo/.codex/config.toml" }
        XCTAssertNil(supervised([], helper: "/h", environment: ["CODEX_HOME": "/home/.codex"],
                                cwd: "/repo/sub/dir", exists: project, read: { _ in nil }))
        XCTAssertEqual(checked, ["/repo/sub/dir/.codex/config.toml", "/repo/sub/.codex/config.toml",
                                 "/repo/.codex/config.toml"])
        checked = []
        XCTAssertNotNil(supervised([], helper: "/h", environment: ["CODEX_HOME": "/home/.codex"],
                                   cwd: "/elsewhere", exists: project, read: { _ in nil }))
        XCTAssertEqual(checked, ["/elsewhere/.codex/config.toml", "/.codex/config.toml"])
        // The user's own CODEX_HOME found while walking up is the base layer, not a project layer.
        XCTAssertNotNil(supervised([], helper: "/h", environment: ["CODEX_HOME": "/repo/.codex"],
                                   cwd: "/repo/sub", exists: project, read: { _ in nil }))
        // Codex's -C/--cd moves the start directory (absolute, or relative to the cwd).
        XCTAssertNil(supervised(["-C", "/repo/x"], helper: "/h", environment: ["CODEX_HOME": "/home/.codex"],
                                cwd: "/elsewhere", exists: project, read: { _ in nil }))
        XCTAssertNil(supervised(["--cd=../repo"], helper: "/h", environment: ["CODEX_HOME": "/home/.codex"],
                                cwd: "/elsewhere", exists: project, read: { _ in nil }))
        XCTAssertNotNil(supervised(["-C", "/elsewhere/y"], helper: "/h", environment: ["CODEX_HOME": "/home/.codex"],
                                   cwd: "/repo", exists: project, read: { _ in nil }))
    }

    func testAttachedShortOptionForms() throws {
        let read: (URL) throws -> String? = { $0.lastPathComponent == "work.config.toml" ? "notify = ['profile']" : nil }
        for form in [["-p=work"], ["-pwork"], ["--profile=work"], ["-p", "work"]] {
            XCTAssertEqual(try launch(form, helper: "/h", environment: ["CODEX_HOME": "/home"], read: read),
                           try FloatCodexNotify.override(helper: "/h", previous: ["profile"]) + form)
        }
        for form in [["-c=notify=['x']"], ["-cnotify=['x']"], ["--config=notify=['x']"], ["-c", "notify=['x']"]] {
            XCTAssertEqual(try launch(form + ["-m", "m"], helper: "/h", read: { _ in nil }),
                           try FloatCodexNotify.override(helper: "/h", previous: ["x"]) + ["-m", "m"])
        }
        // Non-notify overrides keep their exact original spelling.
        XCTAssertEqual(try launch(["-c=model='m'"], helper: "/h", read: { _ in nil }),
                       try FloatCodexNotify.override(helper: "/h", previous: []) + ["-c=model='m'"])
        for bad in [["-p="], ["-c="], ["-p"], ["-c"], ["--profile"], ["-c=notify=oops"]] {
            XCTAssertNil(supervised(bad, helper: "/h", read: { _ in nil }), "\(bad)")
        }
    }

    func testDoubleDashKeepsLaterArgumentsVerbatim() throws {
        let args = try launch(["--no-daemon", "--", "-c", "notify=['x']", "-p", "../bad"], helper: "/h",
                              read: { _ in "notify = ['base']" })
        XCTAssertEqual(args, try FloatCodexNotify.override(helper: "/h", previous: ["base"])
                       + ["--no-daemon", "--", "-c", "notify=['x']", "-p", "../bad"])
    }

    func testNotifyTokenIsFreshHexAndComparedStrictly() {
        let a = FloatCodexNotify.makeToken()
        let b = FloatCodexNotify.makeToken()
        XCTAssertTrue(FloatCodexNotify.isToken(a))
        XCTAssertEqual(a.count, 64)
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(FloatCodexNotify.tokensMatch(a, a))
        XCTAssertFalse(FloatCodexNotify.tokensMatch(a, b))
        XCTAssertFalse(FloatCodexNotify.tokensMatch(nil, a))
        XCTAssertFalse(FloatCodexNotify.tokensMatch(a, nil))
        XCTAssertFalse(FloatCodexNotify.tokensMatch(nil, nil))
        XCTAssertFalse(FloatCodexNotify.tokensMatch("", ""))
        XCTAssertFalse(FloatCodexNotify.tokensMatch(String(a.prefix(32)), String(a.prefix(32))))
        XCTAssertFalse(FloatCodexNotify.tokensMatch(a.uppercased(), a.uppercased()))
        // The token is not hidden from model-run commands: under Codex's default config they inherit the
        // variable, and KERN_PROCARGS2 shows the parent's environment anyway. It is one extra layer, not the
        // boundary; the screen check on every Codex send is (FloatCodexSendGateSourceTests).
        XCTAssertEqual(FloatCodexNotify.tokenVariable, "FLOATERM_NOTIFY_TOKEN")
    }

    /// The source must not claim the token is secret from the model (r3 MED-5), and must say what the gate is.
    func testTokenDocumentationDoesNotClaimSecrecy() throws {
        let url = try FloatTestSource.url("macos/Sources/Features/Float/FloatCodexNotify.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(source.contains("policy drops `*TOKEN*` variables from the commands the model runs"))
        XCTAssertTrue(source.contains("The token is NOT secret from the model"))
        XCTAssertTrue(source.contains("That screen check is the real gate"))
    }

    func testChildEnvironmentCarriesOnlyThisLaunchesToken() {
        let base = ["PATH": "/usr/bin", FloatCodexNotify.tokenVariable: "stale"]
        let token = FloatCodexNotify.makeToken()
        let child = FloatCodexNotify.childEnvironment(base, token: token)
        XCTAssertEqual(child[FloatCodexNotify.tokenVariable], token)
        XCTAssertEqual(child["PATH"], "/usr/bin")
        // No token (agy, or no chained notifier): a stale inherited one is dropped.
        XCTAssertNil(FloatCodexNotify.childEnvironment(base, token: nil)[FloatCodexNotify.tokenVariable])
    }

    /// The helper's wiring: the supervisor puts the token in the child env and the `started` report; the
    /// notifier sends it with `turn_complete` and removes it before running the user's own notifier.
    func testHelperPassesTheTokenAndNeverHandsItOn() throws {
        let source = try String(contentsOf: try FloatTestSource.url("float/mcp/main.swift"), encoding: .utf8)
        let notify = try XCTUnwrap(source.range(of: "if lifecycleArguments.first == FloatCodexNotify.flag {"))
        let run = try XCTUnwrap(source.range(of: "if lifecycleArguments.first == \"--client-run\" {"))
        let notifyBody = String(source[notify.upperBound..<run.lowerBound])
        let unset = try XCTUnwrap(notifyBody.range(of: "unsetenv(FloatCodexNotify.tokenVariable)"))
        let exec = try XCTUnwrap(notifyBody.range(of: "execArguments(chained)"))
        XCTAssertLessThan(unset.lowerBound, exec.lowerBound)
        XCTAssertTrue(notifyBody.contains("report[\"token\"] = notifyToken"))
        let runBody = String(source[run.upperBound...])
        XCTAssertTrue(runBody.contains("notifyToken = FloatCodexNotify.makeToken()"))
        XCTAssertTrue(runBody.contains("FloatCodexNotify.childEnvironment(ProcessInfo.processInfo.environment, token: notifyToken)"))
        XCTAssertTrue(runBody.contains("posix_spawnp(&pid, path, nil, &attributes, &argv, &envp)"))
        XCTAssertTrue(runBody.contains("started[\"token\"] = notifyToken"))
        // Never printed.
        XCTAssertFalse(source.contains("print(notifyToken"))
    }

    func testChainWithoutPayloadStillRunsUserNotifier() throws {
        let original = ["/n", "--flag"]
        XCTAssertEqual(try FloatCodexNotify.chainedArguments(encoded: try FloatCodexNotify.json(original), payload: nil),
                       original)
        XCTAssertEqual(try FloatCodexNotify.chainedArguments(encoded: "[]", payload: nil), [])
    }
}
