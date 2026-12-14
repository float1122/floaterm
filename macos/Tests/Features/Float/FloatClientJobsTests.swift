import Foundation
import Testing
import XCTest
@testable import Ghostty

private final class FloatJobLaunchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func launch(_ process: Process) throws {
        lock.lock(); value += 1; lock.unlock()
        try process.run()
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

/// Hands out queued login-PATH lookup answers (nil once they run out) and counts the calls.
private final class FloatLoginAnswers: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String?]
    private var count = 0
    init(_ answers: [String?]) { self.answers = answers }
    func next() -> String? {
        lock.lock(); defer { lock.unlock() }
        count += 1
        return answers.isEmpty ? nil : answers.removeFirst()
    }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
}

/// Holds a scheduled lookup until the test releases it.
private final class FloatLoginDeferred: @unchecked Sendable {
    private let lock = NSLock()
    private var work: (@Sendable () -> Void)?
    func hold(_ block: @escaping @Sendable () -> Void) { lock.lock(); work = block; lock.unlock() }
    func release() {
        lock.lock(); let block = work; work = nil; lock.unlock()
        block?()
    }
}

/// Shared temporary folders (retained, no deletion), outside any actor so @Sendable closures can read them.
enum FloatExecJobFixture {
    /// Fake home for code jobs (never the real one): code job folders must sit below home.
    static let home: String = FileManager.default.temporaryDirectory
        .appendingPathComponent("exec-jobs-home", isDirectory: true).path

    /// Code jobs need a git work tree below home. A plain name: redaction masks UUID-like path parts in job output.
    static let workTree: String = {
        let root = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("exec-jobs-work-tree", isDirectory: true)
        try? FileManager.default.createDirectory(at: root.appendingPathComponent(".git", isDirectory: true),
                                                 withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.appendingPathComponent(".git/HEAD").path,
                                       contents: Data("ref: refs/heads/main\n".utf8))
        return root.path
    }()

    /// A known login-shell PATH: code jobs are refused while the real one is unknown.
    static let loginPath: @Sendable () -> String? = { "/usr/bin:/bin" }

    /// Browse jobs never touch the real support folder in tests.
    static let browseFolder: String = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("exec-jobs-browse", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.path
    }()
}

final class FloatClientJobsTests: XCTestCase {
    private func fixture(_ body: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("codex")
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        // Temporary fixtures are intentionally retained; no deletion is needed by the runner.
        return script
    }

