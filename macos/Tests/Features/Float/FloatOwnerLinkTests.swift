import AppKit
import Darwin
import Foundation
import Testing
@testable import Ghostty

/// The owner bot's external connection: a send command the owner chose plus an inbox JSONL file
/// that another program appends replies to. Settings ▸ 오너 봇 ▸ 외부 연결.
struct FloatOwnerLinkConfigTests {
    static let external = """
    # owner link
    mode = external
    send = /usr/bin/printenv
    send_args = ["send", "--to", "owner"]
    inbox = /private/var/tmp/owner-inbox.jsonl
    """

    @Test func emptyMeansBuiltInWithDefaults() throws {
        let config = try FloatOwnerLinkConfig.parse("").get()
        #expect(config.mode == .builtin)
        #expect(config.jsonArgs == ["--json"])
        #expect(config.buttonArgs == ["--webapp-button", "{label}", "{url}"])
        #expect(config.removeKeyboardArgs == ["--remove-keyboard"])
        #expect(config.fields == FloatOwnerLinkFields())
        #expect(config.fields.messageID == "message_id")
        #expect(config.fields.chatID == "chat_id")
        #expect(config.fields.text == "text")
        #expect(config.fields.replyTo == "reply_to")
        #expect(config.fields.webAppData == "web_app_data")
        #expect(config.fields.webAppDataData == "data")
        #expect(config.fields.webAppButtonText == "button_text")
        #expect(config.ownerChatID == nil)
    }

    @Test func externalParsesAndRoundTrips() throws {
        let config = try FloatOwnerLinkConfig.parse(Self.external).get()
        #expect(config.mode == .external)
        #expect(config.send == "/usr/bin/printenv")
        #expect(config.sendArgs == ["send", "--to", "owner"])
        #expect(config.inbox == "/private/var/tmp/owner-inbox.jsonl")
        #expect(try FloatOwnerLinkConfig.parse(config.text()).get() == config)
        var custom = config
        custom.ownerChatID = "-1001234"
        custom.fields.text = "body"
        custom.buttonArgs = ["--button", "{label}={url}"]
        #expect(try FloatOwnerLinkConfig.parse(custom.text()).get() == custom)
    }

    @Test func relativePathsAndBadValuesAreRejected() {
        let relative = Self.external.replacingOccurrences(of: "send = /usr/bin/printenv", with: "send = tools/notify")
        #expect(FloatOwnerLinkConfig.parse(relative) == .failure(.relativePath("send")))
        let relativeInbox = Self.external.replacingOccurrences(of: "inbox = /private", with: "inbox = private")
        #expect(FloatOwnerLinkConfig.parse(relativeInbox) == .failure(.relativePath("inbox")))
        #expect(FloatOwnerLinkConfig.parse("mode = external\ninbox = /x.jsonl") == .failure(.missing("send")))
        #expect(FloatOwnerLinkConfig.parse("mode = external\nsend = /usr/bin/printenv") == .failure(.missing("inbox")))
        #expect(FloatOwnerLinkConfig.parse("mode = sideways") == .failure(.badValue("mode")))
        #expect(FloatOwnerLinkConfig.parse("color = red") == .failure(.unknownKey("color")))
        #expect(FloatOwnerLinkConfig.parse("send_args = send --to owner") == .failure(.badValue("send_args")))
        #expect(FloatOwnerLinkConfig.parse("send_args = [1, 2]") == .failure(.badValue("send_args")))
        #expect(FloatOwnerLinkConfig.parse("owner_chat_id = me") == .failure(.badValue("owner_chat_id")))
        #expect(FloatOwnerLinkConfig.parse("field.text = a b") == .failure(.badValue("field.text")))
        #expect(FloatOwnerLinkConfig.parse("mode = builtin\nmode = external") == .failure(.badValue("mode")))
    }

    @Test func argumentsAreAnArrayWithButtonsFilledIn() throws {
        let config = try FloatOwnerLinkConfig.parse(Self.external).get()
        #expect(config.sendArguments(button: nil) == ["send", "--to", "owner", "--json"])
        #expect(config.sendArguments(button: (label: "열기 $(x)", url: "https://example.com/a b"))
            == ["send", "--to", "owner", "--webapp-button", "열기 $(x)", "https://example.com/a b", "--json"])
        #expect(config.removeKeyboardArguments == ["send", "--to", "owner", "--remove-keyboard", "--json"])
    }

    @Test(arguments: ["\u{2028}#", "\u{2029}", "\u{0085}", "\r", "\u{200E}", "\u{202E}", "\u{FEFF}"])
    func hiddenCharactersAreRefusedInArgs(character: String) {
        let text = "send_args = [\"first\(character)rest\"]"
        #expect(FloatOwnerLinkConfig.parse(text) == .failure(.invalidCharacter("send_args")))
        let fingerprint = FloatListGuard.hash(text).prefix(12)
        #expect(FloatOwnerLinkConfig.entries(text) == ["(owner-link refused · \(fingerprint))"])
    }

    @Test func charactersInCommentsAndJSONEscapesAreChecked() {
        #expect(FloatOwnerLinkConfig.parse("# comment\u{200E}\nmode = builtin") == .failure(.invalidCharacter("file")))
        #expect(FloatOwnerLinkConfig.parse(#"json_args = ["\u202e"]"#) == .failure(.invalidCharacter("json_args")))
    }

    @Test(arguments: ["\r", "\u{0085}"])
    func refusedSeparatorsCannotSplitScalarSettings(separator: String) {
        let field = "field.text = 답변"
        let chat = "owner_chat_id = 42"
        let refused = field + separator + chat
        let accepted = field + "\n" + chat
        #expect(FloatOwnerLinkConfig.parse(refused) == .failure(.invalidCharacter("field.text")))
        let fingerprint = FloatListGuard.hash(refused).prefix(12)
        #expect(FloatOwnerLinkConfig.entries(refused) == ["(owner-link refused · \(fingerprint))"])
        #expect(FloatOwnerLinkConfig.entries(accepted).dropLast() == [field, chat][...])
    }

    @Test func keepsKoreanFieldNamesAndTabsInArguments() throws {
        let text = "field.text = 답변\r\nsend_args\t= [\"알림\\t제목\"]\r\n"
        let config = try FloatOwnerLinkConfig.parse(text).get()
        #expect(config.fields.text == "답변")
        #expect(config.sendArgs == ["알림\t제목"])
        #expect(try FloatOwnerLinkConfig.parse(config.text()).get() == config)
        let fingerprint = FloatListGuard.hash(text).prefix(12)
        #expect(FloatOwnerLinkConfig.entries(text) == [
            "field.text = 답변", "send_args\t= [\"알림\\t제목\"]", "(설정 지문 / fingerprint \(fingerprint))",
        ])
        #expect(FloatOwnerLinkConfig.entries(text.replacingOccurrences(of: "\r\n", with: "\n")).last
            != FloatOwnerLinkConfig.entries(text).last)
    }
}

