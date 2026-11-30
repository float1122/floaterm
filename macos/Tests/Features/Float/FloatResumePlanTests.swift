import Foundation
import Testing
@testable import Ghostty

struct FloatResumePlanTests {
    @Test func projectNamesFollowClaudeCode() {
        #expect(FloatResumePlan.projectName("/Users/you") == "-Users-you")
        #expect(FloatResumePlan.projectName("/Users/you/control-room/vendor/ghostty-authfix") == "-Users-you-control-room-vendor-ghostty-authfix")
        #expect(FloatResumePlan.projectName("/a/homepage (1)") == "-a-homepage--1-")
    }

    @Test func aSessionWithNoTranscriptStartsFresh() {
        // A fresh session moved 21 s after it started.
        #expect(FloatResumePlan.decide(transcriptFolder: nil, sessionCwd: nil, paneCwd: "/Users/you") == .fresh)
        #expect(FloatResumePlan.plan(sessionID: nil, paneCwd: "/x", configDirectory: nil) == .fresh)
    }

    @Test func aShellInAnotherFolderResumesFromTheSessionsFolder() {
        let here = FloatResumePlan.decide(transcriptFolder: "-Users-you", sessionCwd: "/Users/you",
                                          paneCwd: "/Users/you", folderExists: { _ in true })
        #expect(here == .resume)
        let moved = FloatResumePlan.decide(transcriptFolder: "-Users-you-appa-main", sessionCwd: "/Users/you/appa-main",
                                           paneCwd: "/Users/you", folderExists: { _ in true })
        #expect(moved == .resumeIn(cwd: "/Users/you/appa-main"))
        #expect(FloatResumePlan.line(moved, command: "claude --resume 'x'") == "cd '/Users/you/appa-main' && claude --resume 'x'")
        // A folder that is gone: try where the shell is.
        let gone = FloatResumePlan.decide(transcriptFolder: "-gone", sessionCwd: "/gone", paneCwd: "/Users/you",
                                          folderExists: { _ in false })
        #expect(gone == .resume)
    }

    @Test func theTranscriptIsFoundInTheSharedProjectsFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("floatterm-tests-\(UUID().uuidString)")
        let projects = root.appendingPathComponent("projects/-tmp-work", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let lines = #"{"type":"summary"}"# + "\n" + #"{"type":"user","cwd":"/tmp/work","sessionId":"s1"}"# + "\n"
        try lines.write(to: projects.appendingPathComponent("s1.jsonl"), atomically: true, encoding: .utf8)
        let found = try #require(FloatResumePlan.locate(sessionID: "s1", projectsRoot: root.appendingPathComponent("projects")))
        #expect(found.folder == "-tmp-work")
        #expect(FloatResumePlan.sessionCwd(transcript: found.file) == "/tmp/work")
        #expect(FloatResumePlan.locate(sessionID: "s2", projectsRoot: root.appendingPathComponent("projects")) == nil)
        #expect(FloatResumePlan.plan(sessionID: "s1", paneCwd: "/tmp/work", configDirectory: root) == .resume)
        #expect(FloatResumePlan.plan(sessionID: "s2", paneCwd: "/tmp/work", configDirectory: root) == .fresh)
    }

    // Profiles link `projects` to ~/.claude/projects; a listing of the link itself fails.
    @Test func theTranscriptIsFoundThroughALinkedProjectsFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("floatterm-tests-\(UUID().uuidString)")
        let shared = root.appendingPathComponent("shared/projects/-tmp-work", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try #"{"type":"user","cwd":"/tmp/work"}"#.write(to: shared.appendingPathComponent("s1.jsonl"), atomically: true, encoding: .utf8)
        let profile = root.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: profile.appendingPathComponent("projects"),
                                                   withDestinationURL: root.appendingPathComponent("shared/projects"))
        #expect(FloatResumePlan.locate(sessionID: "s1", projectsRoot: profile.appendingPathComponent("projects"))?.folder == "-tmp-work")
        #expect(FloatResumePlan.plan(sessionID: "s1", paneCwd: "/tmp/work", configDirectory: profile) == .resume)
    }

    @Test func switchCompletedSaysHowItCameBack() {
        #expect(FloatAccountSwitcher.resumeLabel(.fresh, hadSession: true) == "fresh_no_transcript")
        #expect(FloatAccountSwitcher.resumeLabel(.fresh, hadSession: false) == "fresh")
        #expect(FloatAccountSwitcher.resumeLabel(.resumeIn(cwd: "/x"), hadSession: true) == "resumed_in_folder")
    }

    @Test func noteCallsSkipTheTaggerQueue() {
        #expect(FloatMemoryCLI.lane(for: ["note", "set", "--pane", "P"]) == .notes)
        #expect(FloatMemoryCLI.lane(for: ["flush"]) == .background)
        #expect(FloatMemoryCLI.lane(for: ["add-many"]) == .background)
    }
}
