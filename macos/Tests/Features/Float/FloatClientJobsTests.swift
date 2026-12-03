import Foundation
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

    private var cwd: String { FileManager.default.temporaryDirectory.path }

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
                       ["exec", "--json", "--approve-for-me", "-C", cwd, "-"])
        let script = try fixture(#"""
        [ "$#" -eq 6 ] || exit 21
        [ "$1" = exec ] && [ "$2" = --json ] && [ "$3" = --approve-for-me ] && [ "$4" = -C ] || exit 22
        [ "$5" = "$EXPECTED_CWD" ] || exit 23
        [ "$6" = - ] || exit 24
        text=$(/bin/cat)
        [ "$text" = "$EXPECTED_PROMPT" ] || exit 25
        printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"browsed"}}'
        """#)
        let prompt = "Inspect the page; literal $(exit 99)"
        let jobs = FloatClientJobs(environment: ["EXPECTED_CWD": URL(fileURLWithPath: cwd).standardizedFileURL.path,
                                                 "EXPECTED_PROMPT": FloatClientJobs.browsePreamble + "\n" + prompt],
                                   executable: { script })
        let result = try wait(jobs, jobs.start(client: "codex", cwd: cwd, prompt: prompt, kind: "browse").id)
        XCTAssertEqual(result.state, .succeeded)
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
            let jobs = FloatClientJobs(executable: { script })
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
        let jobs = FloatClientJobs(outputCap: 256, executable: { script })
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
        // The CLI rejects --approve-for-me together with --sandbox.
        XCTAssertFalse(arguments.contains("-s"))
        XCTAssertFalse(arguments.contains("--sandbox"))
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
            let jobs = FloatClientJobs(executable: { script })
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
            let jobs = FloatClientJobs(executable: { script })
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
        let jobs = FloatClientJobs(outputCap: 256, executable: { script })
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
        XCTAssertEqual(result.cwd, URL(fileURLWithPath: cwd).standardizedFileURL.path)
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
        printf '%s\n' "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"$5\"}}"
        """#)
        let jobs = FloatClientJobs(executable: { script }, browseDirectory: { prepared })
        let browse = try wait(jobs, jobs.start(client: "codex", cwd: nil, prompt: "task", kind: "browse").id)
        XCTAssertEqual(browse.cwd, prepared)
        XCTAssertEqual(browse.finalMessage, prepared)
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