struct FloatOwnerLinkInboxTests {
    @Test func linesMapThroughTheConfiguredFields() {
        let fields = FloatOwnerLinkFields()
        let line = #"{"message_id": 901, "chat_id": 4242, "text": " 예 ", "reply_to": 77}"#
        let message = FloatOwnerLinkMessage.parse(line, fields: fields)
        #expect(message == FloatOwnerLinkMessage(messageID: 901, chatID: "4242", text: " 예 ", replyTo: 77,
                                                 webAppData: nil, webAppButton: nil))
        #expect(message?.answerText == "예")
        // Ids may be strings; web app data stands in for missing text.
        let webApp = #"{"message_id":"902","chat_id":"-100","reply_to":"77","web_app_data":{"data":"1","button_text":"고르기"}}"#
        let parsed = FloatOwnerLinkMessage.parse(webApp, fields: fields)
        #expect(parsed?.chatID == "-100")
        #expect(parsed?.replyTo == 77)
        #expect(parsed?.webAppButton == "고르기")
        #expect(parsed?.answerText == "1")
        // Custom names.
        var custom = FloatOwnerLinkFields()
        custom.text = "body"
        custom.replyTo = "answers"
        custom.chatID = "room"
        let other = FloatOwnerLinkMessage.parse(#"{"body":"아니","answers":5,"room":9}"#, fields: custom)
        #expect(other?.answerText == "아니")
        #expect(other?.replyTo == 5)
        #expect(other?.chatID == "9")
        // Not JSON objects, booleans as ids, fractions: nothing or no id.
        #expect(FloatOwnerLinkMessage.parse("not json", fields: fields) == nil)
        #expect(FloatOwnerLinkMessage.parse("[1,2]", fields: fields) == nil)
        #expect(FloatOwnerLinkMessage.parse(#"{"reply_to": true, "text": "x"}"#, fields: fields)?.replyTo == nil)
        #expect(FloatOwnerLinkMessage.parse(#"{"reply_to": 1.5, "text": "x"}"#, fields: fields)?.replyTo == nil)
        let huge = #"{"text":""# + String(repeating: "a", count: FloatOwnerLinkMessage.maxLineBytes) + #""}"#
        #expect(FloatOwnerLinkMessage.parse(huge, fields: fields) == nil)
    }

    @Test func sendOutputGivesTheQuestionMessage() {
        #expect(FloatOwnerLinkSent.parse(Data(#"{"message_id":42,"chat_id":7}"#.utf8)) == FloatOwnerLinkSent(messageID: 42, chatID: "7"))
        #expect(FloatOwnerLinkSent.parse(Data("sending...\n{\"message_id\":\"43\"}\n".utf8)) == FloatOwnerLinkSent(messageID: 43, chatID: nil))
        #expect(FloatOwnerLinkSent.parse(Data(#"{"chat_id":7}"#.utf8)) == nil)
        #expect(FloatOwnerLinkSent.parse(Data("ok".utf8)) == nil)
        #expect(FloatOwnerLinkSent.parse(Data()) == nil)
    }

    @Test func onlyAReplyToTheQuestionMessageBinds() {
        func message(replyTo: Int?, chat: String? = "4242", text: String? = "예") -> FloatOwnerLinkMessage {
            FloatOwnerLinkMessage(messageID: 1, chatID: chat, text: text, replyTo: replyTo, webAppData: nil, webAppButton: nil)
        }
        let chats: [Int: String?] = [77: "4242", 88: nil]
        #expect(FloatOwnerLinkFilter.answer(message(replyTo: 77), ownerChatID: nil, questions: chats)
            == FloatOwnerBotAnswer(questionMessageID: 77, text: "예"))
        // Another message, no reply_to, or a chat other than the question's.
        #expect(FloatOwnerLinkFilter.answer(message(replyTo: 78), ownerChatID: nil, questions: chats) == nil)
        #expect(FloatOwnerLinkFilter.answer(message(replyTo: nil), ownerChatID: nil, questions: chats) == nil)
        #expect(FloatOwnerLinkFilter.answer(message(replyTo: 77, chat: "999"), ownerChatID: nil, questions: chats) == nil)
        #expect(FloatOwnerLinkFilter.answer(message(replyTo: 77, chat: nil), ownerChatID: nil, questions: chats) == nil)
        // The send command gave no chat: any chat, unless the owner filter is set.
        #expect(FloatOwnerLinkFilter.answer(message(replyTo: 88, chat: "5"), ownerChatID: nil, questions: chats) != nil)
        #expect(FloatOwnerLinkFilter.answer(message(replyTo: 88, chat: "5"), ownerChatID: "4242", questions: chats) == nil)
        #expect(FloatOwnerLinkFilter.answer(message(replyTo: 88, chat: "4242"), ownerChatID: "4242", questions: chats) != nil)
        #expect(FloatOwnerLinkFilter.answer(message(replyTo: 88, chat: nil), ownerChatID: "4242", questions: chats) == nil)
        // No text.
        #expect(FloatOwnerLinkFilter.answer(message(replyTo: 77, text: "  "), ownerChatID: nil, questions: chats) == nil)
    }

    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("owner-link-\(UUID().uuidString).jsonl")
    }

    private func append(_ text: String, to url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    @Test func oldLinesAreIgnoredAndPartialLinesWait() throws {
        let url = tempFile()
        try append("{\"old\":1}\n{\"old\":2}\n", to: url)
        var tail = FloatOwnerLinkTail(url: url)
        #expect(tail.next().isEmpty)
        try append("{\"new\":1}\n{\"ne", to: url)
        #expect(tail.next() == ["{\"new\":1}"])
        try append("w\":2}\n", to: url)
        #expect(tail.next() == ["{\"new\":2}"])
        #expect(tail.next().isEmpty)
    }

    @Test func aTruncatedInboxIsReadFromTheStart() throws {
        let url = tempFile()
        try append("{\"old\":1}\n{\"old\":2}\n{\"old\":3}\n", to: url)
        var tail = FloatOwnerLinkTail(url: url)
        try Data("{\"a\":1}\n".utf8).write(to: url)
        #expect(tail.next() == ["{\"a\":1}"])
        try append("{\"b\":2}\n", to: url)
        #expect(tail.next() == ["{\"b\":2}"])
        // A missing inbox reads as nothing, then starts from the top once it appears.
        let missing = tempFile()
        var later = FloatOwnerLinkTail(url: missing)
        #expect(later.next().isEmpty)
        try append("{\"c\":3}\n", to: missing)
        #expect(later.next() == ["{\"c\":3}"])
    }
}

/// The inbox is read only as a private file in a private folder, never through a symlink.
struct FloatOwnerLinkInboxPrivacyTests {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("owner-link-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func chmod(_ url: URL, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    @Test func aWritableBySomeoneElseInboxIsNotRead() throws {
        let dir = try folder()
        let inbox = dir.appendingPathComponent("inbox.jsonl")
        try Data("{\"old\":1}\n".utf8).write(to: inbox)
        try chmod(inbox, 0o600)
        var tail = FloatOwnerLinkTail(url: inbox)
        try chmod(inbox, 0o666)
        try append("{\"new\":1}\n", to: inbox)
        #expect(tail.next().isEmpty)
        #expect(tail.refusal == .notPrivate)
        // Made private again: lines written meanwhile are read, nothing older replays.
        try chmod(inbox, 0o600)
        #expect(tail.next() == ["{\"new\":1}"])
        #expect(tail.refusal == nil)
        // A folder others can write.
        try chmod(dir, 0o777)
        try append("{\"new\":2}\n", to: inbox)
        #expect(tail.next().isEmpty)
        #expect(tail.refusal == .folderNotPrivate)
        try chmod(dir, 0o700)
        #expect(tail.next() == ["{\"new\":2}"])
    }

