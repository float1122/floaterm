import Foundation
import Testing
@testable import Ghostty

// Each office's resource status, read only from a local resource monitor's status.json, rides along with
// GET /v1/office as a `resources` field next to office.json's own keys. Labels, numbers and a severe flag only:
// no host names, paths, volume names, account keys or process names.

enum ResourceFixture {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    static func check(_ metric: String, _ state: String) -> [String: Any] {
        ["metric": metric, "state": state, "value": 1, "threshold": 1, "since": NSNull()]
    }

    /// Shaped like a resource monitor's status.json, with secret-looking text everywhere a leak could come from.
    static func status(generatedAt: Date = now, macDiskState: String = "severe", codexState: String = "bad",
                       quotaState: String = "bad", miniSwapState: String = "bad") -> [String: Any] {
        [
            "generated_at": iso(generatedAt),
            "host": "SECRET-HOST.local",
            "core": ["color": "#7f8c7c", "total_weight": 1.0],
            "modules": [
                "codex": ["ok": true, "values": ["used_percent": 99.0, "plan_type": "pro"],
                          "checks": [check("codex-quota", codexState)]],
                "disks": ["ok": true,
                          "values": ["volumes": ["root": ["free_gb": 18.33, "missing": NSNull()],
                                                 "externaldisk": ["free_gb": 7.97, "missing": false]]],
                          "checks": [check("disk-root", "bad"), check("disk-externaldisk", macDiskState)]],
                "load": ["ok": true, "values": ["average": 24.86, "cores": 10], "checks": [check("load", "ok")]],
                "memory": ["ok": true, "values": ["memory_free_pct": 54], "checks": [check("memory", "ok")]],
                "mini": ["ok": true,
                         "values": ["reachable": true, "memory_free_pct": 60, "used_mb": 688.0,
                                    "disks": ["/": 24.61, "/Volumes/SECRET-VOLUME": 306.0]],
                         "checks": [check("mini-swap", miniSwapState), check("mini-down", "ok")]],
                "processes": ["ok": true, "values": ["claude": 15, "codex": 0], "checks": [check("proc-memory-0", "ok")]],
                "quota": ["ok": true, "values": ["accounts": ["0a0b0c0d1a1b1c1d": ["remaining_pct": 0]]],
                          "checks": [check("quota-0a0b0c0d1a1b1c1d", quotaState)]],
                "swap": ["ok": true, "values": ["used_mb": 1965.31], "checks": [check("swap", "ok")]],
                "windows": ["ok": true,
                            "values": ["reachable": true, "memory_free_pct": 21.73, "disks": ["C:": 18.17, "E:": 3523.1]],
                            "checks": [check("windows-down", "ok"), check("disk-windows-c", "ok")]],
                "example_file_count": ["ok": true, "values": ["count": 3, "directory": "/Users/SECRET/Downloads"],
                                       "checks": [check("example", "severe")]],
            ],
        ]
    }

    static func data(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    static func temp() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("float-res-\(UUID().uuidString)", isDirectory: true)
    }

    static func write(_ url: URL, _ data: Data, mode: Int = 0o600) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }
}

struct FloatOfficeResourcesTests {
    static func office(_ summary: [String: Any]?, _ id: String) -> [String: Any]? {
        (summary?["offices"] as? [String: Any])?[id] as? [String: Any]
    }

    // MARK: summary

    @Test func mapsModulesToTheThreeOffices() throws {
        let summary = try #require(FloatOfficeResources.summary(status: ResourceFixture.status(), now: ResourceFixture.now))
        #expect(summary["generatedAt"] as? String == ResourceFixture.iso(ResourceFixture.now))
        let offices = try #require(summary["offices"] as? [String: Any])
        #expect(Set(offices.keys) == ["mac", "mini", "win"])

        let mac = try #require(Self.office(summary, "mac"))
        #expect(mac["level"] as? String == "severe")
        #expect(mac["severe"] as? Bool == true)
        #expect(mac["cpu"] as? Int == 100)        // load 24.86 on 10 cores, capped
        #expect(mac["mem"] as? Int == 46)         // 100 - 54 free
        #expect(mac["diskFreeGB"] as? Int == 7)   // lowest volume, whole GB rounded down

        let mini = try #require(Self.office(summary, "mini"))
        #expect(mini["level"] as? String == "bad")
        #expect(mini["severe"] as? Bool == false)
        #expect(mini["cpu"] == nil)
        #expect(mini["mem"] as? Int == 40)
        #expect(mini["diskFreeGB"] as? Int == 24)

        let win = try #require(Self.office(summary, "win"))
        #expect(win["level"] as? String == "ok")
        #expect(win["severe"] as? Bool == false)
        #expect(win["mem"] as? Int == 78)
        #expect(win["diskFreeGB"] as? Int == 18)
    }

