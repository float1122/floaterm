// floatterm-reply-sign: signs one owner reply for FloatTerm and appends it to the reply inbox.
//
// A messenger bridge (any language) pipes each owner reply here as one JSON object on stdin:
//   {"message_id": 21, "reply_to": 20, "text": "1", ...}
// The record is appended to the inbox as one line with "mac" added (protocol floaterm-reply-v1,
// see FloatOwnerReplyCore). Other fields are kept. The key is read from the login Keychain item
// FloatTerm created; this tool never creates it, never prints it, and refuses it when the item's
// access list is open or trusts programs other than FloatTerm and the relays listed in
// ~/.config/floaterm/owner-reply-relays (this binary must be listed there itself).
//
// Usage: floatterm-reply-sign [--inbox PATH] [--app PATH] [--check]
//   --inbox PATH  inbox to append to (default ~/.claude/channels/floaterm/inbox.jsonl)
//   --app PATH    FloatTerm.app whose key this is (default: the app bundle containing this binary)
//   --check       only check that the key is readable and trusted; writes nothing
//   --service S   Keychain service (tests only; default do.float.term.owner-reply)
// Exit: 0 ok, 2 bad input/usage, 3 no key / unreadable, 4 access list or relay list refused,
//       5 inbox unsafe or not writable. Errors go to stderr; stdout prints nothing but "ok".
import Foundation

struct Options {
    var inbox = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/channels/floaterm/inbox.jsonl")
    var app: String?
    var service = FloatKeychainReplyKeyStore.defaultService
    var check = false
}

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data("floatterm-reply-sign: \(message)\n".utf8))
    exit(code)
}

func parseOptions(_ args: [String]) -> Options {
    var options = Options()
    var rest = args[...]
    func value(_ flag: String) -> String {
        guard let next = rest.popFirst(), !next.isEmpty else { fail("\(flag) needs a value", code: 2) }
        return next
    }
    while let arg = rest.popFirst() {
        switch arg {
        case "--inbox": options.inbox = URL(fileURLWithPath: value(arg))
        case "--app": options.app = FloatOwnerReplyCore.standardized(value(arg))
        case "--service": options.service = value(arg)
        case "--check": options.check = true
        case "-h", "--help":
            print("usage: floatterm-reply-sign [--inbox PATH] [--app PATH] [--check] < reply.json")
            exit(0)
        default: fail("unknown option \(arg)", code: 2)
        }
    }
    guard options.inbox.path.hasPrefix("/") else { fail("--inbox must be an absolute path", code: 2) }
    return options
}

/// This binary's real path (symlinks resolved), as the Keychain access list names it.
func selfPath() -> String {
    // realpath, not resolvingSymlinksInPath: the latter turns /private/tmp into /tmp.
    guard let url = Bundle.main.executableURL, let real = realpath(url.path, nil) else {
        fail("cannot tell this program's own path", code: 4)
    }
    defer { free(real) }
    return String(cString: real)
}

/// The identities FloatTerm may have in the access list: its bundle and its main executable.
func appIdentities(app: String?, selfPath: String) -> [String] {
    let bundle: String
    if let app {
        bundle = app
    } else if let range = selfPath.range(of: ".app/Contents/MacOS/") {
        bundle = String(selfPath[..<range.lowerBound]) + ".app"
    } else {
        fail("not inside FloatTerm.app; pass --app /path/to/FloatTerm.app", code: 2)
    }
    var paths = [bundle]
    if let executable = Bundle(path: bundle)?.executablePath { paths.append(executable) }
    return paths.compactMap { FloatOwnerReplyCore.trustedIdentity(path: $0) }
}

func readStdin() -> Data {
    var data = Data()
    while let chunk = try? FileHandle.standardInput.read(upToCount: 65536), !chunk.isEmpty {
        data.append(chunk)
        if data.count > FloatOwnerReplySigner.maxInputBytes { fail("input is too large", code: 2) }
    }
    return data
}

let options = parseOptions(Array(CommandLine.arguments.dropFirst()))
let me = selfPath()
let apps = appIdentities(app: options.app, selfPath: me)
guard !apps.isEmpty else { fail("cannot read FloatTerm's Keychain identity", code: 4) }
let relaysFile = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(FloatOwnerReplyCore.relaysListFile)
let relays = FloatOwnerReplyCore.privateListText(relaysFile).map(FloatOwnerReplyCore.relays(fromList:)) ?? []
do {
    // Check the record first so bad input never touches the Keychain.
    let record = options.check ? nil : try FloatOwnerReplySigner.record(from: readStdin())
    let store = FloatKeychainReplyKeyStore(service: options.service)
    let key = try FloatOwnerReplySigner.trustedKey(store: store, appIdentities: apps, relays: relays, selfPath: me)
    guard let record else {
        print("ok")
        exit(0)
    }
    let line = try FloatOwnerReplySigner.signedLine(record, key: key)
    try FloatOwnerReplySigner.append(line, to: options.inbox)
    print("ok")
} catch let failure as FloatOwnerReplySigner.Failure {
    fail(failure.message, code: failure.exitCode)
} catch {
    fail("unexpected error", code: 5)
}
