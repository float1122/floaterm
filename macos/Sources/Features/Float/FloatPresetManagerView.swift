import AppKit
import SwiftUI

struct FloatPresetManagerView: View {
    @ObservedObject var store: FloatPresetStore = .shared
    @State private var selection: FloatPreset.ID?

    var body: some View {
        // Fixed-width list (no split dragging), so a plain HStack is enough.
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    ForEach(store.presets) { preset in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.name.isEmpty ? "이름 없음" : preset.name)
                                .font(.body.weight(.medium))
                            Text(preset.command.isEmpty ? "(셸만 열기)" : preset.command)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .tag(preset.id)
                    }
                    .onMove { store.move(fromOffsets: $0, toOffset: $1) }
                }
                Divider()
                HStack(spacing: 4) {
                    Button(action: addPreset) { Image(systemName: "plus") }
                        .help("프리셋 추가")
                    Button(action: removeSelected) { Image(systemName: "minus") }
                        .disabled(selection == nil)
                        .help("선택한 프리셋 삭제")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(6)
            }
            .frame(width: 200)
            .layoutPriority(0)

            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)

            Group {
                if let preset = store.presets.first(where: { $0.id == selection }) {
                    FloatPresetEditor(preset: preset, store: store)
                        .id(preset.id)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "terminal").font(.largeTitle).foregroundStyle(.tertiary)
                        Text("왼쪽 + 로 프리셋을 추가해").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity)
            .layoutPriority(1)
        }
        .onAppear {
            if selection == nil { selection = store.presets.first?.id }
        }
    }

    private func addPreset() {
        let preset = FloatPreset(name: "새 프리셋", command: "claude", folder: "~")
        store.add(preset)
        selection = preset.id
    }

    private func removeSelected() {
        guard let id = selection else { return }
        let index = store.presets.firstIndex { $0.id == id }
        store.remove(id: id)
        if let index, !store.presets.isEmpty {
            selection = store.presets[min(index, store.presets.count - 1)].id
        } else {
            selection = nil
        }
    }
}

private struct FloatPresetEditor: View {
    let preset: FloatPreset
    let store: FloatPresetStore
    // Observed so accounts added in the 계정 tab show up right away.
    @ObservedObject private var profiles: FloatProfileStore = .shared

    init(preset: FloatPreset, store: FloatPresetStore) {
        self.preset = preset
        self.store = store
    }

