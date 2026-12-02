import Foundation

/// Made-up panes for previews and screenshots (`-FakeData YES`). No network, no keys.
enum FakeData {
    static let mac = PairedMac(host: "mac.example-tailnet.ts.net", port: 47_822, name: "Work Mac", device: "0123456789abcdef",
                               macKx: "", expiresAt: "2027-03-01T00:00:00Z")

    static let panes: [RemotePane] = [
        RemotePane(id: "A1", title: "controller", sessionName: "controller", role: "controller", state: "working", isController: true,
                   busy: true, profileName: "Account 1", remaining5h: 64, tail: """
                   ⏺ Reading 3 files…
                   ⏺ Plan: split the parser, then add tests
                     ⎿ 2 subagents running
                   ✻ Working… (42s · esc to interrupt)
                   """),
        RemotePane(id: "B2", title: "build", sessionName: "build", role: "worker", state: "idle", isController: false,
                   profileName: "Account 2", remaining5h: 88, tail: """
                   $ make test
                   ok   parser        0.41s
                   ok   server        1.12s
                   PASS (37 tests)
                   $
                   """),
        RemotePane(id: "C3", title: "docs", sessionName: "docs", role: "worker", state: "permission", isController: false,
                   profileName: "Account 1", remaining5h: 64, tail: """
                   Edit file docs/guide.md
                   Do you want to make this edit?
                   ❯ 1. Yes
                     2. No, and tell Claude what to do
                   """),
        RemotePane(id: "D4", title: "deploy", sessionName: "deploy", role: nil, state: "done", isController: false,
                   profileName: "Account 3", remaining5h: 12, tail: """
                   $ export API_TOKEN=‹가림›
                   uploading build 214… done
                   health check: 200 OK
                   """),
    ]

    static func text(for pane: String) -> RemotePaneText? {
        guard let row = panes.first(where: { $0.id == pane }) else { return nil }
        let body = (1...18).map { "  line \($0) of earlier output" }.joined(separator: "\n") + "\n" + (row.tail ?? "")
        return RemotePaneText(pane: pane, hash: "0000000000000000", text: body, redacted: body.components(separatedBy: "‹가림›").count - 1,
                              truncated: false)
    }
}
