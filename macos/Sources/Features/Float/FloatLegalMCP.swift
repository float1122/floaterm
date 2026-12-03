import Foundation
import OSLog
import SwiftUI

/// The 법제처 DRF OC key: a self-only login Keychain item (FloatKeychainSecretStore, like the
/// external tagger key), never UserDefaults or logs.
///
/// The bundled `legal-mcp` Python server reads its OC key from a 0600 file (`LAW_OC_FILE`), so
/// while 법률검토 MCP is on Floaterm writes the key atomically to `legal-mcp/oc.key` inside a
/// 0700 folder. Turning 법률검토 MCP off empties the file again.
struct FloatLegalOCKey {
    static let service = "do.float.term.legal-oc"
    static let account = "oc-key"
    static let maxLength = 4096
    private static let logger = Logger(subsystem: "do.float.term", category: "legal")

    let store: FloatSecretStore
    let file: URL
    let selfApp: String?

    init(store: FloatSecretStore = FloatKeychainSecretStore(service: Self.service, account: Self.account,
                                                            label: "Floaterm legal MCP OC key"),
         file: URL = FloatLegalMCP.keyFile,
         selfApp: String? = FloatKeychainAccessCheck.selfApp) {
        self.store = store
        self.file = file
        self.selfApp = selfApp
    }

