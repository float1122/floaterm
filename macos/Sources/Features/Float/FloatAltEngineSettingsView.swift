import SwiftUI

struct FloatAltEngineSettingsView: View {
    private struct Row: Identifiable {
        let id = UUID()
        var engine: FloatAltEngine.Engine
        var attachJSON: String
        var jobJSON: String
        var verifyJSON: String

        init(engine: FloatAltEngine.Engine) {
            self.engine = engine
            attachJSON = Self.encode(engine.attachArgv)
            jobJSON = Self.encode(engine.jobArgv)
            verifyJSON = Self.encode(engine.verifyArgv)
        }

        func editedEngine() throws -> FloatAltEngine.Engine {
            var edited = engine
            edited.attachArgv = try Self.decode(attachJSON)
            edited.jobArgv = try Self.decode(jobJSON)
            edited.verifyArgv = try Self.decode(verifyJSON)
            return edited
        }

        private static func encode(_ argv: [String]?) -> String {
            guard let argv else { return "" }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            return (try? encoder.encode(argv)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }

        private static func decode(_ text: String) throws -> [String]? {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            guard let argv = try? JSONDecoder().decode([String].self, from: Data(text.utf8)), !argv.isEmpty else {
                throw FloatAltEngine.ConfigError.invalidArgument
            }
            return argv
        }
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
                        TextField("사용법", text: $row.engine.howTo)
                        TextField("상태 명령 (선택)", text: Binding(
                            get: { row.engine.statusCommand ?? "" },
                            set: { row.engine.statusCommand = $0.isEmpty ? nil : $0 }))
                        TextField("패널 실행 argv (JSON 배열, 선택)", text: $row.attachJSON)
                        TextField("작업 실행 argv (JSON 배열, 선택)", text: $row.jobJSON)
                        TextField("작업 검증 argv (JSON 배열, 핸드오프 필수)", text: $row.verifyJSON)
                        Text("첫 항목은 실행 파일의 절대 경로야. 인자에 {folder}를 쓸 수 있고, 작업 실행·검증 argv에는 {ticket}도 쓸 수 있어.")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("검증기는 엔진이 방금 수정한 폴더에서 실행되므로 저장소 설정(git hooks, fsmonitor, pager)을 신뢰하면 안 돼.")
                            .font(.caption).foregroundStyle(.secondary)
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
                    let engines = try rows.map { try $0.editedEngine() }
                    let content = try FloatAltEngine.commandContent(engines)
                    try FloatAltEngine.save(engines)
                    FloatAltEngine.commandPin.pin(content)
                    errorMessage = nil
                } catch FloatAltEngine.ConfigError.invalidArgument {
                    errorMessage = "argv는 비워 두거나 실행 파일과 인자가 담긴 JSON 문자열 배열로 적어줘."
                } catch {
                    errorMessage = "저장 실패: \(error.localizedDescription)"
                }
            }
            .disabled(!rows.allSatisfy { $0.engine.isValid })
        }
        .formStyle(.grouped)
    }
}