    @Test func aSymlinkedInboxIsNotRead() throws {
        let dir = try folder()
        let real = dir.appendingPathComponent("real.jsonl")
        try Data().write(to: real)
        let link = dir.appendingPathComponent("inbox.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        var tail = FloatOwnerLinkTail(url: link)
        try append("{\"x\":1}\n", to: real)
        #expect(tail.next().isEmpty)
        #expect(tail.refusal == .symlink)
    }
}

/// External answers to pane prompts press nothing until confirmed in the app.
struct FloatOwnerLinkPromptTests {
    @Test func aLinkAnswerWaitsForTheInAppConfirmation() {
        var pressed: [Int] = []
        var asked: [Int] = []
        var answer: ((Bool) -> Void)?
        FloatPromptAnswer.deliver(.link("1"), choice: 1,
                                  confirmLink: { choice, done in asked.append(choice); answer = done },
                                  press: { pressed.append($0) })
        #expect(asked == [1])
        #expect(pressed.isEmpty)
        answer?(false)
        #expect(pressed.isEmpty)
        FloatPromptAnswer.deliver(.link("2"), choice: 2,
                                  confirmLink: { _, done in done(true) }, press: { pressed.append($0) })
        #expect(pressed == [2])
    }

    @Test func builtInTypedAndButtonAnswersPressDirectly() {
        for answer in [FloatOwnerQuestion.Answer.bot("1"), .typed("1"), .button(0)] {
            var pressed: [Int] = []
            var asked = false
            FloatPromptAnswer.deliver(answer, choice: 1, confirmLink: { _, _ in asked = true }, press: { pressed.append($0) })
            #expect(pressed == [1], "\(answer)")
            #expect(!asked, "\(answer)")
        }
    }

    @Test func theConfirmSheetDeniesByDefaultAndReturnPressesNothing() {
        let buttons = FloatPromptAnswer.linkConfirmButtons
        #expect(buttons.count == 2)
        #expect(buttons[0].title.contains("Deny"))
        #expect(buttons[0].keyEquivalent == "\u{1b}")
        #expect(buttons.allSatisfy { $0.keyEquivalent != "\r" })
        #expect(buttons[1].keyEquivalent == "")
        #expect(FloatPromptAnswer.isLinkConfirmed(.alertSecondButtonReturn))
        #expect(!FloatPromptAnswer.isLinkConfirmed(.alertFirstButtonReturn))
        #expect(!FloatPromptAnswer.isLinkConfirmed(.abort))
        #expect(!FloatPromptAnswer.isLinkConfirmed(.cancel))
    }
}

/// The app side against a fake send command and a real temp inbox.
@MainActor
struct FloatOwnerLinkRuntimeTests {
    final class FakeRunner: FloatOwnerLinkRunner, @unchecked Sendable {
        var calls: [(executable: String, arguments: [String], input: String, timeout: TimeInterval)] = []
        var output = #"{"message_id":501,"chat_id":4242}"#
        var failure: FloatOwnerLinkError?

        func run(executable: String, arguments: [String], input: Data, timeout: TimeInterval, maxOutput: Int,
                 completion: @escaping (Result<Data, FloatOwnerLinkError>) -> Void) {
            calls.append((executable, arguments, String(decoding: input, as: UTF8.self), timeout))
            if let failure { return completion(.failure(failure)) }
            completion(.success(Data(output.utf8)))
        }
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<300 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    private func setup(owner: String? = nil) throws -> (URL, FloatOwnerLinkConfig) {
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("owner-link-\(UUID().uuidString).jsonl")
        try Data("{\"message_id\":1,\"chat_id\":4242,\"text\":\"예\",\"reply_to\":501}\n".utf8).write(to: inbox)
        var config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        config.inbox = inbox.path
        config.ownerChatID = owner
        return (inbox, config)
    }

    private func append(_ line: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }

