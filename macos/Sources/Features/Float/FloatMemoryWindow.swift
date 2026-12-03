import AppKit
import SwiftUI

/// One row of `mem search --json`.
struct FloatMemoryRow: Identifiable, Equatable {
    let id: Int
    let ts: String
    let scope: String
    let kind: String
    let source: String
    let text: String
    let tags: [String]
    let fromRole: String?
    let toRole: String?
    let supersededBy: Int?

    /// nil when the JSON is not a memory row.
    init?(_ object: [String: Any]) {
        guard let id = object["id"] as? Int, let text = object["text"] as? String else { return nil }
        self.id = id
        self.text = text
        ts = object["ts"] as? String ?? ""
        scope = object["scope"] as? String ?? ""
        kind = object["kind"] as? String ?? ""
        source = object["source"] as? String ?? ""
        tags = (object["tags"] as? [String] ?? []).map { tag in
            // Tag index suffix ("환율/3") is bookkeeping, not part of the tag.
            let parts = tag.split(separator: "/")
            return parts.count > 1 && parts.last?.allSatisfy(\.isNumber) == true ? parts.dropLast().joined(separator: "/") : tag
        }
        fromRole = object["from_role"] as? String
        toRole = object["to_role"] as? String
        supersededBy = object["superseded_by"] as? Int
    }

    static func parse(_ data: Data) -> [FloatMemoryRow] {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return list.compactMap(FloatMemoryRow.init)
    }

    var isSuperseded: Bool { supersededBy != nil }
    /// Bundles start with the summary line; that is what the list shows first.
    var headline: String { text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text }
}

/// How an owner edit of a memory ended.
enum FloatMemoryEditResult: Equatable {
    /// Nothing to save (empty or the same text).
    case unchanged
    case saved
    /// `mem` exited with `code`; the editor stays open with the text.
    case failed(code: Int32)

    var status: String? {
        switch self {
        case .unchanged: nil
        case .saved: "저장했어요."
        case .failed(let code): "저장 실패 (mem \(code)). 적은 내용은 그대로 있어요."
        }
    }
}

/// Search, filter, edit (= a new row that supersedes the old) and hide memories.
@MainActor
final class FloatMemoryModel: ObservableObject {
    static let kinds = ["rule", "decision", "fact", "todo", "forbid", "preference"]
    static let kindLabels = ["rule": "규칙", "decision": "결정", "fact": "사실", "todo": "할 일", "forbid": "금지", "preference": "선호"]

    @Published var query = ""
    @Published var scope = ""
    @Published var fromRole = ""
    @Published var kind = ""
    @Published var showSuperseded = false
    @Published private(set) var rows: [FloatMemoryRow] = []
    @Published private(set) var status = ""
    @Published var config = FloatMemoryConfig.load()
    let roles = FloatMemoryRoleTable.load(FloatMemoryPaths.bundledRoles)
    let scopes = FloatMemoryScopes.load(FloatMemoryScopes.file)

    /// Preset scopes first (in preset order), then the fallback table's roles.
    var roleKeys: [String] {
        var keys: [String] = []
        for preset in FloatPresetStore.shared.presets {
            if let key = scopes.presets[preset.name], !keys.contains(key) { keys.append(key) }
        }
        for key in roles?.roles.map(\.key) ?? [] where !keys.contains(key) { keys.append(key) }
        return keys
    }

    func label(_ key: String?) -> String {
        guard let key, !key.isEmpty else { return "" }
        if let roles, roles.roles.contains(where: { $0.key == key }) { return roles.label(key) }
        return scopes.label(key) ?? key
    }

    nonisolated static func searchArguments(query: String, scope: String, fromRole: String, kind: String, all: Bool) -> [String] {
        var args = ["search"]
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { args.append(trimmed) }
        if !scope.isEmpty { args += ["--scope", scope] }
        if !fromRole.isEmpty { args += ["--from", fromRole] }
        if !kind.isEmpty { args += ["--kind", kind] }
        if all { args.append("--all") }
        return args + ["--k", "200", "--json"]
    }

