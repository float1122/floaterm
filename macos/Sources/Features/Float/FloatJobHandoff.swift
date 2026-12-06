import CoreFoundation
import Darwin
import Foundation

enum FloatJobHandoff {
    static let ticketLimit = 65_536
    private static let ticketDirectory = ".float-tickets"

    struct Environment: Sendable {
        var home = NSHomeDirectory()
        var loadEngines: @Sendable () throws -> [FloatAltEngine.Engine] = { try FloatAltEngine.loadChecked() }
        var confirmEngines: @Sendable ([FloatAltEngine.Engine]) throws -> Void = { try FloatAltEngine.requireConfirmation($0) }
    }

    struct Request {
        let engine: String
        let folder: String
        let argv: [String]
        let verifyArgv: [String]?
        let ticket: String
        let timeout: TimeInterval

        var approval: Approval {
            Approval(folder: folder, argv: FloatAltEngine.substituteArgv(argv, folder: folder), verifyArgv: verifyArgv)
        }
    }

    struct Approval {
        let folder: String
        let argv: [String]
        let verifyArgv: [String]?

        func matches(_ other: Approval) -> Bool {
            folder.utf8.elementsEqual(other.folder.utf8) && FloatJobHandoff.sameArgv(argv, other.argv)
                && FloatJobHandoff.sameOptionalArgv(verifyArgv, other.verifyArgv)
        }
    }

    static func prepare(_ args: [String: Any], environment: Environment = .init()) throws -> Request {
        let name = args["engine"] as? String ?? ""
        let engine = try confirmedEngine(name, environment: environment)
        guard let raw = args["folder"] as? String, !raw.utf8.contains(0),
              let absolute = FloatPaneOpenRules.absoluteFolder(raw, home: environment.home),
              let folder = ownedFolder(absolute) else {
            throw FloatClientJobs.InputError.invalid("invalid_folder")
        }
        guard let ticket = args["ticket"] as? String, !ticket.isEmpty,
              ticket.utf8.count <= ticketLimit else {
            throw FloatClientJobs.InputError.invalid("invalid_ticket")
        }
        guard FloatRedact.redact(ticket) == ticket else {
            throw FloatClientJobs.InputError.invalid("ticket_has_secret")
        }
        guard !FloatAPIOwnerAsk.hides(ticket) else {
            throw FloatClientJobs.InputError.invalid("invalid_ticket")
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
        if let verifyArgv = engine.verifyArgv { _ = try renderArgv(verifyArgv, folder: folder) }
        return Request(engine: name, folder: folder, argv: engine.argv, verifyArgv: engine.verifyArgv,
                       ticket: ticket, timeout: timeout)
    }

    static func confirmedEngine(_ name: String, environment: Environment) throws -> (argv: [String], verifyArgv: [String]?) {
        do {
            let engines = try environment.loadEngines()
            let matches = engines.filter { $0.enabled && $0.name.utf8.elementsEqual(name.utf8) }
            guard matches.count == 1, let engine = matches.first else {
                throw FloatClientJobs.InputError.invalid("unknown_engine")
            }
            guard let argv = engine.jobArgv, !argv.isEmpty else {
                throw FloatClientJobs.InputError.invalid("engine_has_no_job")
            }
            try environment.confirmEngines(engines)
            return (argv, engine.verifyArgv)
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

    static func sameOptionalArgv(_ first: [String]?, _ second: [String]?) -> Bool {
        guard let first, let second else { return first == nil && second == nil }
        return sameArgv(first, second)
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

    static func ownedFolder(_ absolute: String) -> String? {
        guard let folder = FloatClientJobs.realPath(absolute) else { return nil }
        var info = stat()
        guard lstat(folder, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else { return nil }
        return folder
    }

    static func ticketPath(folder: String, id: String) -> String {
        (folder == "/" ? "" : folder) + "/" + ticketDirectory + "/" + id + ".md"
    }

    static func writeTicket(_ ticket: Data, folder: String, id: String) throws {
        guard FloatClientJobLog.validID(id) else { throw FloatClientJobs.InputError.invalid("ticket_write_failed") }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = open(folder, flags)
        guard parent >= 0 else { throw FloatClientJobs.InputError.invalid("invalid_folder") }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == getuid() else {
            throw FloatClientJobs.InputError.invalid("invalid_folder")
        }
        let created = mkdirat(parent, ticketDirectory, 0o700) == 0
        guard created || errno == EEXIST else { throw FloatClientJobs.InputError.invalid("unsafe_ticket_dir") }
        let directory = openat(parent, ticketDirectory, flags)
        guard directory >= 0 else { throw FloatClientJobs.InputError.invalid("unsafe_ticket_dir") }
        defer { close(directory) }
        guard fstat(directory, &info) == 0, info.st_uid == getuid(),
              !created || fchmod(directory, 0o700) == 0 else {
            throw FloatClientJobs.InputError.invalid("unsafe_ticket_dir")
        }
        let fd = openat(directory, id + ".md", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw FloatClientJobs.InputError.invalid("ticket_write_failed") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            guard fchmod(fd, 0o600) == 0 else { throw FloatClientJobs.InputError.invalid("ticket_write_failed") }
            try handle.write(contentsOf: ticket)
            try handle.close()
        } catch {
            throw FloatClientJobs.InputError.invalid("ticket_write_failed")
        }
    }
}
