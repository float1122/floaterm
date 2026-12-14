import CryptoKit
import Foundation
import XCTest
@testable import Ghostty

/// approve_script / run_approved_script: the controller approves a reviewed script (path + sha256 + args) once,
/// then runs exactly those bytes itself. Every test works in its own temp folders; no real app state.
final class FloatApprovedScriptTests: XCTestCase {
    private var root = ""
    private var allowed = ""
    private var state: URL!
    private var notices: [String] = []
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("floatterm-approved-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(realpath(base.path, nil).map { String(cString: $0) })
        allowed = root + "/scripts"
        try FileManager.default.createDirectory(atPath: allowed, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        state = URL(fileURLWithPath: root + "/state", isDirectory: true)
        notices = []
    }

    // MARK: Helpers

    private func config(timeout: TimeInterval = 10, cap: Int = 64 * 1024) -> FloatApprovedScriptConfig {
        FloatApprovedScriptConfig(allowedDirectory: allowed, stateDirectory: state, timeout: timeout,
                                  outputCap: cap, now: { [unowned self] in self.clock },
                                  notify: { [unowned self] _, message in self.notices.append(message) })
    }

    @discardableResult
    private func write(_ name: String, _ data: Data, in dir: String? = nil) throws -> String {
        let path = (dir ?? allowed) + "/" + name
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o644]))
        return path
    }

    @discardableResult
    private func write(_ name: String, _ text: String, in dir: String? = nil) throws -> String {
        try write(name, Data(text.utf8), in: dir)
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func sha(path: String) throws -> String {
        sha(try Data(contentsOf: URL(fileURLWithPath: path)))
    }

    private func approve(_ path: String, args: [String] = [], cfg: FloatApprovedScriptConfig? = nil) throws -> FloatApprovedScriptApproval {
        try FloatApprovedScripts.approve(path: path, sha256: try sha(path: path), args: args, config: cfg ?? config()).get()
    }

    private func refusal<T>(_ result: Result<T, FloatApprovedScriptError>, file: StaticString = #filePath, line: UInt = #line) -> String? {
        guard case .failure(let error) = result else {
            XCTFail("expected a refusal", file: file, line: line)
            return nil
        }
        return error.message
    }

    private func git(_ dir: String, _ args: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", dir, "-c", "user.name=t", "-c", "user.email=tester",
                             "-c", "commit.gpgsign=false"] + args
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        env["HOME"] = root
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(args)")
    }

    // MARK: Registration and caller

    func testToolsAreControllerOnlyAndNeverOnTheAPI() throws {
        let registry = try FloatAPIRegistry.load(base: Data(FloatAPIToolsData.json.utf8))
        for tool in FloatApprovedScriptTools.names {
            XCTAssertTrue(FloatControllerTools.handles(tool), tool)
            XCTAssertEqual(registry.tool(named: tool)?.scope, "never", tool)
            XCTAssertFalse(FloatAPIDispatch.handles(tool), tool)
            XCTAssertTrue(FloatAPIRegistry.isNeverName(tool), tool)
        }
        XCTAssertEqual(FloatApprovedScriptTools.names, ["approve_script", "run_approved_script"])
    }

    func testNonControllerPaneIsDenied() {
        let caller = UUID().uuidString
        for tool in FloatApprovedScriptTools.names {
            var denied = 0
            var completions = 0
            FloatControllerTools.run(tool: tool, callerPaneID: caller, args: [:],
                                     controllerPaneID: { UUID().uuidString },
                                     recordDenied: { type, _, _ in if type == "controller_denied" { denied += 1 } }) { result in
                completions += 1
                guard case .failure(let error) = result else { return XCTFail("non-controller was allowed") }
                XCTAssertEqual(error.message, FloatController.notDesignated)
            }
            XCTAssertEqual(denied, 1)
            XCTAssertEqual(completions, 1)
        }
    }

    func testAPICallerIsRefused() {
        for tool in FloatApprovedScriptTools.names {
            let done = expectation(description: tool)
            FloatControllerTools.perform(tool: tool, callerPaneID: "api:abc", args: [:]) { result in
                guard case .failure(let error) = result else { XCTFail("API caller was allowed"); done.fulfill(); return }
                XCTAssertEqual(error.message, "앱은 승인 스크립트 도구를 쓸 수 없어")
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
        }
    }

    // MARK: approve_script refusals

    func testPathOutsideAllowedDirectoryIsRefused() throws {
        let other = root + "/elsewhere"
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: false)
        let path = try write("a.sh", "echo hi\n", in: other)
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: try sha(path: path), args: [], config: config())))
        // Relative and non-normalised spellings are refused too.
        let inside = try write("b.sh", "echo hi\n")
        let digest = try sha(path: inside)
        for spelling in ["scripts/b.sh", allowed + "/../scripts/b.sh", allowed + "//b.sh", allowed + "/./b.sh"] {
            XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: spelling, sha256: digest, args: [], config: config())), spelling)
        }
    }

    func testSymlinkIsRefused() throws {
        let target = try write("real.sh", "echo hi\n")
        let link = allowed + "/link.sh"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: link, sha256: try sha(path: target), args: [], config: config())))
    }

    func testOversizeNulAndNonUTF8AreRefused() throws {
        let big = try write("big.sh", Data(repeating: 0x23, count: FloatApprovedScripts.maxScriptBytes + 1))
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: big, sha256: try sha(path: big), args: [], config: config())))
        let nul = try write("nul.sh", Data("echo a\0b\n".utf8))
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: nul, sha256: try sha(path: nul), args: [], config: config())))
        let bin = try write("bin.sh", Data([0x65, 0x63, 0x68, 0x6f, 0x20, 0xff, 0xfe, 0x0a]))
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: bin, sha256: try sha(path: bin), args: [], config: config())))
        // Exactly at the limit is fine.
        let edge = try write("edge.sh", Data(repeating: 0x23, count: FloatApprovedScripts.maxScriptBytes))
        XCTAssertNoThrow(try approve(edge))
    }

    func testShaMismatchIsRefused() throws {
        let path = try write("a.sh", "echo hi\n")
        let wrong = sha(Data("echo bye\n".utf8))
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: wrong, args: [], config: config())))
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: "XYZ", args: [], config: config())))
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: try sha(path: path).uppercased(), args: [], config: config())))
    }

    func testBadArgsAreRefused() throws {
        let path = try write("a.sh", "echo hi\n")
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: try sha(path: path), args: ["a\0b"], config: config())))
        let many = (0...FloatApprovedScripts.maxArgs).map { "\($0)" }
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: try sha(path: path), args: many, config: config())))
    }

    func testUncommittedOrStagedScriptInGitRepoIsRefused() throws {
        let repo = allowed + "/repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: false)
        try git(repo, "init", "-q", "-b", "main")
        let path = try write("job.sh", "echo one\n", in: repo)
        // Untracked.
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: try sha(path: path), args: [], config: config())))
        try git(repo, "add", "job.sh")
        // Staged but not committed.
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: try sha(path: path), args: [], config: config())))
        try git(repo, "commit", "-q", "-m", "one")
        // Committed and clean: approved.
        XCTAssertNoThrow(try approve(path))
        // Modified in the working tree.
        try write("job.sh", "echo two\n", in: repo)
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: try sha(path: path), args: [], config: config())))
        // Change staged, working tree put back to HEAD's bytes: still refused (something is staged).
        try git(repo, "add", "job.sh")
        try write("job.sh", "echo one\n", in: repo)
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: try sha(path: path), args: [], config: config())))
    }

    func testApproveReturnsShaAndNonceAndStoresAReadOnlySnapshot() throws {
        let path = try write("a.sh", "echo hi\n")
        let approval = try approve(path)
        XCTAssertEqual(approval.sha256, try sha(path: path))
        XCTAssertNotNil(approval.nonce.range(of: #"\A[0-9a-f]{32}\z"#, options: .regularExpression))
        let snapshot = state.appendingPathComponent("snapshots/\(approval.nonce).sh").path
        let attributes = try FileManager.default.attributesOfItem(atPath: snapshot)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o400)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: snapshot)), Data("echo hi\n".utf8))
        let other = try approve(path)
        XCTAssertNotEqual(other.nonce, approval.nonce)
    }

    // MARK: run_approved_script

    func testRunReturnsExitCodeAndOutput() throws {
        let path = try write("a.sh", "echo out\necho err >&2\nexit 3\n")
        let approval = try approve(path)
        let run = try FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: config()).get()
        XCTAssertEqual(run.exitCode, 3)
        XCTAssertFalse(run.timedOut)
        XCTAssertEqual(run.stdout, "out\n")
        XCTAssertEqual(run.stderr, "err\n")
        XCTAssertFalse(run.stdoutTruncated)
    }

    func testArgsReachTheScriptAsPositionalParameters() throws {
        // $0 is compared inside the script: the temp path itself would be masked as a long opaque run.
        let path = try write("a.sh", "[ \"$0\" = '\(allowed)/a.sh' ] && printf 'same|'\nprintf '%s|' \"$@\"\n")
        let approval = try approve(path, args: ["x y", "z"])
        let run = try FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce,
                                               args: ["x y", "z"], config: config()).get()
        XCTAssertEqual(run.stdout, "same|x y|z|")
    }

    func testBashShebangRunsUnderBash() throws {
        let path = try write("a.sh", "#!/usr/bin/env bash\n[ -n \"$BASH_VERSION\" ] && echo bash || echo sh\n")
        let approval = try approve(path)
        let run = try FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: config()).get()
        XCTAssertEqual(run.stdout, "bash\n")
    }

    func testSecondRunIsRefused() throws {
        let path = try write("a.sh", "echo hi\n")
        let approval = try approve(path)
        XCTAssertNoThrow(try FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: config()).get())
        XCTAssertNotNil(refusal(FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: config())))
    }

    func testNonceShaPathOrArgsMismatchIsRefused() throws {
        let path = try write("a.sh", "echo hi\n")
        let other = try write("b.sh", "echo hi\n")
        let approval = try approve(path, args: ["a"])
        let cfg = config()
        XCTAssertNotNil(refusal(FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: String(repeating: "0", count: 32), args: ["a"], config: cfg)))
        XCTAssertNotNil(refusal(FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: ["b"], config: cfg)))
        XCTAssertNotNil(refusal(FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: cfg)))
        XCTAssertNotNil(refusal(FloatApprovedScripts.run(path: other, sha256: approval.sha256, nonce: approval.nonce, args: ["a"], config: cfg)))
        XCTAssertNotNil(refusal(FloatApprovedScripts.run(path: path, sha256: sha(Data("x".utf8)), nonce: approval.nonce, args: ["a"], config: cfg)))
        XCTAssertNotNil(refusal(FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: "not-a-nonce", args: ["a"], config: cfg)))
    }

    func testExpiredApprovalIsRefused() throws {
        let path = try write("a.sh", "echo hi\n")
        let approval = try approve(path)
        clock = clock.addingTimeInterval(FloatApprovedScripts.ttl + 1)
        XCTAssertNotNil(refusal(FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: config())))
    }

    func testSourceSwapAfterApproveDoesNotChangeWhatRuns() throws {
        let path = try write("a.sh", "echo approved\n")
        let approval = try approve(path)
        try write("a.sh", "echo swapped\n")
        let run = try FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: config()).get()
        XCTAssertEqual(run.stdout, "approved\n")
    }

    func testTamperedSnapshotIsRefusedAndNothingRuns() throws {
        let marker = root + "/ran"
        let path = try write("a.sh", "echo approved\n")
        let approval = try approve(path)
        let snapshot = state.appendingPathComponent("snapshots/\(approval.nonce).sh").path
        chmod(snapshot, 0o600)
        try Data("touch '\(marker)'\n".utf8).write(to: URL(fileURLWithPath: snapshot))
        chmod(snapshot, 0o400)
        XCTAssertNotNil(refusal(FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: config())))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
        // The entry was used up before the check: a retry is refused as well.
        XCTAssertNotNil(refusal(FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: config())))
    }

    func testOutputIsCappedAndTimeoutKillsTheChild() throws {
        let loud = try write("loud.sh", "i=0; while [ $i -lt 200 ]; do echo 0123456789; i=$((i+1)); done\n")
        let first = try approve(loud)
        let capped = try FloatApprovedScripts.run(path: loud, sha256: first.sha256, nonce: first.nonce, args: [], config: config(cap: 100)).get()
        XCTAssertEqual(capped.stdout.utf8.count, 100)
        XCTAssertTrue(capped.stdoutTruncated)
        XCTAssertEqual(capped.exitCode, 0)

        let slow = try write("slow.sh", "sleep 30\n")
        let second = try approve(slow)
        let started = Date()
        let run = try FloatApprovedScripts.run(path: slow, sha256: second.sha256, nonce: second.nonce, args: [], config: config(timeout: 0.5)).get()
        XCTAssertTrue(run.timedOut)
        XCTAssertNil(run.exitCode)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    private func logRows() throws -> [[String: Any]] {
        let log = try String(contentsOf: state.appendingPathComponent("run-log.jsonl"), encoding: .utf8)
        return try log.split(separator: "\n").map {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    func testRunWritesStartAndEndRowsWithoutArgValuesOrScriptTextAndDoesNotNotify() throws {
        let path = try write("a.sh", "echo SCRIPT_BODY_MARKER\n")
        let approval = try approve(path, args: ["ARG_VALUE_ONE", "ARG_VALUE_TWO"])
        XCTAssertEqual(notices, [])
        _ = try FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce,
                                         args: ["ARG_VALUE_ONE", "ARG_VALUE_TWO"], config: config()).get()
        let log = try String(contentsOf: state.appendingPathComponent("run-log.jsonl"), encoding: .utf8)
        let rows = try logRows()
        XCTAssertEqual(rows.map { $0["event"] as? String }, ["start", "end"])
        for row in rows {
            XCTAssertEqual(row["path"] as? String, path)
            XCTAssertEqual(row["sha256"] as? String, approval.sha256)
            XCTAssertEqual(row["nonce"] as? String, approval.nonce)
            XCTAssertEqual(row["argc"] as? Int, 2)
            XCTAssertNotNil(row["startedAt"] as? String)
        }
        XCTAssertNil(rows[0]["exitCode"])
        XCTAssertEqual(rows[1]["exitCode"] as? Int, 0)
        XCTAssertFalse(log.contains("ARG_VALUE"))
        XCTAssertFalse(log.contains("SCRIPT_BODY_MARKER"))
        XCTAssertEqual(notices, [])
    }

    func testRunWithNonZeroExitCodeDoesNotNotify() throws {
        let path = try write("a.sh", "exit 3\n")
        let approval = try approve(path)
        let run = try FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce,
                                              args: [], config: config()).get()
        XCTAssertEqual(run.exitCode, 3)
        XCTAssertEqual(notices, [])
        XCTAssertEqual(try logRows().map { $0["event"] as? String }, ["start", "end"])
    }

    func testTimedOutRunDoesNotNotify() throws {
        let path = try write("slow.sh", "sleep 30\n")
        let approval = try approve(path)
        let run = try FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce,
                                              args: [], config: config(timeout: 0.5)).get()
        XCTAssertTrue(run.timedOut)
        XCTAssertNil(run.exitCode)
        XCTAssertEqual(notices, [])
    }

    // The start row is the trace when the child takes everything down; without it nothing runs.
    func testUnwritableStartRowRefusesTheRunAndStillNotifies() throws {
        let marker = root + "/ran"
        let path = try write("a.sh", "touch '\(marker)'\n")
        let approval = try approve(path)
        // A folder where the log file should be: the start row cannot be written.
        try FileManager.default.createDirectory(at: state.appendingPathComponent("run-log.jsonl"), withIntermediateDirectories: false)
        notices = []
        XCTAssertNotNil(refusal(FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: config())))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].contains("a.sh"))
    }

    // A spawn failure leaves an end row (exitCode null, errno name) and a failure notice.
    func testSpawnFailureWritesEndRowWithErrnoNameAndNotifies() throws {
        let path = try write("a.sh", "echo hi\n")
        let approval = try approve(path)
        var cfg = config()
        cfg.shellOverride = root + "/no-such-shell"
        let message = refusal(FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: cfg))
        XCTAssertNotNil(message)
        let rows = try logRows()
        XCTAssertEqual(rows.map { $0["event"] as? String }, ["start", "end"])
        XCTAssertTrue(rows[1]["exitCode"] is NSNull)
        XCTAssertEqual(rows[1]["error"] as? String, "ENOENT")
        XCTAssertEqual(notices.count, 1)
        let notice = try XCTUnwrap(notices.first)
        XCTAssertTrue(notice.contains("a.sh"))
        XCTAssertTrue(notice.contains("ENOENT"))
    }

    // MARK: Git hardening

    func testGitRunsWithoutSystemOrGlobalConfigAndWithFsmonitorOff() throws {
        let repo = allowed + "/repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(atPath: repo + "/.git", withIntermediateDirectories: false)
        let record = root + "/git-record"
        let fake = try write("fake-git", "#!/bin/sh\nprintf 'ARG:%s\\n' \"$@\" >> '\(record)'\nenv >> '\(record)'\nexit 1\n", in: root)
        chmod(fake, 0o755)
        let path = try write("job.sh", "echo hi\n", in: repo)
        var cfg = config()
        cfg.gitPath = fake
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: try sha(path: path), args: [], config: cfg)))
        let seen = try String(contentsOfFile: record, encoding: .utf8)
        XCTAssertTrue(seen.contains("GIT_CONFIG_NOSYSTEM=1\n"))
        XCTAssertTrue(seen.contains("GIT_CONFIG_GLOBAL=/dev/null\n"))
        XCTAssertTrue(seen.contains("ARG:core.fsmonitor=false\n"))
        // A partial clone must never fetch a missing blob through a remote helper.
        XCTAssertTrue(seen.contains("GIT_NO_LAZY_FETCH=1\n"))
        XCTAssertTrue(seen.contains("ARG:-c\nARG:protocol.allow=never\n"))
        // Both -c options come before the subcommand.
        let order = seen.components(separatedBy: "\n").filter { $0.hasPrefix("ARG:") }
        let subcommand = try XCTUnwrap(order.firstIndex(of: "ARG:rev-parse"))
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: "ARG:protocol.allow=never")), subcommand)
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: "ARG:core.fsmonitor=false")), subcommand)
    }

    func testRepoFsmonitorHookNeverRuns() throws {
        let repo = allowed + "/repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: false)
        try git(repo, "init", "-q", "-b", "main")
        let marker = root + "/fsmonitor-ran"
        let hook = try write("fsmonitor.sh", "#!/bin/sh\ntouch '\(marker)'\nexit 1\n", in: root)
        chmod(hook, 0o755)
        let path = try write("job.sh", "echo one\n", in: repo)
        try git(repo, "add", "job.sh")
        try git(repo, "commit", "-q", "-m", "one")
        // Set last, so no git call of the test itself runs it.
        try git(repo, "config", "core.fsmonitor", hook)
        XCTAssertNoThrow(try approve(path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }

    func testTopLevelMustBeTheFolderHoldingTheFoundGitEntry() throws {
        // Outer repo commits inner/job.sh; inner/.git is not a repository, so git answers with the outer top level.
        let outer = allowed + "/outer"
        try FileManager.default.createDirectory(atPath: outer + "/inner", withIntermediateDirectories: true)
        try git(outer, "init", "-q", "-b", "main")
        let path = try write("job.sh", "echo one\n", in: outer + "/inner")
        try git(outer, "add", "inner/job.sh")
        try git(outer, "commit", "-q", "-m", "one")
        try FileManager.default.createDirectory(atPath: outer + "/inner/.git", withIntermediateDirectories: false)
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: try sha(path: path), args: [], config: config())))
    }

    // MARK: Environment allow-list

    private let hostileEnvironment: [String: String] = [
        "HOME": "/home-from-app", "USER": "u", "LANG": "C", "PATH": "/evil/bin",
        "BASH_ENV": "/evil/bash_env", "DYLD_INSERT_LIBRARIES": "/evil/lib.dylib", "NODE_OPTIONS": "--require /evil",
        "PYTHONPATH": "/evil/py", "DEVELOPER_DIR": "/evil/dev", "BASH_FUNC_x%%": "() { echo pwned; }",
        "GIT_DIR": "/evil/git",
    ]
    private let droppedKeys = ["BASH_ENV", "DYLD_INSERT_LIBRARIES", "NODE_OPTIONS", "PYTHONPATH", "DEVELOPER_DIR",
                               "BASH_FUNC_x%%", "GIT_DIR"]

    func testScriptGetsOnlyTheAllowListedEnvironment() throws {
        let path = try write("a.sh", "#!/bin/bash\n/usr/bin/env\n")
        let approval = try approve(path)
        var cfg = config()
        cfg.sourceEnvironment = hostileEnvironment
        let run = try FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: cfg).get()
        let lines = Set(run.stdout.components(separatedBy: "\n"))
        XCTAssertTrue(lines.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin"), run.stdout)
        XCTAssertTrue(lines.contains("HOME=/home-from-app"))
        XCTAssertTrue(lines.contains("USER=u"))
        XCTAssertTrue(lines.contains("LANG=C"))
        for key in droppedKeys {
            XCTAssertFalse(run.stdout.contains(key + "="), key)
        }
        XCTAssertFalse(run.stdout.contains("pwned"))
    }

    func testGitGetsOnlyTheAllowListedEnvironmentPlusPinnedVars() throws {
        let repo = allowed + "/repo"
        try FileManager.default.createDirectory(atPath: repo + "/.git", withIntermediateDirectories: true)
        let record = root + "/git-env"
        let fake = try write("fake-git", "#!/bin/sh\n/usr/bin/env >> '\(record)'\nexit 1\n", in: root)
        chmod(fake, 0o755)
        let path = try write("job.sh", "echo hi\n", in: repo)
        var cfg = config()
        cfg.gitPath = fake
        cfg.sourceEnvironment = hostileEnvironment
        XCTAssertNotNil(refusal(FloatApprovedScripts.approve(path: path, sha256: try sha(path: path), args: [], config: cfg)))
        let lines = Set(try String(contentsOfFile: record, encoding: .utf8).components(separatedBy: "\n"))
        for expected in ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=/home-from-app", "LC_ALL=C", "GIT_CONFIG_NOSYSTEM=1",
                         "GIT_CONFIG_GLOBAL=/dev/null", "GIT_NO_LAZY_FETCH=1"] {
            XCTAssertTrue(lines.contains(expected), expected)
        }
        for key in droppedKeys {
            XCTAssertFalse(lines.contains { $0.hasPrefix(key + "=") }, key)
        }
    }

    // MARK: Orphan start rows

    private func writeLog(_ rows: [[String: Any]]) throws {
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var data = Data()
        for row in rows {
            data.append(try JSONSerialization.data(withJSONObject: row))
            data.append(0x0A)
        }
        try data.write(to: state.appendingPathComponent("run-log.jsonl"))
    }

    private func logRow(_ event: String, nonce: String, path: String) -> [String: Any] {
        ["event": event, "path": path, "sha256": String(repeating: "ab", count: 32), "nonce": nonce,
         "startedAt": "2027-01-01T00:00:00Z", "argc": 0]
    }

    func testOrphanStartRowGetsOneNoticeAndAnEndRowOnce() throws {
        let orphan = String(repeating: "1", count: 32)
        let done = String(repeating: "2", count: 32)
        try writeLog([
            logRow("start", nonce: orphan, path: allowed + "/lost.sh"),
            logRow("start", nonce: done, path: allowed + "/ok.sh"),
            logRow("end", nonce: done, path: allowed + "/ok.sh"),
        ])
        XCTAssertEqual(FloatApprovedScripts.recoverOrphans(config: config()), 1)
        XCTAssertEqual(notices, ["[FloaTerm] 끝 기록 없이 멈춘 승인 스크립트: lost.sh (sha \(String(repeating: "ab", count: 6)))"])
        let rows = try logRows()
        XCTAssertEqual(rows.count, 4)
        let last = try XCTUnwrap(rows.last)
        XCTAssertEqual(last["event"] as? String, "end")
        XCTAssertEqual(last["nonce"] as? String, orphan)
        XCTAssertTrue(last["exitCode"] is NSNull)
        XCTAssertEqual(last["error"] as? String, "NO_END")

        XCTAssertEqual(FloatApprovedScripts.recoverOrphans(config: config()), 0)
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(try logRows().count, 4)
    }

    func testCompletePairsAndMissingLogGiveNoNotice() throws {
        XCTAssertEqual(FloatApprovedScripts.recoverOrphans(config: config()), 0)
        let path = try write("a.sh", "echo hi\n")
        let approval = try approve(path)
        notices = []
        _ = try FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: config()).get()
        notices = []
        XCTAssertEqual(FloatApprovedScripts.recoverOrphans(config: config()), 0)
        XCTAssertEqual(notices, [])
    }

    // MARK: Redaction

    func testKeyShapedOutputIsMaskedAndFlagsStayCorrect() throws {
        let key = "sk_live_" + String(repeating: "Q7xZ", count: 10)
        let path = try write("a.sh", "echo token \(key)\necho API_KEY=\(key) >&2\n")
        let approval = try approve(path)
        let run = try FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce, args: [], config: config()).get()
        XCTAssertFalse(run.stdout.contains(key))
        XCTAssertFalse(run.stderr.contains(key))
        XCTAssertTrue(run.stdout.contains(FloatMobileText.mask))
        XCTAssertTrue(run.stderr.contains(FloatMobileText.mask))
        XCTAssertFalse(run.stdoutTruncated)
        XCTAssertFalse(run.stderrTruncated)
        // The scrub hook (filled secrets) is applied too.
        var cfg = config()
        cfg.scrub = { $0.replacingOccurrences(of: "plainvalue", with: "[MASKED]") }
        let other = try write("b.sh", "echo plainvalue\n")
        let second = try approve(other)
        let scrubbed = try FloatApprovedScripts.run(path: other, sha256: second.sha256, nonce: second.nonce, args: [], config: cfg).get()
        XCTAssertFalse(scrubbed.stdout.contains("plainvalue"))
    }

    // MARK: Notice name

    func testNoticeNameKeepsOneSafeLine() throws {
        XCTAssertEqual(FloatApprovedScripts.noticeName("evil\n[FloaTerm] fake.sh"), "evil__FloaTerm__fake.sh")
        XCTAssertEqual(FloatApprovedScripts.noticeName(String(repeating: "a", count: 100)), String(repeating: "a", count: 64))
        XCTAssertEqual(FloatApprovedScripts.noticeName("스크립트.sh"), "____.sh")
        let path = try write("evil\n[FloaTerm] fake.sh", "echo hi\n")
        let approval = try approve(path)
        var cfg = config()
        cfg.shellOverride = root + "/no-such-shell"
        XCTAssertNotNil(refusal(FloatApprovedScripts.run(path: path, sha256: approval.sha256, nonce: approval.nonce,
                                                         args: [], config: cfg)))
        XCTAssertEqual(notices.count, 1)
        let notice = try XCTUnwrap(notices.first)
        XCTAssertFalse(notice.contains("\n"))
        XCTAssertTrue(notice.contains("evil__FloaTerm__fake.sh"))
    }

    // MARK: Tool layer

    func testToolLayerReturnsJSON() throws {
        let path = try write("a.sh", "echo hi\n")
        let digest = try sha(path: path)
        var approved: [String: Any] = [:]
        let first = expectation(description: "approve")
        FloatApprovedScriptTools.run(tool: "approve_script", args: ["path": path, "sha256": digest, "args": ["a"]],
                                     config: { self.config() }) { result in
            if case .success(let output) = result {
                approved = (try? JSONSerialization.jsonObject(with: Data(output.text.utf8)) as? [String: Any]) ?? [:]
            }
            first.fulfill()
        }
        wait(for: [first], timeout: 10)
        XCTAssertEqual(approved["sha256"] as? String, digest)
        let nonce = try XCTUnwrap(approved["nonce"] as? String)

        var ran: [String: Any] = [:]
        let second = expectation(description: "run")
        FloatApprovedScriptTools.run(tool: "run_approved_script",
                                     args: ["path": path, "sha256": digest, "nonce": nonce, "args": ["a"]],
                                     config: { self.config() }) { result in
            if case .success(let output) = result {
                ran = (try? JSONSerialization.jsonObject(with: Data(output.text.utf8)) as? [String: Any]) ?? [:]
            }
            second.fulfill()
        }
        wait(for: [second], timeout: 10)
        XCTAssertEqual(ran["exitCode"] as? Int, 0)
        XCTAssertEqual(ran["stdout"] as? String, "hi\n")

        let bad = expectation(description: "bad args")
        FloatApprovedScriptTools.run(tool: "approve_script", args: ["path": path, "sha256": digest, "args": [1]],
                                     config: { self.config() }) { result in
            if case .success = result { XCTFail("non-string args accepted") }
            bad.fulfill()
        }
        wait(for: [bad], timeout: 10)
    }
}
