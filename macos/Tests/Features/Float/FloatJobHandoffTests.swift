import Darwin
import Foundation
import XCTest
@testable import Ghostty

final class FloatJobHandoffTests: XCTestCase {
    private func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return try XCTUnwrap(FloatClientJobs.realPath(url.path))
    }

    private func environment(root: String, argv: [String]?, verifyArgv: [String]? = ["/usr/bin/true"],
                             confirmed: Bool = true, enabled: Bool = true,
                             name: String = "alternate") -> FloatJobHandoff.Environment {
        FloatJobHandoff.Environment(workRoots: [root], loadEngines: {
            [.init(name: name, summary: "Alternate engine", howTo: "", enabled: enabled,
                   jobArgv: argv, verifyArgv: verifyArgv)]
        }, confirmEngines: { _ in
            if !confirmed { throw FloatAltEngine.ConfigError.unconfirmed }
        })
    }

    func testTicketRefusesSecretsAndInvisibleCharactersBeforeWriting() throws {
        let root = try folder()
        let support = URL(fileURLWithPath: try folder())
        let env = environment(root: root, argv: ["/bin/echo"])
        let jobs = FloatClientJobs(logDirectory: .init(base: support))
        assertRefusal("ticket_has_secret") {
            _ = try jobs.startHandoff(["engine": "alternate", "folder": root,
                                       "ticket": "GITHUB_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz12"], environment: env)
        }
        assertRefusal("invalid_ticket") {
            _ = try jobs.startHandoff(["engine": "alternate", "folder": root,
                                       "ticket": "Before\u{202E}after"], environment: env)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: support.path).isEmpty)
        let plain = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root,
                                                "ticket": "Review the change.\nCheck the results and then summarize findings."], environment: env)
        XCTAssertEqual(plain.ticket, "Review the change.\nCheck the results and then summarize findings.")
    }

    func testTicketRefusesRegistryValuesAndSplitOrNormalizedTokens() throws {
        let root = try folder()
        var env = environment(root: root, argv: ["/usr/bin/true"])
        env.scrub = { text, compacted in
            let registry = FloatSecretRegistry()
            registry.record(origin: "https://example.invalid", value: "fixture lavender phrase")
            return FloatAPIOwnerAsk.scrub(text, registry: registry, compacted: compacted)
        }
        for ticket in ["Use fixture lavender phrase for the test.",
                       "Use fixture laven\tder phrase for the test.",
                       "Do not use ghp_abcdefghijk\nlmnopqrstuvwxyz12 in the test.",
                       "Check ｇｈｐ＿abcdefghijklmnopqrstuvwxyz12 in the test."] {
            assertRefusal("ticket_has_secret") {
                _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root, "ticket": ticket],
                                               environment: env)
            }
        }
    }

    func testTicketRefusesPrivateInfo() throws {
        let root = try folder()
        let env = environment(root: root, argv: ["/usr/bin/true"])
        for ticket in ["Contact demo@example.invalid.", "Call 010-0000-0000.", "Call 010 0000 0000.",
                       "Call 01000000000.", "Call 010.0000.0000.", "Call 0200000000.",
                       "Call 010‐0000‐0000.", "Call 010–0000–0000.", "Call 010_0000_0000.",
                       "Call 010/0000/0000.", "Call (02)0000-0000.",
                       "Call +1 202 555 0100.", "Try 10.20.30.40.", "Try 172.16.2.3.", "Try 192.168.0.20.",
                       "Try 127.0.0.1.", "Try 169.254.10.20.", "Try 100.64.0.1.", "Try fd00::1.",
                       "Try fe80::1.", "Try ::1.", "Check fixture.lan.", "Check fixture.home.arpa.",
                       "Check fixture.localhost.", "Check fixture.internal.", "Check printer.local."] {
            assertRefusal("ticket_has_private_info") {
                _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root, "ticket": ticket],
                                               environment: env)
            }
        }
        let plain = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root,
                                                 "ticket": "Check 192.0.2.1 and 172.32.0.1 at fixture.internal.example."],
                                                environment: env)
        XCTAssertEqual(plain.ticket, "Check 192.0.2.1 and 172.32.0.1 at fixture.internal.example.")
    }

    func testTicketRefusesSplitOpaqueSecret() throws {
        let root = try folder()
        let env = environment(root: root, argv: ["/usr/bin/true"])
        // A 48-char fake hex run split 24/24 across two opaque lines.
        let half = String(repeating: "deadbeef", count: 3)
        for ticket in ["\(half)\n\(half)", "\(half)\r\n\(half)", "\(half) \(half)",
                       "- \(half)\n* \(half)", "`\(half)` `\(half)`",
                       Array(repeating: "xYzpqrs", count: 6).joined(separator: "\n")] {
            XCTAssertTrue(FloatJobHandoff.hasJoinedOpaqueSecret(ticket))
            assertRefusal("ticket_has_secret") {
                _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root, "ticket": ticket],
                                               environment: env)
            }
        }
        // The joined-line rule alone skips a canonical UUID (prepare still refuses it via the long-run rule).
        XCTAssertFalse(FloatJobHandoff.hasJoinedOpaqueSecret("11111111-2222-4333-8444-555555555555\nReview"))
    }

    func testTicketAllowsOrdinaryProseCodeAndPublicIPv6() throws {
        let root = try folder()
        let env = environment(root: root, argv: ["/usr/bin/true"])
        for ticket in ["Review the change.\nCheck the results.",
                       "Please look at the code and tell me what you see in the next run",
                       "Try 1.2.3.4 at 12:30 with std::vector.", "Run against [2001:db8::1].",
                       "std::vector<int> items;\nfor (auto item : items) { use(item); }"] {
            let request = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root, "ticket": ticket],
                                                      environment: env)
            XCTAssertEqual(request.ticket, ticket)
        }
    }

    func testHandoffEnvironmentIsAllowListed() {
        let environment = FloatClientJobs.handoffEnvironment(
            ["PATH": "/usr/bin:/bin", "HOME": "/tmp/fixture-home", "USER": "fix", "LOGNAME": "fix",
             "SHELL": "/bin/zsh", "TMPDIR": "/tmp", "LANG": "en_US.UTF-8", "TERM": "xterm-256color",
             "LC_ALL": "en_US.UTF-8", "LC_CTYPE": "en_US.UTF-8", "GH_PAT": "fixture",
             "AZURE_CREDENTIALS": "fixture", "DATABASE_URL": "fixture", "SSH_AUTH_SOCK": "fixture",
             "GPG_AGENT_INFO": "fixture", "FOO_API_KEY": "fixture", "FLOATTERM_PANE_ID": "fix"])
        XCTAssertEqual(environment, ["PATH": "/usr/bin:/bin", "HOME": "/tmp/fixture-home", "USER": "fix",
                                     "LOGNAME": "fix", "SHELL": "/bin/zsh", "TMPDIR": "/tmp",
                                     "LANG": "en_US.UTF-8", "TERM": "xterm-256color", "LC_ALL": "en_US.UTF-8",
                                     "LC_CTYPE": "en_US.UTF-8"])
    }

    func testOrphanTicketsAreRemovedAtStart() throws {
        let support = URL(fileURLWithPath: try folder())
        let ticketDir = FloatJobHandoff.ticketDirectory(support: support)
        try FileManager.default.createDirectory(at: ticketDir, withIntermediateDirectories: true)
        let stale = UUID().uuidString + ".md"
        try "stale".write(toFile: ticketDir.appendingPathComponent(stale).path, atomically: true,
                          encoding: .utf8)
        let old = Date(timeIntervalSinceNow: -(FloatClientJobs.maximumTimeout + 300))
        try FileManager.default.setAttributes([FileAttributeKey.modificationDate: old],
                                              ofItemAtPath: ticketDir.appendingPathComponent(stale).path)
        let fresh = UUID().uuidString + ".md"
        try "fresh".write(toFile: ticketDir.appendingPathComponent(fresh).path, atomically: true,
                          encoding: .utf8)
        try "other".write(toFile: ticketDir.appendingPathComponent("not-a-uuid.md").path, atomically: true,
                          encoding: .utf8)
        _ = FloatClientJobs(logDirectory: .init(base: support))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ticketDir.appendingPathComponent(stale).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ticketDir.appendingPathComponent(fresh).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ticketDir.appendingPathComponent("not-a-uuid.md").path))
    }

    func testInitializerWithoutLogDirectoryLeavesPreviewTicketsUntouched() throws {
        let support = try folder()
        let variable = "FLOATTERM_PREVIEW_SUPPORT_DIR"
        let previous = getenv(variable).map { String(cString: $0) }
        defer {
            if let previous { setenv(variable, previous, 1) } else { unsetenv(variable) }
        }
        XCTAssertEqual(setenv(variable, support, 1), 0)
        guard FloatPaths.supportDirectory.path == support else {
            return XCTFail("Expected the temporary preview support directory")
        }
        let directory = FloatJobHandoff.ticketDirectory(support: URL(fileURLWithPath: support))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stale = directory.appendingPathComponent(UUID().uuidString + ".md")
        try "stale".write(to: stale, atomically: true, encoding: .utf8)
        try ageTicket(stale)
        _ = FloatClientJobs()
        XCTAssertEqual(try String(contentsOf: stale, encoding: .utf8), "stale")
    }

    func testOrphanSweepKeepsStaleTicketOwnedByAnotherInstance() throws {
        let root = try folder()
        let support = URL(fileURLWithPath: try folder())
        let logDirectory = FloatClientJobLog.Directory(base: support)
        let jobs = FloatClientJobs(gitDirectory: { nil }, logDirectory: logDirectory, handoffEvent: { _ in })
        let job = try jobs.startHandoff(["engine": "alternate", "folder": root, "ticket": "Review the change."],
                                       environment: environment(root: root, argv: ["/bin/sleep", "60"]))
        defer { jobs.cancel(job.id) }
        let ticket = URL(fileURLWithPath: FloatJobHandoff.ticketPath(support: support, id: job.id))
        try ageTicket(ticket)
        XCTAssertEqual(jobs.status(job.id)?.state, .running)
        _ = FloatClientJobs(logDirectory: logDirectory)
        XCTAssertEqual(try String(contentsOf: ticket, encoding: .utf8), "Review the change.")
    }

    private func ageTicket(_ ticket: URL) throws {
        let old = Date(timeIntervalSinceNow: -(FloatClientJobs.maximumTimeout + 300))
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: ticket.path)
    }

    func testFolderMustBeInsideWorkRootsAndCannotBeHomeOrRoot() throws {
        let home = try folder()
        let root = try folder()
        let project = root + "/project"
        let outside = root + "-outside"
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: project + "/escape", withDestinationPath: outside)
        var env = environment(root: root, argv: ["/usr/bin/true"])
        env.home = home
        env.workRoots = [root, home, "/"]
        let valid = try FloatJobHandoff.prepare(["engine": "alternate", "folder": project, "ticket": "Review"],
                                               environment: env)
        XCTAssertEqual(valid.folder, project)
        for path in [outside, project + "/escape"] {
            assertRefusal("folder_not_in_work_roots") {
                _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": path, "ticket": "Review"],
                                               environment: env)
            }
        }
        for path in ["~", "/"] {
            assertRefusal("folder_too_broad") {
                _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": path, "ticket": "Review"],
                                               environment: env)
            }
        }
    }

    func testHandoffChildEnvironmentStripsSecretNames() {
        let environment = FloatClientJobs.childEnvironment(
            ["FOO_API_KEY": "fixture", "GH_TOKEN": "fixture", "fixture_secret": "fixture",
             "PasswordFixture": "fixture", "PATH": "/usr/bin:/bin", "HOME": "/tmp/fixture-home",
             "FLOATTERM_PANE_ID": "fixture"], stripSecrets: true)
        XCTAssertEqual(environment, ["PATH": "/usr/bin:/bin", "HOME": "/tmp/fixture-home"])
    }

    private func assertRefusal(_ reason: String, file: StaticString = #filePath, line: UInt = #line,
                               _ action: () throws -> Void) {
        XCTAssertThrowsError(try action(), file: file, line: line) { error in
            XCTAssertEqual(error.localizedDescription, reason, file: file, line: line)
        }
    }

    func testValidationOrderAndRefusals() throws {
        let root = try folder()
        assertRefusal("unknown_engine") {
            _ = try FloatJobHandoff.prepare(["engine": "missing", "folder": "relative", "ticket": ""],
                                           environment: environment(root: root, argv: nil, confirmed: false))
        }
        assertRefusal("unknown_engine") {
            _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root, "ticket": "Do the work"],
                                           environment: environment(root: root, argv: ["/bin/echo"], enabled: false))
        }
        assertRefusal("engine_has_no_job") {
            _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": "relative", "ticket": ""],
                                           environment: environment(root: root, argv: nil, confirmed: false))
        }
        assertRefusal("engine_has_no_job") {
            _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root, "ticket": "Do the work"],
                                           environment: environment(root: root, argv: []))
        }
        assertRefusal("alt_engine_unconfirmed: 엔진 설정이 바뀌었어. 설정 ▸ 대체 엔진에서 확인해줘") {
            _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": "relative", "ticket": ""],
                                           environment: environment(root: root, argv: ["/bin/echo"], confirmed: false))
        }
        assertRefusal("invalid_folder") {
            _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root + "/missing", "ticket": ""],
                                           environment: environment(root: root, argv: ["/bin/echo"]))
        }
        for ticket in ["", String(repeating: "a", count: 65_537), "before\0after"] {
            assertRefusal("invalid_ticket") {
                _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root, "ticket": ticket],
                                               environment: environment(root: root, argv: ["/bin/echo"]))
            }
        }
        let valid = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root,
                                                "ticket": String(repeating: "é", count: 32_768), "timeout": 1800],
                                               environment: environment(root: root, argv: ["/bin/echo"]))
        XCTAssertEqual(valid.ticket.utf8.count, 65_536)
        XCTAssertEqual(valid.timeout, 1800)
    }

    func testSymlinkTicketDirectoryIsRefused() throws {
        let root = try folder()
        let support = URL(fileURLWithPath: try folder())
        let elsewhere = try folder()
        let stale = URL(fileURLWithPath: elsewhere).appendingPathComponent(UUID().uuidString + ".md")
        try "stale".write(to: stale, atomically: true, encoding: .utf8)
        try ageTicket(stale)
        try FileManager.default.createSymbolicLink(atPath: support.path + "/handoff-tickets", withDestinationPath: elsewhere)
        let jobs = FloatClientJobs(logDirectory: .init(base: support))
        assertRefusal("unsafe_ticket_dir") {
            _ = try jobs.startHandoff(["engine": "alternate", "folder": root, "ticket": "Do the work"],
                                      environment: environment(root: root, argv: ["/bin/echo", "{ticket}"]))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere), [stale.lastPathComponent])
    }

    func testExclusiveTicketFilePermissionsAndContent() throws {
        let support = URL(fileURLWithPath: try folder())
        let path = support.path + "/handoff-tickets/11111111-2222-4333-8444-555555555555.md"
        var ticket: FloatJobHandoff.Ticket? = try FloatJobHandoff.writeTicket(
            Data("Review the change.\n".utf8), support: support, id: "11111111-2222-4333-8444-555555555555")
        XCTAssertNotNil(ticket)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("Review the change.\n".utf8))
        let file = try FileManager.default.attributesOfItem(atPath: path)
        let directory = try FileManager.default.attributesOfItem(atPath: support.path + "/handoff-tickets")
        XCTAssertEqual(file[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(directory[.posixPermissions] as? Int, 0o700)
        assertRefusal("ticket_write_failed") {
            _ = try FloatJobHandoff.writeTicket(Data("Different ticket".utf8), support: support, id: "11111111-2222-4333-8444-555555555555")
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("Review the change.\n".utf8))
        ticket = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testArgvRendersResolvedFolderAndTicketPath() throws {
        let root = try folder()
        let elsewhere = try folder()
        try FileManager.default.createSymbolicLink(atPath: elsewhere + "/work", withDestinationPath: root)
        let request = try FloatJobHandoff.prepare(["engine": "alternate", "folder": elsewhere + "/work", "ticket": "Review"],
                                                 environment: environment(root: root, argv: ["/bin/echo", "run", "{folder}", "--attach", "{ticket}"]))
        let ticket = FloatJobHandoff.ticketPath(support: URL(fileURLWithPath: elsewhere),
                                                id: "11111111-2222-4333-8444-555555555555")
        XCTAssertEqual(try FloatJobHandoff.renderArgv(request.argv, folder: request.folder, ticket: ticket),
                       ["/bin/echo", "run", root, "--attach", elsewhere + "/handoff-tickets/11111111-2222-4333-8444-555555555555.md"])
    }

    func testHandoffExitMapping() {
        let expected: [(Int32, FloatClientJobs.State, Bool)] = [
            (0, .succeeded, false), (1, .succeeded, true), (3, .blocked_in, false),
            (4, .blocked_out, false), (2, .failed, false), (9, .failed, false),
        ]
        for (exit, state, warn) in expected {
            let result = FloatClientJobs.handoffOutcome(exit)
            XCTAssertEqual(result.state, state)
            XCTAssertEqual(result.warn, warn)
        }
    }

    func testVerifyExitMapping() {
        let expected: [(Int32?, FloatClientJobs.State, Bool, String?)] = [
            (0, .succeeded, false, nil), (1, .succeeded, true, nil), (4, .blocked_out, false, nil),
            (2, .failed, false, "verify_failed"), (nil, .failed, false, "verify_failed"),
        ]
        for (exit, state, warn, message) in expected {
            let result = FloatClientJobs.verifyOutcome(exit, warn: false)
            XCTAssertEqual(result.state, state)
            XCTAssertEqual(result.warn, warn)
            XCTAssertEqual(result.message, message)
        }
        XCTAssertTrue(FloatClientJobs.verifyOutcome(0, warn: true).warn)
    }

    func testSuccessfulHandoffRunsVerifierBeforeItsOnlyEvent() throws {
        let root = try folder()
        let support = URL(fileURLWithPath: try folder())
        let eventLog = FloatEventLog(file: support.appendingPathComponent("events.jsonl"))
        let jobs = FloatClientJobs(gitDirectory: { nil }, logDirectory: .init(base: support),
                                   handoffEvent: { FloatEvents.recordAltJobDone($0, log: eventLog) })
        let job = try jobs.startHandoff(["engine": "alternate", "folder": root, "ticket": "Review the change.", "timeout": 5],
                                       environment: environment(root: root, argv: ["/bin/sh", "-c", "echo job"],
                                                                verifyArgv: ["/bin/sh", "-c", "test -f \"$1\" || exit 2; echo verify; exit 4",
                                                                             "verify", "{ticket}"]))
        let deadline = Date().addingTimeInterval(5)
        while jobs.status(job.id)?.endedAt == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(jobs.status(job.id)?.state, .blocked_out)
        let log = try String(contentsOf: jobs.viewLog(job.id).get(), encoding: .utf8)
        XCTAssertTrue(log.contains("\njob\n# verify\nverify\n"))
        let page = eventLog.read(since: 0, limit: 10)
        XCTAssertEqual(page.lines.count, 1)
        let event = try json(XCTUnwrap(page.lines.first))
        XCTAssertEqual(event["type"] as? String, "alt_job_done")
        XCTAssertEqual(event["job_id"] as? String, job.id)
        XCTAssertEqual(event["state"] as? String, "blocked_out")

        XCTAssertFalse(FileManager.default.fileExists(atPath: support.path + "/handoff-tickets/" + job.id + ".md"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root).isEmpty)
    }

    func testHandoffWithoutVerifierRefusesBeforeWritingOrShowingSummary() throws {
        let root = try folder()
        let support = URL(fileURLWithPath: try folder())
        let jobs = FloatClientJobs(gitDirectory: { nil }, logDirectory: .init(base: support))
        let env = environment(root: root, argv: ["/bin/echo", "{ticket}"], verifyArgv: nil)
        assertRefusal("no_verifier") {
            _ = try jobs.startHandoff(["engine": "alternate", "folder": root, "ticket": "Review the change."],
                                      environment: env)
        }
        let tool = FloatAPITool(name: "job_handoff", scope: "exec", mcp: true, description: "Start a handoff",
                                inputSchema: [:], isPrivate: false)
        let refused = expectation(description: "Owner ask refuses immediately")
        FloatAPIOwnerAsk.ask(app: app, tool: tool,
                             args: ["engine": "alternate", "folder": root, "ticket": "Review the change."],
                             handoffEnvironment: env) { verdict, _ in
            guard case .refused("no_verifier") = verdict else {
                return XCTFail("Expected no_verifier")
            }
            refused.fulfill()
        }
        wait(for: [refused], timeout: 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: support.path).isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root).isEmpty)
    }

    func testHandoffFinishesWithOutputLogAndOneEvent() throws {
        let root = try folder()
        let support = URL(fileURLWithPath: try folder())
        let eventLog = FloatEventLog(file: support.appendingPathComponent("events.jsonl"))
        let jobs = FloatClientJobs(gitDirectory: { nil }, logDirectory: .init(base: support),
                                   handoffEvent: { FloatEvents.recordAltJobDone($0, log: eventLog) })
        let job = try jobs.startHandoff(["engine": "alternate", "folder": root, "ticket": "Review the change.", "timeout": 5],
                                       caller: "controller-pane", environment: environment(root: root, argv: ["/bin/sh", "-c", "echo hi; exit 4"]))
        let deadline = Date().addingTimeInterval(5)
        while jobs.status(job.id)?.endedAt == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        let result = try XCTUnwrap(jobs.status(job.id))
        XCTAssertEqual(result.state, .blocked_out)
        XCTAssertEqual(result.exitStatus, 4)
        XCTAssertEqual(result.promptSpeaker, "exec-job:controller")
        XCTAssertEqual(try json(result.json)["engine"] as? String, "alternate")
        XCTAssertTrue(result.stdout.contains("hi"))
        XCTAssertEqual(jobs.cancel(job.id)?.state, .blocked_out)
        let log = try String(contentsOf: jobs.viewLog(job.id).get(), encoding: .utf8)
        XCTAssertTrue(log.hasSuffix("# job \(job.id) blocked_out exit=4\n"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.path + "/handoff-tickets/" + job.id + ".md"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root).isEmpty)
        let page = eventLog.read(since: 0, limit: 10)
        XCTAssertEqual(page.lines.count, 1)
        let line = try XCTUnwrap(page.lines.first)
        let event = try json(line)
        XCTAssertEqual(event["type"] as? String, "alt_job_done")
        XCTAssertEqual(event["job_id"] as? String, job.id)
        XCTAssertEqual(event["engine"] as? String, "alternate")
        XCTAssertEqual(event["state"] as? String, "blocked_out")
        XCTAssertEqual(event["exit"] as? Int, 4)
        XCTAssertEqual(event["warn"] as? Bool, false)
        XCTAssertTrue(event["cwd"] is NSNull)
        XCTAssertFalse(line.contains(root))
        XCTAssertFalse(line.contains("Review the change."))
        XCTAssertFalse(line.contains("\"hi\""))

        let delivered = try XCTUnwrap(FloatAPIService.streamEvent(line: line, app: app, scrub: { FloatRedact.redact($0) }))
        XCTAssertEqual(delivered.type, "alt_job_done")
        XCTAssertEqual(try json(delivered.json)["job_id"] as? String, job.id)
        let events = FloatAPIService.eventsPage(page, app: app, scrub: { $0 })
        let reply = FloatAPIService.toolText(events, tool: "events_since", scrub: { FloatRedact.redact($0) })
        XCTAssertEqual((try json(reply)["events"] as? [[String: Any]])?.first?["job_id"] as? String, job.id)
    }

    func testCodexHandoffNeverSchedulesMemory() throws {
        let root = try folder()
        let support = URL(fileURLWithPath: try folder())
        let memory = expectation(description: "Handoff must not feed memory")
        memory.isInverted = true
        let jobs = FloatClientJobs(gitDirectory: { nil }, memoryEnabled: { true }, memoryFeed: { _, _ in
            memory.fulfill()
        }, memoryRollout: { _, root in root }, logDirectory: .init(base: support), handoffEvent: { _ in })
        let env = environment(root: root, argv: [
            "/bin/echo", #"{"type":"thread.started","thread_id":"12345678-abcd-1234-abcd-123456789abc"}"#,
        ], name: "codex")
        let job = try jobs.startHandoff(["engine": "codex", "folder": root, "ticket": "Review", "timeout": 5],
                                       environment: env)
        let deadline = Date().addingTimeInterval(5)
        while jobs.status(job.id)?.endedAt == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(jobs.status(job.id)?.state, .succeeded)
        XCTAssertEqual(jobs.status(job.id)?.threadID, "12345678-abcd-1234-abcd-123456789abc")
        wait(for: [memory], timeout: 0.2)
    }

    func testOwnerSummaryUsesResolvedFolderArgvAndWholeTicket() throws {
        let root = try folder()
        let elsewhere = try folder()
        try FileManager.default.createSymbolicLink(atPath: elsewhere + "/work", withDestinationPath: root)
        let ticket = "Review the change. " + String(repeating: "Read this. ", count: 50) + "\nLast paragraph"
        let args: [String: Any] = ["engine": "alternate", "folder": elsewhere + "/work", "ticket": ticket, "timeout": 12]
        let env = environment(root: root, argv: ["/bin/echo", "run", "{folder}", "--attach", "{ticket}"],
                              verifyArgv: ["/bin/echo", "verify", "{ticket}"])
        let request = try FloatJobHandoff.prepare(args, environment: env)
        let tool = FloatAPITool(name: "job_handoff", scope: "exec", mcp: true, description: "Start a handoff",
                               inputSchema: [:], isPrivate: false)
        XCTAssertTrue(FloatAPIRegistry.mustAsk(tool: tool, args: args, app: app))
        let summary = try XCTUnwrap(FloatAPIOwnerAsk.summary(app: app, tool: tool, args: args, handoff: request.approval))
        XCTAssertTrue(summary.contains("엔진: alternate"))
        XCTAssertTrue(summary.contains("폴더: " + root))
        XCTAssertTrue(summary.contains("[\"/bin/echo\",\"run\",\"" + root + "\",\"--attach\",\"{ticket}\"]"))
        XCTAssertTrue(summary.contains("검증 명령(argv): [\"/bin/echo\",\"verify\",\"{ticket}\"]"))
        XCTAssertTrue(summary.contains("티켓: Review the change. " + String(repeating: "Read this. ", count: 50)
                                       + " ⏎ Last paragraph"))
        XCTAssertNil(FloatAPIOwnerAsk.summary(app: app, tool: tool, args: args, handoff: request.approval, scrub: {
            $0.replacingOccurrences(of: "Last paragraph", with: "[REDACTED]")
        }))
        assertRefusal("alt_engine_approval_changed") {
            var approved = args
            approved["_approvedEngine"] = request.approval
            _ = try FloatClientJobs().startHandoff(approved, caller: "api:12345678", environment: environment(
                root: root, argv: ["/bin/echo", "run", "{folder}", "--attach", "{ticket}"], verifyArgv: ["/bin/echo", "changed"]))
        }
    }

    func testOwnerAskRefusesOverlongTicket() {
        let ticket = String(repeating: "a", count: FloatAPIOwnerAsk.shownLimit + 1)
        XCTAssertEqual(FloatAPIOwnerAsk.cannotShow(tool: "job_handoff", args: ["ticket": ticket]), "ticket")
    }

    private var app: FloatAPIApp {
        FloatAPIApp(id: "12345678", name: "Test App", scopes: ["exec", "read"], askScopes: [], allowedOrigins: [],
                    createdAt: Date(), expiresAt: nil, secret: .init(salt: "", hash: "", validUntil: nil))
    }

    private func json(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }
}
