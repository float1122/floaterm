import AppKit
import Foundation

/// Owner-hand requests shown as cards on the paired phone (MOBILE-PROTOCOL.md §10.9): a sign-in code,
/// a CAPTCHA reading, an approval, a confirmation or a permission prompt. Each is the same question the
/// in-app sheet asks (FloatOwnerQuestion); the first answer from any channel wins and closes the rest.
/// The answer value (a code) is handed to the waiting question only: never logged or recorded.
final class FloatMobileAsks {
    static let shared = FloatMobileAsks()
    static let maxCode = 200
    static let maxImageBytes = 120 * 1024

    enum Kind: String, CaseIterable {
        case code, captcha, approve, confirm, prompt
    }

    /// What the phone shows. `choices` are buttons (index = answer); `takesCode` adds a text field.
    struct Spec {
        var kind: Kind
        var title: String
        var detail: String
        var choices: [String]
        var takesCode: Bool
        /// JPEG, at most `maxImageBytes`.
        var image: Data?
        /// Answer for each choice; nil entries mean `.button(index)`.
        var choiceAnswers: [FloatOwnerQuestion.Answer?] = []

        /// Mobile-only floor checks; owner UI answers never pass through this callback.
        var mobileRefusal: ((FloatOwnerQuestion.Answer) -> String?)? = nil

        /// The sheet answer for a phone reply, or nil when the reply does not fit this card. Pure.
        func answer(for reply: Reply) -> FloatOwnerQuestion.Answer? {
            switch reply {
            case .code(let text):
                guard takesCode else { return nil }
                return .typed(text)
            case .choice(let index):
                guard choices.indices.contains(index) else { return nil }
                if choiceAnswers.indices.contains(index), let mapped = choiceAnswers[index] { return mapped }
                return .button(index)
            case .cancel:
                return .dismissed
            }
        }
    }

    enum Reply: Equatable {
        case code(String)
        case choice(Int)
        case cancel

        /// Parses an answer body: `{"code":"…"}`, `{"choice":0}` or `{"cancel":true}` (exactly one).
        static func parse(_ body: [String: Any]) -> Reply? {
            guard body.count == 1 else { return nil }
            if let code = body["code"] as? String {
                let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.count <= maxCode,
                      !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
                return .code(trimmed)
            }
            if let number = body["choice"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
               number.doubleValue == Double(number.intValue), (0..<16).contains(number.intValue) {
                return .choice(number.intValue)
            }
            if let flag = body["cancel"] as? Bool, flag { return .cancel }
            return nil
        }

        /// What may be recorded about a reply: its kind and size only.
        var recordFields: [String: Any] {
            switch self {
            case .code(let text): return ["answer": "code", "codeLength": text.count]
            case .choice(let index): return ["answer": "choice", "choice": index]
            case .cancel: return ["answer": "cancel"]
            }
        }
    }

    private struct Open {
        var id: String
        var paneID: String
        var sessionName: String
        var spec: Spec
        var createdAt: Date
        var expiresAt: Date
        var deliver: (FloatOwnerQuestion.Answer) -> Void
    }

    /// Where answers are delivered: the main thread (FloatOwnerQuestion is main-thread only). Tests run them inline.
    var schedule: (@escaping () -> Void) -> Void = { block in
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }
    private let lock = NSLock()
    private var open: [String: Open] = [:]
    private var counter = 0
    /// Bumps on every add and close: the `asks` WebSocket topic sends a new list when it changes.
    private(set) var revision = 0

    /// Adds a card; returns its id. `deliver` runs on the main thread with the sheet answer.
    func add(_ spec: Spec, paneID: String, sessionName: String, now: Date = Date(), timeout: TimeInterval,
             deliver: @escaping (FloatOwnerQuestion.Answer) -> Void) -> String {
        lock.lock()
        defer { lock.unlock() }
        counter += 1
        revision += 1
        let id = "k\(counter)"
        open[id] = Open(id: id, paneID: paneID, sessionName: sessionName, spec: spec, createdAt: now,
                        expiresAt: now.addingTimeInterval(timeout), deliver: deliver)
        return id
    }

    func remove(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        if open.removeValue(forKey: id) != nil { revision += 1 }
    }

    var currentRevision: Int {
        lock.lock()
        defer { lock.unlock() }
        return revision
    }

    /// Open cards, oldest first. Images are included while the list stays under `imageBudget` bytes.
    func list(now: Date = Date(), imageBudget: Int = 160 * 1024) -> [[String: Any]] {
        lock.lock()
        let items = open.values.filter { $0.expiresAt > now }.sorted { $0.createdAt < $1.createdAt }
        lock.unlock()
        var budget = imageBudget
        return items.map { item in
            var out: [String: Any] = ["id": item.id, "kind": item.spec.kind.rawValue, "paneID": item.paneID,
                                      "sessionName": item.sessionName, "title": item.spec.title, "detail": item.spec.detail,
                                      "choices": item.spec.choices, "takesCode": item.spec.takesCode,
                                      "createdAt": FloatMobileProtocol.timestamp(item.createdAt),
                                      "expiresAt": FloatMobileProtocol.timestamp(item.expiresAt)]
            if let image = item.spec.image {
                let encoded = image.base64EncodedString()
                if encoded.utf8.count <= budget {
                    out["image"] = encoded
                    budget -= encoded.utf8.count
                } else {
                    out["image"] = NSNull()
                    out["imageOmitted"] = true
                }
            }
            return out
        }
    }

    enum AnswerResult: Equatable {
        case delivered(kind: Kind)
        case notFound
        case invalid
        case forbidden(String)
    }

    /// First answer wins: the card is taken out before delivery, so a second answer is `notFound`.
    func answer(_ id: String, _ reply: Reply, now: Date = Date()) -> AnswerResult {
        lock.lock()
        guard let item = open[id], item.expiresAt > now else {
            lock.unlock()
            return .notFound
        }
        // Prompt validation and immediate delivery share the main-thread turn, like prompt-answer.
        if item.spec.mobileRefusal != nil, !Thread.isMainThread {
            lock.unlock()
            return DispatchQueue.main.sync { self.answer(id, reply, now: now) }
        }
        guard let answer = item.spec.answer(for: reply) else {
            lock.unlock()
            return .invalid
        }
        // Permission state is main-thread owned. Never wait for main with the asks lock held.
        lock.unlock()
        if let reason = item.spec.mobileRefusal?(answer) { return .forbidden(reason) }
        lock.lock()
        guard open[id] != nil else { lock.unlock(); return .notFound }
        open[id] = nil
        revision += 1
        lock.unlock()
        schedule { item.deliver(answer) }
        return .delivered(kind: item.spec.kind)
    }

    /// A small JPEG of a screenshot for the phone card (longest side 900 px, shrinking until it fits).
    static func jpeg(_ png: Data) -> Data? {
        guard let source = NSBitmapImageRep(data: png) else { return nil }
        var side: CGFloat = 900
        while side >= 200 {
            let scale = min(1, side / CGFloat(max(source.pixelsWide, source.pixelsHigh, 1)))
            let width = max(1, Int(CGFloat(source.pixelsWide) * scale)), height = max(1, Int(CGFloat(source.pixelsHigh) * scale))
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                             bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            source.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
            NSGraphicsContext.restoreGraphicsState()
            if let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.6]), data.count <= maxImageBytes {
                return data
            }
            side -= 200
        }
        return nil
    }
}
