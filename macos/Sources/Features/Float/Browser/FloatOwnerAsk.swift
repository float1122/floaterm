import AppKit
import OSLog

/// Asks the owner about what is on the page (e.g. a CAPTCHA): shows a screenshot with a pixel grid
/// in an in-app sheet and, when the owner bot is connected, sends it to the owner on Telegram too
/// (FloatOwnerQuestion; the first answer wins). Nothing here solves a challenge; the pane's Claude
/// acts on the owner's answer with browser_click_at / browser_drag.
enum FloatOwnerAsk {
    private static let logger = Logger(subsystem: "do.float.term", category: "owner-ask")

    /// Screenshot pixels between grid lines.
    static let gridStep = 100
    static let defaultReplyTimeout: TimeInterval = 120
    static let maxReplyTimeout: TimeInterval = 600
    /// How long a page question stays open for the owner.
    static let questionLifetime: TimeInterval = 30 * 60

    /// The open question per pane and, once it came, the owner's answer.
    final class Question {
        var handle: FloatOwnerQuestion.Handle?
        var answer: String?
    }

    private(set) static var questions: [String: Question] = [:]
    /// Owner text that is not the open question's answer but must not be lost: an answer nobody
    /// read before a newer question replaced it, or text typed into a sheet that closed unsent.
    /// browser_owner_reply hands it over (and then forgets it).
    private(set) static var lateNotes: [String: [String]] = [:]
    static let maxLateNotes = 10

    static func addLateNote(paneID: String, _ text: String) {
        lateNotes[paneID, default: []].append(text)
        if let notes = lateNotes[paneID], notes.count > maxLateNotes { lateNotes[paneID] = Array(notes.suffix(maxLateNotes)) }
    }

    /// Opens a new question for the pane. The old one is closed; an answer it got that nobody read
    /// is kept as a late note instead of being dropped.
    @discardableResult
    static func open(paneID: String) -> Question {
        if let old = questions[paneID] {
            if let unread = old.answer {
                addLateNote(paneID: paneID, "이전 질문의 답: " + unread)
                FloatEvents.record("owner_answer_kept", paneID: paneID, fields: ["reason": "replaced"])
            }
            old.handle?.cancel()
        }
        let open = Question()
        questions[paneID] = open
        return open
    }

    /// The reply text with any late notes after it; the notes are handed over once. Pure apart
    /// from taking the notes.
    static func withLateNotes(_ answer: String?, paneID: String) -> String? {
        let notes = lateNotes.removeValue(forKey: paneID) ?? []
        return joined(answer, notes: notes)
    }

    /// Pure: the answer, then each late note on its own line.
    static func joined(_ answer: String?, notes: [String]) -> String? {
        guard !notes.isEmpty else { return answer }
        let late = notes.map { "- " + $0 }.joined(separator: "\n")
        guard let answer else { return "늦게 온 오너 메모:\n" + late }
        return answer + "\n\n늦게 온 오너 메모:\n" + late
    }

    /// Tests only: forget every question and note.
    static func resetForTesting() {
        questions = [:]
        lateNotes = [:]
    }

    // MARK: Pure parts (tested)

    /// What the owner's answer becomes for the pane. A skipped sheet or an empty field says so.
    static func answerText(_ answer: FloatOwnerQuestion.Answer) -> String {
        switch answer {
        case .bot(let text), .link(let text): return text
        case .typed(let text): return text.isEmpty ? "(오너가 답을 비워서 보냈어)" : String(text.prefix(FloatOwnerBotFilter.maxReplyLength))
        case .button, .dismissed: return "(오너가 모르겠다고 했어. 사용자에게 넘겨)"
        }
    }

    static func caption(question: String, host: String?) -> String {
        """
        [Floaterm 브라우저] \(host ?? "페이지")
        \(question)
        이 사진에 답장으로 알려 줘. 격자 숫자는 픽셀 좌표야 (예: "x 350 y 420 클릭", "1, 4, 7번 타일").
        """
    }

