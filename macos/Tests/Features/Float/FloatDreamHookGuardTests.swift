import Foundation
import Testing
@testable import Ghostty

/// The bridge hook keeps the dream-haiku agent to its packet files (hook field `agent_type`, Claude Code 2.1.x).
struct FloatDreamHookGuardTests {
    private let nonce = "0123456789abcdef0123456789abcdef"

    private func name(_ kind: String, _ n: Int, _ ext: String) -> String { "\(kind)-\(n)-\(nonce).\(ext)" }

    private struct Run { let status: Int32; let stderr: String }

    private func home() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("floatterm-dream-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: packets(home), withIntermediateDirectories: true)
        return home
    }

    private func packets(_ home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/FloatTerm/mem/dream-packets")
    }

    private func run(_ home: URL, _ input: [String: Any], pane: String? = "S-1") throws -> Run {
        let script = home.appendingPathComponent("hook.sh")
        try FloatClaudeBridge.hookScript.write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, "PreToolUse"]
        var env = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        if let pane { env["FLOATTERM_PANE_ID"] = pane }
        process.environment = env
        let stdin = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr
        try process.run()
        stdin.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: input))
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        return Run(status: process.terminationStatus,
                   stderr: String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    private func read(_ path: String, agent: String? = "dream-haiku", tool: String = "Read") -> [String: Any] {
        var input: [String: Any] = ["hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": ["file_path": path]]
        if let agent {
            input["agent_type"] = agent
            input["agent_id"] = "a1"
        }
        return input
    }

    @Test func dreamHaikuReadsOnlyItsPacketFiles() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let packet = packets(home).appendingPathComponent(name("packet", 7, "txt"))
        try "x".write(to: packet, atomically: true, encoding: .utf8)
        #expect(try run(home, read(packet.path)).status == 0)
        #expect(try run(home, read(packet.path), pane: nil).status == 0)
        let outside = home.appendingPathComponent(".config/other.env")
        let refused = [outside.path, packets(home).path + "/../mem.db", packets(home).path + "/sub/x.txt",
                       name("packet", 7, "txt"), packets(home).appendingPathComponent("packet-7.txt").path]
        for path in refused {
            let out = try run(home, read(path))
            #expect(out.status == 2, "\(path)")
            #expect(out.stderr.contains("dream-packets"))
        }
        // Outside a FloatTerm pane the guard holds too.
        #expect(try run(home, read(outside.path), pane: nil).status == 2)
        // A symlink in the packet folder that points elsewhere is resolved first.
        let link = packets(home).appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: outside.path)
        #expect(try run(home, read(link.path)).status == 2)
        // Any other tool is refused for dream-haiku, and Read only opens packet files.
        #expect(try run(home, read(packet.path, tool: "Bash")).status == 2)
        let replyRead = packets(home).appendingPathComponent(name("reply", 7, "json"))
        #expect(try run(home, read(replyRead.path)).status == 2)
    }

    @Test func dreamHaikuWritesOnlyANewReplyFileInThePacketFolder() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let reply = packets(home).appendingPathComponent(name("reply", 7, "json"))
        #expect(try run(home, read(reply.path, tool: "Write")).status == 0)
        let refused = [
            packets(home).appendingPathComponent(name("packet", 7, "txt")).path,      // not a reply name
            packets(home).appendingPathComponent(name("reply", 7, "json") + ".sh").path,
            packets(home).path + "/../" + name("reply", 7, "json"),
            home.appendingPathComponent(".claude/agents/" + name("reply", 7, "json")).path,
            name("reply", 7, "json"),
            packets(home).appendingPathComponent("reply-7.json").path,          // no nonce
            packets(home).appendingPathComponent("reply-7-0123.json").path,     // short nonce
        ]
        for path in refused {
            #expect(try run(home, read(path, tool: "Write")).status == 2, "\(path)")
        }
        // No overwrite: an existing reply (or a symlink planted under that name) is refused.
        try "{}".write(to: reply, atomically: true, encoding: .utf8)
        #expect(try run(home, read(reply.path, tool: "Write")).status == 2)
        let planted = packets(home).appendingPathComponent(name("reply", 8, "json"))
        try FileManager.default.createSymbolicLink(atPath: planted.path,
                                                   withDestinationPath: home.appendingPathComponent("x").path)
        #expect(try run(home, read(planted.path, tool: "Write")).status == 2)
        // A symlinked packet folder path is resolved: writing through it to elsewhere is refused.
        let elsewhere = home.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let hop = packets(home).appendingPathComponent("hop")
        try FileManager.default.createSymbolicLink(atPath: hop.path, withDestinationPath: elsewhere.path)
        #expect(try run(home, read(hop.appendingPathComponent(name("reply", 9, "json")).path, tool: "Write")).status == 2)
        // Edit is not Write.
        #expect(try run(home, read(packets(home).appendingPathComponent(name("reply", 10, "json")).path, tool: "Edit")).status == 2)
    }

    @Test func otherAgentsAndTheMainThreadAreUntouched() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let outside = home.appendingPathComponent(".config/other.env").path
        #expect(try run(home, read(outside, agent: "general-purpose")).status == 0)
        #expect(try run(home, read(outside, agent: nil)).status == 0)
        // The parent's Agent call naming dream-haiku is not a dream-haiku tool call.
        let spawn: [String: Any] = ["hook_event_name": "PreToolUse", "tool_name": "Agent",
                                    "tool_input": ["subagent_type": "dream-haiku", "prompt": "/p"]]
        #expect(try run(home, spawn).status == 0)
    }
}