    func reload() {
        guard FloatMemory.cliURL != nil else {
            status = "기억 기능이 이 빌드에 없어."
            return
        }
        status = "찾는 중…"
        let args = Self.searchArguments(query: query, scope: scope, fromRole: fromRole, kind: kind, all: showSuperseded)
        FloatMemoryCLI.run(args) { [weak self] code, data in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rows = code == 0 ? FloatMemoryRow.parse(data) : []
                self.status = code == 0 ? "\(self.rows.count)개" : "검색 실패 (mem \(code))"
            }
        }
    }

    /// The owner's edit: a new row on the owner channel that supersedes the old one. `done` gets the
    /// result; the editor closes only on `.saved` or `.unchanged`.
    func save(_ row: FloatMemoryRow, text: String, done: @escaping (FloatMemoryEditResult) -> Void) {
        status = "저장 중…"
        Self.submitEdit(row, text: text) { [weak self] result in
            if let self {
                if let status = result.status { self.status = status }
                if case .failed(let code) = result {
                    FloatEvents.record("memory_edit_failed", paneID: "", fields: ["row": row.id, "code": Int(code)])
                } else {
                    self.reload()
                }
            }
            done(result)
        }
    }

    /// Runs `mem add` for the edit (`FloatMemoryCLI.runner`, so tests swap it). Main thread.
    static func submitEdit(_ row: FloatMemoryRow, text: String, done: @escaping (FloatMemoryEditResult) -> Void) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, body != row.text else { return done(.unchanged) }
        var args = ["add", "--scope", row.scope, "--source", "owner-ui:\(row.id)", "--supersedes", String(row.id),
                    "--from", "owner", "--channel", "owner-ui"]
        if kinds.contains(row.kind) { args += ["--kind", row.kind] }
        FloatMemoryCLI.run(args + ["-"], stdin: body, ownerToken: true) { code, _ in
            MainActor.assumeIsolated { done(code == 0 ? .saved : .failed(code: code)) }
        }
    }

    /// Owner settings: how many memories a session gets, and the bundle window.
    func saveConfig() {
        // recall_k and bundle_window_sec are owner keys: mem config takes them only with the owner token.
        FloatMemoryCLI.run(config.arguments, ownerToken: true) { [weak self] code, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.config = FloatMemoryConfig.load()
                self.status = code == 0 ? "설정 저장: 참고 \(self.config.recallK)개 · 묶음 \(self.config.bundleWindowSec)초" : "설정 저장 실패 (mem \(code))"
            }
        }
    }

    func hide(_ row: FloatMemoryRow) {
        FloatMemoryCLI.run(["retire", String(row.id)]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }
}

/// The 기억 window: Window menu ▸ 기억. One instance, remembers its frame.
final class FloatMemoryWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: FloatMemoryWindowController?
    static let title = "기억"
    static let frameAutosaveName = "FloatMemoryWindow"

    private let model: FloatMemoryModel

    static func toggle() {
        if let window = shared?.window, window.isVisible {
            window.orderOut(nil)
        } else {
            show()
        }
    }

    static func show() {
        let controller = shared ?? FloatMemoryWindowController()
        shared = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        MainActor.assumeIsolated { controller.model.reload() }
    }

    private init() {
        model = MainActor.assumeIsolated { FloatMemoryModel() }
        let window = FloatEditingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.title = FloatMemoryWindowController.title
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.isExcludedFromWindowsMenu = false
        window.contentMinSize = NSSize(width: 520, height: 420)
        window.center()
        window.setFrameAutosaveName(FloatMemoryWindowController.frameAutosaveName)
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: FloatMemoryRoot(model: model))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

private struct FloatMemoryRoot: View {
    @ObservedObject var model: FloatMemoryModel
    @State private var editing: FloatMemoryRow?
    @State private var draft = ""
    @State private var saving = false
    @State private var editError: String?
    @State private var expanded: Set<Int> = []

