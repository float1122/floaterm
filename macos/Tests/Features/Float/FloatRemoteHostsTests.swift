import Foundation
import Testing
@testable import Ghostty

/// Records every call and answers with a canned result. No real process is ever started.
final class FakeRemoteRunner: FloatRemoteRunning {
    struct Call {
        let executable: URL
        let arguments: [String]
        let stdin: Data?
    }

    private(set) var calls: [Call] = []
    var answer: (Call) -> FloatRemoteRunResult

    init(answer: @escaping (Call) -> FloatRemoteRunResult = { _ in .init(status: 0, stdout: Data(), stderr: Data()) }) {
        self.answer = answer
    }

    func run(_ executable: URL, _ arguments: [String], stdin: Data?, timeout: TimeInterval) -> FloatRemoteRunResult {
        let call = Call(executable: executable, arguments: arguments, stdin: stdin)
        calls.append(call)
        return answer(call)
    }
}

struct FloatRemoteHostsTests {
    private func parse(_ text: String) -> FloatRemoteHostsConfig {
        FloatRemoteHosts.parse(Data(text.utf8))
    }

    private let sample = """
    {"hosts": [
      {"name": "studio", "ssh": "studio-box", "os": "macos", "capabilities": ["panes", "browser"],
       "roles": ["builder", "mail-desk"], "relayDir": "~/.floaterm-relay"},
      {"name": "gpu-pc", "ssh": "gpu-pc", "os": "windows", "capabilities": ["gpu", "phone", "build"],
       "roles": ["voice"], "cdpPort": 9333}
    ]}
    """

    @Test func parsesHostsWithDefaults() throws {
        let config = parse(sample)
        #expect(config.errors.isEmpty)
        #expect(config.hosts.count == 2)
        let studio = try #require(config.hosts.first)
        #expect(studio.name == "studio")
        #expect(studio.ssh == "studio-box")
        #expect(studio.os == .macos)
        #expect(studio.capabilities == [.panes, .browser])
        #expect(studio.roles == ["builder", "mail-desk"])
        #expect(studio.relayDir == "~/.floaterm-relay")
        #expect(studio.cdpPort == 9222)
        let pc = config.hosts[1]
        #expect(pc.os == .windows)
        #expect(pc.relayDir == FloatRemoteHosts.defaultRelayDir)
        #expect(pc.cdpPort == 9333)
    }

