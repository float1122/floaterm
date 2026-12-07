import CoreFoundation
import Darwin
import Foundation

// Ticket checks are heuristic. Intervening prose or punctuation can break a split opaque run.
// Away from backticks and single-token lines (including leading Markdown bullets), fragments qualify
// at 16+ characters, or at 4+ if hex-shaped or containing a digit, underscore, or hyphen.
// Private-info checks do not decode defanged or numeric IPv4 spellings or resolve arbitrary hostnames.
enum FloatJobHandoff {
    static let ticketLimit = 65_536
    private static let ticketDirectory = "handoff-tickets"

    struct Environment: Sendable {
        var home = NSHomeDirectory()
        var workRoots: [String]?
        var scrub: @Sendable (String, Bool) -> String = { FloatAPIOwnerAsk.scrub($0, compacted: $1) }
        var loadEngines: @Sendable () throws -> [FloatAltEngine.Engine] = { try FloatAltEngine.loadChecked() }
        var confirmEngines: @Sendable ([FloatAltEngine.Engine]) throws -> Void = { try FloatAltEngine.requireConfirmation($0) }
    }

    struct Request {
        let engine: String
        let folder: String
        let argv: [String]
        let verifyArgv: [String]
        let ticket: String
        let timeout: TimeInterval

        var approval: Approval {
            Approval(folder: folder, argv: FloatAltEngine.substituteArgv(argv, folder: folder), verifyArgv: verifyArgv)
        }
    }

    struct Approval {
        let folder: String
        let argv: [String]
        let verifyArgv: [String]

        func matches(_ other: Approval) -> Bool {
            folder.utf8.elementsEqual(other.folder.utf8) && FloatJobHandoff.sameArgv(argv, other.argv)
                && FloatJobHandoff.sameArgv(verifyArgv, other.verifyArgv)
        }
    }

    static func prepare(_ args: [String: Any], environment: Environment = .init()) throws -> Request {
        let name = args["engine"] as? String ?? ""
        let engine = try confirmedEngine(name, environment: environment)
        guard let raw = args["folder"] as? String, !raw.utf8.contains(0),
              let absolute = FloatPaneOpenRules.absoluteFolder(raw, home: environment.home) else {
            throw FloatClientJobs.InputError.invalid("invalid_folder")
        }
        let folder = try checkedFolder(absolute, environment: environment)
        guard let ticket = args["ticket"] as? String, !ticket.isEmpty,
              ticket.utf8.count <= ticketLimit else {
            throw FloatClientJobs.InputError.invalid("invalid_ticket")
        }
        let normalized = ticket.precomposedStringWithCompatibilityMapping
        let compacted = normalized.filter { !$0.isWhitespace }
        // Check raw runs (including UUID-shaped strings) and compacted runs across ticket formatting.
        guard FloatRedact.redact(ticket) == ticket,
              environment.scrub(ticket, false) == ticket,
              normalized.utf8.elementsEqual(ticket.utf8) || environment.scrub(normalized, false) == normalized,
              environment.scrub(compacted, true) == compacted,
              !Self.hasJoinedOpaqueSecret(normalized) else {
            throw FloatClientJobs.InputError.invalid("ticket_has_secret")
        }
        guard !FloatAPIOwnerAsk.hides(ticket) else {
            throw FloatClientJobs.InputError.invalid("invalid_ticket")
        }
        guard !containsPrivateInfo(ticket),
              normalized.utf8.elementsEqual(ticket.utf8) || !containsPrivateInfo(normalized),
              !containsPrivateInfo(compacted) else {
            throw FloatClientJobs.InputError.invalid("ticket_has_private_info")
        }
        let number = args["timeout"] as? NSNumber
        let timeout = number?.doubleValue ?? FloatClientJobs.defaultTimeout
        if args["timeout"] != nil {
            guard let number, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  timeout.isFinite, timeout > 0, timeout <= FloatClientJobs.maximumTimeout else {
                throw FloatClientJobs.InputError.invalid("timeout must be > 0 and <= 1800")
            }
        }
        _ = try renderArgv(engine.argv, folder: folder)
        _ = try renderArgv(engine.verifyArgv, folder: folder)
        return Request(engine: name, folder: folder, argv: engine.argv, verifyArgv: engine.verifyArgv,
                       ticket: ticket, timeout: timeout)
    }

    static func confirmedEngine(_ name: String, environment: Environment) throws -> (argv: [String], verifyArgv: [String]) {
        do {
            let engines = try environment.loadEngines()
            let matches = engines.filter { $0.enabled && $0.name.utf8.elementsEqual(name.utf8) }
            guard matches.count == 1, let engine = matches.first else {
                throw FloatClientJobs.InputError.invalid("unknown_engine")
            }
            guard let argv = engine.jobArgv, !argv.isEmpty else {
                throw FloatClientJobs.InputError.invalid("engine_has_no_job")
            }
            guard let verifyArgv = engine.verifyArgv, !verifyArgv.isEmpty else {
                throw FloatClientJobs.InputError.invalid("no_verifier")
            }
            try environment.confirmEngines(engines)
            return (argv, verifyArgv)
        } catch let error as FloatClientJobs.InputError {
            throw error
        } catch {
            throw FloatClientJobs.InputError.invalid((error as? FloatAltEngine.ConfigError)?.localizedDescription
                                                      ?? "alt_engine_invalid_config")
        }
    }

