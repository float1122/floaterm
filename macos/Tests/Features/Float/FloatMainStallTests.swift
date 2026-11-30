import Foundation
import Testing
@testable import Ghostty

/// The main thread once stood still for 16 minutes (memory pressure); it moved again the moment
/// WebKit gave up on its GPU process. Control requests queued meanwhile and ran (denied) 16 minutes late.
struct FloatMainStallTests {
    typealias Rules = FloatMainStallRules
    private let now = Date(timeIntervalSince1970: 1_793_256_000)

    @Test func aStallIsSampledThenRecoveredOnceEach() {
        #expect(Rules.action(stalledFor: 10, sampled: false, recovered: false) == .none)
        #expect(Rules.action(stalledFor: Rules.sampleAfter, sampled: false, recovered: false) == .sample)
        #expect(Rules.action(stalledFor: Rules.sampleAfter + 5, sampled: true, recovered: false) == .none)
        #expect(Rules.action(stalledFor: Rules.recoverAfter, sampled: true, recovered: false) == .recover)
        #expect(Rules.action(stalledFor: Rules.recoverAfter, sampled: false, recovered: false) == .recover)
        #expect(Rules.action(stalledFor: 900, sampled: true, recovered: true) == .none)
        #expect(Rules.sampleAfter < Rules.recoverAfter)
    }

    @Test func onlyOurOwnWebKitGPUProcessesAreRecovered() {
        let gpu = "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"
        let content = "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"
        let processes: [FloatMainStallRules.Process] = [
            .init(pid: 54854, path: gpu, responsible: 97294),
            .init(pid: 46045, path: gpu, responsible: 1835),
            .init(pid: 71945, path: content, responsible: 97294),
            .init(pid: 97294, path: "/Applications/FloatTerm.app/Contents/MacOS/ghostty", responsible: 97294),
        ]
        #expect(Rules.gpuProcesses(processes, ownPID: 97294) == [54854])
        #expect(Rules.gpuProcesses(processes, ownPID: 1) == [])
    }

    // A request the main thread has not started within `busyReplyAfter` is answered busy and never runs late;
    // one it started runs as long as the tool needs (page loads, owner replies).
    @Test func aControlRequestEitherStartsOrIsAnsweredBusyNeverBoth() {
        let late = FloatControlTicket()
        #expect(late.expire())
        #expect(!late.start())
        #expect(!late.expire())

        let started = FloatControlTicket()
        #expect(started.start())
        #expect(!started.expire())
        #expect(Rules.busyMessage(waited: 20).contains("20초"))
    }
}
