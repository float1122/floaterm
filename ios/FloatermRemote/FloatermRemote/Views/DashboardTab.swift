import SwiftUI

/// The owner's links and the Mac's read-only dashboard cards.
struct DashboardTab: View {
    @EnvironmentObject private var model: AppModel

    @State private var addingTodo = false
    @State private var showingOffice = false
    @State private var openMini: MiniApp?

    var body: some View {
        NavigationStack {
            List {
                LinksSection(store: model.links)
                Section {
                    Button { showingOffice = true } label: {
                        Label("3D 사무실", systemImage: "cube")
                    }
                }
                Section("미니앱") {
                    ForEach(MiniApp.allCases) { app in
                        Button { openMini = app } label: {
                            Label(app.title, systemImage: app.systemImage)
                        }
                    }
                }
                Section("할 일") {
                    Button("할 일 추가", systemImage: "plus") { addingTodo = true }
                        .disabled(model.locked || model.mac == nil)
                    if let problem = model.todosProblem { Text(problem).font(.caption).foregroundStyle(.secondary) }
                    if model.todosLoading && model.todos.isEmpty { ProgressView() }
                    ForEach(["open", "blocked"], id: \.self) { status in
                        ForEach(model.todos.filter { $0.status == status }) { todo in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(todo.title)
                                Text("\(todo.holder) · \(todo.status == "blocked" ? "막힘" : "진행") · \(todo.updatedAt)")
                                    .font(.caption).foregroundStyle(.secondary)
                                if let note = todo.note { Text(note).font(.caption) }
                            }
                        }
                    }
                    if model.todos.isEmpty && !model.todosLoading { Text("아직 할 일이 없어").foregroundStyle(.secondary) }
                }
                Section("카드") {
                    if model.collectorsDisabled == "folder_not_private" {
                        Text("수집기 폴더 권한을 700으로 해 줘").font(.caption).foregroundStyle(.secondary)
                    }
                    if let problem = model.dashboardProblem {
                        Text(problem).foregroundStyle(.secondary)
                    }
                    if model.dashboardLoading && model.dashboardCards.isEmpty {
                        ProgressView("카드 불러오는 중")
                    } else if model.dashboardCards.isEmpty {
                        Text("아직 카드가 없어").foregroundStyle(.secondary)
                    }
                    ForEach(model.dashboardCards) { card in
                        DashboardCardView(card: card)
                    }
                }
            }
            .tabBarClearance()
            .navigationTitle("대시보드")
            .sheet(isPresented: $addingTodo) { TodoAddSheet() }
            .fullScreenCover(isPresented: $showingOffice) { OfficeView().environmentObject(model) }
            .fullScreenCover(item: $openMini) { app in MiniAppView(app: app).environmentObject(model) }
            .task { await model.loadDashboard(); await model.loadTodos() }
            .refreshable { await model.loadDashboard(); await model.loadTodos() }
        }
    }
}

private struct DashboardCardView: View {
    let card: RemoteDashboardCard

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(card.title).font(.headline)
                Spacer()
                if let now = card.now {
                    Text("지금 \(RemoteDashboardCard.display(now))")
                        .font(.caption).padding(6)
                        .background(.quaternary, in: Capsule())
                }
            }
            if let error = card.errorText {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal) {
                    Grid(alignment: .trailing, horizontalSpacing: 16, verticalSpacing: 8) {
                        GridRow {
                            Text("항목")
                            Text("오늘")
                            Text("어제")
                            Text("7일")
                            Text("전체")
                        }.foregroundStyle(.secondary)
                        ForEach(card.rows.indices, id: \.self) { index in
                            GridRow {
                                Text(card.rows[index].label).gridColumnAlignment(.leading)
                                ForEach(0..<4, id: \.self) { column in
                                    Text(RemoteDashboardCard.display(card.rows[index].values[column]))
                                        .monospacedDigit()
                                }
                            }
                        }
                    }.font(.subheadline).fixedSize(horizontal: true, vertical: false)
                }
                if let note = card.note, !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
                if let updatedAt = card.updatedAt {
                    Text("업데이트 \(updatedAt)").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }.padding(.vertical, 6)
    }
}