    private func wait(_ jobs: FloatClientJobs, _ id: String, timeout: TimeInterval = 5,
                      file: StaticString = #filePath, line: UInt = #line) throws -> FloatClientJobs.Snapshot {
        let until = Date().addingTimeInterval(timeout)
        while Date() < until {
            if let value = jobs.status(id), value.exitStatus != nil || value.state == .failed {
                return value
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTFail("Job did not finish", file: file, line: line)
        throw FloatClientJobs.InputError.invalid("Test deadline")
    }

    private var cwd: String { FloatExecJobFixture.workTree }
    /// The symlink-resolved folder a code job really uses (/var is a link to /private/var).
    private var resolvedCwd: String { FloatClientJobs.realPath(cwd) ?? cwd }
    private var resolvedBrowse: String { URL(fileURLWithPath: FloatExecJobFixture.browseFolder).standardizedFileURL.path }

    func testStdinArgumentsEnvironmentAndSplitEvents() throws {
        // Eleven typed arguments, with cwd kept as one argument and /tmp, $TMPDIR excluded from writes.
        let valid = try fixture(#"""
        [ "$#" -eq 11 ] || exit 21
        [ "$1" = exec ] && [ "$2" = --json ] || exit 22
        [ "$3" = -c ] && [ "$4" = sandbox_workspace_write.exclude_slash_tmp=true ] || exit 22
        [ "$5" = -c ] && [ "$6" = sandbox_workspace_write.exclude_tmpdir_env_var=true ] || exit 22
        [ "$7" = -C ] && [ "$8" = "$(/bin/pwd -P)" ] || exit 22
        [ "$9" = -s ] && [ "${10}" = workspace-write ] && [ "${11}" = - ] || exit 23
        [ -z "$CLAUDE_TEST" ] && [ -z "$ANTHROPIC_API_KEY" ] && [ -z "$FLOATTERM_PANE_ID" ] || exit 24
        [ "$KEEP_TEST" = kept ] || exit 25
        text=$(/bin/cat)
        [ "$text" = 'literal $(exit 99)' ] || exit 26
        printf '%s' '{"type":"item.completed","item":{"type":"agent_'
        /bin/sleep 0.02
        printf '%s\n' 'message","text":"done"}}' 'broken' '{"type":"future.event"}'
        printf '%s' 'diagnostic' >&2
        """#)
        let jobs = FloatClientJobs(environment: ["CLAUDE_TEST": "secret", "ANTHROPIC_API_KEY": "secret",
                                                 "FLOATTERM_PANE_ID": "fake", "KEEP_TEST": "kept"],
                                   home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { valid })
        let job = try jobs.start(client: "codex", cwd: cwd, prompt: "literal $(exit 99)")
        let result = try wait(jobs, job.id)
        XCTAssertEqual(result.state, .succeeded)
        XCTAssertEqual(result.finalMessage, "done")
        XCTAssertEqual(result.malformedEvents, 1)
        XCTAssertEqual(result.stderr, "diagnostic\n")
        XCTAssertEqual(result.exitStatus, 0)
        XCTAssertNotNil(result.startedAt)
        XCTAssertNotNil(result.endedAt)
        XCTAssertTrue(result.json.contains("agent_output"))
        XCTAssertEqual(result.kind, "code")
        XCTAssertNil(result.alternative)
    }

    func testBrowseArgumentsAndSafetyPreambleOnStdin() throws {
        let profile = FloatClientJobs.browseArguments(cwd: cwd)[8]
        let shellEnvironment: [String] = ["-c", "shell_environment_policy.inherit=\"core\""]
            + FloatClientJobs.browseShellEnvironment(path: nil, gitDirectory: nil)
            .flatMap { (pair: (key: String, value: String)) -> [String] in
                let setting: String = "shell_environment_policy.set." + pair.key + "=\"" + pair.value + "\""
                return ["-c", setting]
            }
        XCTAssertEqual(FloatClientJobs.browseArguments(cwd: cwd),
                       ["exec", "--json", "--ignore-user-config", "-c", "approval_policy=\"never\"",
                        "-c", "default_permissions=\"floaterm_browse\"", "-c", profile]
                       + shellEnvironment + ["-C", cwd, "-"])
        XCTAssertEqual(Array(FloatClientJobs.browseArguments(cwd: cwd).dropLast(3).suffix(2)),
                       ["-c", "shell_environment_policy.set.OPENSSL_CONF=\"/dev/null\""])
        XCTAssertTrue(profile.hasPrefix("permissions.floaterm_browse.filesystem={\":minimal\"=\"read\", \"/usr\"=\"read\", "),
                      profile)
        XCTAssertFalse(profile.contains(":root"), profile)
        let script = try fixture(#"""
        [ "$#" -eq "$EXPECTED_COUNT" ] || exit 21
        [ "$1" = exec ] && [ "$2" = --json ] && [ "$3" = --ignore-user-config ] || exit 22
        [ "$4" = -c ] && [ "$5" = 'approval_policy="never"' ] || exit 22
        [ "$6" = -c ] && [ "$7" = 'default_permissions="floaterm_browse"' ] || exit 22
        [ "$8" = -c ] && [ "$9" = "$EXPECTED_PROFILE" ] || exit 22
        shift 9
        environment=
        while [ "$1" = -c ]; do environment="$environment$2;"; shift 2; done
        [ "$environment" = "$EXPECTED_ENVIRONMENT" ] || exit 26
        [ "$1" = -C ] && [ "$2" = "$EXPECTED_CWD" ] || exit 23
        [ "$3" = - ] || exit 24
        text=$(/bin/cat)
        [ "$text" = "$EXPECTED_PROMPT" ] || exit 25
        printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"browsed"}}'
        """#)
        let prompt = "Inspect the page; literal $(exit 99)"
        // The caller's cwd is ignored: browse always runs in its own folder.
        // The profile reopens the job's own cwd, so it is the browse folder's profile, not the caller's.
        let browseProfile = FloatClientJobs.browseArguments(cwd: resolvedBrowse)[8]
        XCTAssertTrue(browseProfile.hasSuffix(", \"" + resolvedBrowse + "\"=\"read\"}")
                      || browseProfile.contains("\"" + resolvedBrowse + "\"=\"read\", "), browseProfile)
        // The job's own PATH and the resolved git folder reach the sandboxed commands' environment.
        let expected = FloatClientJobs.browseArguments(cwd: resolvedBrowse, path: "/opt/homebrew/bin:/usr/bin:/bin",
                                                       gitDirectory: "/Library/Developer/CommandLineTools/usr/bin")
        let expectedEnvironment = expected.dropFirst(9).dropLast(3).enumerated()
            .filter { $0.offset % 2 == 1 }.map { $0.element + ";" }.joined()
        XCTAssertTrue(expectedEnvironment.hasSuffix("shell_environment_policy.set.OPENSSL_CONF=\"/dev/null\";"
                                                    + "shell_environment_policy.set.PATH=\"/opt/homebrew/bin:"
                                                    + "/Library/Developer/CommandLineTools/usr/bin:/usr/bin:/bin\";"),
                      expectedEnvironment)
        let jobs = FloatClientJobs(environment: ["EXPECTED_CWD": resolvedBrowse, "EXPECTED_PROFILE": browseProfile,
                                                 "EXPECTED_PROMPT": FloatClientJobs.browsePreamble + "\n" + prompt,
                                                 "EXPECTED_COUNT": String(expected.count),
                                                 "EXPECTED_ENVIRONMENT": expectedEnvironment,
                                                 "PATH": "/opt/homebrew/bin:/usr/bin:/bin"],
                                   executable: { script }, browseDirectory: { FloatExecJobFixture.browseFolder },
                                   gitDirectory: { "/Library/Developer/CommandLineTools/usr/bin" })
        let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: prompt, kind: "browse").id)
        XCTAssertEqual(result.cwd, resolvedBrowse)
        XCTAssertEqual(result.state, .succeeded, "exit \(String(describing: result.exitStatus))")
        XCTAssertEqual(result.finalMessage, "browsed")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.json.utf8)) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "browse")
        XCTAssertNil(json["alternative"])
        for action in ["payment", "purchase", "entering card numbers", "sending messages or mail", "posting", "sign-up", "deletion",
                       "Stop and report", "human approval"] {
            XCTAssertTrue(FloatClientJobs.browsePreamble.contains(action))
        }
    }

    func testApprovalAuditPreservesLinesAndIsBrowseOnly() throws {
        let events = [
            #"{ "type": "approval.requested", "id": "one" }"#,
            #"{"type":"item.completed","item":{"type":"guardian_review","approved":false}}"#,
            #"{"payload":{"decision":"allow"}}"#,
            #"{"type":"future.event","payload":[{"denied":false}]}"#
        ]
        let body = "/bin/cat >/dev/null\n" + events.enumerated().map { index, event in
            "printf '%s\\n' '\(event)'" + (index == 3 ? " >&2" : "")
        }.joined(separator: "\n")
        let script = try fixture(body)
        for kind in ["browse", "code"] {
            let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { script }, browseDirectory: { FloatExecJobFixture.browseFolder })
            let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task", kind: kind).id)
            // stdout and stderr are drained concurrently, so cross-stream order is not fixed.
            XCTAssertEqual(result.approvals.sorted(), kind == "browse" ? events.sorted() : [])
            XCTAssertEqual(result.approvalCount, kind == "browse" ? events.count : 0)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.json.utf8)) as? [String: Any])
            XCTAssertEqual(json["approvals"] as? [String], result.approvals)
            XCTAssertEqual(json["approval_count"] as? Int, result.approvalCount)
        }
    }

    func testApprovalAuditBoundsNewestAndRedacts() throws {
        let script = try fixture(#"""
        /bin/cat >/dev/null
        i=0
        while [ "$i" -lt 20 ]; do
            printf '{"type":"review","decision":"allow","id":%s}\n' "$i"
            i=$((i+1))
        done
        printf '%s\n' '{"type":"guardian","message":"API_KEY=synthetic-secret-value"}'
        """#)
        let jobs = FloatClientJobs(outputCap: 256, home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { script },
                                   browseDirectory: { FloatExecJobFixture.browseFolder })
        let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task", kind: "browse").id)
        XCTAssertEqual(result.approvalCount, 21)
        XCTAssertLessThanOrEqual(result.approvals.reduce(0) { $0 + $1.utf8.count }, 256)
        XCTAssertTrue(result.approvals.contains { $0.contains(#""id":19"#) })
        XCTAssertFalse(result.approvals.contains { $0.contains(#""id":0}"#) })
        XCTAssertTrue(try XCTUnwrap(result.approvals.last).contains("[REDACTED]"))
        XCTAssertFalse(result.approvals.joined().contains("synthetic-secret-value"))
        let arguments = FloatClientJobs.browseArguments(cwd: cwd)
        XCTAssertFalse(arguments.contains("--dangerously-bypass-approvals-and-sandbox"))
        XCTAssertFalse(arguments.contains("danger-full-access"))
        // Untrusted page text: nothing is approved by a model, and no user MCP servers are loaded.
        XCTAssertFalse(arguments.contains("--approve-for-me"))
        XCTAssertTrue(arguments.contains("approval_policy=\"never\""))
        XCTAssertTrue(arguments.contains("--ignore-user-config"))
    }

    func testBrowseRecordsAutoApprovedActionsWithoutResults() throws {
        // Shape observed from a real auto-reviewed browse run: tool calls appear only as items.
        let script = try fixture(#"""
        /bin/cat >/dev/null
        printf '%s\n' '{"type":"item.started","item":{"id":"item_1","type":"mcp_tool_call","server":"playwright","tool":"browser_navigate","arguments":{"url":"https://example.com"},"result":null,"status":"in_progress"}}'
        printf '%s\n' '{"type":"item.completed","item":{"id":"item_1","type":"mcp_tool_call","server":"playwright","tool":"browser_navigate","arguments":{"url":"https://example.com"},"result":{"content":[{"type":"text","text":"PAGE-BODY"}]},"status":"completed"}}'
        printf '%s\n' '{"type":"item.completed","item":{"id":"item_2","type":"agent_message","text":"done"}}'
        """#)
        for kind in ["browse", "code"] {
            let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { script }, browseDirectory: { FloatExecJobFixture.browseFolder })
            let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task", kind: kind).id)
            guard kind == "browse" else { XCTAssertEqual(result.approvals, []); continue }
            XCTAssertEqual(result.approvalCount, 1)
            let line = try XCTUnwrap(result.approvals.first)
            XCTAssertTrue(line.contains("browser_navigate"))
            XCTAssertTrue(line.contains("https://example.com"))
            XCTAssertFalse(line.contains("PAGE-BODY"))
        }
    }

    func testBrowseRefusalIncludesExactMessageAndAlternative() throws {
        let message = "MCP tool call requires approval, but approval policy is never"
        for body in [
            "printf '%s\\n' '{\"type\":\"error\",\"message\":\"\(message)\"}'",
            "printf '%s\\n' '\(message)' >&2"
        ] {
            let script = try fixture("/bin/cat >/dev/null\n" + body + "\nexit 1")
            let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { script }, browseDirectory: { FloatExecJobFixture.browseFolder })
            let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task", kind: "browse").id)
            XCTAssertEqual(result.state, .blocked)
            XCTAssertEqual(result.message, "approval_required: " + message)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.json.utf8)) as? [String: Any])
            XCTAssertEqual(json["alternative"] as? String,
                           "open a Codex pane and send the task so a human approves browser prompts")
        }
    }

    func testBrowseRefusalPrefixFitsOutputCap() throws {
        let message = "approval required: " + String(repeating: "x", count: 230)
        let script = try fixture("/bin/cat >/dev/null\nprintf '%s\\n' '\(message)' >&2")
        let jobs = FloatClientJobs(outputCap: 256, home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { script },
                                   browseDirectory: { FloatExecJobFixture.browseFolder })
        let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task", kind: "browse").id)
        XCTAssertEqual(result.state, .blocked)
        XCTAssertTrue(result.message.hasPrefix("approval_required: "))
        XCTAssertLessThanOrEqual(result.message.utf8.count, 256)
        XCTAssertNotNil(result.alternative)
    }

    func testInvalidKindRejectedBeforeLaunch() throws {
        let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { nil })
        for kind in ["probe", "", "Browse"] {
            XCTAssertThrowsError(try jobs.start(client: "codex", cwd: cwd, prompt: "task", kind: kind))
        }
        for kind in ["probe", 7, NSNull()] as [Any] {
            let result = FloatClientExecTools.run(tool: "client_exec_start",
                                                 args: ["client": "codex", "cwd": cwd, "prompt": "task", "kind": kind],
                                                 jobs: jobs)
            guard case .failure(let error) = result else { return XCTFail("Invalid kind accepted") }
            XCTAssertTrue(error.message.contains("kind must be code or browse"))
        }
    }

    func testSchemaListsOptionalKinds() throws {
        guard let root = FloatTestSource.root else { throw XCTSkip("Run through float/xctest.sh for source mirror") }
        let source = try String(contentsOf: root.appendingPathComponent("float/mcp/main.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: #"["name": "client_exec_start""#))
        let end = try XCTUnwrap(source.range(of: #"["name": "client_exec_status""#,
                                            range: start.upperBound..<source.endIndex))
        let schema = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(schema.contains(#""kind": ["type": "string", "enum": ["code", "browse"], "default": "code""#))
        XCTAssertTrue(schema.contains(#""client": ["type": "string", "enum": ["codex", "gemini"]]"#))
        XCTAssertTrue(schema.contains(#"required: ["client", "prompt"]"#))
    }

    func testBoundsMalformedAndNonzero() throws {
        let script = try fixture(#"""
        /bin/cat >/dev/null
        i=0
        while [ "$i" -lt 2000 ]; do printf x; printf e >&2; i=$((i+1)); done
        printf '\n%s' '{"type":"item.completed","item":{"type":"agent_message","text":"tail"}}'
        exit 7
        """#)
        let jobs = FloatClientJobs(outputCap: 256, home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { script })
        let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task").id)
        XCTAssertEqual(result.state, .failed)
        XCTAssertEqual(result.exitStatus, 7)
        XCTAssertTrue(result.stdoutTruncated)
        XCTAssertTrue(result.stderrTruncated)
        XCTAssertLessThanOrEqual(result.stdout.utf8.count, 256)
        XCTAssertLessThanOrEqual(result.stderr.utf8.count, 256)
        XCTAssertEqual(result.finalMessage, "tail")
        XCTAssertEqual(result.malformedEvents, 1)
    }

    func testBlockedPreservesExactMessage() throws {
        let message = "MCP tool call requires approval, but approval policy is never"
        let script = try fixture("/bin/cat >/dev/null\nprintf '%s\\n' '{\"type\":\"error\",\"message\":\"\(message)\"}'\nexit 1")
        let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { script })
        let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task").id)
        XCTAssertEqual(result.state, .blocked)
        XCTAssertEqual(result.message, message)
    }

    func testDeadlineCancelQueueAndNoRetry() throws {
        let script = try fixture("/bin/cat >/dev/null\ntrap '' TERM\nexec /bin/sleep 3")
        let launches = FloatJobLaunchCounter()
        let jobs = FloatClientJobs(concurrency: 1, grace: 0.02, home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { script },
                                   launcher: { try launches.launch($0) })
        let first = try jobs.start(client: "codex", cwd: cwd, prompt: "task", timeout: 0.15)
        let second = try jobs.start(client: "codex", cwd: cwd, prompt: "task")
        XCTAssertEqual(jobs.status(second.id)?.state, .queued)
        XCTAssertEqual(jobs.cancel(second.id)?.state, .cancelled)
        XCTAssertNil(jobs.status(second.id)?.startedAt)
        let result = try wait(jobs, first.id)
        XCTAssertEqual(result.state, .timed_out)
        XCTAssertEqual(jobs.status(second.id)?.state, .cancelled)
        let third = try jobs.start(client: "codex", cwd: cwd, prompt: "task")
        // Wait until the managed process has started before cancelling it.
        let until = Date().addingTimeInterval(2)
        while launches.count < 2, Date() < until { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(launches.count, 2)
        XCTAssertEqual(jobs.cancel(third.id)?.state, .cancelled)
        XCTAssertEqual(try wait(jobs, third.id).state, .cancelled)
        XCTAssertEqual(jobs.status(first.id)?.startedAt, result.startedAt)
        XCTAssertEqual(launches.count, 2)
    }

    func testValidationAndMissingExecutable() throws {
        let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { nil })
        for path in ["relative", "", "/nonexistent-fixture-directory"] {
            XCTAssertThrowsError(try jobs.start(client: "codex", cwd: path, prompt: "task"))
        }
        XCTAssertThrowsError(try jobs.start(client: "unsupported", cwd: cwd, prompt: "task"))
        for timeout in [0.0, -1, .infinity, .nan, 1801] {
            XCTAssertThrowsError(try jobs.start(client: "codex", cwd: cwd, prompt: "task", timeout: timeout))
        }
        let script = try fixture("exit 0")
        XCTAssertThrowsError(try jobs.start(client: "codex", cwd: script.path, prompt: "task"))
        let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd + "/./", prompt: "task").id)
        XCTAssertEqual(result.state, .failed)
        XCTAssertEqual(result.message, "Codex executable not found")
        XCTAssertEqual(result.cwd, resolvedCwd)
    }

    /// M11: finished jobs are pruned, so the store never fills up with old results until restart.
    func testFinishedJobsArePrunedSoTheStoreNeverFills() throws {
        let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { nil })
        var ids: [String] = []
        for _ in 0..<300 {
            let id = try jobs.start(client: "codex", cwd: cwd, prompt: "task").id
            XCTAssertEqual(try wait(jobs, id).state, .failed)
            ids.append(id)
        }
        XCTAssertNotNil(jobs.status(ids[ids.count - 1]), "the newest result stays readable")
        XCTAssertNil(jobs.status(ids[0]), "the oldest finished result is pruned")
    }

    func testFullQueueAsksTheCallerToRetryLater() throws {
        // Start at zero and signal instead: libdispatch aborts if a semaphore is freed below its initial value.
        let release = DispatchSemaphore(value: 0)
        release.signal()
        let jobs = FloatClientJobs(concurrency: 1, home: FloatExecJobFixture.home,
                                   loginPath: FloatExecJobFixture.loginPath, executable: { nil },
                                   gitDirectory: { release.wait(); return nil })
        let finished = try jobs.start(client: "codex", cwd: cwd, prompt: "task").id
        XCTAssertEqual(try wait(jobs, finished).state, .failed)
        var ids: [String] = []
        defer {
            for id in ids { jobs.cancel(id) }
            release.signal()
        }
        for _ in 0..<256 {
            ids.append(try jobs.start(client: "codex", cwd: cwd, prompt: "task").id)
        }
        XCTAssertThrowsError(try jobs.start(client: "codex", cwd: cwd, prompt: "task")) { error in
            XCTAssertEqual(error.localizedDescription, "Too many queued or running jobs (256); retry later")
        }
        XCTAssertEqual(jobs.status(finished)?.state, .failed)
        let queued = try XCTUnwrap(ids.last)
        XCTAssertEqual(jobs.cancel(queued)?.state, .cancelled)
        ids.append(try jobs.start(client: "codex", cwd: cwd, prompt: "retry").id)
    }

    /// Kept finished results do not lower the cap: 256 live jobs are accepted next to 64 kept results.
    func testKeptFinishedResultsDoNotCountTowardTheLiveJobCap() throws {
        let release = DispatchSemaphore(value: 0)
        for _ in 0..<FloatClientJobs.finishedKeep { release.signal() }
        let jobs = FloatClientJobs(concurrency: 1, home: FloatExecJobFixture.home,
                                   loginPath: FloatExecJobFixture.loginPath, executable: { nil },
                                   gitDirectory: { release.wait(); return nil })
        var finished: [String] = []
        for _ in 0..<FloatClientJobs.finishedKeep {
            let id = try jobs.start(client: "codex", cwd: cwd, prompt: "task").id
            XCTAssertEqual(try wait(jobs, id).state, .failed)
            finished.append(id)
        }
        var ids: [String] = []
        defer {
            for id in ids { jobs.cancel(id) }
            release.signal()
        }
        for _ in 0..<256 {
            ids.append(try jobs.start(client: "codex", cwd: cwd, prompt: "task").id)
        }
        XCTAssertEqual(ids.count, 256)
        XCTAssertTrue(finished.allSatisfy { jobs.status($0)?.state == .failed }, "kept results stay readable")
        XCTAssertThrowsError(try jobs.start(client: "codex", cwd: cwd, prompt: "task")) { error in
            XCTAssertEqual(error.localizedDescription, "Too many queued or running jobs (256); retry later")
        }
        // Once one live job ends, a new one is accepted even though finished results are still kept.
        XCTAssertEqual(jobs.cancel(try XCTUnwrap(ids.last))?.state, .cancelled)
        ids.append(try jobs.start(client: "codex", cwd: cwd, prompt: "retry").id)
    }

    /// MED-2: a queued job whose folder is swapped for a link to a protected folder never starts.
    func testQueuedCodeJobIsCheckedAgainBeforeItStarts() throws {
        let fm = FileManager.default
        let home = FloatExecJobFixture.home
        let project = home + "/toctou-" + UUID().uuidString.prefix(8).lowercased()
        try fm.createDirectory(atPath: project + "/.git", withIntermediateDirectories: true)
        fm.createFile(atPath: project + "/.git/HEAD", contents: Data("ref: refs/heads/main\n".utf8))
        try fm.createDirectory(atPath: project + "/sub", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: home + "/.toctou-secret", withIntermediateDirectories: true)
        let script = try fixture("/bin/cat >/dev/null\nexec /bin/sleep 1")
        let launches = FloatJobLaunchCounter()
        let jobs = FloatClientJobs(concurrency: 1, home: home, loginPath: FloatExecJobFixture.loginPath, executable: { script },
                                   launcher: { try launches.launch($0) })
        let first = try jobs.start(client: "codex", cwd: cwd, prompt: "task")
        let second = try jobs.start(client: "codex", cwd: project + "/sub", prompt: "task")
        XCTAssertEqual(jobs.status(second.id)?.state, .queued)
        // While it waits, the folder becomes a link to a hidden folder under home (renamed, nothing removed).
        try fm.moveItem(atPath: project + "/sub", toPath: project + "/sub-before")
        try fm.createSymbolicLink(atPath: project + "/sub", withDestinationPath: home + "/.toctou-secret")
        let refused = try wait(jobs, second.id, timeout: 10)
        XCTAssertEqual(refused.state, .failed)
        XCTAssertTrue(refused.message.contains("cwd changed"), refused.message)
        XCTAssertEqual(try wait(jobs, first.id).exitStatus, 0)
        XCTAssertEqual(launches.count, 1)
    }

    /// A codex launcher linked into the checkout (npm/bun/pnpm link) or its interpreter inside it refuses the job.
    func testCodeJobRefusesCwdHoldingALaunchedProgram() throws {
        let fm = FileManager.default
        let home = FloatExecJobFixture.home
        let project = home + "/linked-" + UUID().uuidString.prefix(8).lowercased()
        try fm.createDirectory(atPath: project + "/.git", withIntermediateDirectories: true)
        fm.createFile(atPath: project + "/.git/HEAD", contents: Data("ref: refs/heads/main\n".utf8))
        try fm.createDirectory(atPath: project + "/bin", withIntermediateDirectories: true)
        // The launcher sits in a system-like folder outside home but links into the checkout.
        let inside = project + "/bin/cli.js"
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: URL(fileURLWithPath: inside))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inside)
        let outside = try fixture("exit 0").deletingLastPathComponent().appendingPathComponent("linked-codex")
        try fm.createSymbolicLink(atPath: outside.path, withDestinationPath: inside)
        let linked = FloatClientJobs(home: home, loginPath: FloatExecJobFixture.loginPath, executable: { outside })
        XCTAssertThrowsError(try linked.start(client: "codex", cwd: project, prompt: "task")) { error in
            XCTAssertEqual(error.localizedDescription, FloatClientJobs.launchedBinaryRefusal)
        }
        // A shim outside the checkout whose `env` interpreter is found inside it.
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: URL(fileURLWithPath: project + "/bin/fakenode"))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: project + "/bin/fakenode")
        let shim = try fixture("exit 0")
        try Data("#!/usr/bin/env fakenode\n".utf8).write(to: shim)
        let interpreted = FloatClientJobs(environment: ["PATH": "/usr/bin:" + project + "/bin"], home: home,
                                          loginPath: FloatExecJobFixture.loginPath, executable: { shim })
        XCTAssertThrowsError(try interpreted.start(client: "codex", cwd: project, prompt: "task")) { error in
            XCTAssertEqual(error.localizedDescription, FloatClientJobs.launchedBinaryRefusal)
        }
    }

    func testStderrRefusalSurvivesTailAndSecretsAreRedactedBeforeTruncation() throws {
        let script = try fixture(#"""
        /bin/cat >/dev/null
        printf '%s\n' 'approval required: synthetic tool' >&2
        printf 'API_KEY=%060d\n' 1
        i=0
        while [ "$i" -lt 100 ]; do printf '%s\n' 'diagnostic filler' >&2; i=$((i+1)); done
        """#)
        let jobs = FloatClientJobs(outputCap: 256, home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { script })
        let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task").id)
        XCTAssertEqual(result.state, .blocked)
        XCTAssertEqual(result.message, "approval required: synthetic tool")
        XCTAssertTrue(result.stderrTruncated)
        XCTAssertFalse(result.stdout.contains("000000"))
        XCTAssertTrue(result.stdout.contains("[REDACTED]"))
    }

    func testFailedJobIsNeverRetriedAndLauncherErrorsAreReported() throws {
        let script = try fixture("/bin/cat >/dev/null\nexit 9")
        let launches = FloatJobLaunchCounter()
        let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { script }, launcher: { try launches.launch($0) })
        let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task").id)
        XCTAssertEqual(result.state, .failed)
        XCTAssertEqual(result.exitStatus, 9)
        XCTAssertEqual(launches.count, 1)
        _ = jobs.cancel(result.id)
        XCTAssertEqual(jobs.status(result.id)?.state, .failed)
        XCTAssertEqual(launches.count, 1)
        let failing = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { script }, launcher: { _ in
            throw FloatClientJobs.InputError.invalid("Synthetic launch failure")
        })
        let failure = try wait(failing, failing.start(client: "codex", cwd: cwd, prompt: "task").id)
        XCTAssertEqual(failure.state, .failed)
        XCTAssertEqual(failure.message, "Synthetic launch failure")
    }

    func testBrowseDefaultsToDedicatedFolderAndCodeRequiresCwd() throws {
        // A plain name: redaction masks UUID-like path parts in job output.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("browse-default-test", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("codex-browse", isDirectory: true)
        let prepared = try FloatClientJobs.prepareBrowseDirectory(at: folder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path))
        XCTAssertEqual(try FloatClientJobs.prepareBrowseDirectory(at: folder), prepared)

        let script = try fixture(#"""
        /bin/cat >/dev/null
        # The cwd is the argument before the final "-".
        while [ "$#" -gt 2 ]; do shift; done
        printf '%s\n' "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"$1\"}}"
        """#)
        let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { script }, browseDirectory: { prepared })
        let browse = try wait(jobs, jobs.start(client: "codex", cwd: nil, prompt: "task", kind: "browse").id)
        XCTAssertEqual(browse.cwd, prepared)
        XCTAssertEqual(browse.finalMessage, prepared)
        // A caller-supplied cwd never replaces the dedicated folder.
        let ignored = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task", kind: "browse").id)
        XCTAssertEqual(ignored.cwd, prepared)
        XCTAssertEqual(ignored.finalMessage, prepared)
        XCTAssertThrowsError(try jobs.start(client: "codex", cwd: nil, prompt: "task"))
        if case .success = FloatClientExecTools.run(tool: "client_exec_start",
                                                    args: ["client": "codex", "prompt": "task", "cwd": 3], jobs: jobs) {
            XCTFail("non-string cwd must be refused")
        }
    }

    func testGeminiArgumentsEmptyStdinEnvironmentAndJSON() throws {
        let script = try fixture(#"""
        [ "$#" -eq 7 ] || exit 21
        [ "$1" = -p ] && [ "$2" = 'literal $(exit 99)' ] || exit 22
        [ "$3" = --output-format ] && [ "$4" = json ] || exit 23
        [ "$5" = --mode ] && [ "$6" = accept-edits ] && [ "$7" = --sandbox ] || exit 24
        [ -z "$(/bin/cat)" ] || exit 25
        [ -z "$SERVICE_KEY" ] && [ -z "$service_token" ] && [ -z "$MY_SECRET" ] || exit 26
        [ -z "$PASSWORD" ] && [ -z "$FLOATTERM_PANE_ID" ] && [ -z "$CLAUDE_TEST" ] || exit 27
        # /var is a symlink to /private/var: compare resolved paths.
        [ "$KEEP_TEST" = kept ] && [ "$(pwd -P)" = "$(cd "$EXPECTED_CWD" && pwd -P)" ] || exit 28
        printf '%s\n' '{' '  "result": "done",' '  "is_error": false,' '  "permission_denials": []' '}'
        """#)
        let jobs = FloatClientJobs(environment: ["SERVICE_KEY": "secret", "service_token": "secret",
                                                 "MY_SECRET": "secret", "PASSWORD": "secret",
                                                 "FLOATTERM_PANE_ID": "fake", "CLAUDE_TEST": "secret",
                                                 "KEEP_TEST": "kept",
                                                 "EXPECTED_CWD": URL(fileURLWithPath: cwd).standardizedFileURL.path],
                                   home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { nil }, geminiExecutable: { script })
        let result = try wait(jobs, jobs.start(client: "gemini", cwd: cwd, prompt: "literal $(exit 99)").id)
        XCTAssertEqual(result.state, .succeeded, "exit \(String(describing: result.exitStatus)) \(result.message)")
        XCTAssertEqual(result.finalMessage, "done")
        XCTAssertEqual(result.malformedEvents, 0)
        XCTAssertEqual(result.approvalCount, 0)
    }

    func testGeminiUnterminatedJSONRefusalAndOverlongDiagnostic() throws {
        let script = try fixture(#"""
        /bin/cat >/dev/null
        printf '%s' '{"error":{"message":"permission denied: shell"}}'
        """#)
        let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, geminiExecutable: { script })
        let result = try wait(jobs, jobs.start(client: "gemini", cwd: cwd, prompt: "task").id)
        XCTAssertEqual(result.state, .blocked)
        XCTAssertEqual(result.message, "permission denied: shell")
        let long = try fixture(#"""
        /bin/cat >/dev/null
        printf 'permission denied: ' >&2
        i=0
        while [ "$i" -lt 1000 ]; do printf x >&2; i=$((i+1)); done
        """#)
        let bounded = FloatClientJobs(outputCap: 256, home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, geminiExecutable: { long })
        XCTAssertEqual(try wait(bounded, bounded.start(client: "gemini", cwd: cwd, prompt: "task").id).state, .blocked)
    }

    func testGeminiMalformedRefusalAndValidation() throws {
        for message in ["Shell tool call denied: permission denied", "Permission required: allow shell?",
                        "Tool not allowed in print mode"] {
            let payload = try JSONSerialization.data(withJSONObject: ["error": ["message": message]])
            let script = try fixture("/bin/cat >/dev/null\nprintf '%s\\n' 'broken' '\(String(decoding: payload, as: UTF8.self))'")
            let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { nil }, geminiExecutable: { script })
            let result = try wait(jobs, jobs.start(client: "gemini", cwd: cwd, prompt: "task").id)
            XCTAssertEqual(result.state, .blocked)
            XCTAssertEqual(result.message, message)
            XCTAssertEqual(result.malformedEvents, 1)
        }
        let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, geminiExecutable: { nil })
        XCTAssertThrowsError(try jobs.start(client: "gemini", cwd: nil, prompt: "task"))
        XCTAssertThrowsError(try jobs.start(client: "gemini", cwd: cwd, prompt: "task", kind: "browse"))
        let result = try wait(jobs, jobs.start(client: "gemini", cwd: cwd, prompt: "task").id)
        XCTAssertEqual(result.state, .failed)
        XCTAssertEqual(result.message, "Antigravity executable (agy) not found")
    }

    func testGeminiVerifiedStatusShapeAndPromptLimit() throws {
        // Shape observed from a real agy 1.5.23 print-mode run.
        let ok = try fixture(#"""
        printf '%s' '{"conversation_id":"c","status":"SUCCESS","response":"done\n","num_turns":1}'
        """#)
        let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, geminiExecutable: { ok })
        let success = try wait(jobs, jobs.start(client: "gemini", cwd: cwd, prompt: "task").id)
        XCTAssertEqual(success.state, .succeeded)
        XCTAssertEqual(success.finalMessage, "done\n")
        let bad = try fixture(#"""
        printf '%s' '{"conversation_id":"c","status":"FAILED","response":""}'
        """#)
        let failing = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, geminiExecutable: { bad })
        XCTAssertEqual(try wait(failing, failing.start(client: "gemini", cwd: cwd, prompt: "task").id).state, .failed)
        let huge = String(repeating: "a", count: FloatClientJobs.geminiPromptLimit + 1)
        XCTAssertThrowsError(try jobs.start(client: "gemini", cwd: cwd, prompt: huge))
    }

    func testControllerOnlyDispatch() {
        for tool in FloatClientJobs.names {
            XCTAssertTrue(FloatControllerTools.handles(tool))
            var refused = false
            FloatControllerTools.run(tool: tool, callerPaneID: "unregistered-job-test", args: [:]) { result in
                if case .failure = result { refused = true }
            }
            XCTAssertTrue(refused)
        }
    }

    private func jobLogBase() throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        return base.resolvingSymlinksInPath()
    }

    func testJobLogTerminalSafeText() {
        XCTAssertEqual(FloatClientJobLog.terminalSafe("a\u{1B}[31mb\n"), "a<U+001B>[31mb\n")
        XCTAssertEqual(FloatClientJobLog.terminalSafe("a\tb"), "a\tb")
        XCTAssertEqual(FloatClientJobLog.terminalSafe("\u{07}"), "<U+0007>")
        XCTAssertEqual(FloatClientJobLog.terminalSafe("a\u{9B}31mb\u{7F}"), "a<U+009B>31mb<U+007F>")
        XCTAssertEqual(FloatClientJobLog.terminalSafe("한글 é"), "한글 é")
    }

    func testJobLogIDValidation() {
        XCTAssertTrue(FloatClientJobLog.validID("AAAA0000-0000-0000-0000-000000000001"))
        XCTAssertFalse(FloatClientJobLog.validID("../x"))
        XCTAssertFalse(FloatClientJobLog.validID("a/b"))
        XCTAssertFalse(FloatClientJobLog.validID(""))
    }

    func testJobStatusIncludesRedactedLogWithHeaderAndFooter() throws {
        let script = try fixture(#"printf 'a\033[31mb\n' >&2; printf 'MY_PASSWORD=secret123\n'"#)
        let base = try jobLogBase()
        let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath,
                                   executable: { script }, gitDirectory: { nil },
                                   logDirectory: .init(base: base))
        let job = try jobs.start(client: "codex", cwd: cwd, prompt: "look")
        let result = try wait(jobs, job.id)
        let path = try XCTUnwrap(result.log)
        XCTAssertEqual(path, base.path + "/client-jobs/\(job.id).log")
        let url = URL(fileURLWithPath: path)
        XCTAssertEqual(try jobs.viewLog(job.id).get(), url)
        let log = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(log.hasPrefix("# job \(job.id) kind=code client=codex started "))
        XCTAssertTrue(log.contains("a<U+001B>[31mb\n"))
        XCTAssertTrue(result.stderr.contains("a\u{1B}[31mb\n"))
        XCTAssertFalse(log.contains("secret123"))
        XCTAssertTrue(log.contains("[REDACTED]"))
        XCTAssertTrue(log.hasSuffix("# job \(job.id) succeeded exit=0\n"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.json.utf8)) as? [String: Any])
        XCTAssertEqual(json["log"] as? String, path)
        let controller = try FloatClientExecTools.run(tool: "client_exec_status", args: ["job_id": job.id],
                                                       jobs: jobs, caller: "controller-pane").get()
        let controllerRow = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(controller.text.utf8)) as? [String: Any])
        XCTAssertEqual(controllerRow["log"] as? String, path)
        let file = try FileManager.default.attributesOfItem(atPath: path)
        let folder = try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)
        XCTAssertEqual((file[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((folder[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testJobLogCapWritesOneMarkerAndStopsOutput() throws {
        let directory = FloatClientJobLog.Directory(base: try jobLogBase(), cap: 192)
        let log = try XCTUnwrap(directory.create(id: "AAAA0000-0000-0000-0000-000000000001", kind: "code", client: "codex"))
        log.append("first\n")
        log.append("01234567890123456789012345678901234567890123456789012345678901234567890123456789\n")
        log.append("last\n")
        log.finish(outcome: .succeeded, exit: 0)
        let url = try XCTUnwrap(directory.existingLog(id: "AAAA0000-0000-0000-0000-000000000001"))
        let contents = try String(contentsOf: url, encoding: .utf8)
        XCTAssertLessThanOrEqual(contents.utf8.count, 192)
        XCTAssertEqual(Array(contents.split(separator: "\n").dropFirst()), [
            "first", "# log truncated", "# job AAAA0000-0000-0000-0000-000000000001 succeeded exit=0",
        ])
    }

    func testJobLogPruneKeepsNewestAndIgnoresOtherNamesAndSymlinks() throws {
        let directory = FloatClientJobLog.Directory(base: try jobLogBase(), keep: 3)
        let files = FileManager.default
        try files.createDirectory(at: directory.url, withIntermediateDirectories: false)
        let oldest = directory.url.appendingPathComponent("AAAA0000-0000-0000-0000-000000000001.log")
        let second = directory.url.appendingPathComponent("AAAA0000-0000-0000-0000-000000000002.log")
        let third = directory.url.appendingPathComponent("AAAA0000-0000-0000-0000-000000000003.log")
        let unrelated = directory.url.appendingPathComponent("notes.log")
        for (file, seconds) in [(oldest, 1.0), (second, 2.0), (third, 3.0), (unrelated, 0.0)] {
            try Data("fixture\n".utf8).write(to: file)
            try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: file.path)
        }
        let link = directory.url.appendingPathComponent("AAAA0000-0000-0000-0000-000000000004.log")
        try files.createSymbolicLink(at: link, withDestinationURL: unrelated)
        XCTAssertNil(directory.create(id: "AAAA0000-0000-0000-0000-000000000002", kind: "code", client: "codex"))
        XCTAssertNil(directory.create(id: "AAAA0000-0000-0000-0000-000000000004", kind: "code", client: "codex"))
        XCTAssertNil(directory.existingLog(id: "AAAA0000-0000-0000-0000-000000000004"))
        let newest = try XCTUnwrap(directory.create(id: "AAAA0000-0000-0000-0000-000000000005", kind: "code", client: "codex"))
        newest.finish(outcome: .succeeded, exit: 0)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: directory.url.path).sorted(), [
            "AAAA0000-0000-0000-0000-000000000002.log",
            "AAAA0000-0000-0000-0000-000000000003.log",
            "AAAA0000-0000-0000-0000-000000000004.log",
            "AAAA0000-0000-0000-0000-000000000005.log",
            "notes.log",
        ])
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), unrelated.path)
    }

    func testJobLogPruneKeepsTheOldestLogWhileItsWriterIsActive() throws {
        let directory = FloatClientJobLog.Directory(base: try jobLogBase(), keep: 2)
        let running = try XCTUnwrap(directory.create(id: "AAAA0000-0000-0000-0000-000000000001",
                                                     kind: "handoff", client: "alternate", hasVerifier: true))
        let path = try XCTUnwrap(directory.existingLog(id: "AAAA0000-0000-0000-0000-000000000001"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: path.path)
        let completed = try XCTUnwrap(directory.create(id: "AAAA0000-0000-0000-0000-000000000002",
                                                       kind: "code", client: "codex"))
        completed.finish(outcome: .succeeded, exit: 0)
        let newest = try XCTUnwrap(directory.create(id: "AAAA0000-0000-0000-0000-000000000003",
                                                    kind: "code", client: "codex"))
        newest.finish(outcome: .succeeded, exit: 0)
        XCTAssertEqual(directory.existingLog(id: "AAAA0000-0000-0000-0000-000000000001"), path)
        XCTAssertNil(directory.existingLog(id: "AAAA0000-0000-0000-0000-000000000002"))
        running.beginVerification()
        running.append("verify output\n")
        running.finish(outcome: .succeeded, exit: 0)
        let log = try String(contentsOf: path, encoding: .utf8)
        XCTAssertTrue(log.contains("# verify\nverify output\n"))
    }

    func testJobViewRefusals() {
        let jobs = FloatClientJobs()
        switch FloatJobViewTools.parse([:], profileID: "default", lookup: jobs.viewLog) {
        case .failure(let reason): XCTAssertEqual(reason.rawValue, "invalid_job_id")
        case .success: XCTFail("Missing job ID was accepted")
        }
        switch FloatJobViewTools.parse(["job_id": "AAAA0000-0000-0000-0000-000000000001"],
                                       profileID: "default", lookup: jobs.viewLog) {
        case .failure(let reason): XCTAssertEqual(reason.rawValue, "unknown_job")
        case .success: XCTFail("Unknown job was accepted")
        }
        switch FloatJobViewTools.parse(["job_id": "AAAA0000-0000-0000-0000-000000000001"],
                                       profileID: "default", lookup: { _ in .failure(.noLog) }) {
        case .failure(let reason): XCTAssertEqual(reason.rawValue, "no_log")
        case .success: XCTFail("Missing log was accepted")
        }
    }

    func testJobViewParsesTransientCustomPreset() throws {
        let directory = FloatClientJobLog.Directory(base: try jobLogBase())
        let log = try XCTUnwrap(directory.create(id: "AAAA0000-0000-0000-0000-000000000001", kind: "code", client: "codex"))
        let view = try FloatJobViewTools.parse(["job_id": "AAAA0000-0000-0000-0000-000000000001"], profileID: "default") { id in
            directory.existingLog(id: id).map { .success($0) } ?? .failure(.noLog)
        }.get()
        XCTAssertTrue(view.transient)
        XCTAssertEqual(view.target, .tab)
        XCTAssertEqual(view.preset.client, .custom)
        XCTAssertEqual(view.preset.profileID, "default")
        XCTAssertEqual(view.preset.name, "job AAAA0000")
        XCTAssertEqual(view.preset.folder, directory.url.path)
        XCTAssertEqual(view.preset.command, "/usr/bin/tail -n +1 -F '\(directory.url.path)/AAAA0000-0000-0000-0000-000000000001.log'")
        log.finish(outcome: .succeeded, exit: 0)
    }
}


private final class FloatJobMemoryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [([String], Bool)] = []
    let called: XCTestExpectation
    init(_ called: XCTestExpectation) { self.called = called }
    func feed(_ args: [String], _ ownerToken: Bool) {
        lock.lock(); calls.append((args, ownerToken)); lock.unlock()
        called.fulfill()
    }
    var values: [([String], Bool)] { lock.lock(); defer { lock.unlock() }; return calls }
}

extension FloatClientJobsTests {
    private var memoryThread: String { "12345678-abcd-1234-abcd-123456789abc" }

    private func memoryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func memoryDay(_ home: URL, date: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy/MM/dd"
        return home.appendingPathComponent("sessions/" + formatter.string(from: date), isDirectory: true)
    }

    @discardableResult private func memoryRollout(_ home: URL, prefix: String = "fixture", date: Date = Date()) throws -> URL {
        let day = memoryDay(home, date: date)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let file = day.appendingPathComponent("rollout-" + prefix + "-" + memoryThread + ".jsonl")
        try Data("synthetic rollout".utf8).write(to: file)
        return file
    }

    private func threadScript(tail: String = "") throws -> URL {
        try fixture("/bin/cat >/dev/null\nprintf '%s\\n' '{\"type\":\"thread.started\",\"thread_id\":\"" + memoryThread + "\"}'\n" + tail)
    }

    func testCodexThreadStatusAndMemoryOnceForCodeOnly() throws {
        for (caller, speaker) in [(nil, "exec-job:unknown"), ("api:app-1", "exec-job:api:app-1"),
                                  ("AAAA0000-0000-0000-0000-000000000001", "exec-job:controller")] as [(String?, String)] {
            let home = try memoryHome()
            let rollout = try memoryRollout(home)
            let event = expectation(description: "memory feed " + speaker)
            event.assertForOverFulfill = true
            let recorder = FloatJobMemoryRecorder(event)
            let script = try threadScript(tail: "printf '%s\\n' '{\"type\":\"thread.started\",\"thread_id\":\"abcdefab\"}'")
            let jobs = FloatClientJobs(environment: ["CODEX_HOME": home.path], home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath,executable: { script },
                                       memoryEnabled: { true }, memoryFeed: { recorder.feed($0, $1) })
            let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task", caller: caller).id)
            XCTAssertEqual(result.threadID, memoryThread, result.state.rawValue + ": " + result.message)
            let status = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.json.utf8)) as? [String: Any])
            XCTAssertEqual(status["thread_id"] as? String, memoryThread)
            XCTAssertNil(status["prompt_speaker"])
            wait(for: [event], timeout: 2)
            _ = jobs.cancel(result.id)
            _ = jobs.status(result.id)
            Thread.sleep(forTimeInterval: 0.05)
            let calls = recorder.values
            XCTAssertEqual(calls.count, 1)
            XCTAssertFalse(try XCTUnwrap(calls.first).1)
            // The prompt is labelled with its real source, never as the controller's words.
            XCTAssertEqual(calls.first?.0, ["feed-transcript", "--final", "--client", "codex", "--key",
                                           "pane:peer:" + result.id, "--speaker", "peer",
                                           "--prompt-speaker", speaker,
                                           rollout.resolvingSymlinksInPath().path])
        }
    }

    func testBrowseJobsNeverFeedMemory() throws {
        let home = try memoryHome()
        try memoryRollout(home)
        let event = expectation(description: "browse never feeds")
        event.isInverted = true
        let recorder = FloatJobMemoryRecorder(event)
        let script = try threadScript()
        let jobs = FloatClientJobs(environment: ["CODEX_HOME": home.path], home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath,executable: { script },
                                   browseDirectory: { FloatExecJobFixture.browseFolder },
                                   memoryEnabled: { true }, memoryFeed: { recorder.feed($0, $1) })
        let result = try wait(jobs, jobs.start(client: "codex", cwd: nil, prompt: "task", kind: "browse").id)
        XCTAssertEqual(result.threadID, memoryThread)
        wait(for: [event], timeout: 0.3)
        XCTAssertEqual(recorder.values.count, 0)
    }

    func testMalformedAbsentAndGeminiThreadsNeverFeed() throws {
        for body in ["", "{\"type\":\"thread.started\"}",
                     "{\"type\":\"thread.started\",\"thread_id\":17}",
                     "{\"type\":\"thread.started\",\"thread_id\":\"invalid/path\"}",
                     "{\"type\":\"thread.started\",\"thread_id\":\"abcdefab\\n\"}",
                     "{\"type\":\"thread.started\",\"thread_id\":\"abc\"}"] {
            let home = try memoryHome()
            try memoryRollout(home)
            let event = expectation(description: "no malformed thread feed")
            event.isInverted = true
            let recorder = FloatJobMemoryRecorder(event)
            let script = try fixture("/bin/cat >/dev/null\nprintf '%s\\n' '" + body + "'")
            let jobs = FloatClientJobs(environment: ["CODEX_HOME": home.path], home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath,executable: { script },
                                       memoryEnabled: { true }, memoryFeed: { recorder.feed($0, $1) })
            let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task").id)
            XCTAssertNil(result.threadID)
            let status = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.json.utf8)) as? [String: Any])
            XCTAssertNil(status["thread_id"])
            wait(for: [event], timeout: 0.1)
        }
        let home = try memoryHome()
        try memoryRollout(home)
        let event = expectation(description: "Gemini never feeds")
        event.isInverted = true
        let recorder = FloatJobMemoryRecorder(event)
        let script = try threadScript()
        let jobs = FloatClientJobs(environment: ["CODEX_HOME": home.path], home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath,geminiExecutable: { script },
                                   memoryEnabled: { true }, memoryFeed: { recorder.feed($0, $1) })
        let result = try wait(jobs, jobs.start(client: "gemini", cwd: cwd, prompt: "task").id)
        XCTAssertNil(result.threadID)
        wait(for: [event], timeout: 0.1)
    }

    func testCodexMissingAmbiguousSymlinkEscapingAndDisabledMemorySkip() throws {
        for scenario in ["missing", "ambiguous", "symlink", "escape", "disabled"] {
            let home = try memoryHome()
            if scenario == "ambiguous" {
                try memoryRollout(home)
                try memoryRollout(home, prefix: "second")
            } else if scenario == "symlink" {
                try FileManager.default.createDirectory(at: memoryDay(home), withIntermediateDirectories: true)
                let link = memoryDay(home).appendingPathComponent("rollout-link-" + memoryThread + ".jsonl")
                // The only suffix match is a symlink; its target name is deliberately unrelated.
                let other = memoryDay(home).appendingPathComponent("unrelated.jsonl")
                try Data("synthetic rollout".utf8).write(to: other)
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
            } else if scenario == "escape" {
                let outside = try memoryHome()
                try memoryRollout(outside)
                let day = memoryDay(home)
                try FileManager.default.createDirectory(at: day.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: day, withDestinationURL: memoryDay(outside))
            } else if scenario == "disabled" {
                try memoryRollout(home)
            }
            let event = expectation(description: "skip " + scenario)
            event.isInverted = true
            let recorder = FloatJobMemoryRecorder(event)
            let script = try threadScript()
            let enabled = scenario != "disabled"
            let jobs = FloatClientJobs(environment: ["CODEX_HOME": home.path], home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath,executable: { script },
                                       memoryEnabled: { enabled }, memoryFeed: { recorder.feed($0, $1) })
            let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task").id)
            XCTAssertEqual(result.threadID, memoryThread, result.state.rawValue + ": " + result.message)
            wait(for: [event], timeout: 0.2)
            XCTAssertEqual(recorder.values.count, 0)
        }
    }

    func testCodexCancelledTimedOutAndFailedThreadsStillFeedOnce() throws {
        for state in [FloatClientJobs.State.cancelled, .timed_out, .failed] {
            let home = try memoryHome()
            try memoryRollout(home)
            let event = expectation(description: "feed " + state.rawValue)
            event.assertForOverFulfill = true
            let recorder = FloatJobMemoryRecorder(event)
            let script = try threadScript(tail: state == .failed ? "exit 7" : "exec /bin/sleep 5")
            let jobs = FloatClientJobs(grace: 0.02, environment: ["CODEX_HOME": home.path], home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath,executable: { script },
                                       memoryEnabled: { true }, memoryFeed: { recorder.feed($0, $1) })
            let job = try jobs.start(client: "codex", cwd: cwd, prompt: "task", timeout: state == .timed_out ? 2 : 3)
            if state == .cancelled || state == .timed_out {
                let deadline = Date().addingTimeInterval(2)
                while jobs.status(job.id)?.threadID != memoryThread, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
                XCTAssertEqual(jobs.status(job.id)?.threadID, memoryThread)
                if state == .cancelled {
                    _ = jobs.cancel(job.id)
                }
            }
            XCTAssertEqual(try wait(jobs, job.id).state, state)
            wait(for: [event], timeout: 5)
            _ = jobs.cancel(job.id)
            Thread.sleep(forTimeInterval: 0.05)
            XCTAssertEqual(recorder.values.count, 1)
            XCTAssertFalse(try XCTUnwrap(recorder.values.first).1)
        }
    }

    func testCodexRolloutLocalDatesAndExactSuffix() throws {
        let home = try memoryHome()
        let start = Date()
        let previous = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: start))
        let end = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: start))
        var job = FloatClientJobs.Snapshot(id: "test", client: "codex", cwd: cwd)
        job.threadID = memoryThread
        job.startedAt = start
        job.endedAt = end
        let root = home.appendingPathComponent("sessions")
        let file = try memoryRollout(home, date: previous)
        XCTAssertEqual(FloatClientJobs.rollout(for: job, sessionsRoot: root), file.resolvingSymlinksInPath())
        try memoryRollout(home, date: end)
        XCTAssertNil(FloatClientJobs.rollout(for: job, sessionsRoot: root))
        let unrelatedHome = try memoryHome()
        let day = memoryDay(unrelatedHome)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        try Data("synthetic rollout".utf8).write(to: day.appendingPathComponent("rollout-fixture-" + memoryThread + ".jsonl.extra"))
        try Data("synthetic rollout".utf8).write(to: day.appendingPathComponent("rollout-" + memoryThread + ".jsonl"))
        XCTAssertNil(FloatClientJobs.rollout(for: job, sessionsRoot: unrelatedHome.appendingPathComponent("sessions")))
    }
}

/// Exec job boundaries: browse cwd and approvals, code job cwd, and the memory label of a job prompt.
struct FloatExecJobSecurityTests {
    /// A fake home (temporary, retained) with the protected folders, a git project and a plain folder.
    private static let home: String = {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("exec-security-home", isDirectory: true)
        for sub in ["Library/LaunchAgents/.git", ".config/tool", ".codex", ".ssh/.git", "work/app/.git/hooks",
                    "work/app/src", "plain"] {
            try? fm.createDirectory(at: root.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }
        for repo in ["Library/LaunchAgents", ".ssh", "work/app"] {
            fm.createFile(atPath: root.appendingPathComponent(repo + "/.git/HEAD").path, contents: Data("ref: refs/heads/main\n".utf8))
        }
        try? fm.createSymbolicLink(atPath: fm.temporaryDirectory.appendingPathComponent("exec-security-link-home").path,
                                   withDestinationPath: root.path)
        try? fm.createSymbolicLink(atPath: fm.temporaryDirectory.appendingPathComponent("exec-security-link-app").path,
                                   withDestinationPath: root.appendingPathComponent("work/app").path)
        return root.path
    }()

    private static func refusal(_ path: String, home: String = home, searchPath: String = "/usr/bin:/bin") -> String? {
        do {
            _ = try FloatClientJobs.codeDirectory(path, home: home, searchPath: searchPath)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// A real repository marker: a .git folder holding HEAD.
    private static func makeRepo(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path + "/.git", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path + "/.git/HEAD", contents: Data("ref: refs/heads/main\n".utf8))
    }

    @Test func codeJobRefusesRootHomeAncestorsAndProtectedHomeFolders() {
        let home = Self.home
        let temp = FileManager.default.temporaryDirectory.path
        for path in ["/", home, home + "/", home + "/./", temp, "/var", "/private",
                     home + "/Library", home + "/Library/LaunchAgents",
                     home + "/.config", home + "/.config/tool", home + "/.codex", home + "/.ssh"] {
            let message = Self.refusal(path)
            #expect(message?.contains("must not be /") == true, "\(path) must be refused")
        }
    }

    /// (a) Every hidden folder directly under home and everything below it, even a git checkout.
    @Test func codeJobRefusesEveryHiddenFolderUnderHome() throws {
        let fm = FileManager.default
        let home = Self.home
        for repo in [".aws", ".gnupg/repo", ".local/share/app", ".zsh/plugins/x"] {
            try Self.makeRepo(home + "/" + repo)
        }
        for path in [home + "/.aws", home + "/.gnupg/repo", home + "/.local/share/app", home + "/.zsh/plugins/x"] {
            #expect(Self.refusal(path)?.contains("must not be /") == true, "\(path) must be refused")
        }
        // A dot folder deeper inside a project is still allowed.
        try fm.createDirectory(atPath: home + "/work/app/.github", withIntermediateDirectories: true)
        #expect(Self.refusal(home + "/work/app/.github") == nil)
    }

    /// (b) Every client launcher folder FloatShell searches, and everything below it, even inside home.
    @Test func codeJobRefusesClientLauncherFolders() throws {
        let fm = FileManager.default
        let bin = Self.home + "/tools/bin"
        try Self.makeRepo(Self.home + "/tools")
        try fm.createDirectory(atPath: bin + "/sub", withIntermediateDirectories: true)
        // A trailing slash and the /var alias still name the same folder (matched by device and inode).
        for searchPath in ["/usr/bin:" + bin + "/", "/usr/bin:" + (FloatClientJobs.realPath(bin) ?? bin)] {
            for path in [bin, bin + "/sub"] {
                #expect(Self.refusal(path, searchPath: searchPath)?.contains("must not be /") == true, "\(path) must be refused")
            }
        }
        // Without that PATH entry the same checkout is a normal work tree.
        let project = try #require(FloatClientJobs.realPath(bin + "/sub"))
        #expect(try FloatClientJobs.codeDirectory(bin + "/sub", home: Self.home, searchPath: "/usr/bin") == project)
        // Its parent holds the launcher folder, so it is refused too.
        #expect(Self.refusal(Self.home + "/tools", searchPath: "/usr/bin:" + bin)?.contains("must not be /") == true)
        let searched = FloatShell.clientSearchDirectories(home: "/Users/x", path: "/usr/bin:relative")
        #expect(searched == ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/Users/x/.local/bin"])
    }

    /// A fake home (temporary) with a git project `projects` whose `tools/bin` is a launcher folder candidate,
    /// and a sibling project `other`.
    private static func launcherHome(_ name: String) throws -> String {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(name, isDirectory: true).path
        try makeRepo(home + "/projects")
        try makeRepo(home + "/other")
        try fm.createDirectory(atPath: home + "/projects/tools/bin", withIntermediateDirectories: true)
        return home
    }

    /// A launcher folder below cwd (a PATH entry inside the project) refuses cwd, even before it exists.
    @Test func codeJobRefusesLauncherFolderBelowCwd() throws {
        let home = try Self.launcherHome("exec-security-launcher-below")
        for launcher in [home + "/projects/tools/bin", home + "/projects/tools/bin/", home + "/projects/not-yet/bin",
                         home + "/projects/tools/../tools/bin"] {
            #expect(Self.refusal(home + "/projects", home: home, searchPath: "/usr/bin:" + launcher)?
                .contains("must not contain a client launcher folder") == true, "\(launcher) below cwd must refuse it")
        }
        // A symlinked spelling of cwd is resolved before comparing.
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("exec-security-launcher-link").path
        try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: home + "/projects")
        #expect(Self.refusal(link, home: home, searchPath: home + "/projects/tools/bin") != nil)
    }

    /// The launcher folder itself, and anything inside it, is refused.
    @Test func codeJobRefusesTheLauncherFolderItself() throws {
        let home = try Self.launcherHome("exec-security-launcher-self")
        let bin = home + "/projects/tools/bin"
        let real = try #require(FloatClientJobs.realPath(bin))
        for searchPath in [bin, real, "/usr/bin:" + bin + "/"] {
            #expect(Self.refusal(bin, home: home, searchPath: searchPath)?.contains("must not be /") == true)
        }
    }

    /// An unrelated sibling of the launcher's project is still allowed.
    @Test func codeJobAllowsSiblingOfLauncherFolder() throws {
        let home = try Self.launcherHome("exec-security-launcher-sibling")
        let other = try #require(FloatClientJobs.realPath(home + "/other"))
        #expect(try FloatClientJobs.codeDirectory(home + "/other", home: home,
                                                  searchPath: "/usr/bin:" + home + "/projects/tools/bin") == other)
        // A name that only shares a string prefix is not inside the launcher's project.
        try Self.makeRepo(home + "/projects-two")
        #expect(Self.refusal(home + "/projects-two", home: home, searchPath: home + "/projects/tools/bin") == nil)
    }

    /// The firmlink alias /System/Volumes/Data/... names the same folders, on either side of the comparison.
    @Test func codeJobRefusesLauncherBelowFirmlinkAlias() throws {
        let home = try Self.launcherHome("exec-security-launcher-firmlink")
        let real = try #require(FloatClientJobs.realPath(home))
        let alias = "/System/Volumes/Data" + real
        guard FileManager.default.fileExists(atPath: alias) else { return }
        let refusals = [
            Self.refusal(alias + "/projects", home: home, searchPath: real + "/projects/tools/bin"),
            Self.refusal(real + "/projects", home: home, searchPath: alias + "/projects/tools/bin"),
            Self.refusal(alias + "/projects", home: home, searchPath: alias + "/projects/not-yet/bin"),
        ]
        for message in refusals {
            #expect(message?.contains("must not contain a client launcher folder") == true)
        }
        #expect(FloatClientJobs.comparableComponents(alias + "/projects/not-yet/bin")
                == FloatClientJobs.comparableComponents(real + "/projects/not-yet/bin"))
    }

    /// A PATH entry that is a symlink is compared by its realpath: a link outside home into the checkout.
    @Test func codeJobRefusesSymlinkedPathEntryIntoCwd() throws {
        let home = try Self.launcherHome("exec-security-launcher-pathlink")
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("exec-security-pathlink-bin").path
        try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: home + "/projects/tools/bin")
        for path in [home + "/projects", home + "/projects/tools/bin"] {
            #expect(Self.refusal(path, home: home, searchPath: "/usr/bin:" + link) != nil, "\(path) must be refused")
        }
        #expect(Self.refusal(home + "/other", home: home, searchPath: "/usr/bin:" + link) == nil)
    }

    /// Programs Floaterm runs are compared by realpath, so a link into the checkout refuses it.
    @Test func codeJobRefusesLaunchedProgramInsideCwd() throws {
        let fm = FileManager.default
        let home = try Self.launcherHome("exec-security-launched")
        fm.createFile(atPath: home + "/projects/cli.js", contents: Data("#!/bin/sh\n".utf8))
        let link = fm.temporaryDirectory.appendingPathComponent("exec-security-launched-codex").path
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: home + "/projects/cli.js")
        #expect(throws: FloatClientJobs.InputError.self) {
            try FloatClientJobs.codeDirectory(home + "/projects", home: home, searchPath: "", launchedBinaries: [link])
        }
        // Without that program the same checkout is allowed.
        #expect(Self.refusal(home + "/projects", home: home, searchPath: "") == nil)
        let other = try #require(FloatClientJobs.realPath(home + "/other"))
        #expect(try FloatClientJobs.codeDirectory(home + "/other", home: home, searchPath: "",
                                                  launchedBinaries: [link, "/usr/bin/true"]) == other)
    }

    /// The interpreter of a script launcher: absolute as written, or the env name found on PATH.
    @Test func scriptInterpreterFollowsTheShebang() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("exec-security-shebang", isDirectory: true).path
        try fm.createDirectory(atPath: base + "/bin", withIntermediateDirectories: true)
        fm.createFile(atPath: base + "/bin/fakenode", contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o700])
        let scripts = ["env": "#!/usr/bin/env fakenode\n", "env-s": "#!/usr/bin/env -S fakenode --flag\r\n",
                       "absolute": "#!/bin/sh -e\n", "binary": "\u{7F}ELF", "missing": "#!/usr/bin/env not-on-path-xyz\n"]
        for (name, body) in scripts {
            fm.createFile(atPath: base + "/" + name, contents: Data(body.utf8))
        }
        let path = "relative:" + base + "/bin"
        #expect(FloatClientJobs.scriptInterpreter(base + "/env", searchPath: path) == base + "/bin/fakenode")
        #expect(FloatClientJobs.scriptInterpreter(base + "/env-s", searchPath: path) == base + "/bin/fakenode")
        #expect(FloatClientJobs.scriptInterpreter(base + "/absolute", searchPath: path) == "/bin/sh")
        #expect(FloatClientJobs.scriptInterpreter(base + "/binary", searchPath: path) == nil)
        #expect(FloatClientJobs.scriptInterpreter(base + "/missing", searchPath: path) == nil)
        #expect(FloatClientJobs.scriptInterpreter(base + "/env", searchPath: "") == nil)
    }

    /// The launcher PATH set is the app PATH, the pane-shell PATH and the cached login-shell PATH; without a
    /// known login PATH there is no set at all (fail closed), never the app and pane PATH alone.
    @Test func launcherSearchPathIsTheUnionOfAppPaneAndLoginPaths() {
        #expect(FloatClientJobs.launcherSearchPath(process: "/usr/bin", pane: "/a/claude:/usr/bin", login: "/login/bin")
                == "/usr/bin:/a/claude:/usr/bin:/login/bin")
        #expect(FloatClientJobs.launcherSearchPath(process: "/usr/bin", pane: "", login: "/login/bin") == "/usr/bin:/login/bin")
        #expect(FloatClientJobs.launcherSearchPath(process: "/usr/bin", pane: "", login: nil) == nil)
        #expect(FloatClientJobs.launcherSearchPath(process: "/usr/bin", pane: "/a", login: "") == nil)
        let parsed = FloatShell.parseLoginShellOutput("rc noise\n/x/bin/claude\n"
                                                      + FloatShell.loginPathMarker + "/x/bin:/login/bin\n")
        #expect(parsed.directory == "/x/bin")
        #expect(parsed.path == "/x/bin:/login/bin")
        let noClaude = FloatShell.parseLoginShellOutput(FloatShell.loginPathMarker + "/login/bin\n")
        #expect(noClaude.directory == nil)
        #expect(noClaude.path == "/login/bin")
        #expect(FloatShell.parseLoginShellOutput("").path == nil)
        // A lookup the timeout killed never yields a PATH, even when a marker line made it out.
        let output = "/x/bin/claude\n" + FloatShell.loginPathMarker + "/x/bin\n"
        #expect(FloatShell.loginLookupResult(output: output, timedOut: true).path == nil)
        #expect(FloatShell.loginLookupResult(output: output, timedOut: true).directory == "/x/bin")
        #expect(FloatShell.loginLookupResult(output: output, timedOut: false).path == "/x/bin")
    }

    /// P-MED-2: the login PATH cache starts unknown, a failed lookup leaves it unknown but retryable, and a
    /// known PATH is neither looked up again nor dropped by a later failing lookup.
    @Test func loginPathCacheIsUnknownUntilLoadedAndRetriesAfterAFailure() {
        let answers = FloatLoginAnswers([nil, "/a/bin:/b/bin", "/never"])
        let cache = FloatLoginPathCache(lookup: { answers.next() }, run: { $0() })
        #expect(cache.path == nil)
        #expect(cache.state == .unknown)
        #expect(cache.refreshIfNeeded())
        #expect(cache.state == .failed)
        #expect(cache.path == nil)
        #expect(cache.refreshIfNeeded())
        #expect(cache.path == "/a/bin:/b/bin")
        #expect(!cache.refreshIfNeeded())
        #expect(answers.calls == 2)
        cache.record(nil)
        #expect(cache.path == "/a/bin:/b/bin")
        cache.record("")
        #expect(cache.path == "/a/bin:/b/bin")
    }

    /// While a lookup runs, another refresh does not start a second shell; a failure ends the loading state.
    @Test func loginPathCacheRunsOneLookupAtATime() {
        let pending = FloatLoginDeferred()
        let cache = FloatLoginPathCache(lookup: { nil }, run: { pending.hold($0) })
        #expect(cache.refreshIfNeeded())
        #expect(cache.state == .loading)
        #expect(!cache.refreshIfNeeded())
        cache.beginExternalLookup()
        #expect(cache.state == .loading)
        pending.release()
        #expect(cache.state == .failed)
        #expect(cache.path == nil)
    }

    /// P-MED-2: a code job is refused while the login PATH is unknown (not loaded yet, or the lookup failed or
    /// timed out), and the refusal asks for a new lookup. Browse jobs do not depend on it.
    @Test func codeJobIsRefusedWhileTheLoginPathIsUnknown() throws {
        let retries = FloatLoginAnswers([])
        let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: { nil },
                                   refreshLoginPath: { _ = retries.next() }, executable: { nil },
                                   browseDirectory: { FloatExecJobFixture.browseFolder })
        for client in ["codex", "gemini"] {
            do {
                _ = try jobs.start(client: client, cwd: FloatExecJobFixture.workTree, prompt: "task")
                Issue.record("\(client) code job must be refused")
            } catch {
                #expect(error.localizedDescription == FloatClientJobs.loginPathRefusal)
            }
        }
        #expect(retries.calls == 2)
        _ = try jobs.start(client: "codex", cwd: nil, prompt: "task", kind: "browse")
        #expect(retries.calls == 2)
        let known = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath,
                                    refreshLoginPath: { _ = retries.next() }, executable: { nil })
        #expect(try known.start(client: "codex", cwd: FloatExecJobFixture.workTree, prompt: "task").state != .blocked)
        #expect(retries.calls == 2)
    }

    /// Code jobs take /tmp and $TMPDIR out of the writable roots.
    @Test func codeArgumentsExcludeTemporaryFolders() {
        #expect(FloatClientJobs.codeArguments(cwd: "/fixture/app")
                == ["exec", "--json", "-c", "sandbox_workspace_write.exclude_slash_tmp=true",
                    "-c", "sandbox_workspace_write.exclude_tmpdir_env_var=true",
                    "-C", "/fixture/app", "-s", "workspace-write", "-"])
    }

    /// The job docs name the residual risk of repository files that run later.
    @Test func execStartDocsNameTheResidualRisk() throws {
        let root = try #require(try JSONSerialization.jsonObject(with: Data(FloatAPIToolsData.json.utf8)) as? [String: Any])
        let tools = try #require(root["tools"] as? [[String: Any]])
        let start = try #require(tools.first { $0["name"] as? String == "client_exec_start" })
        let text = try #require(start["description"] as? String)
        #expect(text.contains("Residual risk"))
        #expect(text.contains("Makefile"))
        #expect(text.contains("checked again right before"))
    }

    /// (c) A .git at home (or above) never makes a folder under home a work tree.
    @Test func codeJobIgnoresGitAtHomeAndAbove() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("exec-security-githome", isDirectory: true).path
        try Self.makeRepo(home)
        try Self.makeRepo(home + "/work/proj")
        for sub in ["notes/sub", "work/proj/src"] {
            try fm.createDirectory(atPath: home + "/" + sub, withIntermediateDirectories: true)
        }
        for path in [home + "/notes", home + "/notes/sub", home + "/work"] {
            #expect(Self.refusal(path, home: home)?.contains("git work tree") == true, "\(path) must be refused")
        }
        let project = try #require(FloatClientJobs.realPath(home + "/work/proj"))
        #expect(try FloatClientJobs.codeDirectory(home + "/work/proj/src", home: home, searchPath: "") == project + "/src")
    }

    /// M-4 allowlist: a real repository outside home is refused, wherever it is.
    @Test func codeJobRefusesRepositoriesOutsideHome() throws {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("exec-security-outside", isDirectory: true).path
        try Self.makeRepo(outside + "/repo")
        try FileManager.default.createDirectory(atPath: outside + "/repo/bin", withIntermediateDirectories: true)
        for path in [outside + "/repo", outside + "/repo/bin"] {
            #expect(Self.refusal(path)?.contains("must not be /") == true, "\(path) must be refused")
        }
        // System folders that exist on this machine are outside the (fake) home too.
        for path in ["/opt/homebrew", "/opt/homebrew/bin", "/usr/local", "/Users/Shared", "/Volumes", "/tmp"]
            where FileManager.default.fileExists(atPath: path) {
            #expect(Self.refusal(path)?.contains("must not be /") == true, "\(path) must be refused")
        }
    }

    /// M-5: the firmlink alias /System/Volumes/Data/... is the same folder, so it gets the same answer.
    @Test func codeJobMatchesHomeThroughFirmlinkAliases() throws {
        let real = try #require(FloatClientJobs.realPath(Self.home))
        let alias = "/System/Volumes/Data" + real
        guard FileManager.default.fileExists(atPath: alias) else { return }
        for path in [alias, alias + "/Library/LaunchAgents", alias + "/.ssh", alias + "/.config/tool", alias + "/plain/.."] {
            #expect(Self.refusal(path)?.contains("must not be /") == true, "\(path) must be refused")
        }
        #expect(try FloatClientJobs.codeDirectory(alias + "/work/app/src", home: Self.home, searchPath: "") == real + "/work/app/src")
    }

    /// M-3: only a .git folder holding HEAD, or a .git file starting with gitdir:, marks a repository.
    @Test func codeJobNeedsARealGitMarker() throws {
        let fm = FileManager.default
        let base = Self.home + "/markers"
        for sub in ["empty-file", "plain-folder/.git", "gitdir-file", "junk-file"] {
            try fm.createDirectory(atPath: base + "/" + sub, withIntermediateDirectories: true)
        }
        fm.createFile(atPath: base + "/empty-file/.git", contents: Data())
        fm.createFile(atPath: base + "/junk-file/.git", contents: Data("not a repo\n".utf8))
        fm.createFile(atPath: base + "/gitdir-file/.git", contents: Data("gitdir: /elsewhere/.git/worktrees/x\n".utf8))
        for path in [base + "/empty-file", base + "/plain-folder", base + "/junk-file"] {
            #expect(Self.refusal(path)?.contains("git work tree") == true, "\(path) must be refused")
        }
        #expect(Self.refusal(base + "/gitdir-file") == nil)
        #expect(FloatClientJobs.hasGitMarker(Self.home + "/work/app"))
        #expect(!FloatClientJobs.hasGitMarker(base + "/plain-folder"))
    }

    @Test func codeJobRefusesNonGitFoldersAndGitInternals() {
        #expect(Self.refusal(Self.home + "/plain")?.contains("git work tree") == true)
        #expect(Self.refusal(Self.home + "/work/app/.git/hooks")?.contains("git work tree") == true)
        #expect(Self.refusal(Self.home + "/work/app/.git")?.contains("git work tree") == true)
        #expect(Self.refusal("relative/path") != nil)
        #expect(Self.refusal("/nonexistent-exec-security-folder") != nil)
    }

    @Test func codeJobResolvesSymlinksBeforeChecking() throws {
        let temp = FileManager.default.temporaryDirectory
        _ = Self.home
        // A link to the home folder is the home folder.
        #expect(Self.refusal(temp.appendingPathComponent("exec-security-link-home").path)?.contains("must not be /") == true)
        let project = try #require(FloatClientJobs.realPath(Self.home + "/work/app"))
        #expect(try FloatClientJobs.codeDirectory(temp.appendingPathComponent("exec-security-link-app").path,
                                                  home: Self.home, searchPath: "/usr/bin:/bin") == project)
        #expect(try FloatClientJobs.codeDirectory(Self.home + "/work/app/src", home: Self.home,
                                                  searchPath: "/usr/bin:/bin") == project + "/src")
    }

    @Test func codeJobStartRefusesTheRealHomeAndRoot() {
        let jobs = FloatClientJobs(loginPath: FloatExecJobFixture.loginPath, executable: { nil },
                                   browseDirectory: { FloatExecJobFixture.browseFolder })
        for path in ["/", NSHomeDirectory(), NSHomeDirectory() + "/.ssh", NSHomeDirectory() + "/Library"] {
            #expect(throws: FloatClientJobs.InputError.self) {
                try jobs.start(client: "codex", cwd: path, prompt: "task")
            }
            #expect(throws: FloatClientJobs.InputError.self) {
                try jobs.start(client: "gemini", cwd: path, prompt: "task")
            }
        }
        let fake = FloatClientJobs(home: Self.home, loginPath: FloatExecJobFixture.loginPath, executable: { nil })
        #expect(throws: FloatClientJobs.InputError.self) {
            try fake.start(client: "codex", cwd: Self.home + "/plain", prompt: "task")
        }
    }

    @Test func browseIgnoresTheCallerCwd() throws {
        let jobs = FloatClientJobs(home: FloatExecJobFixture.home, loginPath: FloatExecJobFixture.loginPath, executable: { nil }, browseDirectory: { FloatExecJobFixture.browseFolder })
        let expected = URL(fileURLWithPath: FloatExecJobFixture.browseFolder).standardizedFileURL.path
        let cwds: [String?] = ["/", NSHomeDirectory(), Self.home + "/work/app", nil]
        for cwd in cwds {
            let job = try jobs.start(client: "codex", cwd: cwd, prompt: "task", kind: "browse")
            #expect(job.cwd == expected)
        }
    }

    @Test func browseArgumentsNeverAutoApprove() {
        let arguments = FloatClientJobs.browseArguments(cwd: "/fixture/browse")
        #expect(!arguments.contains("--approve-for-me"))
        #expect(!arguments.contains("--dangerously-bypass-approvals-and-sandbox"))
        #expect(!arguments.contains("danger-full-access"))
        let policy = arguments.firstIndex(of: "approval_policy=\"never\"")
        #expect(policy != nil)
        #expect(policy.map { arguments[$0 - 1] } == "-c")
        #expect(arguments.contains("--ignore-user-config"))
        // The read-only permission profile, never -s (it would replace the profile and its denied reads).
        #expect(!arguments.contains("-s"))
        #expect(arguments.contains("default_permissions=\"floaterm_browse\""))
        #expect(arguments.contains { $0.hasPrefix("permissions.floaterm_browse.filesystem={\":minimal\"=\"read\"") })
        #expect(!arguments.contains { $0.contains(":root") })
        #expect(!arguments.contains { $0.contains("\"write\"") })
        #expect(!arguments.contains("workspace-write"))
        // L-1: commands start from Codex's core environment (HOME, PATH, USER, ...), never the app's
        // inherited one with its keys, tokens and sockets.
        let inherit = arguments.firstIndex(of: "shell_environment_policy.inherit=\"core\"")
        #expect(inherit.map { arguments[$0 - 1] } == "-c")
        #expect(!arguments.contains { $0.hasPrefix("shell_environment_policy.inherit=") && $0.hasSuffix("\"all\"") })
        #expect(FloatClientJobs.browsePreamble.isEmpty == false)
    }

    /// MED-1 / L-6 / P-MED-1: the browse profile reads only system folders (`:minimal` plus a fixed allowlist)
    /// and the browse folder (cwd). Home is not on the list, so nothing in it is readable, yet it is not
    /// denied either: a deny also hides the folder's metadata and `/bin/sh` (posix `cd`) then fails with
    /// "Not a directory" inside the browse folder. /Volumes, /Users/Shared, /private/tmp (`:minimal` opens it
    /// read-write) and /private/var/folders are denied outright. Secrets keep their named denies, by link and
    /// realpath (a link may point into an allowlisted folder), except a name on the path to cwd.
    @Test func browseProfileReadsOnlySystemFoldersAndTheBrowseFolder() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("exec-security-browse-home", isDirectory: true).path
        try fm.createDirectory(atPath: home + "/dotfiles", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: home + "/support/codex-browse", withIntermediateDirectories: true)
        fm.createFile(atPath: home + "/dotfiles/zshrc", contents: Data())
        try? fm.createSymbolicLink(atPath: home + "/.zshrc", withDestinationPath: home + "/dotfiles/zshrc")
        // A second link to the same file: its realpath is listed once (TOML refuses a duplicate key).
        try? fm.createSymbolicLink(atPath: home + "/.zprofile", withDestinationPath: home + "/dotfiles/zshrc")
        let real = try #require(FloatClientJobs.realPath(home))
        let denied = FloatClientJobs.browseDeniedReads(home: home, codexHome: nil)
        #expect(denied == ["/Volumes", "/Users/Shared", "/private/tmp", "/private/var/tmp", "/private/var/folders",
                           "/opt/homebrew/var", "/dev/tty*", "/dev/pty*", "/dev/cu.*",
                           real + "/.ssh", real + "/.config", real + "/.aws", real + "/.netrc", real + "/.gnupg",
                           real + "/.docker", real + "/.kube", real + "/.git-credentials", real + "/.gitconfig",
                           real + "/.npmrc", real + "/.zshrc", real + "/dotfiles/zshrc", real + "/.zshenv",
                           real + "/.zprofile", real + "/.zlogin", real + "/.bashrc", real + "/.bash_profile",
                           real + "/.profile", real + "/Library/Keychains", real + "/.codex/auth.json"])
        // The home folder itself is never denied (its metadata must stay visible for `cd`).
        #expect(!denied.contains(real))
        #expect(!denied.contains(home))
        #expect(FloatClientJobs.browseDeniedReads(home: home, codexHome: "/elsewhere/codex-home").contains("/elsewhere/codex-home/auth.json"))
        // A relative CODEX_HOME is ignored in favour of ~/.codex.
        #expect(FloatClientJobs.browseDeniedReads(home: home, codexHome: "relative").contains(real + "/.codex/auth.json"))
        let profile = try #require(FloatClientJobs.browseArguments(cwd: "/fixture/browse", home: home)
            .first { $0.hasPrefix("permissions.floaterm_browse.filesystem=") })
        // MED-B: Homebrew's program folders only; /opt/homebrew itself (var: databases and logs, etc) is not listed.
        let reads = [":minimal", "/usr", "/bin", "/sbin", "/System", "/Library", "/Applications",
                     "/opt/homebrew/bin", "/opt/homebrew/sbin", "/opt/homebrew/Cellar", "/opt/homebrew/Caskroom",
                     "/opt/homebrew/opt", "/opt/homebrew/lib", "/opt/homebrew/libexec", "/opt/homebrew/share",
                     "/opt/homebrew/Frameworks", "/private/etc", "/private/var/select", "/dev"]
        #expect(FloatClientJobs.browseSystemReads == Array(reads.dropFirst()))
        #expect(!FloatClientJobs.browseSystemReads.contains("/opt/homebrew"))
        #expect(!FloatClientJobs.browseSystemReads.contains {
            $0.hasPrefix("/opt/homebrew/var") || $0.hasPrefix("/opt/homebrew/etc")
        })
        // H-1: other terminals (ttys*, legacy tty??/pty??, serial tty.*/cu.*) and the controlling /dev/tty are
        // denied by glob; /dev itself stays readable (/dev/null, /dev/zero, /dev/urandom).
        for terminal in ["/dev/tty*", "/dev/pty*", "/dev/cu.*"] { #expect(denied.contains(terminal)) }
        #expect(FloatClientJobs.browseTerminalDenies == ["/dev/tty*", "/dev/pty*", "/dev/cu.*"])
        // MED-A: /private/var/tmp (`:minimal` opens it read and write) is denied like /private/tmp.
        #expect(FloatClientJobs.browseSharedDenies.contains("/private/var/tmp"))
        #expect(profile == "permissions.floaterm_browse.filesystem={"
                + (reads.map { "\"" + $0 + "\"=\"read\"" } + denied.map { "\"" + $0 + "\"=\"deny\"" }
                   + ["\"/fixture/browse\"=\"read\""]).joined(separator: ", ") + "}")
        #expect(!profile.contains(":root"))
        #expect(!profile.contains("\"/Users\""))
        #expect(!profile.contains("\"" + real + "\""))
        // The browse folder under home is reopened read-only, under its given path and its realpath.
        let cwd = home + "/support/codex-browse"
        #expect(cwd != real + "/support/codex-browse")
        #expect(FloatClientJobs.browseReadableRoots(cwd: cwd) == [cwd, real + "/support/codex-browse"])
        let underHome = try #require(FloatClientJobs.browseArguments(cwd: cwd, home: home)
            .first { $0.hasPrefix("permissions.floaterm_browse.filesystem=") })
        #expect(underHome.hasSuffix(", \"" + cwd + "\"=\"read\", \"" + real + "/support/codex-browse\"=\"read\"}"))
        #expect(!underHome.contains("\"write\""))
        // Quotes and backslashes in a path stay inside the TOML string.
        let odd = FloatClientJobs.browseArguments(cwd: "/x", home: "/no\"such\\home").joined(separator: " ")
        #expect(odd.contains("\"/no\\\"such\\\\home/.ssh\"=\"deny\""))
    }

    /// L-6: a named deny on the path to the browse folder would hide that folder's metadata and break `cd`
    /// in `/bin/sh`, so it is dropped (the folders around it stay unreadable: home is not on the allowlist).
    /// The shared denies stay even above cwd: /private/tmp must never become writable.
    @Test func browseDeniesSkipThePathToTheBrowseFolder() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("exec-security-browse-chain", isDirectory: true).path
        try fm.createDirectory(atPath: home + "/.config/floaterm/codex-browse", withIntermediateDirectories: true)
        let real = try #require(FloatClientJobs.realPath(home))
        let cwd = home + "/.config/floaterm/codex-browse"
        let denied = FloatClientJobs.browseDeniedReads(home: home, codexHome: nil, cwd: cwd)
        #expect(!denied.contains(real + "/.config"))
        #expect(denied.contains(real + "/.ssh"))
        #expect(denied.contains(real + "/Library/Keychains"))
        #expect(Array(denied.prefix(9)) == ["/Volumes", "/Users/Shared", "/private/tmp", "/private/var/tmp",
                                            "/private/var/folders", "/opt/homebrew/var",
                                            "/dev/tty*", "/dev/pty*", "/dev/cu.*"])
        let profile = try #require(FloatClientJobs.browseArguments(cwd: cwd, home: home)
            .first { $0.hasPrefix("permissions.floaterm_browse.filesystem=") })
        #expect(!profile.contains("\"" + real + "/.config\""))
        #expect(profile.contains("\"" + real + "/.config/floaterm/codex-browse\"=\"read\""))
        // A name that only starts like a folder on the path is still denied.
        let near = FloatClientJobs.browseDeniedReads(home: home, codexHome: nil, cwd: real + "/.configs/x")
        #expect(near.contains(real + "/.config"))
        // Every key appears once, whatever the overlap between cwd and the denies.
        let keys = profile.dropFirst("permissions.floaterm_browse.filesystem={".count).dropLast()
            .components(separatedBy: ", ").map { $0.components(separatedBy: "\"=\"").first ?? "" }
        #expect(Set(keys).count == keys.count)
    }

    /// Read-only git in the browse folder: the commands get git settings that never read the user's or the
    /// system git config (~/.gitconfig stays denied, Xcode's system config names the keychain helper), and
    /// the real git of the active developer folder before /usr/bin, whose xcrun shim cannot run sandboxed.
    @Test func browseShellEnvironmentRunsGitWithoutUserConfig() {
        let expected: [(key: String, value: String)] = [
            ("GIT_CONFIG_GLOBAL", "/dev/null"), ("GIT_CONFIG_NOSYSTEM", "1"), ("GIT_OPTIONAL_LOCKS", "0"),
            ("GIT_CONFIG_COUNT", "2"), ("GIT_CONFIG_KEY_0", "core.excludesFile"), ("GIT_CONFIG_VALUE_0", "/dev/null"),
            ("GIT_CONFIG_KEY_1", "core.attributesFile"), ("GIT_CONFIG_VALUE_1", "/dev/null"),
            ("OPENSSL_CONF", "/dev/null")]
        func pairs(_ list: [(key: String, value: String)]) -> [String] { list.map { $0.key + "=" + $0.value } }
        // Without a usable git folder PATH is left alone (inherited as before).
        #expect(pairs(FloatClientJobs.browseShellEnvironment(path: "/usr/bin:/bin", gitDirectory: nil)) == pairs(expected))
        let tools = "/Library/Developer/CommandLineTools/usr/bin"
        #expect(pairs(FloatClientJobs.browseShellEnvironment(path: "/opt/homebrew/bin:/usr/bin:/bin", gitDirectory: tools))
                == pairs(expected) + ["PATH=/opt/homebrew/bin:" + tools + ":/usr/bin:/bin"])
        // Inserted right before /usr/bin, so nothing found earlier on PATH is shadowed; once, even if listed.
        #expect(FloatClientJobs.browseShellPath("/a/bin:" + tools + ":/usr/bin:/bin:/usr/bin", gitDirectory: tools)
                == "/a/bin:" + tools + ":/usr/bin:/bin:/usr/bin")
        // Empty and relative entries (they would search the browse folder) and control characters are dropped.
        #expect(FloatClientJobs.browseShellPath(":./bin:bin:/ok\n/x:/usr/bin::/bin", gitDirectory: tools)
                == tools + ":/usr/bin:/bin")
        // No /usr/bin: appended last. No PATH at all: the system default.
        #expect(FloatClientJobs.browseShellPath("/opt/homebrew/bin", gitDirectory: tools) == "/opt/homebrew/bin:" + tools)
        #expect(FloatClientJobs.browseShellPath(nil, gitDirectory: tools) == tools + ":/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(FloatClientJobs.browseShellPath("", gitDirectory: tools) == tools + ":/usr/bin:/bin:/usr/sbin:/sbin")
    }

    /// The settings reach Codex as `shell_environment_policy.set` entries after the permission profile, which
    /// keeps every deny and gains no write entry (no temp folder is needed for read-only git).
    @Test func browseArgumentsSetTheGitEnvironmentForCommands() throws {
        let tools = "/Library/Developer/CommandLineTools/usr/bin"
        let arguments = FloatClientJobs.browseArguments(cwd: "/fixture/browse", home: "/fixture/home",
                                                        path: "/usr/bin:/bin", gitDirectory: tools)
        #expect(Array(arguments.suffix(3)) == ["-C", "/fixture/browse", "-"])
        let profile = try #require(arguments.firstIndex { $0.hasPrefix("permissions.floaterm_browse.filesystem=") })
        let sets = Array(arguments[(profile + 1)..<(arguments.count - 3)])
        let environment = FloatClientJobs.browseShellEnvironment(path: "/usr/bin:/bin", gitDirectory: tools)
        let expected: [String] = ["-c", "shell_environment_policy.inherit=\"core\""]
            + environment.flatMap { (pair: (key: String, value: String)) -> [String] in
                let setting: String = "shell_environment_policy.set." + pair.key + "=\"" + pair.value + "\""
                return ["-c", setting]
            }
        #expect(sets == expected)
        #expect(sets.contains("shell_environment_policy.set.GIT_CONFIG_GLOBAL=\"/dev/null\""))
        #expect(sets.contains("shell_environment_policy.set.GIT_CONFIG_NOSYSTEM=\"1\""))
        #expect(Array(sets.suffix(4)) == ["-c", "shell_environment_policy.set.OPENSSL_CONF=\"/dev/null\"",
                                          "-c", "shell_environment_policy.set.PATH=\"" + tools + ":/usr/bin:/bin\""])
        for secret in [".gitconfig", ".git-credentials", ".config"] {
            #expect(arguments[profile].contains("\"/fixture/home/" + secret + "\"=\"deny\""))
        }
        #expect(!arguments.contains { $0.contains("\"write\"") })
        // TOML escaping holds for odd PATH entries too.
        let odd = FloatClientJobs.browseArguments(cwd: "/x", home: "/h", path: "/a\"b\\c:/usr/bin", gitDirectory: tools)
        #expect(odd.contains("shell_environment_policy.set.PATH=\"/a\\\"b\\\\c:" + tools + ":/usr/bin\""))
    }

    /// The git folder is the active developer folder's usr/bin, only when its git is an executable whose
    /// realpath lies inside a folder the browse profile reads (else the sandboxed shell could not run it).
    @Test func browseGitDirectoryMustBeReadableInTheSandbox() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("exec-security-developer", isDirectory: true).path
        try fm.createDirectory(atPath: root + "/Dev/usr/bin", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/NoGit/usr/bin", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/Plain/usr/bin", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/Dev/usr/bin/git", contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        fm.createFile(atPath: root + "/Plain/usr/bin/git", contents: Data(), attributes: [.posixPermissions: 0o644])
        try? fm.createSymbolicLink(atPath: root + "/Link", withDestinationPath: root + "/Dev")
        let real = try #require(FloatClientJobs.realPath(root))
        #expect(FloatClientJobs.browseGitDirectory(developerDirectory: root + "/Dev", readableRoots: [real])
                == root + "/Dev/usr/bin")
        #expect(FloatClientJobs.browseGitDirectory(developerDirectory: root + "/Link", readableRoots: [real])
                == root + "/Link/usr/bin")
        // Outside every readable root (a link resolves first), no git, not executable, relative or nil: none.
        #expect(FloatClientJobs.browseGitDirectory(developerDirectory: root + "/Dev", readableRoots: ["/usr"]) == nil)
        #expect(FloatClientJobs.browseGitDirectory(developerDirectory: root + "/Link", readableRoots: [real + "/Other"]) == nil)
        #expect(FloatClientJobs.browseGitDirectory(developerDirectory: root + "/NoGit", readableRoots: [real]) == nil)
        #expect(FloatClientJobs.browseGitDirectory(developerDirectory: root + "/Plain", readableRoots: [real]) == nil)
        #expect(FloatClientJobs.browseGitDirectory(developerDirectory: "relative/Dev", readableRoots: [real]) == nil)
        #expect(FloatClientJobs.browseGitDirectory(developerDirectory: nil, readableRoots: [real]) == nil)
        // A root that merely starts like the folder does not count.
        #expect(FloatClientJobs.browseGitDirectory(developerDirectory: root + "/Dev", readableRoots: [real + "/De"]) == nil)
        // The default roots are the profile's system reads.
        #expect(FloatClientJobs.browseGitDirectory(developerDirectory: root + "/Dev") == nil)
    }

    /// C4: a file planted in the browse folder (AGENTS.md and the like) refuses the job and stays in place.
    @Test func browseRefusesAPlantedFolderAndKeepsItsFiles() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("exec-security-browse-planted", isDirectory: true).path
        try fm.createDirectory(atPath: folder + "/.git", withIntermediateDirectories: true)
        fm.createFile(atPath: folder + "/AGENTS.md", contents: Data("planted\n".utf8))
        fm.createFile(atPath: folder + "/bad\u{1B}[2Jname", contents: Data())
        let jobs = FloatClientJobs(executable: { nil }, browseDirectory: { folder })
        do {
            _ = try jobs.start(client: "codex", cwd: nil, prompt: "task", kind: "browse")
            Issue.record("a planted browse folder must refuse the job")
        } catch {
            let message = error.localizedDescription
            #expect(message.contains("AGENTS.md"))
            #expect(message.contains("bad?[2Jname"))
            #expect(!message.contains("\u{1B}"))
        }
        #expect(fm.fileExists(atPath: folder + "/AGENTS.md"), "never deleted")
    }

    /// C4: the browse folder must be a real folder of this user (not a link); its mode is forced to 0700.
    @Test func browseFolderIsARealPrivateFolder() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory
        let folder = temp.appendingPathComponent("exec-security-browse-mode", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        let prepared = try FloatClientJobs.prepareBrowseDirectory(at: folder)
        let mode = try #require(fm.attributesOfItem(atPath: prepared)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o7777 == 0o700)
        let link = temp.appendingPathComponent("exec-security-browse-link").path
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: folder.path)
        #expect(throws: FloatClientJobs.InputError.self) { try FloatClientJobs.secureBrowseDirectory(link) }
        let jobs = FloatClientJobs(executable: { nil }, browseDirectory: { link })
        #expect(throws: FloatClientJobs.InputError.self) {
            try jobs.start(client: "codex", cwd: nil, prompt: "task", kind: "browse")
        }
    }

    @Test func jobPromptSpeakerIsTheRealSource() {
        #expect(FloatClientJobs.promptSpeaker(caller: nil) == "exec-job:unknown")
        #expect(FloatClientJobs.promptSpeaker(caller: "") == "exec-job:unknown")
        #expect(FloatClientJobs.promptSpeaker(caller: "AAAA0000-0000-0000-0000-000000000001") == "exec-job:controller")
        #expect(FloatClientJobs.promptSpeaker(caller: "api:app-1") == "exec-job:api:app-1")
        #expect(FloatClientJobs.promptSpeaker(caller: "api:a b\n/c") == "exec-job:api:abc")
        #expect(FloatClientJobs.promptSpeaker(caller: "api:" + String(repeating: "x", count: 100)).count
                == "exec-job:".count + 64)
        for caller in [nil, "api:x", "pane"] as [String?] {
            #expect(FloatClientJobs.promptSpeaker(caller: caller) != "controller")
            #expect(FloatClientJobs.promptSpeaker(caller: caller) != "owner")
        }
    }
}
