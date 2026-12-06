import Foundation
import XCTest
@testable import Ghostty

final class FloatJobHandoffTests: XCTestCase {
    private func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return try XCTUnwrap(FloatClientJobs.realPath(url.path))
    }

    private func environment(argv: [String]?, verifyArgv: [String]? = nil,
                             confirmed: Bool = true, enabled: Bool = true) -> FloatJobHandoff.Environment {
        FloatJobHandoff.Environment(loadEngines: {
            [.init(name: "alternate", summary: "Alternate engine", howTo: "", enabled: enabled,
                   jobArgv: argv, verifyArgv: verifyArgv)]
        }, confirmEngines: { _ in
            if !confirmed { throw FloatAltEngine.ConfigError.unconfirmed }
        })
    }

    func testTicketRefusesSecretsAndInvisibleCharactersBeforeWriting() throws {
        let root = try folder()
        let env = environment(argv: ["/bin/echo"])
        let jobs = FloatClientJobs()
        assertRefusal("ticket_has_secret") {
            _ = try jobs.startHandoff(["engine": "alternate", "folder": root,
                                       "ticket": "GITHUB_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz12"], environment: env)
        }
        assertRefusal("invalid_ticket") {
            _ = try jobs.startHandoff(["engine": "alternate", "folder": root,
                                       "ticket": "Before\u{202E}after"], environment: env)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/.float-tickets"))
        let plain = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root,
                                                "ticket": "Review the change.\nCheck the results."], environment: env)
        XCTAssertEqual(plain.ticket, "Review the change.\nCheck the results.")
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
                                           environment: environment(argv: nil, confirmed: false))
        }
        assertRefusal("unknown_engine") {
            _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root, "ticket": "Do the work"],
                                           environment: environment(argv: ["/bin/echo"], enabled: false))
        }
        assertRefusal("engine_has_no_job") {
            _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": "relative", "ticket": ""],
                                           environment: environment(argv: nil, confirmed: false))
        }
        assertRefusal("engine_has_no_job") {
            _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root, "ticket": "Do the work"],
                                           environment: environment(argv: []))
        }
        assertRefusal("alt_engine_unconfirmed: 엔진 설정이 바뀌었어. 설정 ▸ 대체 엔진에서 확인해줘") {
            _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": "relative", "ticket": ""],
                                           environment: environment(argv: ["/bin/echo"], confirmed: false))
        }
        assertRefusal("invalid_folder") {
            _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root + "/missing", "ticket": ""],
                                           environment: environment(argv: ["/bin/echo"]))
        }
        for ticket in ["", String(repeating: "a", count: 65_537), "before\0after"] {
            assertRefusal("invalid_ticket") {
                _ = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root, "ticket": ticket],
                                               environment: environment(argv: ["/bin/echo"]))
            }
        }
        let valid = try FloatJobHandoff.prepare(["engine": "alternate", "folder": root,
                                                "ticket": String(repeating: "é", count: 32_768), "timeout": 1800],
                                               environment: environment(argv: ["/bin/echo"]))
        XCTAssertEqual(valid.ticket.utf8.count, 65_536)
        XCTAssertEqual(valid.timeout, 1800)
    }

    func testSymlinkTicketDirectoryIsRefused() throws {
        let root = try folder()
        let elsewhere = try folder()
        try FileManager.default.createSymbolicLink(atPath: root + "/.float-tickets", withDestinationPath: elsewhere)
        let jobs = FloatClientJobs()
        assertRefusal("unsafe_ticket_dir") {
            _ = try jobs.startHandoff(["engine": "alternate", "folder": root, "ticket": "Do the work"],
                                      environment: environment(argv: ["/bin/echo", "{ticket}"]))
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: elsewhere).isEmpty)
    }

    func testExclusiveTicketFilePermissionsAndContent() throws {
        let root = try folder()
        let id = "11111111-2222-4333-8444-555555555555"
        let path = root + "/.float-tickets/11111111-2222-4333-8444-555555555555.md"
        try FloatJobHandoff.writeTicket(Data("Review the change.\n".utf8), folder: root, id: id)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("Review the change.\n".utf8))
        let file = try FileManager.default.attributesOfItem(atPath: path)
        let directory = try FileManager.default.attributesOfItem(atPath: root + "/.float-tickets")
        XCTAssertEqual(file[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(directory[.posixPermissions] as? Int, 0o700)
        assertRefusal("ticket_write_failed") {
            try FloatJobHandoff.writeTicket(Data("Different ticket".utf8), folder: root, id: id)
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("Review the change.\n".utf8))
    }

    func testArgvRendersResolvedFolderAndTicketPath() throws {
        let root = try folder()
        let elsewhere = try folder()
        try FileManager.default.createSymbolicLink(atPath: elsewhere + "/work", withDestinationPath: root)
        let request = try FloatJobHandoff.prepare(["engine": "alternate", "folder": elsewhere + "/work", "ticket": "Review"],
                                                 environment: environment(argv: ["/bin/echo", "run", "{folder}", "--attach", "{ticket}"]))
        let ticket = FloatJobHandoff.ticketPath(folder: request.folder, id: "11111111-2222-4333-8444-555555555555")
        XCTAssertEqual(try FloatJobHandoff.renderArgv(request.argv, folder: request.folder, ticket: ticket),
                       ["/bin/echo", "run", root, "--attach", root + "/.float-tickets/11111111-2222-4333-8444-555555555555.md"])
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

    func testSuccessfulHandoffRunsOptionalVerifierBeforeItsOnlyEvent() throws {
        let root = try folder()
        let support = URL(fileURLWithPath: try folder())
        let eventLog = FloatEventLog(file: support.appendingPathComponent("events.jsonl"))
        let jobs = FloatClientJobs(gitDirectory: { nil }, logDirectory: .init(base: support),
                                   handoffEvent: { FloatEvents.recordAltJobDone($0, log: eventLog) })
        let job = try jobs.startHandoff(["engine": "alternate", "folder": root, "ticket": "Review the change.", "timeout": 5],
                                       environment: environment(argv: ["/bin/sh", "-c", "echo job"],
                                                                verifyArgv: ["/bin/sh", "-c", "echo verify; exit 4"]))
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

        let unverified = try jobs.startHandoff(
            ["engine": "alternate", "folder": root, "ticket": "Review the change.", "timeout": 5],
            environment: environment(argv: ["/bin/sh", "-c", "echo job"]))
        let unverifiedDeadline = Date().addingTimeInterval(5)
        while jobs.status(unverified.id)?.endedAt == nil, Date() < unverifiedDeadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(jobs.status(unverified.id)?.state, .succeeded)
        let unverifiedLog = try String(contentsOf: jobs.viewLog(unverified.id).get(), encoding: .utf8)
        XCTAssertTrue(unverifiedLog.contains("\njob\n"))
        XCTAssertFalse(unverifiedLog.contains("# verify"))
    }

    func testHandoffFinishesWithOutputLogAndOneEvent() throws {
        let root = try folder()
        let support = URL(fileURLWithPath: try folder())
        let eventLog = FloatEventLog(file: support.appendingPathComponent("events.jsonl"))
        let jobs = FloatClientJobs(gitDirectory: { nil }, logDirectory: .init(base: support),
                                   handoffEvent: { FloatEvents.recordAltJobDone($0, log: eventLog) })
        let job = try jobs.startHandoff(["engine": "alternate", "folder": root, "ticket": "Review the change.", "timeout": 5],
                                       caller: "controller-pane", environment: environment(argv: ["/bin/sh", "-c", "echo hi; exit 4"]))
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
        XCTAssertEqual(try String(contentsOfFile: root + "/.float-tickets/" + job.id + ".md", encoding: .utf8), "Review the change.")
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

    func testOwnerSummaryUsesResolvedFolderArgvAndWholeTicket() throws {
        let root = try folder()
        let elsewhere = try folder()
        try FileManager.default.createSymbolicLink(atPath: elsewhere + "/work", withDestinationPath: root)
        let ticket = "Review the change. " + String(repeating: "Read this. ", count: 50) + "\nLast paragraph"
        let args: [String: Any] = ["engine": "alternate", "folder": elsewhere + "/work", "ticket": ticket, "timeout": 12]
        let env = environment(argv: ["/bin/echo", "run", "{folder}", "--attach", "{ticket}"],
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
                argv: ["/bin/echo", "run", "{folder}", "--attach", "{ticket}"], verifyArgv: ["/bin/echo", "changed"]))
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