    @Test func acceptsATopLevelArray() {
        let config = parse(#"[{"name": "a", "ssh": "a", "os": "linux"}]"#)
        #expect(config.errors.isEmpty)
        #expect(config.hosts.map(\.name) == ["a"])
    }

    @Test func brokenJSONIsAnErrorNotACrash() {
        let config = parse("{not json")
        #expect(config.hosts.isEmpty)
        #expect(!config.errors.isEmpty)
    }

    @Test func missingFileMeansNoHosts() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID().uuidString).json")
        let config = FloatRemoteHosts.load(file: url)
        #expect(config.hosts.isEmpty)
        #expect(config.errors.isEmpty)
    }

    @Test func rawIPsAreRefusedAndTailnetAddressesNamed() {
        let plain = parse(#"[{"name": "a", "ssh": "192.168.1.20", "os": "linux"}]"#)
        #expect(plain.hosts.isEmpty)
        #expect(plain.errors.count == 1)

        let tailnet = parse(#"[{"name": "a", "ssh": "100.100.100.100", "os": "linux"}]"#)
        #expect(tailnet.hosts.isEmpty)
        #expect(tailnet.errors.first?.contains("100.64.0.0/10") == true)

        // user@host, IPv6 and option-looking values are not aliases either.
        for bad in ["me@box", "fe80::1", "-oProxyCommand=x", "box name", "box;rm"] {
            let config = parse(#"[{"name": "a", "ssh": "\#(bad)", "os": "linux"}]"#)
            #expect(config.hosts.isEmpty, "\(bad) should be refused")
        }
    }

    @Test func tailnetAddressAnywhereInTheFileWarns() {
        let config = parse(#"[{"name": "a", "ssh": "box", "os": "linux", "note": "was 100.64.0.10"}]"#)
        #expect(config.hosts.count == 1)
        #expect(config.warnings.contains { $0.contains("100.64.0.0/10") })
        // 100.128.x.x is outside the shared range.
        #expect(!FloatRemoteHosts.containsTailnetAddress("100.128.0.1"))
        #expect(FloatRemoteHosts.containsTailnetAddress("x 100.64.0.1 y"))
        #expect(FloatRemoteHosts.containsTailnetAddress("100.127.255.254"))
        #expect(!FloatRemoteHosts.containsTailnetAddress("1100.64.0.1"))
    }

    @Test func ipv4Detection() {
        #expect(FloatRemoteHosts.ipv4Octets("10.0.0.1") == [10, 0, 0, 1])
        #expect(FloatRemoteHosts.ipv4Octets("300.0.0.1") == nil)
        #expect(FloatRemoteHosts.ipv4Octets("box-1") == nil)
        #expect(FloatRemoteHosts.isTailnetIPv4("100.64.0.0"))
        #expect(!FloatRemoteHosts.isTailnetIPv4("100.63.255.255"))
    }

    @Test func roleCharset() {
        for good in ["builder", "mail-desk", "voice_2", "a.b", "R2"] {
            #expect(FloatRemoteHosts.isValidRole(good), "\(good)")
        }
        let tooLong = String(repeating: "a", count: 41)
        for bad in ["", "-lead", "has space", "semi;colon", "quote\"", "new\nline", "한글", tooLong, "$(x)"] {
            #expect(!FloatRemoteHosts.isValidRole(bad), "\(bad)")
        }
    }

    @Test func badRolesAndCapabilitiesAreDroppedWithWarnings() throws {
        let config = parse(#"[{"name": "a", "ssh": "box", "os": "linux", "capabilities": ["gpu", "teleport"], "roles": ["ok", "bad role"]}]"#)
        let host = try #require(config.hosts.first)
        #expect(host.capabilities == [.gpu])
        #expect(host.roles == ["ok"])
        #expect(config.warnings.count == 2)
    }

    @Test func entryErrorsSkipOnlyThatHost() {
        let config = parse("""
        [{"name": "a", "ssh": "box", "os": "plan9"},
         {"name": "b", "ssh": "box2", "os": "linux", "relayDir": "~/../etc"},
         {"name": "c", "ssh": "box3", "os": "linux", "relayDir": "~/relay dir"},
         {"name": "d", "ssh": "box4", "os": "linux", "cdpPort": 70000},
         {"name": "e", "ssh": "box5", "os": "linux"},
         {"name": "E", "ssh": "box6", "os": "linux"}]
        """)
        #expect(config.hosts.map(\.name) == ["e"])
        #expect(config.errors.count == 5)
    }

    @Test func relayDirShapes() {
        #expect(FloatRemoteHosts.isValidRelayDir("~/.floaterm-relay"))
        #expect(FloatRemoteHosts.isValidRelayDir("/srv/relay"))
        #expect(!FloatRemoteHosts.isValidRelayDir("relative/dir"))
        #expect(!FloatRemoteHosts.isValidRelayDir("~/a/../b"))
        #expect(!FloatRemoteHosts.isValidRelayDir("~/a'b"))
        #expect(!FloatRemoteHosts.isValidRelayDir("~/$(x)"))
        #expect(!FloatRemoteHosts.isValidRelayDir("~user/x"))
    }

    @Test func rolesResolveToTheirHost() throws {
        let config = parse(sample)
        #expect(config.host(forRole: "VOICE")?.name == "gpu-pc")
        #expect(config.host(forRole: "builder")?.name == "studio")
        #expect(config.host(forRole: "nobody") == nil)
        #expect(config.knownRoles == ["builder", "mail-desk", "voice"])
        #expect(config.host(named: "Studio")?.ssh == "studio-box")
    }

    @Test func aRoleClaimedTwiceWarnsAndTheFirstHostKeepsIt() {
        let config = parse(#"[{"name": "a", "ssh": "a", "os": "linux", "roles": ["x"]}, {"name": "b", "ssh": "b", "os": "linux", "roles": ["x"]}]"#)
        #expect(config.host(forRole: "x")?.name == "a")
        #expect(config.hosts[1].roles.isEmpty)
        #expect(config.warnings.count == 1)
    }

    // MARK: Liveness

    @Test func livenessRunsSSHInBatchModeWithAnArgumentArray() throws {
        let config = parse(sample)
        let runner = FakeRemoteRunner()
        #expect(FloatRemoteHosts.isAlive(config.hosts[0], runner: runner))
        let call = try #require(runner.calls.first)
        #expect(call.executable.path == "/usr/bin/ssh")
        #expect(call.arguments == ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "studio-box", "true"])
        #expect(call.stdin == nil)

        _ = FloatRemoteHosts.isAlive(config.hosts[1], runner: runner)
        #expect(runner.calls[1].arguments.last == "exit 0")

        let down = FakeRemoteRunner { _ in .init(status: 255, stdout: Data(), stderr: Data()) }
        #expect(!FloatRemoteHosts.isAlive(config.hosts[0], runner: down))
    }

    // MARK: Tailscale

    @Test func tailscaleSuggestsPeerNamesNeverAddresses() throws {
        let status = """
        {"Self": {"HostName": "me", "DNSName": "me.tail-x.ts.net.", "TailscaleIPs": ["100.64.0.1"]},
         "Peer": {
           "k1": {"HostName": "studio-box", "DNSName": "studio-box.tail-x.ts.net.", "OS": "macOS", "Online": true, "TailscaleIPs": ["100.64.0.2"]},
           "k2": {"HostName": "gpu", "DNSName": "gpu.tail-x.ts.net.", "OS": "windows", "Online": false, "TailscaleIPs": ["100.64.0.3"]}
         }}
        """
        let rows = FloatRemoteHosts.tailscaleSuggestions(statusJSON: Data(status.utf8), configured: parse(sample).hosts)
        #expect(rows.count == 2)
        let gpu = try #require(rows.first { $0["hostName"] as? String == "gpu" })
        #expect(gpu["dnsName"] as? String == "gpu.tail-x.ts.net")
        #expect(gpu["online"] as? Bool == false)
        #expect(gpu["configured"] as? Bool == false)
        let studio = try #require(rows.first { $0["hostName"] as? String == "studio-box" })
        #expect(studio["configured"] as? Bool == true)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
        #expect(!text.contains("100.64"))
    }

    @Test func tailscaleAbsentIsSilent() {
        let runner = FakeRemoteRunner()
        let data = FloatRemoteHosts.tailscaleStatus(runner: runner, candidates: ["/nope/tailscale"]) { _ in false }
        #expect(data == nil)
        #expect(runner.calls.isEmpty)
        #expect(FloatRemoteHosts.tailscaleSuggestions(statusJSON: Data("garbage".utf8), configured: []).isEmpty)
    }

    @Test func tailscaleStatusIsReadOnly() throws {
        let runner = FakeRemoteRunner { _ in .init(status: 0, stdout: Data("{}".utf8), stderr: Data()) }
        let data = FloatRemoteHosts.tailscaleStatus(runner: runner, candidates: ["/x/tailscale"]) { _ in true }
        #expect(data != nil)
        let call = try #require(runner.calls.first)
        #expect(call.arguments == ["status", "--json"])
    }

    // MARK: Process runner (local programs only, never ssh)

    @Test func runnerPipesStdinAndCollectsOutput() {
        let result = FloatProcessRunner().run(URL(fileURLWithPath: "/bin/cat"), [], stdin: Data("hello\n".utf8), timeout: 5)
        #expect(result.status == 0)
        #expect(String(decoding: result.stdout, as: UTF8.self) == "hello\n")
    }

    @Test func runnerSurvivesAChildThatNeverReadsStdin() {
        // 256 KB is far over a pipe buffer: the write must fail (EPIPE), not block or SIGPIPE the test host.
        let big = Data(repeating: 0x61, count: 256 * 1024)
        let start = Date()
        let result = FloatProcessRunner().run(URL(fileURLWithPath: "/usr/bin/true"), [], stdin: big, timeout: 5)
        #expect(result.status == 0)
        #expect(Date().timeIntervalSince(start) < 4)
    }

    @Test func runnerTimesOut() {
        let result = FloatProcessRunner().run(URL(fileURLWithPath: "/bin/sleep"), ["5"], stdin: nil, timeout: 0.5)
        #expect(result.status == -1)
    }

    @Test func exampleFileParsesClean() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let example = testFile
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("examples/hosts.json")
        let config = FloatRemoteHosts.load(file: example)
        #expect(config.errors.isEmpty)
        #expect(config.warnings.isEmpty)
        #expect(!config.hosts.isEmpty)
    }
}
