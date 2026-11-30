import AppKit
import CryptoKit
import OSLog

/// Asks the owner on Telegram about what is on the page (e.g. a CAPTCHA): sends a
/// screenshot with a pixel grid through floaterm-alert, then reads the owner's reply to
/// that message from the floaterm-alert inbox. Nothing here solves a challenge; the pane's
/// Claude acts on the owner's answer with browser_click_at / browser_drag.
enum FloatOwnerAsk {
    private static let logger = Logger(subsystem: "do.float.term", category: "owner-ask")

    /// Screenshot pixels between grid lines.
    static let gridStep = 100
    static let defaultReplyTimeout: TimeInterval = 120
    static let maxReplyTimeout: TimeInterval = 600

    /// Written by the relay; only signed lines from a 0600 file count (FloatOwnerReplyAuth).
    static var inboxURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/channels/floaterm/inbox.jsonl")
    }

    /// The last question per pane: the Telegram message ids a reply must answer.
    private static var pending: [String: [Int]] = [:]

    // MARK: Pure parts (tested)

    /// The message ids in `floaterm-alert send` output ("sent 2 message(s) ids=10,11").
    static func messageIDs(fromSendOutput output: String) -> [Int] {
        guard let range = output.range(of: "ids=") else { return [] }
        return output[range.upperBound...].prefix { $0.isNumber || $0 == "," }
            .split(separator: ",").compactMap { Int($0) }
    }

    /// The text of the newest inbox line that replies to one of `ids` and carries the relay's
    /// valid signature (see FloatOwnerReplyAuth). No key: no reply counts (fail closed).
    static func reply(inInbox text: String, to ids: [Int], key: SymmetricKey?) -> String? {
        guard !ids.isEmpty, let key else { return nil }
        var found: String?
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let entry = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let replyTo = (entry["reply_to"] as? NSNumber)?.intValue, ids.contains(replyTo),
                  let body = entry["text"] as? String else { continue }
            guard FloatOwnerReplyAuth.isAuthentic(entry, key: key) else {
                logger.debug("owner reply ignored: missing or invalid signature")
                continue
            }
            found = body
        }
        return found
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

    // MARK: Telegram

    /// Saves the gridded screenshot, sends it with the question, and remembers the
    /// message ids for `waitForReply`. Completes with the image path.
    static func ask(paneID: String, question: String, host: String?, screenshot: NSBitmapImageRep,
                    completion: @escaping (Result<String, FloatBrowserControl.ControlError>) -> Void) {
        guard let grid = gridded(screenshot), let png = grid.representation(using: .png, properties: [:]) else {
            return completion(.failure(.init(message: "격자 그림을 만들지 못했어")))
        }
        let dir = FloatPaths.supportDirectory.appendingPathComponent("screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("ask-\(Int(Date().timeIntervalSince1970 * 1000)).png")
        do { try png.write(to: url) } catch {
            return completion(.failure(.init(message: "그림 저장 실패: \(error.localizedDescription)")))
        }
        let binary = FloatTelegramAlert.shared.binary
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            return completion(.failure(.init(message: "floaterm-alert 이 없어서 오너에게 보낼 수 없어")))
        }
        // Replies only count when the relay signs them with this key; without it, don't ask.
        guard FloatOwnerReplyAuth.loadOrCreateKey() != nil else {
            return completion(.failure(.init(message: "답장 확인 키(owner-reply.key)를 읽거나 만들 수 없어서 오너에게 묻지 않았어")))
        }
        let message = caption(question: question, host: host)
        DispatchQueue.global(qos: .userInitiated).async {
            let output = send(binary: binary, message: message, file: url)
            DispatchQueue.main.async {
                let ids = messageIDs(fromSendOutput: output ?? "")
                guard !ids.isEmpty else {
                    return completion(.failure(.init(message: "텔레그램 전송 실패 (floaterm-alert 출력에 메시지 번호가 없어)")))
                }
                pending[paneID] = ids
                FloatEvents.record("owner_asked", paneID: paneID, fields: ["messages": ids.map(String.init).joined(separator: ",")])
                completion(.success(url.path))
            }
        }
    }

    /// Polls the inbox until the owner replies to this pane's last question.
    static func waitForReply(paneID: String, timeout: TimeInterval,
                             completion: @escaping (Result<String, FloatBrowserControl.ControlError>) -> Void) {
        guard let ids = pending[paneID] else {
            return completion(.failure(.init(message: "보낸 질문이 없어. browser_ask_owner 먼저 불러.")))
        }
        let deadline = Date().addingTimeInterval(min(max(timeout, 1), maxReplyTimeout))
        func poll() {
            DispatchQueue.global(qos: .utility).async {
                let text = FloatOwnerReplyAuth.readInbox()
                let answer = reply(inInbox: text, to: ids, key: FloatOwnerReplyAuth.loadOrCreateKey())
                DispatchQueue.main.async {
                    if let answer {
                        pending[paneID] = nil
                        return completion(.success(answer))
                    }
                    if Date() > deadline {
                        return completion(.failure(.init(message: "아직 오너 답이 없어. browser_owner_reply 를 다시 불러서 더 기다려.")))
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: poll)
                }
            }
        }
        poll()
    }

    /// Runs `floaterm-alert send [--file <path>]` with the message on STDIN; returns its stdout. Blocking.
    static func send(binary: URL, message: String, file: URL?) -> String? {
        let plan = FloatTelegramAlert.launchPlan(binary: binary, shebang: FloatTelegramAlert.shebang(of: binary)) {
            FileManager.default.isExecutableFile(atPath: $0)
        }
        let process = Process()
        process.executableURL = plan.executable
        process.arguments = plan.arguments + (file.map { ["--file", $0.path] } ?? [])
        process.environment = plan.environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        do { try process.run() } catch {
            logger.error("floaterm-alert did not start: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? writer.write(contentsOf: Data(message.utf8))
        try? writer.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            logger.error("floaterm-alert exited with status \(process.terminationStatus, privacy: .public)")
        }
        return String(decoding: data, as: UTF8.self)
    }
}
