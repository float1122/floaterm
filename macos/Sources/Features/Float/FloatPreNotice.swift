import Foundation
import OSLog

/// A tidy-up notice before a pane is cut off by an app update restart. Each pane hears about each
/// event once, `lead` ahead (15 minutes). The text goes to `<usage>/<paneID>.notice`;
/// the hook bridge hands it to the session at its next tool call or prompt (FloatClaudeBridge), and a pane sitting
/// idle gets it typed in. Pure rules here, unit-tested; `deliver` touches files and panes.
enum FloatPreNotice {
    enum Kind: String {
        case update
        case altEngine
    }

    /// Keys kept per pane, so one event is never announced twice.
    static let keptKeys = 20

    private static let logger = Logger(subsystem: "do.float.term", category: "prenotice")

    static let lead: TimeInterval = 15 * 60

    static func hhmm(_ date: Date, timeZone: TimeZone = .current) -> String {
        let format = DateFormatter()
        format.dateFormat = "HH:mm"
        format.timeZone = timeZone
        return format.string(from: date)
    }

    /// Within `lead` of `at` (or past it).
    static func isDue(at: Date, now: Date, lead: TimeInterval = lead) -> Bool {
        at.timeIntervalSince(now) <= lead
    }

    static func text(_ kind: Kind, at: Date, name: String, why: String? = nil, timeZone: TimeZone = .current) -> String {
        if kind == .altEngine {
            return sanitized("Tokens low (\(why ?? "0")% left, no other account has room). Ask the owner/controller whether to continue this work with \(name). How: call alt_engine_info.")
        }
        let when = hhmm(at, timeZone: timeZone)
        let what = "Floaterm restarts at \(when) for an update (세션 재시작)."
        return sanitized("[Floaterm] \(what) Commit current work and write 남은 단계 into note_set(slot=task).")
    }

    /// One line the hook can put inside a JSON string as is: no quotes, backslashes or control characters.
    static func sanitized(_ text: String) -> String {
        String(String.UnicodeScalarView(FloatInvisibleScalars.withPrevious(text).compactMap { previous, scalar in
            if scalar == "\"" { return "'" }
            if scalar == "\\" { return "/" }
            return FloatNudgeGate.isUnsafe(scalar, after: previous) ? nil : scalar
        }))
    }

    /// The notice file: "<epoch> <kind>\n<text>\n".
    static func fileText(seq: Int, kind: Kind, text: String) -> String {
        "\(seq) \(kind.rawValue)\n\(text)\n"
    }

    /// Writes the notice unless `key` was announced to this pane before. Returns whether it is new.
    @discardableResult
    /// `typeIfIdle` false: only the hook hands it over (next tool call or prompt), so an idle pane is not woken for it.
    /// `yieldToUnseen`: keep a notice the pane has not heard yet (a move or restart) instead of replacing it.
    static func deliver(paneID: String, kind: Kind, key: String, text: String, now: Date = Date(),
                        usageDirectory: URL = FloatPaths.usageDirectory, typeIfIdle: Bool = true,
                        yieldToUnseen: Bool = false) -> Bool {
        if let reason = FloatClientAdapters.readinessRefusal(for: FloatControllerTools.surface(paneID)?.floatLaunch?.client) {
            logger.notice("notice refused pane=\(paneID, privacy: .public) reason=\(reason, privacy: .public)")
            return false
        }
        let base = usageDirectory.appendingPathComponent("\(paneID).notice")
        let keysURL = base.appendingPathExtension("keys")
        let keys = ((try? String(contentsOf: keysURL, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        guard !keys.contains(key) else { return false }
        if yieldToUnseen, hasUnseen(base: base, now: now) { return false }
        let seq = Int(now.timeIntervalSince1970)
        var typed = false
        do {
            try FileManager.default.createDirectory(at: usageDirectory, withIntermediateDirectories: true)
            try Data((Array(keys.suffix(keptKeys - 1)) + [key]).joined(separator: "\n").utf8).write(to: keysURL, options: .atomic)
            // An idle pane hears it now; the hook then skips the same notice (seen).
            if typeIfIdle, FloatControllerTools.surface(paneID) != nil, FloatControllerTools.liveNudgeRefusal(paneID: paneID) == nil {
                try Data(String(seq).utf8).write(to: base.appendingPathExtension("seen"), options: .atomic)
                typed = true
            }
            try Data(fileText(seq: seq, kind: kind, text: text).utf8).write(to: base, options: .atomic)
            if typed, let pane = FloatControllerTools.surface(paneID) { FloatControllerTools.typeAndSubmit(text, to: pane) }
        } catch {
            logger.error("notice write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        if kind == .update {
            FloatEvents.record("pre_restart_notice", paneID: paneID, fields: [
                "kind": kind.rawValue, "key": key, "delivery": typed ? "typed" : "hook",
            ], now: now)
        }
        return true
    }

    /// A notice written within the hour that the pane has not been handed yet (the hook's own rule).
    static func hasUnseen(base: URL, now: Date) -> Bool {
        guard let text = try? String(contentsOf: base, encoding: .utf8),
              let seq = text.split(separator: " ").first.flatMap({ Int($0) }) else { return false }
        let seen = (try? String(contentsOf: base.appendingPathExtension("seen"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return seen != String(seq) && now.timeIntervalSince1970 - Double(seq) < 3600
    }
}
