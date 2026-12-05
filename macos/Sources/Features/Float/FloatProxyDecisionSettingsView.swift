import AppKit
import SwiftUI

/// Settings ▸ 오너 봇 ▸ 대리 결정 / Proxy decisions (FloatProxyDecision.Settings, saved to owner-decide.json, 0600).
/// Off by default; only a save here turns it on (the file is signed). The default never-auto categories are fixed;
/// custom words add to them.
final class FloatProxyDecisionDraft: ObservableObject {
    @Published var settings = FloatProxyDecision.Settings()
    @Published var keywordsText = ""
    @Published var quietOn = false
    @Published var quietStartHour = 0
    @Published var quietEndHour = 8
    @Published var message: String?

    func load() {
        settings = FloatProxyDecision.Settings.load()
        keywordsText = settings.keywords.joined(separator: ", ")
        quietOn = settings.quietStart != nil
        quietStartHour = (settings.quietStart ?? 0) / 60
        quietEndHour = (settings.quietEnd ?? 8 * 60) / 60
        message = nil
    }

    func save() {
        var next = settings
        next.keywords = keywordsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.count <= 60 }
        next.quietStart = quietOn ? quietStartHour * 60 : nil
        next.quietEnd = quietOn ? quietEndHour * 60 : nil
        do {
            try next.save()
            next.unverifiedEnable = false
            settings = next
            message = "저장됨 / Saved"
        } catch {
            message = "저장 못 했어 / Could not save"
        }
    }
}

struct FloatProxyDecisionSettingsSection: View {
    @StateObject private var draft = FloatProxyDecisionDraft()

    var body: some View {
        Section {
            Toggle("켜기 / On", isOn: $draft.settings.enabled)
            if draft.settings.unverifiedEnable && !draft.settings.enabled {
                Text("설정 파일에는 켜짐으로 적혀 있지만 이 창에서 저장한 게 아니라서 꺼져 있어요. 켜려면 켜기를 누르고 저장하세요. / The file says on, but it was not saved here, so it stays off until you turn it on and save.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Stepper("답 없으면 \(draft.settings.timeoutMinutes)분 뒤 실행 / Run after \(draft.settings.timeoutMinutes) min of silence",
                    value: $draft.settings.timeoutMinutes, in: 1...60)
            Text("답 없으면 실행해도 되는 종류 (고른 것만) / Kinds that may run on silence (only those picked)")
                .font(.caption)
            ForEach(FloatProxyDecision.safeCategories.sorted(), id: \.self) { category in
                Toggle(category, isOn: Binding(
                    get: { draft.settings.autoCategories.contains(category) },
                    set: { on in
                        var list = Set(draft.settings.autoCategories)
                        if on { list.insert(category) } else { list.remove(category) }
                        draft.settings.autoCategories = list.sorted()
                    }))
            }
            Text("자동 실행 안 함 (항상) / Never auto-run: " + FloatProxyDecision.defaultCategories.joined(separator: ", "))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("늘 오너 답을 기다림 / Always wait for the owner: "
                 + FloatProxyDecision.plainCategories.subtracting(FloatProxyDecision.safeCategories).sorted()
                    .joined(separator: ", "))
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("추가 단어 (쉼표로) / Extra hold words (comma-separated)", text: $draft.keywordsText)
            Toggle("조용한 시간 / Quiet hours", isOn: $draft.quietOn)
            if draft.quietOn {
                Stepper("시작 \(draft.quietStartHour):00 / Start", value: $draft.quietStartHour, in: 0...23)
                Stepper("끝 \(draft.quietEndHour):00 / End", value: $draft.quietEndHour, in: 0...23)
            }
            Stepper("열린 결정 최대 \(draft.settings.maxPending) / Max open", value: $draft.settings.maxPending, in: 1...20)
            Stepper("시간당 최대 \(draft.settings.maxPerHour) / Max per hour", value: $draft.settings.maxPerHour, in: 1...60)
            Stepper("하루 최대 \(draft.settings.maxPerDay) / Max per day", value: $draft.settings.maxPerDay, in: 1...500)
            HStack {
                Button("감사 기록 열기 / Open audit log") {
                    let file = FloatMobileChatConfig.load().decisions
                    if FileManager.default.fileExists(atPath: file.path) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                }
                Spacer()
                if let message = draft.message {
                    Text(message).font(.caption).foregroundStyle(message.hasPrefix("저장됨") ? Color.green : Color.red)
                }
                Button("저장 / Save") { draft.save() }
            }
        } header: {
            Text("대리 결정 / Proxy decisions")
        } footer: {
            Text("컨트롤러가 오너 대신 정한 걸 근거와 함께 봇·폰에 올려요. 위에서 고른 종류만 답이 없으면 정한 시간 뒤 실행하고, 나머지와 돈·삭제·키·단체 발송·법·서비스 멈춤·질문 잠금은 답이 올 때까지 기다려요. 조용한 시간에는 실행하지 않고 끝나면 다시 물어요. / The controller posts a decision it made for you with its reasons. Only the kinds picked above run after the timeout unless you answer; everything else, and money, deletion, keys, bulk sends, legal matters, downtime and question-locked work, waits for your answer. Nothing runs during quiet hours; it asks again when they end.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear { draft.load() }
    }
}
