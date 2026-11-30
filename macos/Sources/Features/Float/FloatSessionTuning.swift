import SwiftUI

/// Claude Code's auto-compact threshold, kept as env CLAUDE_AUTOCOMPACT_PCT_OVERRIDE in the shared
/// settings.json (profiles symlink it, so one value covers every login). Other keys stay as they are.
enum FloatCompactThreshold {
    static let envKey = "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE"
    static let range = 5...95
    static let step = 5

    /// The percent in a settings object, or nil when unset or not a number in range.
    static func percent(in settings: [String: Any]?) -> Int? {
        let env = settings?["env"] as? [String: Any]
        let raw = env?[envKey]
        let value = (raw as? String).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? (raw as? Int)
        guard let value, range.contains(value) else { return nil }
        return value
    }

    /// A copy of `settings` with the percent set (nil removes the key; an empty env is dropped).
    static func applying(_ percent: Int?, to settings: [String: Any]) -> [String: Any] {
        var updated = settings
        var env = settings["env"] as? [String: Any] ?? [:]
        if let percent {
            env[envKey] = String(min(max(percent, range.lowerBound), range.upperBound))
        } else {
            env.removeValue(forKey: envKey)
        }
        if env.isEmpty { updated.removeValue(forKey: "env") } else { updated["env"] = env }
        return updated
    }

    static func load() -> Int? {
        percent(in: try? FloatClaudeBridge.readSettings())
    }

    static func save(_ percent: Int?) throws {
        let current = try FloatClaudeBridge.readSettings() ?? [:]
        try FloatClaudeBridge.writeSettings(applying(percent, to: current))
    }
}

/// Settings ▸ 기억: how many memories the memory engine hands a session (mem config.json recall_k) and the
/// session context compaction threshold. Both apply from the next Claude start.
struct FloatSessionTuningSection: View {
    @State private var recallK = FloatMemoryConfig.load().recallK
    @State private var compactOn = FloatCompactThreshold.load() != nil
    @State private var compactPercent = FloatCompactThreshold.load() ?? 30
    @State private var message: String?

    var body: some View {
        Section {
            HStack {
                Stepper("기억 참조 개수: \(recallK)개", value: $recallK, in: FloatMemoryConfig.recallRange)
                Button("저장") { saveRecall() }
                    .disabled(FloatMemory.cliURL == nil)
            }
            Toggle("세션 맥락 압축 기준 직접 정하기", isOn: $compactOn)
                .onChange(of: compactOn) { _ in saveCompact() }
            Stepper("컨텍스트 \(compactPercent)% 차면 압축", value: $compactPercent,
                    in: FloatCompactThreshold.range, step: FloatCompactThreshold.step)
                .disabled(!compactOn)
                .onChange(of: compactPercent) { _ in saveCompact() }
            if let message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("참조·압축")
        } footer: {
            Text("참조 개수는 기억을 불러올 때 넣는 개수야(mem config.json recall_k). 압축 기준은 공유 settings.json 의 env \(FloatCompactThreshold.envKey) 에 써(다른 설정은 그대로 둬). 끄면 그 값을 지우고 Claude Code 기본값으로 돌아가. 이미 떠 있는 Claude는 다음 시작부터 반영돼.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        recallK = FloatMemoryConfig.load().recallK
        let percent = FloatCompactThreshold.load()
        compactOn = percent != nil
        compactPercent = percent ?? 30
    }

    private func saveRecall() {
        var config = FloatMemoryConfig.load()
        config.recallK = recallK
        message = "저장 중…"
        FloatMemoryCLI.run(config.arguments) { code, _ in
            DispatchQueue.main.async {
                recallK = FloatMemoryConfig.load().recallK
                message = code == 0 ? "참조 개수 \(recallK)개로 저장했어." : "저장 실패 (mem \(code))"
            }
        }
    }

    private func saveCompact() {
        do {
            try FloatCompactThreshold.save(compactOn ? compactPercent : nil)
            message = compactOn ? "\(compactPercent)%에서 압축하게 저장했어." : "압축 기준을 기본값으로 돌렸어."
        } catch {
            message = "settings.json 저장 실패: \(error.localizedDescription)"
        }
    }
}