    @Test func accountQuotasAndUnknownModulesDoNotColourAnOffice() throws {
        let status = ResourceFixture.status(macDiskState: "ok", codexState: "severe", quotaState: "severe", miniSwapState: "ok")
        let summary = try #require(FloatOfficeResources.summary(status: status, now: ResourceFixture.now))
        // disk-root is still "bad"; codex, quota and the plugin module never make the Mac severe.
        #expect(Self.office(summary, "mac")?["level"] as? String == "bad")
        #expect(Self.office(summary, "mac")?["severe"] as? Bool == false)
        #expect(Self.office(summary, "mini")?["level"] as? String == "ok")
    }

    @Test func summaryCarriesNoNamesPathsOrKeys() throws {
        let summary = try #require(FloatOfficeResources.summary(status: ResourceFixture.status(), now: ResourceFixture.now))
        let text = String(decoding: ResourceFixture.data(summary), as: UTF8.self)
        for secret in ["SECRET", "/Volumes", "/Users", "C:", "E:", "externaldisk", "root", "0a0b0c0d", "codex", "quota",
                       "claude", "example", "disk-", "#7f8c7c"] {
            #expect(!text.contains(secret), "leaked \(secret)")
        }
    }

    @Test func staleFutureOrMalformedStatusGivesNothing() {
        let old = ResourceFixture.status(generatedAt: ResourceFixture.now.addingTimeInterval(-11 * 60))
        #expect(FloatOfficeResources.summary(status: old, now: ResourceFixture.now) == nil)
        let future = ResourceFixture.status(generatedAt: ResourceFixture.now.addingTimeInterval(2 * 60))
        #expect(FloatOfficeResources.summary(status: future, now: ResourceFixture.now) == nil)
        var noTime = ResourceFixture.status()
        noTime["generated_at"] = "yesterday"
        #expect(FloatOfficeResources.summary(status: noTime, now: ResourceFixture.now) == nil)
        var noModules = ResourceFixture.status()
        noModules["modules"] = "x"
        #expect(FloatOfficeResources.summary(status: noModules, now: ResourceFixture.now) == nil)
        let onlyQuota: [String: Any] = ["generated_at": ResourceFixture.iso(ResourceFixture.now),
                                        "modules": ["quota": ["ok": true, "values": [:], "checks": []]]]
        #expect(FloatOfficeResources.summary(status: onlyQuota, now: ResourceFixture.now) == nil)
    }

    @Test func badNumbersAreLeftOut() throws {
        var status = ResourceFixture.status()
        var modules = try #require(status["modules"] as? [String: Any])
        modules["memory"] = ["ok": true, "values": ["memory_free_pct": "lots"], "checks": [ResourceFixture.check("memory", "ok")]]
        modules["load"] = ["ok": true, "values": ["average": 3.0, "cores": 0], "checks": []]
        status["modules"] = modules
        let mac = try #require(Self.office(FloatOfficeResources.summary(status: status, now: ResourceFixture.now), "mac"))
        #expect(mac["mem"] == nil)
        #expect(mac["cpu"] == nil)
        #expect(mac["level"] as? String == "severe")
    }

    // MARK: file

    @Test func readsTheStatusFileSafely() throws {
        let dir = ResourceFixture.temp()
        let file = dir.appendingPathComponent("status.json")
        #expect(FloatOfficeResources.read(nil, now: ResourceFixture.now) == nil)
        #expect(FloatOfficeResources.read(file, now: ResourceFixture.now) == nil)            // missing

        try ResourceFixture.write(file, ResourceFixture.data(ResourceFixture.status()))
        #expect(Self.office(FloatOfficeResources.read(file, now: ResourceFixture.now), "mac")?["severe"] as? Bool == true)

        try ResourceFixture.write(file, ResourceFixture.data(ResourceFixture.status()), mode: 0o644)
        #expect(FloatOfficeResources.read(file, now: ResourceFixture.now) == nil)            // not owner-only

        var big = ResourceFixture.status()
        big["pad"] = String(repeating: "x", count: FloatOfficeResources.maxStatusBytes)
        try ResourceFixture.write(file, ResourceFixture.data(big))
        #expect(FloatOfficeResources.read(file, now: ResourceFixture.now) == nil)            // too large

        try ResourceFixture.write(file, Data("not json".utf8))
        #expect(FloatOfficeResources.read(file, now: ResourceFixture.now) == nil)

        let real = dir.appendingPathComponent("real.json")
        try ResourceFixture.write(real, ResourceFixture.data(ResourceFixture.status()))
        let link = dir.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(FloatOfficeResources.read(link, now: ResourceFixture.now) == nil)            // symlink
    }