    var body: some View {
        VStack(spacing: 0) {
            filters
            Divider()
            if model.rows.isEmpty {
                Text(model.status.isEmpty ? "기억이 없어." : model.status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(model.rows) { row in
                    rowView(row)
                }
                .listStyle(.inset)
            }
            Divider()
            HStack {
                Text(model.status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("새로고침") { model.reload() }.controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .sheet(item: $editing) { row in
            editor(row)
        }
    }

    private var filters: some View {
        VStack(spacing: 8) {
            TextField("검색 (태그·본문)", text: $model.query)
                .textFieldStyle(.roundedBorder)
                .onSubmit { model.reload() }
            HStack(spacing: 10) {
                Picker("역할", selection: $model.scope) {
                    Text("전체").tag("")
                    ForEach(model.roleKeys, id: \.self) { Text(model.label($0)).tag($0) }
                }
                Picker("보낸 쪽", selection: $model.fromRole) {
                    Text("전체").tag("")
                    ForEach(model.roleKeys, id: \.self) { Text(model.label($0)).tag($0) }
                }
                Picker("종류", selection: $model.kind) {
                    Text("전체").tag("")
                    ForEach(FloatMemoryModel.kinds, id: \.self) { Text(FloatMemoryModel.kindLabels[$0] ?? $0).tag($0) }
                }
                Toggle("대체됨도 보기", isOn: $model.showSuperseded)
            }
            HStack(spacing: 14) {
                Stepper("참고 개수: \(model.config.recallK)개", value: $model.config.recallK,
                        in: FloatMemoryConfig.recallRange)
                Stepper("묶음 시간: \(model.config.bundleWindowSec)초", value: $model.config.bundleWindowSec,
                        in: FloatMemoryConfig.windowRange, step: 30)
                Button("설정 저장") { model.saveConfig() }
                Spacer()
            }
            .controlSize(.small)
            .help("세션이 시작될 때 넣는 기억 개수와, 오너 말을 한 묶음으로 보는 간격. 바꾸면 다음 시작·다음 묶음부터 적용돼.")
            .controlSize(.small)
            .onChange(of: model.scope) { _ in model.reload() }
            .onChange(of: model.fromRole) { _ in model.reload() }
            .onChange(of: model.kind) { _ in model.reload() }
            .onChange(of: model.showSuperseded) { _ in model.reload() }
        }
        .padding(12)
    }

    @ViewBuilder
    private func rowView(_ row: FloatMemoryRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(FloatMemoryModel.kindLabels[row.kind] ?? row.kind)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(kindColor(row.kind).opacity(0.18), in: Capsule())
                Text(model.label(row.scope)).font(.caption.weight(.medium))
                if let from = row.fromRole {
                    Text("\(model.label(from)) → \(model.label(row.toRole))").font(.caption).foregroundStyle(.secondary)
                }
                Text(String(row.ts.prefix(16)).replacingOccurrences(of: "T", with: " ")).font(.caption).foregroundStyle(.secondary)
                Text(row.source).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                Spacer()
                if let next = row.supersededBy {
                    Text(next == 0 ? "숨김" : "대체됨 → #\(next)").font(.caption2).foregroundStyle(.orange)
                }
            }
            Text(expanded.contains(row.id) ? row.text : row.headline)
                .font(.callout)
                .textSelection(.enabled)
                .lineLimit(expanded.contains(row.id) ? nil : 3)
                .onTapGesture {
                    if expanded.contains(row.id) { expanded.remove(row.id) } else { expanded.insert(row.id) }
                }
            HStack(spacing: 4) {
                ForEach(Array(row.tags.prefix(8).enumerated()), id: \.offset) { _, tag in
                    Text("#" + tag).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                if !row.isSuperseded {
                    Button("수정") { draft = row.text; editError = nil; editing = row }.controlSize(.mini)
                    Button("숨기기") { model.hide(row) }.controlSize(.mini)
                }
            }
        }
        .opacity(row.isSuperseded ? 0.45 : 1)
        .padding(.vertical, 4)
    }

    private func editor(_ row: FloatMemoryRow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("기억 수정 — 저장하면 새 기억이 되고, 지금 것은 「대체됨」으로 남아.").font(.callout)
            TextEditor(text: $draft)
                .font(.system(size: 13))
                .frame(minWidth: 520, minHeight: 260)
                .border(Color.secondary.opacity(0.3))
            HStack {
                if let editError {
                    Text(editError).font(.caption).foregroundStyle(.red)
                }
                Spacer()
                Button("취소") { editing = nil }
                    .disabled(saving)
                Button("저장") {
                    saving = true
                    editError = nil
                    model.save(row, text: draft) { result in
                        saving = false
                        if case .failed = result {
                            editError = result.status
                        } else {
                            editing = nil
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving)
            }
        }
        .padding(16)
    }

    private func kindColor(_ kind: String) -> Color {
        switch kind {
        case "forbid": .red
        case "rule": .purple
        case "decision": .blue
        case "todo": .orange
        case "preference": .pink
        default: .gray
        }
    }
}

/// Settings ▸ 기억: one switch for hooks + FloatTerm feeding, plus maintenance buttons.
struct FloatMemorySettingsView: View {
    @State private var enabled = FloatMemory.isEnabled && FloatMemoryBridge.isInstalled
    @State private var recallOn = FloatRecallInjection.isOn()
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                Toggle("공유 기억 켜기", isOn: Binding(get: { enabled }, set: setEnabled))
                    .disabled(FloatMemory.cliURL == nil)
                Toggle("세션 시작·compact 때 관련 기억 자동으로 넣기", isOn: Binding(get: { recallOn }, set: { on in
                    do {
                        try FloatRecallInjection.set(on)
                        recallOn = on
                    } catch {
                        message = "설정을 못 바꿨어: \(error.localizedDescription)"
                    }
                }))
                .disabled(!enabled)
            } footer: {
                Text("켜면 세션이 시작·재개·compact될 때 그 패널의 할 일·가져갈 메모를 넣어 줘(SessionStart 훅). 그 패널 역할(앱A·앱B·컨트롤러…)의 관련 기억 자동 주입은 기본 꺼짐이야 — 세션은 컨텍스트로 일하다가 필요할 때 mem search 로 찾아. 세션 간 메시지·할 일·텔레그램·끝난 턴(오너 말 + 최종 응답)은 3분 묶음으로 저장돼. 저장 전에 비밀 값은 가려. 끄면 훅을 지우고 패널 역할 파일도 지워. 이미 떠 있는 Claude는 다음 시작부터 반영돼.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            FloatTaggerSection(tagger: FloatTagger.shared)
            FloatLegalMCPSection()
            FloatSessionTuningSection()
            Section {
                HStack {
                    Button("기억 창 열기") { FloatMemoryWindowController.show() }
                    Button("텔레그램·메모 지금 가져오기") {
                        message = "가져오는 중…"
                        MainActor.assumeIsolated {
                            FloatMemory.shared.ingestNow { code, _ in message = code == 0 ? "가져왔어." : "실패 (mem \(code))" }
                        }
                    }
                    .disabled(!enabled)
                }
                Text("저장 위치: \(FloatMemoryPaths.database.path)").font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if FloatMemory.cliURL == nil {
                Text("이 빌드에는 mem CLI가 안 들어 있어 (float/build.sh로 빌드한 앱에서만 켜져).")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { enabled = FloatMemory.isEnabled && FloatMemoryBridge.isInstalled }
    }

    private func setEnabled(_ on: Bool) {
        do {
            try MainActor.assumeIsolated { try FloatMemoryBridge.setEnabled(on) }
            enabled = FloatMemory.isEnabled && FloatMemoryBridge.isInstalled
            message = on ? "켰어. 새로 시작하는 세션부터 기억이 들어가." : "껐어."
        } catch {
            enabled = FloatMemory.isEnabled && FloatMemoryBridge.isInstalled
            message = "실패: \(error.localizedDescription)"
        }
    }
}
