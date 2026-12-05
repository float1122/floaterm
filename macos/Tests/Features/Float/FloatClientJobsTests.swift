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

/// Shared temporary folders (retained, no deletion), outside any actor so @Sendable closures can read them.
enum FloatExecJobFixture {
    /// Code jobs need a git work tree. A plain name: redaction masks UUID-like path parts in job output.
    static let workTree: String = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("exec-jobs-work-tree", isDirectory: true)
        try? FileManager.default.createDirectory(at: root.appendingPathComponent(".git", isDirectory: true),
                                                 withIntermediateDirectories: true)
        return root.path
    }()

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
        // Seven typed arguments, with cwd kept as one argument.
        let valid = try fixture(#"""
        [ "$#" -eq 7 ] || exit 21
        [ "$1" = exec ] && [ "$2" = --json ] && [ "$3" = -C ] || exit 22
        [ "$5" = -s ] && [ "$6" = workspace-write ] && [ "$7" = - ] || exit 23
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
                                   executable: { valid })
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
        XCTAssertEqual(FloatClientJobs.browseArguments(cwd: cwd),
                       ["exec", "--json", "--ignore-user-config", "-c", "approval_policy=\"never\"",
                        "-s", "workspace-write", "-C", cwd, "-"])
        let script = try fixture(#"""
        [ "$#" -eq 10 ] || exit 21
        [ "$1" = exec ] && [ "$2" = --json ] && [ "$3" = --ignore-user-config ] || exit 22
        [ "$4" = -c ] && [ "$5" = 'approval_policy="never"' ] || exit 22
        [ "$6" = -s ] && [ "$7" = workspace-write ] && [ "$8" = -C ] || exit 22
        [ "$9" = "$EXPECTED_CWD" ] || exit 23
        [ "${10}" = - ] || exit 24
        text=$(/bin/cat)
        [ "$text" = "$EXPECTED_PROMPT" ] || exit 25
        printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"browsed"}}'
        """#)
        let prompt = "Inspect the page; literal $(exit 99)"
        // The caller's cwd is ignored: browse always runs in its own folder.
        let jobs = FloatClientJobs(environment: ["EXPECTED_CWD": resolvedBrowse,
                                                 "EXPECTED_PROMPT": FloatClientJobs.browsePreamble + "\n" + prompt],
                                   executable: { script }, browseDirectory: { FloatExecJobFixture.browseFolder })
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
            let jobs = FloatClientJobs(executable: { script }, browseDirectory: { FloatExecJobFixture.browseFolder })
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
        let jobs = FloatClientJobs(outputCap: 256, executable: { script },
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
            let jobs = FloatClientJobs(executable: { script }, browseDirectory: { FloatExecJobFixture.browseFolder })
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
            let jobs = FloatClientJobs(executable: { script }, browseDirectory: { FloatExecJobFixture.browseFolder })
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
        let jobs = FloatClientJobs(outputCap: 256, executable: { script },
                                   browseDirectory: { FloatExecJobFixture.browseFolder })
        let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task", kind: "browse").id)
        XCTAssertEqual(result.state, .blocked)
        XCTAssertTrue(result.message.hasPrefix("approval_required: "))
        XCTAssertLessThanOrEqual(result.message.utf8.count, 256)
        XCTAssertNotNil(result.alternative)
    }

    func testInvalidKindRejectedBeforeLaunch() throws {
        let jobs = FloatClientJobs(executable: { nil })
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
        let jobs = FloatClientJobs(outputCap: 256, executable: { script })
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
        let jobs = FloatClientJobs(executable: { script })
        let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task").id)
        XCTAssertEqual(result.state, .blocked)
        XCTAssertEqual(result.message, message)
    }

    func testDeadlineCancelQueueAndNoRetry() throws {
        let script = try fixture("/bin/cat >/dev/null\ntrap '' TERM\nexec /bin/sleep 3")
        let launches = FloatJobLaunchCounter()
        let jobs = FloatClientJobs(concurrency: 1, grace: 0.02, executable: { script },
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
        let jobs = FloatClientJobs(executable: { nil })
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

    func testStderrRefusalSurvivesTailAndSecretsAreRedactedBeforeTruncation() throws {
        let script = try fixture(#"""
        /bin/cat >/dev/null
        printf '%s\n' 'approval required: synthetic tool' >&2
        printf 'API_KEY=%060d\n' 1
        i=0
        while [ "$i" -lt 100 ]; do printf '%s\n' 'diagnostic filler' >&2; i=$((i+1)); done
        """#)
        let jobs = FloatClientJobs(outputCap: 256, executable: { script })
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
        let jobs = FloatClientJobs(executable: { script }, launcher: { try launches.launch($0) })
        let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task").id)
        XCTAssertEqual(result.state, .failed)
        XCTAssertEqual(result.exitStatus, 9)
        XCTAssertEqual(launches.count, 1)
        _ = jobs.cancel(result.id)
        XCTAssertEqual(jobs.status(result.id)?.state, .failed)
        XCTAssertEqual(launches.count, 1)
        let failing = FloatClientJobs(executable: { script }, launcher: { _ in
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
        printf '%s\n' "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"$9\"}}"
        """#)
        let jobs = FloatClientJobs(executable: { script }, browseDirectory: { prepared })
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
                                   executable: { nil }, geminiExecutable: { script })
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
        let jobs = FloatClientJobs(geminiExecutable: { script })
        let result = try wait(jobs, jobs.start(client: "gemini", cwd: cwd, prompt: "task").id)
        XCTAssertEqual(result.state, .blocked)
        XCTAssertEqual(result.message, "permission denied: shell")
        let long = try fixture(#"""
        /bin/cat >/dev/null
        printf 'permission denied: ' >&2
        i=0
        while [ "$i" -lt 1000 ]; do printf x >&2; i=$((i+1)); done
        """#)
        let bounded = FloatClientJobs(outputCap: 256, geminiExecutable: { long })
        XCTAssertEqual(try wait(bounded, bounded.start(client: "gemini", cwd: cwd, prompt: "task").id).state, .blocked)
    }

    func testGeminiMalformedRefusalAndValidation() throws {
        for message in ["Shell tool call denied: permission denied", "Permission required: allow shell?",
                        "Tool not allowed in print mode"] {
            let payload = try JSONSerialization.data(withJSONObject: ["error": ["message": message]])
            let script = try fixture("/bin/cat >/dev/null\nprintf '%s\\n' 'broken' '\(String(decoding: payload, as: UTF8.self))'")
            let jobs = FloatClientJobs(executable: { nil }, geminiExecutable: { script })
            let result = try wait(jobs, jobs.start(client: "gemini", cwd: cwd, prompt: "task").id)
            XCTAssertEqual(result.state, .blocked)
            XCTAssertEqual(result.message, message)
            XCTAssertEqual(result.malformedEvents, 1)
        }
        let jobs = FloatClientJobs(geminiExecutable: { nil })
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
        let jobs = FloatClientJobs(geminiExecutable: { ok })
        let success = try wait(jobs, jobs.start(client: "gemini", cwd: cwd, prompt: "task").id)
        XCTAssertEqual(success.state, .succeeded)
        XCTAssertEqual(success.finalMessage, "done\n")
        let bad = try fixture(#"""
        printf '%s' '{"conversation_id":"c","status":"FAILED","response":""}'
        """#)
        let failing = FloatClientJobs(geminiExecutable: { bad })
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
            let jobs = FloatClientJobs(environment: ["CODEX_HOME": home.path], executable: { script },
                                       memoryEnabled: { true }, memoryFeed: { recorder.feed($0, $1) })
            let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task", caller: caller).id)
            XCTAssertEqual(result.threadID, memoryThread)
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
        let jobs = FloatClientJobs(environment: ["CODEX_HOME": home.path], executable: { script },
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
            let jobs = FloatClientJobs(environment: ["CODEX_HOME": home.path], executable: { script },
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
        let jobs = FloatClientJobs(environment: ["CODEX_HOME": home.path], geminiExecutable: { script },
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
            let jobs = FloatClientJobs(environment: ["CODEX_HOME": home.path], executable: { script },
                                       memoryEnabled: { enabled }, memoryFeed: { recorder.feed($0, $1) })
            let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: "task").id)
            XCTAssertEqual(result.threadID, memoryThread)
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
            let jobs = FloatClientJobs(grace: 0.02, environment: ["CODEX_HOME": home.path], executable: { script },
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
        try? fm.createSymbolicLink(atPath: fm.temporaryDirectory.appendingPathComponent("exec-security-link-home").path,
                                   withDestinationPath: root.path)
        try? fm.createSymbolicLink(atPath: fm.temporaryDirectory.appendingPathComponent("exec-security-link-app").path,
                                   withDestinationPath: root.appendingPathComponent("work/app").path)
        return root.path
    }()

    private static func refusal(_ path: String) -> String? {
        do {
            _ = try FloatClientJobs.codeDirectory(path, home: home)
            return nil
        } catch {
            return error.localizedDescription
        }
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
                                                  home: Self.home) == project)
        #expect(try FloatClientJobs.codeDirectory(Self.home + "/work/app/src", home: Self.home) == project + "/src")
    }

    @Test func codeJobStartRefusesTheRealHomeAndRoot() {
        let jobs = FloatClientJobs(executable: { nil }, browseDirectory: { FloatExecJobFixture.browseFolder })
        for path in ["/", NSHomeDirectory(), NSHomeDirectory() + "/.ssh", NSHomeDirectory() + "/Library"] {
            #expect(throws: FloatClientJobs.InputError.self) {
                try jobs.start(client: "codex", cwd: path, prompt: "task")
            }
            #expect(throws: FloatClientJobs.InputError.self) {
                try jobs.start(client: "gemini", cwd: path, prompt: "task")
            }
        }
        let fake = FloatClientJobs(home: Self.home, executable: { nil })
        #expect(throws: FloatClientJobs.InputError.self) {
            try fake.start(client: "codex", cwd: Self.home + "/plain", prompt: "task")
        }
    }

    @Test func browseIgnoresTheCallerCwd() throws {
        let jobs = FloatClientJobs(executable: { nil }, browseDirectory: { FloatExecJobFixture.browseFolder })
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
        #expect(FloatClientJobs.browsePreamble.isEmpty == false)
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