    /// Printable, one line, not empty, not huge.
    static func normalized(_ key: String) -> String? {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxLength,
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f }) else { return nil }
        return trimmed
    }

    /// Replaces the stored key with a fresh self-only item.
    func save(_ key: String) -> Bool {
        guard let value = Self.normalized(key) else { return false }
        return store.replace(with: Data(value.utf8)) == .added
    }

    var isStored: Bool { read() != nil }

    func read() -> String? {
        switch store.trustedRead(selfApp: selfApp) {
        case .found(let data):
            return String(data: data, encoding: .utf8).flatMap(Self.normalized)
        case .missing:
            return nil
        case .failed(let status):
            Self.logger.error("legal OC key item unreadable or not FloatTerm's own (status \(status, privacy: .public)); save the key again")
            return nil
        }
    }

    /// Atomically writes the stored key to the 0600 file `legal-mcp` reads (dir 0700).
    /// False when there is no key to write (empties any existing file).
    @discardableResult
    func writeFile() -> Bool {
        guard let key = read() else {
            clearFile()
            return false
        }
        let fm = FileManager.default
        let dir = file.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try FloatClaudeBridge.writeAtomically(Data(key.utf8), to: file, permissions: 0o600)
            return true
        } catch {
            Self.logger.error("legal OC key file not written: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Empties the key file (it stays, 0600 and empty).
    func clearFile() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path),
              let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        try? handle.truncate(atOffset: 0)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// Registers the bundled `floatterm-legal` MCP server (Korean law lookup via 법제처 DRF) and
/// manages the `legal-review` Claude Code skill across `~/.claude` and every profile.
enum FloatLegalMCP {
    static let serverName = "floatterm-legal"
    static let enabledKey = "FloatLegalMCPEnabled"
    static let envKeyFile = "LAW_OC_FILE"
    static let envLogDir = "LEGAL_MCP_LOG_DIR"
    static let ocKeyURL = URL(string: "https://open.law.go.kr")!

    static let skillFolderName = "legal-review"
    static let skillFileName = "SKILL.md"
    static let skillDisabledFileName = "SKILL.md.disabled"
    static let skillMarker = "<!-- floatterm:legal-review -->"

    private static let logger = Logger(subsystem: "do.float.term", category: "legal")

    // MARK: Paths

    static func directory(support: URL) -> URL {
        support.appendingPathComponent("legal-mcp", isDirectory: true)
    }

    static func keyFile(support: URL) -> URL {
        directory(support: support).appendingPathComponent("oc.key")
    }

    static func logDirectory(support: URL) -> URL {
        directory(support: support).appendingPathComponent("logs", isDirectory: true)
    }

    static var directory: URL { directory(support: FloatPaths.supportDirectory) }
    static var keyFile: URL { keyFile(support: FloatPaths.supportDirectory) }
    static var logDirectory: URL { logDirectory(support: FloatPaths.supportDirectory) }

    static var serverScript: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/legal-mcp/run_server.py")
    }

    static var serverExists: Bool {
        FileManager.default.fileExists(atPath: serverScript.path)
    }

    /// Ensures the parent folder and audit log directory exist with 0700 permissions.
    static func prepareLogDirectory(_ logDir: URL = Self.logDirectory, fm: FileManager = .default) throws {
        let parent = logDir.deletingLastPathComponent()
        for dir in [parent, logDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }

    // MARK: Setting

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    static func setEnabledValue(_ on: Bool, in defaults: UserDefaults) {
        defaults.set(on, forKey: enabledKey)
    }

    static var isEnabled: Bool {
        get { isEnabled(in: .standard) }
        set { setEnabledValue(newValue, in: .standard) }
    }

    /// Pure outcome of saving the OC key in Settings. The draft is cleared only after the key is stored;
    /// the note never contains the key.
    struct KeyApply: Equatable {
        var keyDraft: String
        var keyStored: Bool
        var note: String
        var saved: Bool
        var keyFailed = false
    }

    static func applyKey(draft: String, keyStored: Bool, saveKey: (String) -> Bool) -> KeyApply {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return KeyApply(keyDraft: draft, keyStored: keyStored, note: "OC 키를 넣어 줘.", saved: false)
        }
        guard saveKey(draft) else {
            return KeyApply(keyDraft: draft, keyStored: keyStored,
                            note: "OC 키를 저장하지 못했어 (한 줄로 된 키만 돼). 입력한 키는 그대로 있어.",
                            saved: false, keyFailed: true)
        }
        return KeyApply(keyDraft: "", keyStored: true, note: "저장됨", saved: true)
    }

    // MARK: MCP registration

    /// User-scope MCP server entry. Only paths go in `-e`, never the OC key itself.
    static func desiredEntry(serverScript: String = Self.serverScript.path,
                             keyFile: String = Self.keyFile.path,
                             logDir: String = Self.logDirectory.path) -> FloatMCPRegistration.Entry {
        FloatMCPRegistration.Entry(
            command: "/usr/bin/env",
            args: ["python3", "-B", "-E", "-s", serverScript],
            env: [
                envKeyFile: keyFile,
                envLogDir: logDir,
            ]
        )
    }

    static func registered(inConfig data: Data) -> FloatMCPRegistration.Entry? {
        FloatMCPRegistration.registered(inConfig: data, serverName: serverName)
    }

    static func registered(for profile: FloatProfile) -> FloatMCPRegistration.Entry? {
        FloatMCPRegistration.registered(for: profile, serverName: serverName)
    }

    /// nil = already registered with the exact same command, args and env.
    static func registerScript(existing: FloatMCPRegistration.Entry?,
                               serverScript: String = Self.serverScript.path,
                               keyFile: String = Self.keyFile.path,
                               logDir: String = Self.logDirectory.path,
                               quote: (String) -> String = FloatClaudeBridge.shellQuoted) -> String? {
        FloatMCPRegistration.registerScript(
            serverName: serverName,
            existing: existing,
            desired: desiredEntry(serverScript: serverScript, keyFile: keyFile, logDir: logDir),
            quote: quote
        )
    }

    /// nil = nothing registered, nothing to run.
    static func unregisterScript(existing: FloatMCPRegistration.Entry?) -> String? {
        FloatMCPRegistration.unregisterScript(serverName: serverName, existing: existing)
    }

    static func register(completion: @escaping (String) -> Void) {
        register { _, _, report in completion(report) }
    }

    static func register(result: @escaping (_ ok: Bool, _ changed: Bool, _ report: String) -> Void) {
        guard serverExists else {
            return result(false, false, "법률검토 도구 파일이 앱에 없어 (\(serverScript.path)). float/build.sh 로 다시 빌드해줘.")
        }
        try? prepareLogDirectory()
        let scriptPath = serverScript.path
        let keyPath = keyFile.path
        let logPath = logDirectory.path
        FloatMCPRegistration.runProfiles(
            script: { profile, quote in
                Self.registerScript(existing: Self.registered(for: profile), serverScript: scriptPath,
                                    keyFile: keyPath, logDir: logPath, quote: quote)
            },
            verb: "등록",
            completion: result
        )
    }

    static func unregister(completion: @escaping (String) -> Void) {
        unregister { _, _, report in completion(report) }
    }

    static func unregister(result: @escaping (_ ok: Bool, _ changed: Bool, _ report: String) -> Void) {
        FloatMCPRegistration.runProfiles(
            script: { profile, _ in Self.unregisterScript(existing: Self.registered(for: profile)) },
            verb: "해제",
            completion: result
        )
    }

    /// Turns 법률검토 MCP on or off: updates UserDefaults, key file, skill files, and MCP registration.
    static func setEnabled(_ on: Bool,
                           defaults: UserDefaults = .standard,
                           key: FloatLegalOCKey = FloatLegalOCKey(),
                           logDir: URL = Self.logDirectory,
                           completion: @escaping (_ ok: Bool, _ changed: Bool, _ report: String) -> Void = { _, _, _ in }) {
        setEnabledValue(on, in: defaults)
        if on {
            try? prepareLogDirectory(logDir)
            _ = key.writeFile()
            installSkillAll()
            register(result: completion)
        } else {
            key.clearFile()
            disableSkillAll()
            unregister(result: completion)
        }
    }

    // MARK: Skill (skills/legal-review/SKILL.md)

    /// Must match `skills/legal-review/SKILL.md` byte-for-byte (verified by FloatLegalMCPTests).
    static let skillContent = #"""
    ---
    name: legal-review
    description: >-
      Korean statute, precedent, and administrative rule verification via the
      floatterm-legal MCP server (법제처 DRF). Activates when the user says
      "법률검토", "법 위반인지", "조문 확인", "판례 찾아줘", or "legal review".
    ---
    <!-- floatterm:legal-review -->

    # Legal Review (법률검토)

    Verify every Korean legal claim against official 법제처 DRF text. 기억·추측 인용 禁, 原文 대조 必.

    ## Prereq (先 확인)

    Requires MCP server `floatterm-legal` tools:
    `law_find`, `law_search`, `law_article`, `law_history`, `case_search`, `case_text`, `case_lookup`, `decision_text`, `admrul_search`, `admrul_text`.

    - Tool missing or `MissingKey` error → tell the user to turn on `설정 ▸ 법률검토` and enter their 법제처 OC key, then 停. Never fabricate or answer from memory instead.

    ## Query Rules (검색 禁則)

    - Send only law names, article numbers, case numbers, and abstract legal keywords.
    - 사실관계·personal info (이름·주민등록번호·전화번호·이메일·URL·사건 당사자·회사명 등) 禁.

    ## Steps (先→後)

    1. **Extract claims:** split the document or question into individual legal claims (쟁점별 분리).
    2. **Set 기준일 (`as_of`):** identify the target date (`YYYYMMDD`) for each claim. Past event or contract date → pass `as_of` 必; current law → omit `as_of` (현행).
    3. **Verify statutes:** find the exact statute via `law_search` if unsure, locate relevant articles via `law_find`, then fetch verbatim text via `law_article(as_of)`. Use `law_history` when revision timeline or 부칙 matters.
    4. **Check precedents·decisions·admin rules (필요 시):**
       - Precedents: `case_lookup` (exact 사건번호) or `case_search` → `case_text`.
       - Decisions·interpretations: `decision_text` (`expc` 법령해석례, `decc` 행정심판례, `ttSpecialDecc` 조세심판원, `ftc` 공정위, `ppc` 개보위, `detc` 헌재).
       - Administrative rules (지침·고시·예규·훈령): `admrul_search` → `admrul_text`.
    5. **Quote verbatim:** cite 原文 verbatim with 시행일 and the masked source URL returned by the tool. Never paraphrase inside quotes.

    ## Output

    Summarize every claim in a table, followed by quoted 原文 (with 시행일 + source URL) for each verified item:

    | 쟁점 (Claim) | 기준일 | 근거 (법령·조문·시행일·URL) | 판정 | route |
    |---|---|---|---|---|
    | ... | YYYYMMDD / 현행 | ... | 일치 / 불일치 / 근거 없음 / 해석 필요 | 자동 통과 / 사람 확인 / 변호사·세무사 회부 |

    - **판정:** `일치` (原文 matches claim) / `불일치` (contradicts 原文) / `근거 없음` (no supporting provision found) / `해석 필요` (depends on facts or open legal interpretation).
    - **route:**
      - `자동 통과`: clear statutory match, low risk.
      - `사람 확인`: minor ambiguity, factual check needed, or DRF text unavailable (e.g. HTML-only precedent).
      - `변호사·세무사 회부`: penalties (형벌·과태료·행정처분), tax (세금·조세), or multi-step judgments (복합·다단계 법리 판단) → 必 회부.

    Always end the response with:

    법률 자문이 아님 (not legal advice)

    """#

    enum SkillInstallOutcome: Equatable {
        case unchanged
        case written
        /// A different file (not an older Floaterm copy) was there; it was copied to `backup` first.
        case replaced(backup: URL)
    }

    enum SkillDisableOutcome: Equatable {
        case missing
        case disabled(URL)
        case foreignUntouched
    }

    /// Skills folders to manage: `~/.claude/skills` (created on install if missing) and each profile's
    /// existing `skills` folder, once per real folder.
    static func skillTargets(shared: URL, profileDirectories: [URL], includeMissingShared: Bool = true,
                             fm: FileManager = .default) -> [URL] {
        var seen = Set<String>()
        var out: [URL] = []
        let candidates = [shared.appendingPathComponent("skills", isDirectory: true)]
            + profileDirectories.map { $0.appendingPathComponent("skills", isDirectory: true) }
        for (index, dir) in candidates.enumerated() {
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue
            guard exists || (index == 0 && includeMissingShared) else { continue }
            let real = dir.resolvingSymlinksInPath().standardizedFileURL.path
            if seen.insert(real).inserted { out.append(dir) }
        }
        return out
    }

    /// Writes `legal-review/SKILL.md` into `skillsDir`. A foreign file (without `skillMarker`) is backed up
    /// next to it as `SKILL.md.bak-<epoch>` first; an older Floaterm copy is refreshed in place.
    static func installSkill(into skillsDir: URL, now: Date = Date(),
                             fm: FileManager = .default) throws -> SkillInstallOutcome {
        let skillDir = skillsDir.appendingPathComponent(skillFolderName, isDirectory: true)
        try fm.createDirectory(at: skillDir, withIntermediateDirectories: true)
        let file = skillDir.appendingPathComponent(skillFileName)
        let data = Data(skillContent.utf8)
        var outcome = SkillInstallOutcome.written
        if let existing = try? Data(contentsOf: file) {
            if existing == data { return .unchanged }
            if !String(decoding: existing, as: UTF8.self).contains(skillMarker) {
                let stamp = Int(now.timeIntervalSince1970)
                let backup = skillDir.appendingPathComponent("\(skillFileName).bak-\(stamp)")
                try existing.write(to: backup, options: .withoutOverwriting)
                outcome = .replaced(backup: backup)
            }
        }
        try data.write(to: file, options: .atomic)
        return outcome
    }

    /// Renames our `legal-review/SKILL.md` to `SKILL.md.disabled` (never deletes). Foreign files (without
    /// `skillMarker`) are left untouched.
    static func disableSkill(in skillsDir: URL, now: Date = Date(),
                             fm: FileManager = .default) throws -> SkillDisableOutcome {
        let skillDir = skillsDir.appendingPathComponent(skillFolderName, isDirectory: true)
        let file = skillDir.appendingPathComponent(skillFileName)
        guard let existing = try? Data(contentsOf: file) else { return .missing }
        guard String(decoding: existing, as: UTF8.self).contains(skillMarker) else { return .foreignUntouched }
        let disabled = skillDir.appendingPathComponent(skillDisabledFileName)
        if fm.fileExists(atPath: disabled.path) {
            if let prev = try? Data(contentsOf: disabled),
               !String(decoding: prev, as: UTF8.self).contains(skillMarker) {
                let stamp = Int(now.timeIntervalSince1970)
                let backup = skillDir.appendingPathComponent("\(skillDisabledFileName).bak-\(stamp)")
                try prev.write(to: backup, options: .withoutOverwriting)
            }
            _ = try fm.replaceItemAt(disabled, withItemAt: file)
        } else {
            try fm.moveItem(at: file, to: disabled)
        }
        return .disabled(disabled)
    }

    static func installSkillAll(store: FloatProfileStore = .shared) {
        let dirs = store.all.compactMap(\.configDirectory)
        for skills in skillTargets(shared: FloatProfileStore.sharedClaudeDirectory, profileDirectories: dirs) {
            do {
                if case .replaced(let backup) = try installSkill(into: skills) {
                    logger.notice("legal-review skill replaced; old copy kept as \(backup.lastPathComponent, privacy: .public)")
                }
            } catch {
                logger.error("legal-review skill not installed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    static func disableSkillAll(store: FloatProfileStore = .shared) {
        let dirs = store.all.compactMap(\.configDirectory)
        for skills in skillTargets(shared: FloatProfileStore.sharedClaudeDirectory,
                                   profileDirectories: dirs, includeMissingShared: false) {
            do {
                _ = try disableSkill(in: skills)
            } catch {
                logger.error("legal-review skill not disabled: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

/// Settings ▸ 기억 ▸ 법률검토: toggle for `floatterm-legal` MCP + skill, self-only Keychain OC key
/// field (shows only "저장됨" after save), and link to open.law.go.kr.
struct FloatLegalMCPSection: View {
    @State private var enabled = FloatLegalMCP.isEnabled
    @State private var keyDraft = ""
    @State private var keyStored = false
    @State private var note: String?
    @State private var mcpStatus: String?

    var body: some View {
        Section {
            Toggle("법률검토 MCP 켜기", isOn: Binding(get: { enabled }, set: setEnabled))
                .disabled(!enabled && !FloatLegalMCP.serverExists)
            HStack(spacing: 8) {
                SecureField("법제처 OC 키", text: $keyDraft, prompt: Text(keyStored ? "저장됨" : "법제처 OC 키"))
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.password)
                    .onSubmit(saveKey)
                Button("저장", action: saveKey)
                    .disabled(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            HStack {
                if let statusText = note ?? (keyStored ? "저장됨" : nil) {
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Link("OC 키 받기", destination: FloatLegalMCP.ocKeyURL)
                    .font(.caption)
            }
            if !FloatLegalMCP.serverExists {
                Text("이 빌드에는 legal-mcp가 안 들어 있어 (float/build.sh로 빌드한 앱에서만 켜져).")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let mcpStatus {
                Text(mcpStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("법률검토")
        } footer: {
            Text("켜면 법제처 국가법령정보센터(DRF) 조회 도구(floatterm-legal MCP)와 법률검토 스킬을 등록해. OC 키는 키체인에만 저장되고 다시 보이지 않아. 끄면 키 파일을 비우고 MCP·스킬을 내려. 이미 떠 있는 Claude는 재시작해야 반영돼.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear {
            enabled = FloatLegalMCP.isEnabled
            keyStored = FloatLegalOCKey().isStored
        }
    }

    private func saveKey() {
        let ocKey = FloatLegalOCKey()
        let result = FloatLegalMCP.applyKey(draft: keyDraft, keyStored: keyStored, saveKey: { ocKey.save($0) })
        keyDraft = result.keyDraft
        keyStored = result.keyStored
        note = result.note
        if result.keyFailed {
            FloatEvents.record("secret_save_failed", paneID: "", fields: ["field": "legal_oc_key", "kind": "store"])
            return
        }
        if result.saved, enabled {
            _ = ocKey.writeFile()
        }
    }

    private func setEnabled(_ on: Bool) {
        enabled = on
        note = nil
        mcpStatus = "법률검토 도구(MCP) \(on ? "등록" : "해제") 중…"
        let ocKey = FloatLegalOCKey()
        if on, !ocKey.isStored {
            note = "OC 키를 아직 안 넣었어. 키를 저장하면 바로 쓸 수 있어."
        }
        FloatLegalMCP.setEnabled(on, key: ocKey) { _, _, report in
            mcpStatus = report
        }
    }
}