    /// Draws a labeled grid every `step` pixels over a screenshot.
    static func gridded(_ source: NSBitmapImageRep, step: Int = gridStep) -> NSBitmapImageRep? {
        let width = source.pixelsWide, height = source.pixelsHigh
        guard width > 0, height > 0, step > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        source.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        let line = NSColor.systemRed.withAlphaComponent(0.55)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 18),
            .foregroundColor: NSColor.white,
            .backgroundColor: NSColor.systemRed.withAlphaComponent(0.8),
        ]
        // Cocoa draws bottom-up; labels count pixels from the top-left like the tools do.
        for x in stride(from: step, to: width, by: step) {
            line.setFill()
            NSRect(x: x, y: 0, width: 1, height: height).fill()
            NSString(string: "\(x)").draw(at: NSPoint(x: x + 2, y: height - 22), withAttributes: attributes)
        }
        for y in stride(from: step, to: height, by: step) {
            line.setFill()
            NSRect(x: 0, y: height - y, width: width, height: 1).fill()
            NSString(string: "\(y)").draw(at: NSPoint(x: 2, y: height - y + 2), withAttributes: attributes)
        }
        context.flushGraphics()
        return rep
    }

    // MARK: Asking

    /// Saves the gridded screenshot and asks the owner. Completes with the image path and the tool
    /// text once the question is out (or fails when nothing could ask).
    /// How a paired phone shows the question (browser_ask_owner `kind`).
    enum MobileKind: String {
        case captcha, code, approve
    }

    /// The phone card for a page question. Pure apart from the JPEG.
    static func mobileSpec(kind: MobileKind, question: String, host: String?, png: Data) -> FloatMobileAsks.Spec {
        let title = (host ?? "페이지")
        switch kind {
        case .captcha:
            return .init(kind: .captcha, title: "캡챠 / CAPTCHA: " + title, detail: question, choices: ["모르겠어 / Skip"],
                         takesCode: true, image: FloatMobileAsks.jpeg(png), choiceAnswers: [.button(1)])
        case .code:
            return .init(kind: .code, title: "인증 코드 / Sign-in code: " + title, detail: question, choices: ["모르겠어 / Skip"],
                         takesCode: true, image: FloatMobileAsks.jpeg(png), choiceAnswers: [.button(1)])
        case .approve:
            return .init(kind: .approve, title: "승인 필요 / Approval: " + title, detail: question,
                         choices: ["완료했어 / Done", "못 했어 / Couldn't"], takesCode: false, image: FloatMobileAsks.jpeg(png),
                         choiceAnswers: [.typed("완료했어 (폰에서 승인 끝) / Done on the phone"), .button(1)])
        }
    }

    static func ask(paneID: String, question: String, host: String?, screenshot: NSBitmapImageRep, kind: MobileKind = .captcha,
                    completion: @escaping (Result<(path: String, text: String), FloatBrowserControl.ControlError>) -> Void) {
        guard let grid = gridded(screenshot), let png = grid.representation(using: .png, properties: [:]) else {
            return completion(.failure(.init(message: "격자 그림을 만들지 못했어")))
        }
        let dir = FloatPaths.supportDirectory.appendingPathComponent("screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("ask-\(Int(Date().timeIntervalSince1970 * 1000)).png")
        do { try png.write(to: url) } catch {
            return completion(.failure(.init(message: "그림 저장 실패: \(error.localizedDescription)")))
        }
        let open = open(paneID: paneID)
        let inApp = FloatOwnerQuestion.InApp(
            title: "오너 질문 / Question: \(host ?? "페이지")",
            message: question + "\n\n격자 숫자는 픽셀 좌표야. 아래 칸에 답을 적어 줘. / Grid numbers are pixels; type your answer below.",
            buttons: ["보내기 / Send", "모르겠어 / Skip"],
            image: NSImage(data: png), textField: true)
        let width = grid.pixelsWide, height = grid.pixelsHigh
        open.handle = FloatOwnerQuestion.ask(
            paneID: paneID, inApp: inApp, botText: caption(question: question, host: host), botPhoto: png,
            timeout: questionLifetime,
            mobile: mobileSpec(kind: kind, question: question, host: host, png: png),
            asked: { channels, error in
                let text = FloatOwnerBotText.askedPage(channels: channels, botError: error, width: width, height: height)
                guard channels != .none, !(channels == .botOnly && error != nil) else {
                    if questions[paneID] === open { questions[paneID] = nil }
                    return completion(.failure(.init(message: text)))
                }
                FloatEvents.record("owner_asked", paneID: paneID, fields: ["via": channels.rawValue])
                completion(.success((url.path, text)))
            },
            done: { answer in
                guard questions[paneID] === open else { return }
                guard let answer else {
                    questions[paneID] = nil
                    return
                }
                open.answer = answerText(answer)
                logger.notice("owner answered a page question")
            },
            kept: { text, reason in
                addLateNote(paneID: paneID, "보내지 않고 닫힌 질문 창에 적던 답(\(reason.rawValue)): " + text)
            })
    }

    /// Waits until the owner answers this pane's open question.
    static func waitForReply(paneID: String, timeout: TimeInterval,
                             completion: @escaping (Result<String, FloatBrowserControl.ControlError>) -> Void) {
        guard questions[paneID] != nil else {
            if let notes = withLateNotes(nil, paneID: paneID) { return completion(.success(notes)) }
            return completion(.failure(.init(message: "열린 질문이 없어 (안 보냈거나 시간이 지났어). browser_ask_owner 먼저 불러.")))
        }
        let deadline = Date().addingTimeInterval(min(max(timeout, 1), maxReplyTimeout))
        func check() {
            guard let open = questions[paneID] else {
                if let notes = withLateNotes(nil, paneID: paneID) { return completion(.success(notes)) }
                return completion(.failure(.init(message: "질문이 닫혔어 (시간이 지났거나 새 질문으로 바뀌었어).")))
            }
            if let answer = open.answer {
                questions[paneID] = nil
                return completion(.success(withLateNotes(answer, paneID: paneID) ?? answer))
            }
            if Date() > deadline {
                return completion(.failure(.init(message: "아직 오너 답이 없어. browser_owner_reply 를 다시 불러서 더 기다려.")))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: check)
        }
        check()
    }
}