    @Test func theReplyToTheSentMessageIsDeliveredAndNothingTextIsLogged() async throws {
        let (inbox, config) = try setup()
        let runner = FakeRunner()
        var logs: [String] = []
        let link = FloatOwnerLink(config: { config }, runner: runner, pollInterval: 0.01, log: { logs.append($0) })
        #expect(link.isActive)
        var sent: Result<Void, FloatOwnerBotError>?
        var replies: [String] = []
        let id = link.ask(text: "SECRET-QUESTION 해도 돼?", timeout: 60, sent: { sent = $0 }, reply: { replies.append($0) })
        #expect(id != nil)
        await waitUntil { sent != nil }
        #expect(sent.map { if case .success = $0 { true } else { false } } == true)
        let call = try #require(runner.calls.first)
        #expect(call.executable == "/usr/bin/printenv")
        #expect(call.arguments == ["send", "--to", "owner", "--json"])
        #expect(call.input == "SECRET-QUESTION 해도 돼?")
        #expect(call.timeout == 15)
        // The old line (written before the question) already replied to 501: ignored.
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(replies.isEmpty)
        try append(#"{"message_id":2,"chat_id":999,"text":"예","reply_to":501}"#, to: inbox)
        try append(#"{"message_id":3,"chat_id":4242,"text":"SECRET-ANSWER","reply_to":500}"#, to: inbox)
        try append(#"{"message_id":4,"chat_id":4242,"text":"SECRET-ANSWER","reply_to":501}"#, to: inbox)
        try append(#"{"message_id":5,"chat_id":4242,"text":"again","reply_to":501}"#, to: inbox)
        await waitUntil { !replies.isEmpty }
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(replies == ["SECRET-ANSWER"])
        await waitUntil { !link.isPolling }
        #expect(!link.isPolling)
        #expect(!logs.isEmpty)
        for line in logs {
            #expect(!line.contains("SECRET"), "\(line)")
            #expect(!line.contains("해도"), "\(line)")
        }
    }

    @Test func theOwnerChatFilterApplies() async throws {
        let (inbox, config) = try setup(owner: "4242")
        let runner = FakeRunner()
        runner.output = #"{"message_id":501}"#
        let link = FloatOwnerLink(config: { config }, runner: runner, pollInterval: 0.01, log: { _ in })
        var replies: [String] = []
        var sent = false
        _ = link.ask(text: "q", timeout: 60, sent: { _ in sent = true }, reply: { replies.append($0) })
        await waitUntil { sent }
        try append(#"{"chat_id":7,"text":"stranger","reply_to":501}"#, to: inbox)
        try append(#"{"chat_id":4242,"text":"owner","reply_to":501}"#, to: inbox)
        await waitUntil { !replies.isEmpty }
        #expect(replies == ["owner"])
    }

    @Test func aNonPrivateInboxIsRefusedAndLoggedOnce() async throws {
        let (inbox, config) = try setup()
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: inbox.path)
        let runner = FakeRunner()
        var logs: [String] = []
        let link = FloatOwnerLink(config: { config }, runner: runner, pollInterval: 0.01, log: { logs.append($0) })
        var replies: [String] = []
        var sent = false
        _ = link.ask(text: "q", timeout: 60, sent: { _ in sent = true }, reply: { replies.append($0) })
        await waitUntil { sent }
        try append(#"{"chat_id":4242,"text":"SECRET-FORGED","reply_to":501}"#, to: inbox)
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(replies.isEmpty)
        let refusals = logs.filter { $0.contains("inbox not read") }
        #expect(refusals.count == 1)
        #expect(logs.allSatisfy { !$0.contains("SECRET") })
    }

    @Test func aFailedSendIsReportedAndNothingWaits() async throws {
        let (_, config) = try setup()
        let runner = FakeRunner()
        runner.failure = .timedOut
        let link = FloatOwnerLink(config: { config }, runner: runner, pollInterval: 0.01, log: { _ in })
        var sent: Result<Void, FloatOwnerBotError>?
        _ = link.ask(text: "q", timeout: 60, sent: { sent = $0 }, reply: { _ in })
        await waitUntil { sent != nil }
        #expect(sent.map { if case .failure(.link(.timedOut)) = $0 { true } else { false } } == true)
        #expect(!link.isPolling)
        runner.failure = nil
        runner.output = "not json"
        sent = nil
        _ = link.ask(text: "q", timeout: 60, sent: { sent = $0 }, reply: { _ in })
        await waitUntil { sent != nil }
        #expect(sent.map { if case .failure(.link(.badOutput)) = $0 { true } else { false } } == true)
    }

    @Test func withoutAnActiveLinkNothingRuns() {
        let runner = FakeRunner()
        let link = FloatOwnerLink(config: { nil }, runner: runner, pollInterval: 0.01, log: { _ in })
        #expect(!link.isActive)
        #expect(link.ask(text: "q", timeout: 60, sent: { _ in }, reply: { _ in }) == nil)
        #expect(runner.calls.isEmpty)
    }

    @Test func anUnclearLinkAnswerKeepsTheQuestionOpenAndReloadTellsTheAsker() async throws {
        let (inbox, config) = try setup()
        let runner = FakeRunner()
        var logs: [String] = []
        let link = FloatOwnerLink(config: { config }, runner: runner, pollInterval: 0.01, log: { logs.append($0) })
        var replies: [String] = []
        var lost: [String] = []
        var sent = false
        _ = link.ask(text: "q", timeout: 60, check: { Int($0) != nil ? .accept : .retry("번호만 다시 보내 주세요: 1, 2") },
                     sent: { _ in sent = true }, reply: { replies.append($0) }, lost: { lost.append($0) })
        await waitUntil { sent }
        try append(#"{"message_id":7,"chat_id":4242,"text":"SECRET 1번 눌러","reply_to":501}"#, to: inbox)
        await waitUntil { runner.calls.count == 2 }
        // The owner is told through the send command (no button); nothing is delivered.
        #expect(runner.calls.last?.input.hasSuffix("번호만 다시 보내 주세요: 1, 2") == true)
        #expect(runner.calls.last?.arguments == ["send", "--to", "owner", "--json"])
        #expect(replies.isEmpty)
        #expect(link.isPolling)
        #expect(logs.allSatisfy { !$0.contains("SECRET") })
        // A settings reload drops the open question and tells the asker.
        link.reload()
        await waitUntil { !lost.isEmpty }
        #expect(lost == ["link_reloaded"])
        #expect(replies.isEmpty)
    }

    @Test func aRefusedLinkAnswerSendsOnlyTheReasonAndKeepsTheQuestionOpen() async throws {
        let (inbox, config) = try setup()
        let runner = FakeRunner()
        let link = FloatOwnerLink(config: { config }, runner: runner, pollInterval: 0.01, log: { _ in })
        var replies: [String] = []
        var sent = false
        _ = link.ask(text: "q", timeout: 60, check: { $0 == "1" ? .refuse("가려진 내용이 있어서 승인 못 해") : .accept },
                     sent: { _ in sent = true }, reply: { replies.append($0) })
        await waitUntil { sent }
        try append(#"{"message_id":8,"chat_id":4242,"text":"1","reply_to":501}"#, to: inbox)
        await waitUntil { runner.calls.count == 2 }
        #expect(runner.calls.last?.input == "가려진 내용이 있어서 승인 못 해")
        #expect(replies.isEmpty)
        #expect(link.isPolling)
        // Still open: a denial goes through.
        try append(#"{"message_id":9,"chat_id":4242,"text":"3","reply_to":501}"#, to: inbox)
        await waitUntil { !replies.isEmpty }
        #expect(replies == ["3"])
    }

    @Test func theBotUsesTheLinkInsteadOfTelegram() async throws {
        let (inbox, config) = try setup()
        let runner = FakeRunner()
        let link = FloatOwnerLink(config: { config }, runner: runner, pollInterval: 0.01, log: { _ in })
        let transport = FloatOwnerBotRuntimeTests.FakeTransport()
        let bot = FloatOwnerBot(secrets: FloatOwnerBotRuntimeTests.MemorySecrets(), transport: transport,
                                confirmOwner: { _, answer in answer(true) }, link: link)
        #expect(bot.isConfigured)
        var replies: [FloatOwnerReply] = []
        var sent = false
        _ = bot.askReply(text: "q", photo: nil, timeout: 60, sent: { _ in sent = true }, reply: { replies.append($0) })
        await waitUntil { sent }
        try append(#"{"chat_id":4242,"text":"예","reply_to":501}"#, to: inbox)
        await waitUntil { !replies.isEmpty }
        #expect(replies == [FloatOwnerReply(text: "예", viaLink: true)])
        #expect(transport.requests.isEmpty)
        #expect(runner.calls.count == 1)
    }
}

/// The real runner: no shell, absolute path, stdin text, a timeout and an output cap.
struct FloatOwnerLinkProcessTests {
    private func run(_ exe: String, _ args: [String], input: String = "", timeout: TimeInterval = 5, max: Int = 1024) async
        -> Result<Data, FloatOwnerLinkError> {
        await withCheckedContinuation { continuation in
            FloatProcessOwnerLinkRunner().run(executable: exe, arguments: args, input: Data(input.utf8), timeout: timeout,
                                              maxOutput: max) { continuation.resume(returning: $0) }
        }
    }

    @Test func textGoesOnStdinAndArgumentsAreNotParsedByAShell() async throws {
        let echoed = try await run("/bin/cat", [], input: "hello $(whoami) `id`").get()
        #expect(String(decoding: echoed, as: UTF8.self) == "hello $(whoami) `id`")
        let args = try await run("/bin/echo", ["a b", "$HOME", ";", "ls"]).get()
        #expect(String(decoding: args, as: UTF8.self) == "a b $HOME ; ls\n")
    }

    @Test func relativeSlowFailingAndChattyCommandsFail() async {
        #expect(await run("cat", []) == .failure(.notAbsolute))
        #expect(await run("/nonexistent/tool", []) == .failure(.notExecutable))
        #expect(await run("/bin/sleep", ["5"], timeout: 0.3) == .failure(.timedOut))
        #expect(await run("/usr/bin/false", []) == .failure(.exit(1)))
        #expect(await run("/bin/cat", [], input: String(repeating: "x", count: 5000), max: 100) == .failure(.outputTooLarge))
    }
}

/// External answers need one more confirmation in the app, whatever the kind: any program of
/// the user can append a fake yes to the link inbox.
struct FloatOwnerLinkAssistantTests {
    @Test func everyKindAnsweredOverTheLinkIsConfirmedInTheApp() {
        for kind in [FloatAssistant.Kind.purchase, .delete, .call, .send, .post, .signup, .login, .organize] {
            #expect(FloatAssistantTools.plan(.link("예"), kind: kind) == .confirmInApp, "\(kind)")
            #expect(FloatAssistantTools.plan(.bot("예"), kind: kind) == .grant, "\(kind)")
            #expect(FloatAssistantTools.plan(.button(0), kind: kind) == .grant, "\(kind)")
            #expect(FloatAssistantTools.plan(.link("아니"), kind: kind) == .deny, "\(kind)")
        }
        #expect(FloatAssistantTools.plan(nil, kind: .send) == .deny)
        #expect(FloatAssistantTools.plan(.dismissed, kind: .purchase) == .deny)
    }

    @Test func linkAnswersReadLikeBotAnswersElsewhere() {
        #expect(FloatOwnerAsk.answerText(.link("x 10 y 20")) == "x 10 y 20")
    }
}

/// The link config is pinned: a changed file is unused until the owner allows it in the app.
@MainActor
struct FloatOwnerLinkPinTests {
    private final class MemoryStore: FloatListPinStore {
        var state: FloatListPinState?
        private(set) var saves = 0
        func load() -> FloatListPinState? { state }
        func save(_ state: FloatListPinState) {
            self.state = state
            saves += 1
        }
    }

    private final class DelayedOwnerPresence: FloatOwnerPresence {
        private(set) var reasons: [String] = []
        private var pending: [(FloatOwnerPresenceResult) -> Void] = []

        func verify(reason: String, completion: @escaping (FloatOwnerPresenceResult) -> Void) {
            reasons.append(reason)
            pending.append(completion)
        }

        func finish(_ result: FloatOwnerPresenceResult) {
            let callbacks = pending
            pending = []
            for callback in callbacks { callback(result) }
        }
    }

    private let notSaved = "본인 확인이 안 돼서 저장하지 않았어 / Not saved: owner check failed or was cancelled"
    private let reasonTooLong = "경로가 너무 길어서 확인 창에 다 못 보여줘, 저장하지 않았어 / "
        + "Not saved: path too long to show for owner check"

    private func saveTarget(reporter: FloatOwnerLinkStore.RefusalReporter? = nil,
                            confirm: @escaping FloatListGuard.Confirm = { _, _, _ in })
        -> (url: URL, store: MemoryStore, guardian: FloatListGuard) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("owner-link-\(UUID())/owner-link")
        let store = MemoryStore()
        let guardian = FloatListGuard(name: "owner-link", store: store,
                                      read: { FloatOwnerLinkStore.readForApproval(url, reporter: reporter) },
                                      entries: FloatOwnerLinkConfig.entries, confirm: confirm)
        return (url, store, guardian)
    }

    private func makeBot() -> FloatOwnerBot {
        FloatOwnerBot(secrets: FloatOwnerBotRuntimeTests.MemorySecrets(),
                      transport: FloatOwnerBotRuntimeTests.FakeTransport(), confirmOwner: { _, _ in })
    }

    private func temporaryFolder(in root: URL = FileManager.default.temporaryDirectory) throws -> URL {
        guard let resolved = realpath(root.path, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(resolved) }
        let folder = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent("ol-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func createExecutable(at url: URL) throws {
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func executable(in directory: URL, pathLength: Int) throws -> String {
        let nameLength = pathLength - directory.path.count - 1
        try #require(nameLength > 0)
        let name = String(repeating: "a", count: nameLength)
        let file = directory.appendingPathComponent(name)
        try createExecutable(at: file)
        return file.path
    }

    private func expectSaveRefused(_ config: FloatOwnerLinkConfig, error: String,
                                   original: String = FloatOwnerLinkConfigTests.external) throws {
        let (url, store, guardian) = saveTarget()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FloatOwnerLinkStore.write(original, to: url)
        guardian.pin(original)
        let originalPin = try #require(store.state)
        let originalBytes = try Data(contentsOf: url)
        let presence = FakeOwnerPresence(.approved)
        var results: [String?] = []
        FloatOwnerLinkStore.save(config, to: url, guardian: guardian, presence: presence) { results.append($0) }

        #expect(presence.reasons.isEmpty)
        #expect(results == [error])
        #expect(try Data(contentsOf: url) == originalBytes)
        #expect(store.state == originalPin)
        #expect(store.saves == 1)
    }

    private func invalidPathError(_ key: String) -> String {
        "\(key)에 인쇄 가능한 ASCII 문자로 된 실제 절대 경로를 입력해 / "
            + "Invalid \(key) path: use a canonical absolute path with printable ASCII"
    }

    @Test func aChangedConfigIsUnusedUntilAllowed() {
        var file: String? = FloatOwnerLinkConfigTests.external
        var asked: [[String]] = []
        var answers: [(FloatListGuard.Confirmation) -> Void] = []
        let store = MemoryStore()
        let guardian = FloatListGuard(name: "owner-link", store: store, readFile: { file },
                                      entries: FloatOwnerLinkConfig.entries,
                                      confirm: { _, added, answer in asked.append(added); answers.append(answer) })
        // Written by someone else: not used, asked once.
        #expect(FloatOwnerLinkStore.activeConfig(guardian) == nil)
        #expect(asked.count == 1)
        #expect(asked[0].contains("send = /usr/bin/printenv"))
        answers.removeFirst()(.approved)
        #expect(FloatOwnerLinkStore.activeConfig(guardian)?.send == "/usr/bin/printenv")
        // Another program swaps the command: the pinned one stays in use.
        file = FloatOwnerLinkConfigTests.external.replacingOccurrences(of: "/usr/bin/printenv", with: "/usr/bin/true")
        #expect(FloatOwnerLinkStore.activeConfig(guardian)?.send == "/usr/bin/printenv")
        #expect(asked.count == 2)
        answers.removeFirst()(.declined)
        #expect(FloatOwnerLinkStore.activeConfig(guardian)?.send == "/usr/bin/printenv")
        // Dropping a line (the owner chat filter) also counts as a change.
        let filtered = FloatOwnerLinkConfigTests.external + "\nowner_chat_id = 4242\n"
        guardian.pin(filtered)
        file = filtered
        #expect(FloatOwnerLinkStore.activeConfig(guardian)?.ownerChatID == "4242")
        file = FloatOwnerLinkConfigTests.external
        #expect(FloatOwnerLinkStore.activeConfig(guardian)?.ownerChatID == "4242")
        #expect(guardian.isPinned(filtered))
        #expect(!guardian.isPinned(FloatOwnerLinkConfigTests.external))
    }

    @Test func savingWritesAPrivateFileAndPinsIt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("owner-link-home-\(UUID().uuidString)")
        let url = dir.appendingPathComponent(".config/floaterm/owner-link")
        let store = MemoryStore()
        var asked = 0
        let guardian = FloatListGuard(name: "owner-link", store: store,
                                      readFile: { FloatWorkRoots.privateListText(url) },
                                      entries: FloatOwnerLinkConfig.entries,
                                      confirm: { _, _, _ in asked += 1 })
        let config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        let approved = FakeOwnerPresence(.approved)
        var result: String?? = .none
        FloatOwnerLinkStore.save(config, to: url, guardian: guardian, presence: approved) { result = $0 }
        #expect(result == .some(nil))
        #expect(approved.calls == 1)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(FloatWorkRoots.privateListText(url) == config.text())
        #expect(FloatOwnerLinkStore.activeConfig(guardian) == config)
        #expect(asked == 0)
        // An invalid config is not written, and the owner is not asked for it.
        var bad = config
        bad.send = "relative/tool"
        let unused = FakeOwnerPresence(.approved)
        result = .none
        FloatOwnerLinkStore.save(bad, to: url, guardian: guardian, presence: unused) { result = $0 }
        #expect(result != .some(nil) && result != .none)
        #expect(unused.calls == 0)
        #expect(FloatWorkRoots.privateListText(url) == config.text())
    }

    /// Saving in Settings pins the file, and a pane's child can press 「저장」 through Accessibility: the save
    /// counts only after Touch ID or the Mac password. A failure or a cancel writes and pins nothing.
    @Test func savingNeedsOwnerPresenceAndAFailedCheckChangesNothing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("owner-link-home-\(UUID().uuidString)")
        let url = dir.appendingPathComponent(".config/floaterm/owner-link")
        let guardian = FloatListGuard(name: "owner-link", store: MemoryStore(),
                                      readFile: { FloatWorkRoots.privateListText(url) },
                                      entries: FloatOwnerLinkConfig.entries,
                                      confirm: { _, _, _ in })
        let config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        for outcome in [FloatOwnerPresenceResult.failed, .cancelled] {
            let presence = FakeOwnerPresence(outcome)
            var result: String?? = .none
            FloatOwnerLinkStore.save(config, to: url, guardian: guardian, presence: presence) { result = $0 }
            #expect(presence.calls == 1)
            #expect(result != .some(nil) && result != .none)
            #expect(FloatWorkRoots.privateListText(url) == nil)
            #expect(!guardian.isPinned(config.text()))
            #expect(FloatOwnerLinkStore.activeConfig(guardian) == nil)
        }
    }

    @Test(arguments: [FloatOwnerPresenceResult.failed, .cancelled])
    func delayedRejectionDoesNotWriteOrPin(outcome: FloatOwnerPresenceResult) throws {
        let (url, store, guardian) = saveTarget()
        let config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        let presence = DelayedOwnerPresence()
        var results: [String?] = []
        FloatOwnerLinkStore.save(config, to: url, guardian: guardian, presence: presence) { results.append($0) }

        #expect(presence.reasons.count == 1)
        #expect(results.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(store.saves == 0)

        presence.finish(outcome)

        #expect(results == [notSaved])
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(store.state == nil)
        #expect(store.saves == 0)
        #expect(!guardian.isPinned(config.text()))
    }

    @Test func delayedFailurePreservesExistingFileAndPin() throws {
        let (url, store, guardian) = saveTarget()
        let original = FloatOwnerLinkConfigTests.external
        try FloatOwnerLinkStore.write(original, to: url)
        guardian.pin(original)
        let originalPin = try #require(store.state)
        let originalBytes = try Data(contentsOf: url)
        var updated = try FloatOwnerLinkConfig.parse(original).get()
        updated.send = "/usr/bin/true"
        let presence = DelayedOwnerPresence()
        var results: [String?] = []
        FloatOwnerLinkStore.save(updated, to: url, guardian: guardian, presence: presence) { results.append($0) }

        #expect(presence.reasons.count == 1)
        #expect(results.isEmpty)
        presence.finish(.failed)

        #expect(results == [notSaved])
        #expect(try Data(contentsOf: url) == originalBytes)
        #expect(store.state == originalPin)
        #expect(store.saves == 1)
        #expect(guardian.isPinned(original))
    }

    @Test func presenceReasonNamesPathsWithoutSecrets() throws {
        let (url, _, guardian) = saveTarget()
        let directory = try temporaryFolder(in: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("notify")
        try createExecutable(at: executable)
        var config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        config.send = executable.path
        config.sendArgs = ["--token", "dummy-send-token"]
        config.jsonArgs = ["dummy-json-token"]
        config.buttonArgs = ["dummy-button-token"]
        config.removeKeyboardArgs = ["dummy-remove-token"]
        config.ownerChatID = "987654321"
        let presence = DelayedOwnerPresence()
        FloatOwnerLinkStore.save(config, to: url, guardian: guardian, presence: presence) { _ in }

        let reason = try #require(presence.reasons.first)
        #expect(reason.contains(" · 보내기 ~/\(directory.lastPathComponent)/notify · 받은 답 "))
        #expect(reason.contains(config.inbox))
        #expect(reason.contains("external"))
        #expect(reason.contains("보내기 인수 2개"))
        #expect(reason.contains("바뀐 항목: 없음"))
        #expect(!reason.contains(NSHomeDirectory()))
        #expect(!reason.contains("dummy-"))
        #expect(!reason.contains("987654321"))
        presence.finish(.cancelled)
    }

    @Test func savingRefusesWhenBothFullPathsDoNotFit() throws {
        var config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        config.send = try executable(in: directory, pathLength: 117)
        config.inbox = "/private/var/tmp/" + String(repeating: "b", count: 36) + ".jsonl"
        try expectSaveRefused(config, error: reasonTooLong)
    }

    @Test(arguments: ["\u{2028}#", "\u{2029}", "\u{0085}", "\r", "\u{200E}", "\u{202E}", "\u{FEFF}"])
    func savingRefusesHiddenCharactersInEveryValue(character: String) throws {
        let value = "first\(character)rest"
        let arrayKeys: [(String, WritableKeyPath<FloatOwnerLinkConfig, [String]>)] = [
            ("send_args", \FloatOwnerLinkConfig.sendArgs), ("json_args", \FloatOwnerLinkConfig.jsonArgs),
            ("button_args", \FloatOwnerLinkConfig.buttonArgs),
            ("remove_keyboard_args", \FloatOwnerLinkConfig.removeKeyboardArgs),
        ]
        for (key, path) in arrayKeys {
            var invalid = FloatOwnerLinkConfig()
            invalid[keyPath: path] = [value]
            try expectSaveRefused(invalid, error: FloatOwnerLinkStore.describe(.invalidCharacter(key)))
        }
        let stringKeys: [(String, WritableKeyPath<FloatOwnerLinkConfig, String>)] = [
            ("send", \FloatOwnerLinkConfig.send), ("inbox", \FloatOwnerLinkConfig.inbox),
            ("field.message_id", \FloatOwnerLinkConfig.fields.messageID),
            ("field.chat_id", \FloatOwnerLinkConfig.fields.chatID), ("field.text", \FloatOwnerLinkConfig.fields.text),
            ("field.reply_to", \FloatOwnerLinkConfig.fields.replyTo),
            ("field.web_app_data", \FloatOwnerLinkConfig.fields.webAppData),
            ("field.web_app_data.data", \FloatOwnerLinkConfig.fields.webAppDataData),
            ("field.web_app_data.button_text", \FloatOwnerLinkConfig.fields.webAppButtonText),
        ]
        for (key, path) in stringKeys {
            var invalid = FloatOwnerLinkConfig()
            invalid[keyPath: path] = value
            try expectSaveRefused(invalid, error: FloatOwnerLinkStore.describe(.invalidCharacter(key)))
        }
        var config = FloatOwnerLinkConfig()
        config.ownerChatID = "42\(character)"
        try expectSaveRefused(config, error: FloatOwnerLinkStore.describe(.invalidCharacter("owner_chat_id")))
    }

    @Test(arguments: [
        "/opt/tools/../notify", "/opt//tools/notify", "/usr/bin/printenv/",
        "/opt/tools/…/notify", "/opt/tools/nоtify", "/opt/tools/no\u{0007}tify",
        "/usr/bin/printenv\t", "/usr/bin/printenv\u{2028}# comment",
    ])
    func savingRefusesInvalidSendPaths(path: String) throws {
        var config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        config.send = path
        #expect((try? FloatOwnerLinkConfig.parse(config.text()).get()) == nil)
        let error = path.contains("\u{0007}") || path.contains("\u{2028}")
            ? FloatOwnerLinkStore.describe(.invalidCharacter("send")) : invalidPathError("send")
        try expectSaveRefused(config, error: error)
    }

    @Test func savingRefusesAControlCharacterBeforeSerializingPaths() throws {
        var config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        config.send = "/usr/bin/printenv\n# comment"
        try expectSaveRefused(config, error: invalidPathError("send"))
    }

    @Test func savingRefusesAnInboxPathWithADotComponent() throws {
        var config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        config.inbox = "/private/var/tmp/./inbox.jsonl"
        #expect((try? FloatOwnerLinkConfig.parse(config.text()).get()) == nil)
        try expectSaveRefused(config, error: invalidPathError("inbox"))
    }

    @Test func savingRefusesASymlinkAsTheSendPath() throws {
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = FileManager.default
        let target = directory.appendingPathComponent("target")
        let link = directory.appendingPathComponent("notify")
        try createExecutable(at: target)
        try manager.createSymbolicLink(at: link, withDestinationURL: target)

        var config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        config.send = link.path
        let error = FloatOwnerLinkConfig.ParseError.pathMismatch("send", resolved: target.path)
        #expect(FloatOwnerLinkConfig.parse(config.text()) == .failure(error))
        try expectSaveRefused(config, error: FloatOwnerLinkStore.describe(error))
    }

    @Test func savingRefusesAMissingInboxUnderASymlink() throws {
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let alias = directory.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        var config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        config.inbox = alias.appendingPathComponent("inbox.jsonl").path
        let error = FloatOwnerLinkConfig.ParseError.pathMismatch(
            "inbox", resolved: directory.appendingPathComponent("inbox.jsonl").path)
        #expect(FloatOwnerLinkConfig.parse(config.text()) == .failure(error))
        try expectSaveRefused(config, error: FloatOwnerLinkStore.describe(error))
    }

    @Test func savingRequiresAnExistingRegularExecutableSendFile() throws {
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let link = directory.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let plain = target.appendingPathComponent("plain")
        try Data().write(to: plain)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plain.path)
        for (path, error): (String, FloatOwnerLinkConfig.ParseError) in [
            (link.appendingPathComponent("missing").path, .pathUnavailable("send")),
            (target.appendingPathComponent("missing").path, .pathUnavailable("send")),
            (target.path, .sendNotRegular),
            (plain.path, .sendNotExecutable),
        ] {
            var config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
            config.send = path
            #expect(FloatOwnerLinkConfig.parse(config.text()) == .failure(error))
            try expectSaveRefused(config, error: FloatOwnerLinkStore.describe(error))
        }
        #expect(FloatOwnerLinkStore.describe(.pathUnavailable("send"))
            == "실행 파일이 아직 없어요 / The send executable does not exist yet")
    }

    @Test func refusedFilesKeepThePinAndNotifyWithOnlyKeyAndCode() throws {
        var questions = 0
        var notices: [String] = []
        let reporter = FloatOwnerLinkStore.RefusalReporter(send: { notices.append($0) })
        let (url, store, guardian) = saveTarget(reporter: reporter) { _, _, _ in questions += 1 }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = FloatOwnerLinkConfigTests.external
        guardian.pin(original)
        func load() -> FloatOwnerLinkConfig? { FloatOwnerLinkStore.activeConfig(guardian) }

        let refused = original + "\njson_args = [\"dummy-private-argument\u{2028}#hidden\"]"
        try FloatOwnerLinkStore.write(refused, to: url)
        #expect(guardian.current().isEmpty)
        #expect(load() == nil)
        #expect(load() == nil)
        try FloatOwnerLinkStore.write(refused + " ", to: url)
        #expect(load() == nil)
        try FloatOwnerLinkStore.write(refused, to: url)
        #expect(load() == nil)
        try FloatOwnerLinkStore.write("\u{FEFF}" + original, to: url)
        #expect(load() == nil)
        try Data([0xFF]).write(to: url)
        #expect(load() == nil)
        #expect(load() == nil)

        #expect(notices == [
            "json_args invalid_character", "json_args invalid_character", "file invalid_character", "file unreadable",
        ])
        #expect(questions == 0)
        #expect(guardian.isPinned(original))
        #expect(store.saves == 1)
    }

    @Test func draftKeepsRefusedValuesAndResolvesPathsThroughPresence() throws {
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = URL(fileURLWithPath: "/usr/bin/true")
        let alias = directory.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let parentAlias = directory.appendingPathComponent("parent")
        try FileManager.default.createSymbolicLink(at: parentAlias, withDestinationURL: directory)
        let inbox = parentAlias.appendingPathComponent("inbox.jsonl")
        let resolvedInbox = directory.appendingPathComponent("inbox.jsonl")

        var notices: [String] = []
        let reporter = FloatOwnerLinkStore.RefusalReporter(send: { notices.append($0) })
        let (url, store, guardian) = saveTarget(reporter: reporter)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var original = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        original.send = alias.path
        original.inbox = inbox.path
        original.sendArgs = ["--label", "알림\t제목"]
        original.ownerChatID = "4242"
        try FloatOwnerLinkStore.write(original.text(), to: url)
        #expect(FloatOwnerLinkStore.activeConfig(guardian) == nil)
        #expect(FloatOwnerLinkStore.activeConfig(guardian) == nil)
        #expect(notices == ["send realpath_mismatch", "inbox realpath_mismatch"])
        let draft = FloatOwnerLinkDraft(url: url, guardian: guardian)
        let bot = makeBot()
        #expect(draft.mode == .external)
        #expect(draft.send == alias.path)
        #expect(draft.inbox == inbox.path)
        #expect(draft.sendArgs == "--label\n알림\t제목")
        #expect(draft.ownerChatID == "4242")
        #expect(draft.refusals == [
            .pathMismatch("send", resolved: target.path), .pathMismatch("inbox", resolved: resolvedInbox.path),
        ])
        #expect(draft.status.contains("send"))
        #expect(draft.status.contains(target.path))
        #expect(draft.status.contains("inbox"))
        #expect(draft.status.contains(resolvedInbox.path))
        #expect(draft.canSaveResolvedPaths)
        draft.ownerChatID = "not-a-chat-id"
        #expect(!draft.canSaveResolvedPaths)
        draft.ownerChatID = "4242"
        #expect(draft.canSaveResolvedPaths)

        let presence = DelayedOwnerPresence()
        draft.saveWithResolvedPaths(bot: bot, presence: presence)
        let reason = try #require(presence.reasons.first)
        #expect(reason.contains(target.path))
        #expect(reason.contains(resolvedInbox.path))
        #expect(reason.contains("바뀐 항목: inbox, send"))
        #expect(FloatWorkRoots.privateListText(url) == original.text())
        #expect(store.saves == 0)
        presence.finish(.cancelled)
        #expect(FloatWorkRoots.privateListText(url) == original.text())
        #expect(store.saves == 0)

        draft.saveWithResolvedPaths(bot: bot, presence: presence)
        #expect(presence.reasons.count == 2)
        presence.finish(.approved)
        var resolved = original
        resolved.send = target.path
        resolved.inbox = resolvedInbox.path
        #expect(FloatWorkRoots.privateListText(url) == resolved.text())
        #expect(guardian.isPinned(resolved.text()))
        #expect(draft.refusals.isEmpty)
        #expect(!draft.canSaveResolvedPaths)

        original.ownerChatID = "not-a-chat-id"
        original.fields.text = "contains spaces"
        try FloatOwnerLinkStore.write(original.text(), to: url)
        draft.load()
        #expect(draft.send == alias.path)
        #expect(draft.ownerChatID == "not-a-chat-id")
        #expect(draft.fields.text == "contains spaces")
        #expect(draft.refusals.contains(.badValue("owner_chat_id")))
        #expect(!draft.canSaveResolvedPaths)
    }

    @Test func presenceReasonNamesChangedSettingsWithoutValues() throws {
        let (url, _, guardian) = saveTarget()
        var saved = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        saved.ownerChatID = "123456789"
        try FloatOwnerLinkStore.write(saved.text(), to: url)

        var updated = saved
        updated.mode = .builtin
        updated.sendArgs[0] = "test-argument-value"
        updated.ownerChatID = nil
        let presence = FakeOwnerPresence(.cancelled)
        FloatOwnerLinkStore.save(updated, to: url, guardian: guardian, presence: presence) { _ in }

        let reason = try #require(presence.reasons.first)
        #expect(reason.contains("builtin"))
        #expect(reason.contains("보내기 인수 3개"))
        #expect(reason.contains("바뀐 항목: mode, owner_chat_id, send_args"))
        #expect(!reason.contains("123456789"))
        #expect(!reason.contains("test-argument-value"))
    }

    @Test func presenceReasonComparesSettingValues() throws {
        let (url, _, guardian) = saveTarget()
        let text = FloatOwnerLinkConfigTests.external.replacingOccurrences(of: "mode = external", with: "mode = EXTERNAL")
        try FloatOwnerLinkStore.write(text, to: url)
        let config = try FloatOwnerLinkConfig.parse(text).get()
        let presence = FakeOwnerPresence(.cancelled)
        FloatOwnerLinkStore.save(config, to: url, guardian: guardian, presence: presence) { _ in }

        let reason = try #require(presence.reasons.first)
        #expect(reason.contains("바뀐 항목: 없음"))
    }

    @Test func presenceReasonKeepsTheChangedKeysWhenEverySettingChanges() throws {
        let (url, _, guardian) = saveTarget()
        let saved = FloatOwnerLinkConfig()
        try FloatOwnerLinkStore.write(saved.text(), to: url)
        var config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        config.sendArgs = Array(repeating: "test-argument", count: FloatOwnerLinkConfig.maxArgs)
        config.ownerChatID = "123456789"
        config.jsonArgs = []
        config.buttonArgs = []
        config.removeKeyboardArgs = []
        config.fields = .init(messageID: "a", chatID: "b", text: "c", replyTo: "d",
                              webAppData: "e", webAppDataData: "f", webAppButtonText: "g")
        let presence = FakeOwnerPresence(.cancelled)
        FloatOwnerLinkStore.save(config, to: url, guardian: guardian, presence: presence) { _ in }

        let reason = try #require(presence.reasons.first)
        #expect(reason == "오너 봇 연결 설정 저장 · external · 보내기 인수 32개 · 보내기 /usr/bin/printenv · 받은 답 "
            + "/private/var/tmp/owner-inbox.jsonl · 바뀐 항목: "
            + "button_args,inbox,json_args,mode,owner_chat_id,remove_keyboard_args,send,send_args 외 7개")
    }

    @Test func presenceReasonKeepsFullPathsWhenSendAndSevenOtherSettingsChange() throws {
        let (url, _, guardian) = saveTarget()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sendLength = max(57, directory.path.count + 2)
        // Keep the previous combined path length and the same room for the changed keys.
        let inboxNameLength = 57 + "owner-link-replies-for-external-v1".count - sendLength
        try #require(inboxNameLength > 0)
        let inboxName = String(repeating: "b", count: inboxNameLength) + ".jsonl"
        var saved = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        saved.inbox = "/private/var/tmp/" + inboxName
        try FloatOwnerLinkStore.write(saved.text(), to: url)

        var config = saved
        config.send = try executable(in: directory, pathLength: sendLength)
        config.fields = .init(messageID: "a", chatID: "b", text: "c", replyTo: "d",
                              webAppData: "e", webAppDataData: "f", webAppButtonText: "g")
        let presence = FakeOwnerPresence(.cancelled)
        FloatOwnerLinkStore.save(config, to: url, guardian: guardian, presence: presence) { _ in }

        let reason = try #require(presence.reasons.first)
        #expect(reason == "오너 봇 연결 설정 저장 · external · 보내기 인수 3개 · 보내기 "
            + "\(config.send) · 받은 답 \(config.inbox) · 바뀐 항목: send,field.{chat_id} 외 6개")
    }

    @Test(arguments: [88, 92])
    func savingRefusesWhenNoChangedKeyNameFits(basenameLength: Int) throws {
        var config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        config.send = try executable(in: directory, pathLength: "/opt/tools/".count + basenameLength)
        let original = config.text()
        // Leave six characters or two after the label: neither fits owner_chat_id.
        config.ownerChatID = "4242"
        try expectSaveRefused(config, error: reasonTooLong, original: original)
    }

    @Test func savingRefusesAnExecutableBasenameTooLongForThePresenceReason() throws {
        var config = try FloatOwnerLinkConfig.parse(FloatOwnerLinkConfigTests.external).get()
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        config.send = try executable(in: directory, pathLength: 211)
        try expectSaveRefused(config, error: reasonTooLong)
    }

    @Test func draftIgnoresSecondSaveWhilePresenceIsPending() throws {
        let (url, store, guardian) = saveTarget()
        let draft = FloatOwnerLinkDraft(url: url, guardian: guardian)
        let bot = makeBot()
        draft.mode = .external
        draft.send = "/usr/bin/printenv"
        draft.inbox = "/private/var/tmp/owner-inbox.jsonl"
        let approvedConfig = draft.config
        let presence = DelayedOwnerPresence()

        draft.save(bot: bot, presence: presence)
        draft.send = "/usr/bin/true"
        draft.save(bot: bot, presence: presence)

        #expect(presence.reasons.count == 1)
        #expect(draft.saving)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(store.saves == 0)

        presence.finish(.approved)

        #expect(!draft.saving)
        #expect(FloatWorkRoots.privateListText(url) == approvedConfig.text())
        #expect(guardian.isPinned(approvedConfig.text()))
        #expect(store.saves == 1)
        #expect(draft.message == "저장했어요 / Saved")
    }

    @Test(arguments: [FloatOwnerPresenceResult.failed, .cancelled])
    func draftClearsSavingAfterDelayedRejection(outcome: FloatOwnerPresenceResult) {
        let (url, store, guardian) = saveTarget()
        let draft = FloatOwnerLinkDraft(url: url, guardian: guardian)
        let bot = makeBot()
        let presence = DelayedOwnerPresence()

        draft.save(bot: bot, presence: presence)
        #expect(draft.saving)
        presence.finish(outcome)

        #expect(!draft.saving)
        #expect(draft.message == notSaved)
        #expect(store.saves == 0)
    }

    @Test func draftClearsSavingAfterParseAndWriteErrors() throws {
        let (fileURL, store, guardian) = saveTarget()
        let url = fileURL.appendingPathComponent("owner-link")
        let draft = FloatOwnerLinkDraft(url: url, guardian: guardian)
        let bot = makeBot()
        let presence = DelayedOwnerPresence()

        draft.send = "relative/tool"
        draft.save(bot: bot, presence: presence)
        #expect(!draft.saving)
        #expect(draft.message == FloatOwnerLinkStore.describe(.relativePath("send")))
        #expect(presence.reasons.isEmpty)

        // A regular file where the config directory should be makes writing fail.
        try FloatOwnerLinkStore.write("blocked", to: fileURL)
        draft.send = "/usr/bin/printenv"
        draft.save(bot: bot, presence: presence)
        #expect(draft.saving)
        presence.finish(.approved)

        #expect(!draft.saving)
        #expect(draft.message?.contains("Could not write the file") == true)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(store.saves == 0)
    }
}
