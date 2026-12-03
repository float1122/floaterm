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

/// Memory's share of a session's context window (mem config.json context_total_pct): 0 is off (fixed limits).
enum FloatContextTotal {
    static let range = 5...95
    static let step = 5

    /// The value written to mem: 0 when the toggle is off. The stepper moves in 5s from 5, but mem also
    /// takes 1-4 (set with the CLI); such a value is kept as it is, not raised to 5, until the user steps.
    static func stored(on: Bool, percent: Int) -> Int {
        on ? min(max(percent, 1), range.upperBound) : 0
    }

    /// One line when Claude Code compacts before memory could fill up to `percent`.
    static func warning(percent: Int, compactPercent: Int?) -> String? {
        guard let compactPercent, percent > compactPercent else { return nil }
        return "압축 기준(\(compactPercent)%)보다 높아서 다 채우기 전에 압축돼"
    }
}

/// Sends context_total_pct writes in request order. It compares against the last requested value, not
/// config.json: a write still waiting on the mem queue has not landed yet, so a quick ON then OFF (or
/// 30 -> 35 -> 30) would otherwise skip the last write and leave the disk behind the UI. Main thread.
final class FloatContextTotalWriter {
    private(set) var requested: Int

    init(current: Int) { requested = current }

    /// Starts over from what config.json holds now (the section reloads).
    func reset(to current: Int) { requested = current }

    /// Writes `wanted` unless it is already the last requested value; false when nothing was sent.
    /// `done` gets mem's exit code. A failed write puts `requested` back to the disk value.
    @discardableResult
    func request(_ wanted: Int, done: @escaping (Int32) -> Void) -> Bool {
        guard wanted != requested else { return false }
        requested = wanted
        var config = FloatMemoryConfig.load()
        config.contextTotalPct = wanted
        // context_total_pct is an owner key: mem config takes it only with FloatTerm's owner token.
        FloatMemoryCLI.run(config.arguments, ownerToken: true) { [weak self] code, _ in
            if code != 0, let self, self.requested == wanted {
                self.requested = FloatMemoryConfig.load().contextTotalPct
            }
            done(code)
        }
        return true
    }
}

/// Settings ▸ 기억: how many memories the memory engine hands a session (mem config.json recall_k) and the
/// session context compaction threshold. Both apply from the next Claude start.
struct FloatSessionTuningSection: View {
    @State private var recallK = FloatMemoryConfig.load().recallK
    @State private var totalOn = FloatMemoryConfig.load().contextTotalPct > 0
    @State private var totalPercent = FloatMemoryConfig.load().contextTotalPct > 0 ? FloatMemoryConfig.load().contextTotalPct : 30
    @State private var totalWriter = FloatContextTotalWriter(current: FloatMemoryConfig.load().contextTotalPct)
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
            Toggle("기억 컨텍스트 총량 정하기", isOn: $totalOn)
                .disabled(FloatMemory.cliURL == nil)
                .onChange(of: totalOn) { _ in saveTotal() }
            Stepper("세션 컨텍스트 \(totalPercent)%까지만 채우기", value: $totalPercent,
                    in: FloatContextTotal.range, step: FloatContextTotal.step)
                .disabled(!totalOn || FloatMemory.cliURL == nil)
                .onChange(of: totalPercent) { _ in saveTotal() }
            Text("Claude Code가 쓴 양과 합쳐 이 %를 넘으면 기억을 더 안 넣어. 끄면 예전 고정 한도(시작 3,000토큰·질문당 1,200자)로 돌아가.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if totalOn, let warning = FloatContextTotal.warning(percent: totalPercent,
                                                                 compactPercent: compactOn ? compactPercent : nil) {
                Text(warning).font(.caption).foregroundStyle(.orange)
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
        let config = FloatMemoryConfig.load()
        recallK = config.recallK
        totalWriter.reset(to: config.contextTotalPct)
        totalOn = config.contextTotalPct > 0
        if config.contextTotalPct > 0 { totalPercent = config.contextTotalPct }
        let percent = FloatCompactThreshold.load()
        compactOn = percent != nil
        compactPercent = percent ?? 30
    }

    private func saveRecall() {
        var config = FloatMemoryConfig.load()
        config.recallK = recallK
        message = "저장 중…"
        // recall_k is an owner key: mem config takes it only with FloatTerm's owner token.
        FloatMemoryCLI.run(config.arguments, ownerToken: true) { code, _ in
            DispatchQueue.main.async {
                recallK = FloatMemoryConfig.load().recallK
                message = code == 0 ? "참조 개수 \(recallK)개로 저장했어." : "저장 실패 (mem \(code))"
            }
        }
    }

    private func saveTotal() {
        let wanted = FloatContextTotal.stored(on: totalOn, percent: totalPercent)
        if wanted != totalWriter.requested { message = "저장 중…" }
        totalWriter.request(wanted) { code in
            let saved = FloatMemoryConfig.load().contextTotalPct
            if code != 0 {
                message = "저장 실패 (mem \(code))"
            } else {
                message = saved > 0 ? "세션 컨텍스트 \(saved)%까지만 기억을 채우게 저장했어." : "기억 한도를 예전 고정 한도로 돌렸어."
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