    var body: some View {
        Form {
            // Full-width stacked fields: no Form label column, so no duplicate
            // labels and no half-width fields. The caption above is the only label.
            fieldBlock("이름") {
                TextField("", text: binding(for: \.name))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
            }
            Picker("클라이언트", selection: clientSelection) {
                Text("Claude Code").tag(FloatClient.claude)
                Text("Codex").tag(FloatClient.codex)
                Text("Gemini (Antigravity)").tag(FloatClient.gemini)
                Text("Custom").tag(FloatClient.custom)
            }
            fieldBlock("명령") {
                // Grows with its content up to 8 lines; a longer command scrolls inside the field, and hidden
                // characters (bidi, zero-width) are not made visible here.
                TextField("", text: binding(for: \.command),
                          prompt: Text(isClaude ? "claude --resume 세션ID" : "실행 명령"), axis: .vertical)
                    .labelsHidden()
                    .lineLimit(1...8)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                    .font(.body.monospaced())
                    .textFieldStyle(.roundedBorder)
            }
            fieldBlock("폴더") {
                HStack(spacing: 8) {
                    TextField("", text: binding(for: \.folder), prompt: Text("~ (홈)"))
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                        .font(.body.monospaced())
                        .textFieldStyle(.roundedBorder)
                    Button("선택…", action: chooseFolder)
                }
            }
            if isClaude {
                FloatCommandBuilder(command: binding(for: \.command))
                Picker("Claude 계정", selection: binding(for: \.profileID)) {
                    Text("기본 계정 (설정 기준)").tag(String?.none)
                    ForEach(profiles.all) { profile in
                        Text(accountLabel(profile)).tag(Optional(profile.id))
                    }
                }
            } else {
                Text("메모리 주입·자동 재개·권한 자동 응답은 Claude만 지원")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if FloatPresetStore.hasHiddenCharacters(preset) {
                Label("숨은 문자가 있어서 서명 안 됨 — 기본 모양으로 열려 / Hidden characters: not signed, opens in the basic shape",
                      systemImage: "exclamationmark.shield")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if !folderExists {
                Label("폴더가 없어서 홈에서 열려", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Text("명령은 로그인 셸에 입력돼. 명령이 끝나도 터미널은 닫히지 않아.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Section("열기") {
                HStack {
                    Button("새 탭") { FloatPresetLauncher.launch(preset, target: .tab) }
                    Button("오른쪽 분할") { FloatPresetLauncher.launch(preset, target: .split(.right)) }
                    Button("아래 분할") { FloatPresetLauncher.launch(preset, target: .split(.down)) }
                    Button("새 창") { FloatPresetLauncher.launch(preset, target: .window) }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var isClaude: Bool { !FloatClientAdapters.isNonClaude(preset.client) }

    private func binding<Value>(for field: WritableKeyPath<FloatPreset, Value>) -> Binding<Value> {
        Binding(get: { preset[keyPath: field] }, set: { value in
            edit { $0[keyPath: field] = value }
        })
    }

    // Use the displayed values to identify the owner's edit. Only edits to the visible command, folder,
    // or client can establish trust; name and account changes carry forward the current preset's trust.
    private func edit(_ change: (inout FloatPreset) -> Void) {
        var edited = preset
        change(&edited)
        store.ownerEdit(previous: preset, edited: edited)
    }

    private var clientSelection: Binding<FloatClient> {
        Binding(get: { preset.client?.effectiveClient ?? .claude }, set: { client in
            edit { edited in
                edited.client = client
                switch client {
                case .claude: edited.command = "claude"
                case .codex: edited.command = "codex"
                case .gemini: edited.command = "agy"
                default: edited.command = ""
                }
            }
        })
    }

    /// Label above a full-width field, so the field reads as editable.
    private func fieldBlock<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func accountLabel(_ profile: FloatProfile) -> String {
        let email = profiles.accounts[profile.id]?.email ?? "로그인 안 됨"
        return "\(profile.name) — \(email)"
    }

    private var folderExists: Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: preset.resolvedFolder, isDirectory: &isDir) && isDir.boolValue
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: preset.resolvedFolder)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let home = NSHomeDirectory()
        edit { $0.folder = url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path }
    }
}

/// Pick a Claude option, type its value, 추가 → appended to the command
/// (starts with `claude`, single spaces, quoting handled).
private struct FloatCommandBuilder: View {
    @Binding var command: String
    @State private var flag: FloatClaudeFlag = FloatClaudeFlag.all[0]
    @State private var value = ""

    var body: some View {
        // Three full-width rows (option, value, add): nothing sits side by side
        // in the Form row, so the value field never collapses.
        VStack(alignment: .leading, spacing: 6) {
            Picker("옵션", selection: $flag) {
                ForEach(FloatClaudeFlag.all) { option in
                    Text("\(option.flag)  ·  \(option.summary)").tag(option)
                }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            .onChange(of: flag) { _ in value = "" }

            valueField
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack {
                Spacer()
                Button("추가") {
                    command = FloatClaudeFlag.append(flag, value: value, to: command)
                    value = ""
                }
                .disabled(flag.valueIsRequired && value.trimmingCharacters(in: .whitespaces).isEmpty)
                .keyboardShortcut(.return, modifiers: [.command])
            }
            Text("옵션 고르고 값 넣고 추가(⌘↩) → 명령 뒤에 자동으로 붙어. 명령이 비어 있으면 claude 부터 시작해.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var valueField: some View {
        switch flag.value {
        case .none:
            Text("값 없음").font(.caption).foregroundStyle(.secondary)
        case .text(let placeholder), .optional(let placeholder):
            TextField("", text: $value, prompt: Text(placeholder))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .frame(minWidth: 160, maxWidth: .infinity)
                .onSubmit {
                    guard !(flag.valueIsRequired && value.isEmpty) else { return }
                    command = FloatClaudeFlag.append(flag, value: value, to: command)
                    value = ""
                }
        case .choice(let choices):
            Picker("값", selection: $value) {
                Text("선택…").tag("")
                ForEach(choices, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
