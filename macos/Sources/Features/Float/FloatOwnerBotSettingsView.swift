import SwiftUI

/// Settings ▸ 오너 봇: the connection mode (built-in bot or an external connection, FloatOwnerLink),
/// then either Floaterm's own Telegram bot for owner questions or the external send command and
/// inbox. The bot token is typed here by the owner only, goes straight to the Keychain
/// (FloatOwnerBot.connect) and is never shown again.
struct FloatOwnerBotSettingsView: View {
    @ObservedObject private var bot: FloatOwnerBot = .shared
    @StateObject private var link = FloatOwnerLinkDraft()
    @State private var token = ""
    /// True from a connect click until that connect settles, so later state flips leave the field alone.
    @State private var submitted = false

    var body: some View {
        Form {
            Section {
                Picker("연결 방식 / Connection", selection: linkMode) {
                    Text("내장 봇 / Built-in bot").tag(FloatOwnerLinkMode.builtin as FloatOwnerLinkMode?)
                    Text("외부 연결 / External").tag(FloatOwnerLinkMode.external as FloatOwnerLinkMode?)
                    if let invalid = link.invalidMode {
                        Text(invalid.isEmpty ? "빈 값 / Empty" : invalid).tag(nil as FloatOwnerLinkMode?)
                    }
                }
                .pickerStyle(.segmented)
                Text(link.status)
                    .font(.caption)
                    .foregroundStyle(link.refusals.isEmpty ? Color.secondary : Color.red)
                if link.canSaveResolvedPaths {
                    Button("해석된 경로로 다시 저장 / Save with resolved path") { link.saveWithResolvedPaths(bot: bot) }
                        .disabled(link.saving)
                }
                if link.mode == .external || link.savedMode != link.mode || !link.refusals.isEmpty {
                    HStack {
                        if let message = link.message {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(message.hasPrefix("저장") ? Color.green : Color.red)
                        }
                        Spacer()
                        Button("저장 / Save") { link.save(bot: bot) }
                            .disabled(link.saving)
                    }
                }
            } header: {
                Text("연결 방식 / Connection")
            }

            if link.mode == .external || !link.refusals.isEmpty {
                FloatOwnerLinkSections(draft: link)
            }
            if link.mode == .builtin && link.invalidMode == nil {
                builtinSections
            }

            FloatProxyDecisionSettingsSection()
        }
        .formStyle(.grouped)
        .onAppear {
            link.load()
            bot.refresh()
        }
        .onChange(of: bot.state) { state in
            guard submitted, state != .checking else { return }
            submitted = false
            // The token leaves view state only once it is stored; a refused or failed connect keeps it.
            if case .failed = state, !token.isEmpty {
                FloatEvents.record("secret_save_failed", paneID: "", fields: ["field": "bot_token", "kind": "connect_failed"])
            }
            token = FloatOwnerBotText.tokenDraft(token, after: state)
        }
    }

    private var linkMode: Binding<FloatOwnerLinkMode?> {
        Binding(get: { link.invalidMode == nil ? link.mode : nil }, set: { mode in
            if let mode { link.selectMode(mode) }
        })
    }

    @ViewBuilder
    private var builtinSections: some View {
        Section {
            Text(FloatOwnerBotText.status(bot.state))
                .foregroundStyle(statusColor)
            if case .waitingForStart(_, let code) = bot.state {
                Text(code)
                    .font(.system(.title2, design: .monospaced))
                    .textSelection(.enabled)
                Text("봇에게 「/start \(code)」 를 보내면 이 앱에 「이 계정이 맞아요?」 창이 떠요. 이름과 ID가 본인이면 「맞아요」. 코드는 10분 동안만 써요. / After you send \"/start \(code)\", this app asks \"Is this you?\" with the sender's name and ID. The code works for 10 minutes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("상태 / Status")
        }

        if showsConnect {
            Section {
                SecureField("봇 토큰 / Bot token", text: $token)
                    .textContentType(.password)
                    .onSubmit(connect)
                HStack {
                    Spacer()
                    Button("연결 / Connect", action: connect)
                        .keyboardShortcut(.defaultAction)
                        .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text("봇 연결 / Connect a bot")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("1. 텔레그램에서 @BotFather 에게 /newbot 을 보내 이 앱 전용 봇을 만들어요 (다른 프로그램이 쓰는 봇은 쓰지 마세요).")
                    Text("2. BotFather가 준 토큰을 여기에 붙여 넣고 「연결」. 토큰은 키체인에만 저장되고 다시 보이지 않아요.")
                    Text("3. 앱이 보여 주는 코드로 새 봇에게 「/start 코드」 를 10분 안에 보내고, 앱에 뜨는 확인 창에서 본인 계정이 맞으면 「맞아요」.")
                    Text("연결 전에는 질문이 앱 창으로만 와요. / Until connected, owner questions appear only in the app.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }

        if showsDisconnect {
            Section {
                HStack {
                    Text("연결을 끊으면 토큰과 오너 정보가 키체인에서 지워지고, 질문은 앱 창으로만 와요. / Disconnecting removes the token and owner from the Keychain.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("연결 끊기 / Disconnect", role: .destructive) { bot.disconnect() }
                }
            }
        }
    }

    private var showsConnect: Bool {
        switch bot.state {
        case .off, .failed: true
        case .checking, .waitingForStart, .connected: false
        }
    }

    private var showsDisconnect: Bool {
        switch bot.state {
        case .off, .checking: false
        case .waitingForStart, .connected: true
        case .failed: bot.isConfigured
        }
    }

    private var statusColor: Color {
        switch bot.state {
        case .connected: .green
        case .failed: .red
        default: .primary
        }
    }

    private func connect() {
        // Kept in the field until the bot stores it (see onChange); a bad token stays to be fixed.
        submitted = true
        bot.connect(token: token)
    }
}