    static func sameArgv(_ first: [String], _ second: [String]) -> Bool {
        first.count == second.count && zip(first, second).allSatisfy { $0.0.utf8.elementsEqual($0.1.utf8) }
    }

    static func renderArgv(_ argv: [String], folder: String, ticket: String? = nil) throws -> [String] {
        do {
            let rendered = try FloatAltEngine.renderArgv(argv, folder: folder, ticket: ticket)
            // Caller-controlled substitutions may supply arguments but cannot select the executable.
            guard let executable = rendered.first, let configured = argv.first,
                  executable.utf8.elementsEqual(configured.utf8) else {
                throw FloatAltEngine.ConfigError.invalidExecutable
            }
            return rendered
        } catch let error as FloatAltEngine.ConfigError {
            throw FloatClientJobs.InputError.invalid(error.localizedDescription)
        }
    }

    static func checkedFolder(_ absolute: String, environment: Environment) throws -> String {
        guard let folder = FloatClientJobs.realPath(absolute) else {
            throw FloatClientJobs.InputError.invalid("invalid_folder")
        }
        guard folder != "/",
              FloatClientJobs.comparableComponents(folder) != FloatClientJobs.comparableComponents(environment.home) else {
            throw FloatClientJobs.InputError.invalid("folder_too_broad")
        }
        var info = stat()
        guard lstat(folder, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw FloatClientJobs.InputError.invalid("invalid_folder")
        }
        let roots = environment.workRoots ?? FloatWorkRoots.configured(home: environment.home)
        guard roots.compactMap(FloatClientJobs.realPath).contains(where: { FloatWorkRoots.isInside(folder, root: $0) }) else {
            throw FloatClientJobs.InputError.invalid("folder_not_in_work_roots")
        }
        return folder
    }

