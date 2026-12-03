import SwiftUI

struct TodoAddSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var holder = "controller"
    @State private var note = ""
    @State private var pending: RemoteTodoAdd?
    @State private var target: PairedMac?
    @State private var sending = false
    @State private var problem: String?
    @State private var confirming = false

    private var holders: [String] {
        ["controller"] + Set(model.panes.map(\.displayName).filter { !$0.isEmpty && $0 != "controller" }).sorted()
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("제목", text: $title, axis: .vertical)
                Picker("담당", selection: $holder) {
                    ForEach(holders, id: \.self) { Text($0).tag($0) }
                }
                TextField("메모", text: $note, axis: .vertical)
                if let problem { Text(problem).foregroundStyle(.orange) }
                Button(sending ? "추가하는 중" : "추가 내용 확인") {
                    // Freeze both the request and pairing before Face ID; retries keep the same client ID.
                    if pending == nil { pending = RemoteTodoAdd(title: title, holder: holder, note: note); target = model.mac }
                    confirming = true
                }
                .disabled(sending || model.locked || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .disabled(sending)
            .navigationTitle("할 일 추가")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("닫기") { dismiss() }.disabled(sending) } }
            .confirmationDialog("이 할 일을 맥에 추가할까?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Face ID로 확인하고 추가") {
                    guard let pending else { return }
                    sending = true
                    Task {
                        problem = await model.addTodo(pending, target: target)
                        sending = false
                        if problem == nil { dismiss() }
                    }
                }
                Button("계속 편집", role: .cancel) { pending = nil }
            } message: {
                if let pending { Text("\(pending.title)\n담당: \(pending.holder)\n\(pending.note)") }
            }
            .interactiveDismissDisabled(sending)
        }
    }
}
