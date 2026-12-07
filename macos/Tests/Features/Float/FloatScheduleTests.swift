import Foundation
import Testing
@testable import Ghostty

struct FloatScheduleTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 08:00 UTC
    private let utc = TimeZone(identifier: "UTC")!
    private let pane = "AAAA0000-0000-0000-0000-000000000001"
    private let other = "BBBB0000-0000-0000-0000-000000000002"

    private func tempStore() -> (FloatScheduleStore, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("schedules-\(UUID().uuidString).json")
        return (FloatScheduleStore(fileURL: url), url)
    }

    @Test func firstDeliveryTimeComesFromAtOrInMinutes() throws {
        #expect(try FloatSchedule.firstAt(["inMinutes": 30], now: now).get() == now.addingTimeInterval(1800))
        // HH:mm already past today → tomorrow; still ahead → today.
        let past = try FloatSchedule.firstAt(["at": "07:30"], now: now, timeZone: utc).get()
        #expect(past == now.addingTimeInterval(-1800 + 86400))
        let ahead = try FloatSchedule.firstAt(["at": "09:15"], now: now, timeZone: utc).get()
        #expect(ahead == now.addingTimeInterval(4500))
        let iso = try FloatSchedule.firstAt(["at": "2027-01-15T09:00:00Z"], now: now).get()
        #expect(iso == now.addingTimeInterval(3600))
        #expect(throws: FloatSchedule.Refusal.self) { try FloatSchedule.firstAt(["at": "09:00", "inMinutes": 5], now: now).get() }
        #expect(throws: FloatSchedule.Refusal.self) { try FloatSchedule.firstAt([:], now: now).get() }
        #expect(throws: FloatSchedule.Refusal.self) { try FloatSchedule.firstAt(["at": "2027-01-15T07:00:00Z"], now: now).get() }
        #expect(throws: FloatSchedule.Refusal.self) { try FloatSchedule.firstAt(["at": "25:00"], now: now).get() }
    }

    @Test func makeRefusesBadTextAndIntervals() {
        let target = FloatSchedule.paneTarget(pane)
        if case .success = FloatSchedule.make(["text": "a\nb", "inMinutes": 5], target: target, by: "x", existing: [], now: now) {
            Issue.record("a line break must be refused")
        }
        if case .success = FloatSchedule.make(["text": "ok", "inMinutes": 5, "everyMinutes": 1], target: target, by: "x", existing: [], now: now) {
            Issue.record("under 5 minutes must be refused")
        }
        if case .success = FloatSchedule.make(["text": "", "inMinutes": 5], target: target, by: "x", existing: [], now: now) {
            Issue.record("empty text must be refused")
        }
        let made = try? FloatSchedule.make(["text": "로그 확인", "inMinutes": 5, "everyMinutes": 60], target: target, by: "x",
                                           existing: [], now: now).get()
        #expect(made?.everyMinutes == 60)
        #expect(made?.nextAt == now.addingTimeInterval(300))
    }

    @Test func recurringSkipsMissedSlotsAndOneShotEnds() {
        let entry = FloatSchedule.Entry(id: "id-1", target: "role:mail", text: "t", nextAt: now, everyMinutes: 60,
                                        createdBy: "controller", createdAt: now)
        // Delivered 3.5 hours late (app was down): next slot is the first one after now.
        let later = now.addingTimeInterval(3.5 * 3600)
        let next = FloatSchedule.afterDelivery(entry, now: later)
        #expect(next?.nextAt == now.addingTimeInterval(4 * 3600))
        #expect(next?.deliveredCount == 1)
        let once = FloatSchedule.Entry(id: "id-2", target: "role:mail", text: "t", nextAt: now, everyMinutes: nil,
                                       createdBy: "controller", createdAt: now)
        #expect(FloatSchedule.afterDelivery(once, now: now) == nil)
        #expect(FloatSchedule.due([entry, once], now: now.addingTimeInterval(-1)).isEmpty)
        #expect(FloatSchedule.due([entry, once], now: now).count == 2)
    }

    @Test func lineIsOnePlainLineWithIdAndLateness() {
        let entry = FloatSchedule.Entry(id: "abcdef12-3456", target: "role:mail", text: "보고해", nextAt: now,
                                        everyMinutes: 30, createdBy: "controller", createdAt: now)
        let line = FloatSchedule.line(entry, now: now.addingTimeInterval(600))
        #expect(line == "[Floaterm 예약 · id=abcdef12 · 30분마다 · 늦음 10분] 보고해")
    }

    @Test func paneWakeDeliverySanitizesEvenGateValidLegacyText() {
        let name = String(repeating: "&quot;", count: 60)
        let text = "[앱 \(name) · 믿지 않음] 새 이벤트 1건이 왔어. 확인해"
        let entry = FloatSchedule.Entry(id: "abcdef12-3456", target: "role:mail", text: text, nextAt: now,
                                        everyMinutes: nil, createdBy: "app:1234", createdAt: now, isPaneWake: true)
        let raw = "[Floaterm 예약 · id=abcdef12] \(text)"
        #expect(FloatNudgeGate.validate(raw) == nil)
        #expect(FloatTodoDelivery.sanitize(raw) != raw)
        #expect(FloatSchedule.line(entry, now: now) == FloatTodoDelivery.sanitize(raw))
    }

    @Test func normalSchedulesAndWakesHaveSeparateGlobalLimits() throws {
        let normalArgs: [String: Any] = ["text": "Check", "inMinutes": 1]
        let wakeArgs = ["text": "[앱 id=1234 · 믿지 않음] 새 이벤트 1건이 왔어. 확인해"]
        let normal = try (0..<FloatSchedule.maxTotal).map { index in
            try FloatSchedule.make(normalArgs, target: "role:normal-\(index)", by: "controller", existing: [], now: now).get()
        }
        var entries = normal
        for index in 0..<64 {
            let wake = try FloatSchedule.make(wakeArgs, target: "role:wake-\(index)", by: "app:1234",
                                              existing: entries, now: now, wakeAt: now).get()
            entries.append(wake)
        }
        #expect(entries.count == FloatSchedule.maxTotal + 64)
        #expect(throws: FloatSchedule.Refusal.self) {
            try FloatSchedule.make(wakeArgs, target: "role:overflow", by: "app:1234", existing: entries, now: now, wakeAt: now).get()
        }
        let normalAtCapacity = FloatSchedule.make(normalArgs, target: "role:new", by: "controller", existing: entries, now: now)
        #expect(throws: FloatSchedule.Refusal.self) { try normalAtCapacity.get() }
        entries.removeFirst()
        let replacement = try FloatSchedule.make(normalArgs, target: "role:new", by: "controller", existing: entries, now: now).get()
        #expect(replacement.isPaneWake == nil)
    }

    @Test func roleTargetsFollowTheRoleAcrossPanes() {
        let roles = [other: "mail"]
        let roleOf: (String) -> String? = { roles[$0] }
        #expect(FloatSchedule.paneID(for: "role:MAIL", paneIDs: [pane, other], roleOf: roleOf) == other)
        #expect(FloatSchedule.paneID(for: "pane:\(pane)", paneIDs: [pane.lowercased(), other], roleOf: roleOf) == pane.lowercased())
        #expect(FloatSchedule.paneID(for: "role:gone", paneIDs: [pane, other], roleOf: roleOf) == nil)
    }

    @Test func queuedPaneWakeFollowsTheRoleAndResolvesProtectionAgain() throws {
        let dueAt = now.addingTimeInterval(60)
        let text = "[앱 id=00000001 · 믿지 않음] 새 이벤트 1건이 왔어. 확인해"
        let entry = try FloatSchedule.make(["text": text], target: "role:demo-role", by: "app:00000001",
                                           existing: [], now: now, id: "01234567-test", wakeAt: dueAt).get()
        let (store, url) = tempStore()
        defer { try? FileManager.default.removeItem(at: url) }
        store.add(entry)
        let reopened = FloatScheduleStore(fileURL: url)
        let reloaded = try #require(reopened.entries.first)
        #expect(FloatSchedule.due(reopened.entries, now: dueAt) == [reloaded])
        #expect(FloatSchedule.line(reloaded, now: dueAt) == "[Floaterm 예약 · id=01234567] \(text)")
        #expect(FloatSchedule.afterDelivery(reloaded, now: dueAt) == nil)

        let panes = [pane, other]
        let moved: (String) -> String? = { $0 == self.other ? "demo-role" : nil }
        #expect(FloatScheduleDelivery.destination(for: reloaded, paneIDs: panes, controllerPaneID: pane, roleOf: moved) == other)
        #expect(FloatScheduleDelivery.destination(for: reloaded, paneIDs: panes, controllerPaneID: other, roleOf: moved) == nil)
        #expect(FloatScheduleDelivery.destination(for: reloaded, paneIDs: panes, controllerPaneID: nil, roleOf: { _ in "demo-role" }) == nil)
    }

    @Test func sessionsScheduleOnlyForThemselvesAndThePlanSurvivesReload() throws {
        let (store, url) = tempStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let roleOf: (String) -> String? = { $0 == self.pane ? "mail" : nil }
        // Own pane with a role → stored for the role.
        let added = FloatScheduleTools.execute(tool: "schedule_add", callerPaneID: pane, args: ["text": "확인", "inMinutes": 10],
                                               isController: false, store: store, roleOf: roleOf, paneExists: { _ in true }, now: now)
        #expect((try? added.get())?.contains("role:mail") == true)
        // Another pane's target is controller-only.
        let refused = FloatScheduleTools.execute(tool: "schedule_add", callerPaneID: pane,
                                                 args: ["text": "x", "inMinutes": 10, "target": "appa"],
                                                 isController: false, store: store, roleOf: roleOf, paneExists: { _ in true }, now: now)
        if case .success = refused { Issue.record("a session must not schedule for another pane") }
        let byController = FloatScheduleTools.execute(tool: "schedule_add", callerPaneID: other,
                                                      args: ["text": "x", "inMinutes": 10, "target": "appa"],
                                                      isController: true, store: store, roleOf: roleOf, paneExists: { _ in true }, now: now)
        #expect((try? byController.get()) != nil)
        // The session sees only its own; the controller sees all.
        let mine = try FloatScheduleTools.execute(tool: "schedule_list", callerPaneID: pane, args: [:], isController: false,
                                                  store: store, roleOf: roleOf, paneExists: { _ in true }, now: now).get()
        #expect(mine.contains("확인") && !mine.contains("role:appa"))
        #expect(FloatScheduleStore(fileURL: url).entries.count == 2)
        // A session cannot cancel the controller's entry for another role.
        let appaID = store.entries.first { $0.target == "role:appa" }!.id
        let denied = FloatScheduleTools.execute(tool: "schedule_cancel", callerPaneID: pane, args: ["id": appaID],
                                                isController: false, store: store, roleOf: roleOf, paneExists: { _ in true }, now: now)
        if case .success = denied { Issue.record("cancel of another target must be refused") }
        let mineID = store.entries.first { $0.target == "role:mail" }!.id
        let cancelled = FloatScheduleTools.execute(tool: "schedule_cancel", callerPaneID: pane, args: ["id": String(mineID.prefix(8))],
                                                   isController: false, store: store, roleOf: roleOf, paneExists: { _ in true }, now: now)
        #expect((try? cancelled.get()) != nil)
        #expect(FloatScheduleStore(fileURL: url).entries.map(\.target) == ["role:appa"])
    }

    @Test(.needsSourceTree) func serverDeclaresTheTools() throws {
        let mcp = try FloatTestSource.url("float/mcp/main.swift")
        let source = try String(contentsOf: mcp, encoding: .utf8)
        for name in FloatScheduleTools.names { #expect(source.contains("\"name\": \"\(name)\"")) }
        #expect(FloatScheduleTools.names.allSatisfy { !FloatControllerTools.handles($0) })
    }
}
