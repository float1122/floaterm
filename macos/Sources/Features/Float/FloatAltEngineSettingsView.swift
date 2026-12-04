import SwiftUI

struct FloatAltEngineSettingsView: View {
    private struct Row: Identifiable {
        let id = UUID()
        var engine: FloatAltEngine.Engine
    }

    @State private var rows = FloatAltEngine.load().map { Row(engine: $0) }
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section("Alternate engine") {
                ForEach($rows) { $row in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Toggle("사용", isOn: $row.engine.enabled)
                            Spacer()
                            Button("삭제", role: .destructive) {
                                rows.removeAll { $0.id == row.id }
                            }
                        }
                        TextField("Free harness", text: $row.engine.name)
                        TextField("간단한 설명", text: $row.engine.summary)
                        TextField("Start: ./start.sh <repo> · Status: ./status.sh", text: $row.engine.howTo)
                        TextField("상태 명령 (선택)", text: Binding(
                            get: { row.engine.statusCommand ?? "" },
                            set: { row.engine.statusCommand = $0.isEmpty ? nil : $0 }))
                        Text("이름 1–40자 · 설명 120자 · 사용법 600자 · 상태 명령 200자")
                            .font(.caption).foregroundStyle(.secondary)
                        Divider()
                    }
                }
                Button("추가") {
                    rows.append(Row(engine: .init(name: "", summary: "", howTo: "", enabled: true)))
                }
                Text("토큰이 부족하면 전환할지 오너에게 물어봐. 자동으로 실행하거나 작업을 넘기지 않아. 상태 명령은 alt_engine_info(status: true) 요청 때만 실행돼. 키는 입력하지 마.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            Button("저장") {
                do {
                    try FloatAltEngine.save(rows.map(\.engine))
                    errorMessage = nil
                } catch {
                    errorMessage = "저장 실패: \(error.localizedDescription)"
                }
            }
            .disabled(!rows.allSatisfy { $0.engine.isValid })
        }
        .formStyle(.grouped)
    }
}
