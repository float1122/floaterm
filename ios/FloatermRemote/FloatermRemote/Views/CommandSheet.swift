import SwiftUI

/// A command waiting for the owner's confirmation.
struct PendingCommand: Identifiable {
    let id = UUID()
    let command: RemoteCommand
}

/// Under a pane's screen: its permission dialog's choices, resume, switch account and a one-line input.
/// Every action opens the confirmation sheet first; nothing is sent from here directly.
struct CommandBar: View {
    @EnvironmentObject private var model: AppModel
    let pane: RemotePane
    @Binding var pending: PendingCommand?
    /// The line being typed; the pane view clears it once the Mac took it.
    @Binding var text: String
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let prompt = pane.prompt {
                VStack(alignment: .leading, spacing: 6) {
                    Text(prompt.question.isEmpty ? "권한 질문" : prompt.question).font(.subheadline.bold())
                    if !prompt.detail.isEmpty {
                        // The whole command, never cut: a long one scrolls inside a capped box.
                        ScrollView {
                            Text(prompt.detail)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 160)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(prompt.options) { option in
                        Button("\(option.number). \(option.label)") {
                            pending = PendingCommand(command: .answer(hash: prompt.hash, choice: option.number, label: option.label,
                                                                      detail: prompt.detail))
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    }
                }
            }
            HStack(spacing: 8) {
                if pane.canResume {
                    Button { pending = PendingCommand(command: .resume) } label: {
                        Label("살리기", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                }
                if !otherProfiles.isEmpty {
                    Menu {
                        ForEach(otherProfiles) { profile in
                            Button(profile.name) {
                                pending = PendingCommand(command: .switchAccount(profileID: profile.id, name: profile.name))
                            }
                        }
                    } label: {
                        Label("계정 바꾸기", systemImage: "person.2")
                    }
                    .buttonStyle(.bordered)
                }
            }
            HStack(spacing: 8) {
                TextField("이 패널에 보낼 한 줄", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.send)
                    .onSubmit(confirmSend)
                Button(action: confirmSend) { Image(systemName: "paperplane.fill") }
                    .buttonStyle(.borderedProminent)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("보내기")
            }
            .keepsKeyboard()
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var otherProfiles: [RemoteProfile] {
        model.profiles.filter { $0.id != pane.profileID }
    }

    private func confirmSend() {
        let line = text.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return }
        if let found = RemoteCommand.sendProblem(line) {
            problem = found
            return
        }
        problem = nil
        pending = PendingCommand(command: .send(text: line, clientID: UUID().uuidString))
    }
}

/// The confirmation before anything reaches a pane: target, state and what is sent. 「보내기」 signs with the
/// bio key, so iOS asks for Face ID right then. A refusal stays on the sheet with the Mac's reason.
struct CommandConfirmSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let pane: RemotePane
    let pending: PendingCommand
    /// Called when the Mac took the command.
    var onDone: () -> Void = {}
    @State private var running = false
    @State private var refusal: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    Text(pane.displayName).font(.title3.bold())
                    StateBadge(state: pane.state)
                    Spacer()
                }
                if let profile = pane.profileName {
                    Text(profile).font(.subheadline).foregroundStyle(.secondary)
                }
                Text(pending.command.title).font(.headline)
                ScrollView {
                    Text(pending.command.preview)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(maxHeight: 280)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 10))
                if let refusal {
                    Label(refusal, systemImage: "exclamationmark.octagon")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                    if case .send(let text, _) = pending.command {
                        Button("컨트롤러에게 부탁") {
                            if model.askController(pane: pane, text: text) {
                                dismiss()
                            } else {
                                self.refusal = model.sendBlock?.hint ?? "지금은 컨트롤러에게 못 보내"
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                Spacer()
                Button {
                    Task { await confirm() }
                } label: {
                    HStack {
                        if running { ProgressView() } else { Image(systemName: "faceid") }
                        Text(refusal == nil ? "Face ID로 보내기" : "다시 보내기")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(running)
            }
            .padding()
            .navigationTitle("확인")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func confirm() async {
        running = true
        defer { running = false }
        if let reason = await model.run(pending.command, on: pane) {
            refusal = reason
        } else {
            onDone()
            dismiss()
        }
    }
}