    private static let email = try! NSRegularExpression(
        pattern: #"(?i)[a-z0-9.!#$%&'*+/=?^_`{|}~-]{1,64}@[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+"#)
    private static let phone = try! NSRegularExpression(
        pattern: #"(?<![0-9])(?:01[016789]|0[2-6][0-9]?|\(0[2-6][0-9]?\))[\s.\-‐-―_/]*[0-9]{3,4}[\s.\-‐-―_/]*[0-9]{4}(?![0-9])|\+[1-9](?:[ ()-]*[0-9]){7,}"#)
    private static let ipv4 = try! NSRegularExpression(
        pattern: #"(?<![0-9.])[0-9]{1,3}(?:\.[0-9]{1,3}){3}(?![0-9]|\.[0-9])"#)
    private static let ipv6 = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_:])[0-9A-Fa-f]*:[0-9A-Fa-f:]*(?![A-Za-z0-9_:])"#)
    private static let internalHost = try! NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9_.-])(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+(?:lan|home\.arpa|localhost|local|internal)(?![a-z0-9_-]|\.[a-z0-9])"#)
    private static let opaqueToken = try! NSRegularExpression(pattern: #"[A-Za-z0-9_-]+"#)
    private static let opaqueFragment = try! NSRegularExpression(
        pattern: #"\A(?:[A-Za-z0-9_-]{16,}|[0-9A-Fa-f]{4,}|(?=[A-Za-z0-9_-]*[0-9_-])[A-Za-z0-9_-]{4,})\z"#)
    /// A canonical UUID standing alone (8-4-4-4-12 hex).
    private static let canonicalUUID = try! NSRegularExpression(
        pattern: #"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#)

    static func containsEmail(_ text: String) -> Bool {
        email.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func containsPhone(_ text: String) -> Bool {
        phone.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func containsPrivateIPv4(_ text: String) -> Bool {
        ipv4.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains { match in
            guard let range = Range(match.range, in: text) else { return false }
            let octets = text[range].split(separator: ".").compactMap { UInt8($0) }
            guard octets.count == 4 else { return false }
            switch (octets[0], octets[1]) {
            case (10, _), (172, 16...31), (192, 168), (127, _), (169, 254), (0, _),
                  (100, 64...127): return true
            default: return false
            }
        }
    }

    static func containsPrivateIPv6(_ text: String) -> Bool {
        ipv6.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains { match in
            guard let range = Range(match.range, in: text) else { return false }
            let raw = String(text[range])
            if raw == "::1" { return true }
            var address = in6_addr()
            guard inet_pton(AF_INET6, raw, &address) == 1,
                  let first = UInt16(raw.prefix(while: { $0 != ":" }), radix: 16) else { return false }
            switch first {
            case 0xfc00...0xfdff: return true   // unique local fc00::/7
            case 0xfe80...0xfebf: return true   // link-local fe80::/10
            default: break
            }
            return false
        }
    }

    static func containsInternalHost(_ text: String) -> Bool {
        internalHost.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func containsPrivateInfo(_ text: String) -> Bool {
        containsEmail(text) || containsPhone(text) || containsPrivateIPv4(text) || containsPrivateIPv6(text)
            || containsInternalHost(text)
    }

    /// Joins opaque fragments across whitespace, bullets and backticks before checking the run length.
    static func hasJoinedOpaqueSecret(_ text: String) -> Bool {
        var run = ""
        func finish() -> Bool {
            guard run.utf8.count >= 32 else { return false }
            return canonicalUUID.firstMatch(in: run, range: NSRange(run.startIndex..., in: run)) == nil
        }
        for line in text.split(whereSeparator: { $0.isNewline }) {
            var trimmed = line.drop(while: { $0.isWhitespace })
            if let bullet = trimmed.first, bullet == "-" || bullet == "*",
               trimmed.dropFirst().first?.isWhitespace == true {
                trimmed = trimmed.dropFirst()
            }
            let content = String(trimmed)
            let matches = opaqueToken.matches(in: content, range: NSRange(content.startIndex..., in: content))
            var end = content.startIndex
            for match in matches {
                guard let range = Range(match.range, in: content) else { continue }
                let token = String(content[range])
                let gap = content[end..<range.lowerBound]
                let tail = content[range.upperBound...]
                let standalone = matches.count == 1 && gap.allSatisfy(opaqueSeparator)
                    && tail.allSatisfy(opaqueSeparator)
                let marked = gap.last == "`" || tail.first == "`"
                let fragment = opaqueFragment.firstMatch(in: token, range: NSRange(token.startIndex..., in: token)) != nil
                let isUUID = token.utf8.count == 36
                    && canonicalUUID.firstMatch(in: token, range: NSRange(token.startIndex..., in: token)) != nil
                let joins = !isUUID && (standalone || marked || fragment)
                if !gap.allSatisfy(opaqueSeparator) || !joins {
                    if finish() { return true }
                    run = ""
                }
                if joins { run += token }
                end = range.upperBound
            }
            if !content[end...].allSatisfy(opaqueSeparator) {
                if finish() { return true }
                run = ""
            }
        }
        return finish()
    }

    private static func opaqueSeparator(_ character: Character) -> Bool {
        character.isWhitespace || character == "`"
    }

    static func ticketDirectory(support: URL) -> URL {
        support.appendingPathComponent(ticketDirectory, isDirectory: true)
    }

    static func ticketPath(support: URL, id: String) -> String {
        ticketDirectory(support: support).appendingPathComponent(id + ".md").path
    }

    /// Holds the original directory and locked file open until the job releases its ticket.
    final class Ticket {
        private let directory: Int32
        private let fd: Int32
        private let name: String
        private let path: String

        fileprivate init(directory: Int32, fd: Int32, name: String, path: String) {
            self.directory = directory
            self.fd = fd
            self.name = name
            self.path = path
        }

        deinit {
            var original = stat(), entry = stat(), current = stat()
            if fstat(fd, &original) == 0, fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
               entry.st_dev == original.st_dev, entry.st_ino == original.st_ino,
               lstat(path, &current) == 0, current.st_dev == original.st_dev, current.st_ino == original.st_ino {
                _ = unlinkat(directory, name, 0)
            }
            close(fd)
            close(directory)
        }
    }

    static func writeTicket(_ ticket: Data, support: URL, id: String) throws -> Ticket {
        guard FloatClientJobLog.validID(id) else { throw FloatClientJobs.InputError.invalid("ticket_write_failed") }
        do {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        } catch {
            throw FloatClientJobs.InputError.invalid("unsafe_ticket_dir")
        }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = open(support.path, flags)
        guard parent >= 0 else { throw FloatClientJobs.InputError.invalid("unsafe_ticket_dir") }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == getuid() else {
            throw FloatClientJobs.InputError.invalid("unsafe_ticket_dir")
        }
        guard mkdirat(parent, ticketDirectory, 0o700) == 0 || errno == EEXIST else {
            throw FloatClientJobs.InputError.invalid("unsafe_ticket_dir")
        }
        let directory = openat(parent, ticketDirectory, flags)
        guard directory >= 0 else { throw FloatClientJobs.InputError.invalid("unsafe_ticket_dir") }
        guard fstat(directory, &info) == 0, info.st_uid == getuid(), fchmod(directory, 0o700) == 0 else {
            close(directory)
            throw FloatClientJobs.InputError.invalid("unsafe_ticket_dir")
        }
        let name = id + ".md"
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            close(directory)
            throw FloatClientJobs.InputError.invalid("ticket_write_failed")
        }
        let file = Ticket(directory: directory, fd: fd, name: name, path: ticketPath(support: support, id: id))
        do {
            guard flock(fd, LOCK_EX) == 0, fchmod(fd, 0o600) == 0 else {
                throw FloatClientJobs.InputError.invalid("ticket_write_failed")
            }
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: ticket)
            return file
        } catch {
            throw FloatClientJobs.InputError.invalid("ticket_write_failed")
        }
    }
}