    @Test func statusFileIsAGenericSettingWithAnAppSupportDefault() throws {
        let defaults = try #require(UserDefaults(suiteName: "float-res-\(UUID().uuidString)"))
        #expect(FloatOfficeResources.statusFile(defaults) == FloatOfficeResources.defaultStatusFile)
        #expect(FloatOfficeResources.defaultStatusFile.path.hasSuffix("Library/Application Support/FloatTerm/resource-status.json"))
        defaults.set("relative/status.json", forKey: FloatOfficeResources.statusFileKey)
        #expect(FloatOfficeResources.statusFile(defaults) == FloatOfficeResources.defaultStatusFile)
        defaults.set("/opt/example/status.json", forKey: FloatOfficeResources.statusFileKey)
        #expect(FloatOfficeResources.statusFile(defaults).path == "/opt/example/status.json")
    }

    // MARK: attach

    @Test func attachKeepsTheOfficeBytesAndAddsOneKey() throws {
        let office = OfficeFixture.officeJSON()
        let resources: [String: Any] = ["generatedAt": "2027-01-15T08:00:00Z",
                                        "offices": ["mac": ["level": "severe", "severe": true]]]
        let out = FloatOfficeResources.attach(resources, to: office)
        // Everything before office.json's closing brace is unchanged.
        let text = String(decoding: office, as: UTF8.self)
        let close = try #require(text.lastIndex(of: "}"))
        #expect(String(decoding: out, as: UTF8.self).hasPrefix(String(text[..<close])))
        let object = try #require(try JSONSerialization.jsonObject(with: out) as? [String: Any])
        #expect(object["schemaVersion"] as? Int == 1)
        #expect(object["generatedAt"] as? String == OfficeFixture.generatedAt)
        #expect((object["offices"] as? [Any])?.count == 1)
        let attached = try #require(object["resources"] as? [String: Any])
        #expect(((attached["offices"] as? [String: Any])?["mac"] as? [String: Any])?["severe"] as? Bool == true)
    }

    @Test func attachLeavesBytesAloneWhenThereIsNothingToAddOrTheKeyExists() {
        let office = OfficeFixture.officeJSON()
        #expect(FloatOfficeResources.attach(nil, to: office) == office)
        let taken = Data("{\"generatedAt\":\"g\",\"resources\":{\"x\":1}}".utf8)
        #expect(FloatOfficeResources.attach(["offices": [:]], to: taken) == taken)
        let notObject = Data("[1,2]".utf8)
        #expect(FloatOfficeResources.attach(["offices": [:]], to: notObject) == notObject)
    }

    @Test func attachToAnEmptyObject() throws {
        let out = FloatOfficeResources.attach(["offices": ["win": ["level": "ok", "severe": false]]], to: Data("{ }\n".utf8))
        let object = try #require(try JSONSerialization.jsonObject(with: out) as? [String: Any])
        #expect(Set(object.keys) == ["resources"])
    }
}

// MARK: Through the signed server

struct FloatOfficeResourcesServerTests {
    @Test func officeAnswerCarriesResourcesFromTheStatusFile() throws {
        var statusFile: URL?
        var officeDir: URL?
        let h = MobileHarness.make(panes: []) { env in
            let root = env.devicesFile.deletingLastPathComponent()
            officeDir = root.appendingPathComponent("office", isDirectory: true)
            env.officeDirectory = officeDir!
            statusFile = root.appendingPathComponent("resource-status.json")
            env.officeResourceStatus = statusFile
        }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        try OfficeFixture.install(try #require(officeDir))
        try ResourceFixture.write(try #require(statusFile),
                                  ResourceFixture.data(ResourceFixture.status(generatedAt: h.clock.now)))

        let result = FloatMobileChatTests.get(h, phone, "/v1/office")
        #expect(result.status == 200)
        let body = try #require(result.body)
        #expect(body["generatedAt"] as? String == OfficeFixture.generatedAt)
        let resources = try #require(body["resources"] as? [String: Any])
        let mac = try #require((resources["offices"] as? [String: Any])?["mac"] as? [String: Any])
        #expect(mac["severe"] as? Bool == true)
        #expect(!String(describing: body).contains("SECRET"))
    }

    @Test func officeAnswerIsUnchangedWithoutAUsableStatusFile() throws {
        var officeDir: URL?
        let h = MobileHarness.make(panes: []) { env in
            let root = env.devicesFile.deletingLastPathComponent()
            officeDir = root.appendingPathComponent("office", isDirectory: true)
            env.officeDirectory = officeDir!
            env.officeResourceStatus = root.appendingPathComponent("missing-status.json")
        }
        let phone = FakePhone()
        #expect(mobilePair(h, phone))
        #expect(mobileOpenSession(h, phone))
        try OfficeFixture.install(try #require(officeDir))
        let result = FloatMobileChatTests.get(h, phone, "/v1/office")
        #expect(result.status == 200)
        #expect(result.body?["resources"] == nil)
        #expect(result.body?["generatedAt"] as? String == OfficeFixture.generatedAt)
    }
}
