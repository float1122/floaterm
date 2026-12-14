import AppKit
import SwiftUI

/// Settings → 연결된 앱: the owner connects local programs to the app API (docs/floaterm/API.md). Each app gets a
/// token shown once, a set of scopes and optional browser origins. Dangerous scopes are granted only after a
/// confirmation here, and can ask the owner before every call.
struct FloatAPIAppsSettingsView: View {
    @State private var apps: [FloatAPIApp] = []
    @State private var pendingRevocations: [String] = []
    @State private var name = ""
    @State private var chosen: Set<String> = []
    @State private var askEveryCall: Set<String> = []
    @State private var origins = ""
    @State private var expiryDays = 90
    @State private var confirmDanger: [String]?
    @State private var revoking: FloatAPIApp?
    @State private var shownToken: (name: String, token: String)?
    @State private var message: String?
    // 외부 AI 비서 연결
    @State private var externalOn = FloatAPIExternal.isEnabled
    @State private var externalListening = false
    @State private var address = FloatAPIExternal.address?.absoluteString ?? ""
    @State private var checkResult: String?
    @State private var checking = false
    @State private var assistantName = ""
    @State private var assistantDays = FloatAPIExternal.defaultDays
    /// The paste text for the assistant just made (holds its token): shown with the token, gone with it.
    @State private var assistantPaste: String?

    private var store: FloatAPIAppStore { .shared }
    private var registry: FloatAPIRegistry? { FloatAPIServer.shared.registry }

    /// Scopes an app can hold (pane-bound and never-listed ones are not grants).
    private var grantable: [FloatAPIScope] {
        (registry?.scopes ?? []).filter { $0.name != FloatAPIRegistry.paneScope && $0.name != FloatAPIRegistry.neverScope }
    }

    var body: some View {
        Form {
            Section {
                Text("이 맥의 다른 프로그램이 Floaterm 을 HTTP 로 부르게 해 (127.0.0.1:\(String(FloatAPIRegistry.port)) 과 api.sock, 이 맥 안에서만). 앱마다 토큰 하나와 권한(scope)을 줘. 토큰은 만들 때 한 번만 보여 주고 해시만 저장해. 브라우저 도구·비밀값 채우기·메모·로그인 파일을 다루는 도구는 API 에 없어. 하지만 ⚠︎ 권한은 사실상 이 맥에서 뭐든 시킬 수 있어: pane:input 은 다른 패널에 글을 쳐 넣고, exec 는 명령·코딩 작업을 돌리고, pane:manage 는 명령으로 패널을 열고, remote·peer 는 다른 맥과 그 브라우저(원격 CDP)까지 닿아. 그 패널·작업·원격 쪽은 네 파일과 로그인에 닿을 수 있어. pane:input·pane:manage·exec·remote 는 부를 때마다 꼭 물어보고, 컨트롤러·비서 패널은 어떤 권한으로도 못 건드려.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                LabeledContent("받기", value: apps.isEmpty ? "꺼짐 (연결된 앱이 없어)" : "켜짐 (이 맥 안에서만)")
                LabeledContent("문서", value: "docs/floaterm/API.md")
            }

            if let shownToken {
                Section("새 토큰 — \(shownToken.name)") {
                    Text("지금만 보여 줘. 창을 닫으면 다시 볼 수 없어 (잃어버리면 새 토큰 만들기).")
                        .font(.callout).foregroundStyle(.orange)
                    Text(shownToken.token)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                    HStack {
                        Button("복사") { Self.copyConcealed(shownToken.token) }
                        if let assistantPaste {
                            Button("비서에 붙일 글 복사") { Self.copyConcealed(assistantPaste) }
                        }
                        Button("다 적었어 (숨기기)") {
                            self.shownToken = nil
                            self.assistantPaste = nil
                        }
                    }
                }
            }

            assistantSection

            Section("연결된 앱") {
                if apps.isEmpty && pendingRevocations.isEmpty {
                    Text("아직 없어").foregroundStyle(.secondary)
                }
                ForEach(apps) { app in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name).bold()
                            Text("ftk_\(app.id)_… · " + app.scopes.joined(separator: ", "))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Text(detail(app))
                                .font(.caption)
                                .foregroundStyle(app.isExpired(now: Date()) ? .orange : .secondary)
                        }
                        Spacer()
                        if FloatAPIIssueTool.hasIssuedFile(app) {
                            // Apps connected by the controller (api_app_issue): the token is only in a file.
                            Button("토큰 복사") { copyIssued(app, thenDelete: false) }
                            // Copy, then remove the plaintext file (review L-1): the token then lives only in the app.
                            Button("복사 후 삭제") { copyIssued(app, thenDelete: true) }
                        }
                        Button("새 토큰") { rotate(app) }
                        Button("끊기", role: .destructive) { revoking = app }
                    }
                }
                ForEach(pendingRevocations, id: \.self) { id in
                    LabeledContent {
                        Button("끊기 대기 · 다시 시도 / Revoke pending · Retry") { revoke(id: id) }
                    } label: {
                        Text(id).font(.body.monospaced())
                    }
                }
            }

            Section("앱 연결하기") {
                TextField("앱 이름", text: $name)
                ForEach(grantable, id: \.name) { scope in
                    let dangerous = registry?.isDangerous(scope: scope.name) ?? true
                    HStack {
                        Toggle(isOn: binding(scope.name, in: $chosen)) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(scope.name + (dangerous ? "  ⚠︎" : "")).font(.body.monospaced())
                                Text(scope.label).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if dangerous, chosen.contains(scope.name) {
                            Spacer()
                            if FloatAPIRegistry.forcedAsk.contains(scope.name) {
                                // Always asks; cannot be turned off.
                                Toggle("매번 나한테 묻기 (항상)", isOn: .constant(true))
                                    .toggleStyle(.checkbox)
                                    .disabled(true)
                            } else {
                                // Peer writes (pair, send, reply, remove) always ask; this toggle covers peer reads.
                                Toggle(scope.name == FloatAPIRegistry.peerScope ? "매번 나한테 묻기 (쓰기는 항상)" : "매번 나한테 묻기",
                                       isOn: binding(scope.name, in: $askEveryCall))
                                    .toggleStyle(.checkbox)
                            }
                        }
                    }
                }
                TextField("브라우저 출처 (선택, 쉼표로: https://example.com, http://localhost:5173)", text: $origins)
                Picker("만료", selection: $expiryDays) {
                    Text("30일").tag(30)
                    Text("90일").tag(90)
                    Text("1년").tag(365)
                    Text("없음").tag(0)
                }
                Button("연결하고 토큰 만들기") { create(confirmed: false) }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || chosen.isEmpty || registry == nil)
            }

            if let message {
                Section { Text(message).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .alert("위험한 권한을 줄까?", isPresented: Binding(get: { confirmDanger != nil }, set: { if !$0 { confirmDanger = nil } })) {
            Button("취소", role: .cancel) { confirmDanger = nil }
            Button("줄게", role: .destructive) {
                confirmDanger = nil
                create(confirmed: true)
            }
        } message: {
            Text("\(name) 에게 " + (confirmDanger ?? []).joined(separator: ", ")
                 + " 을(를) 줘. 되돌리기 어려운 일(지우기, 패널 입력·열고 닫기, 명령·원격·피어 실행, 업데이트)을 할 수 있는 권한이야. 믿는 프로그램에만 줘.")
        }
        .alert("이 앱을 끊을까?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } })) {
            Button("취소", role: .cancel) { revoking = nil }
            Button("끊기", role: .destructive) {
                if let app = revoking { revoke(app) }
                revoking = nil
            }
        } message: {
            Text("\(revoking?.name ?? "") 의 토큰이 바로 안 먹게 돼.")
        }
    }

    /// Pasteboard type clipboard managers skip (nspasteboard.org): the token is not kept in their history.
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let clearAfter: TimeInterval = 60

    /// Copies the token marked concealed, and clears it after a minute unless something else was copied since.
    static func copyConcealed(_ token: String, pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(token, forType: .string)
        pasteboard.setString("", forType: concealedType)
        let change = pasteboard.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + clearAfter) {
            if pasteboard.changeCount == change { pasteboard.clearContents() }
        }
    }

    private func binding(_ name: String, in set: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(name) },
                set: { on in if on { set.wrappedValue.insert(name) } else { set.wrappedValue.remove(name) } })
    }

    private func detail(_ app: FloatAPIApp) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        var parts = ["만든 날 " + formatter.string(from: app.createdAt)]
        // An app the controller connected (api_app_issue), with what it may call.
        if app.isAssistant, let tools = app.tools {
            parts.insert("외부 AI 비서 (자기 할 일만 봄) · 도구: "
                         + tools.filter { FloatAPIApp.internetTools.contains($0) }.joined(separator: ", "), at: 0)
        } else if let tools = app.tools {
            parts.insert("컨트롤러가 연결한 인터넷 앱 · 도구: "
                         + tools.filter { FloatAPIApp.internetTools.contains($0) }.joined(separator: ", "), at: 0)
        }
        if let expires = app.expiresAt {
            parts.append((app.isExpired(now: Date()) ? "만료됨 " : "만료 ") + formatter.string(from: expires))
        }
        parts.append(app.lastUsedAt.map { "마지막 사용 " + formatter.string(from: $0) } ?? "아직 안 씀")
        if !app.askScopes.isEmpty { parts.append("매번 묻기: " + app.askScopes.joined(separator: ", ")) }
        if !app.allowedOrigins.isEmpty { parts.append("출처: " + app.allowedOrigins.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    private func reload() {
        FloatAPIIssueTool.removeExpired(store.apps)
        apps = store.apps.sorted { $0.createdAt < $1.createdAt }
        pendingRevocations = store.pendingRevocationIDs
        refreshExternalStatus()
    }

    // MARK: 외부 AI 비서 연결

    @ViewBuilder private var assistantSection: some View {
        Section("외부 AI 비서 연결") {
            Text("밖에 있는 AI 비서(MCP 를 쓰는 앱)가 이 맥의 할 일을 보고 결과를 남기게 해. 비서는 자기한테 맡긴 할 일(담당 \"비서: 이름\")과 자기가 만든 할 일만 봐. 쓸 수 있는 건 todo_list·todo_add·panes_list 뿐이고, 할 일 제목·내용은 그 비서 회사로 나가. 공개 주소(터널)는 네가 직접 만들어야 해. Floaterm 은 터널을 켜거나 설정하지 않아.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("외부 연결 포트 켜기 (127.0.0.1:\(String(FloatAPIExternal.port)), /v1/mcp 만)", isOn: $externalOn)
                .onChange(of: externalOn) { on in
                    FloatAPIExternal.isEnabled = on
                    FloatAPIServer.shared.refresh()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { refreshExternalStatus() }
                }
            LabeledContent("상태", value: externalStatus)
            HStack {
                TextField("공개 주소 (https://…)", text: $address)
                Button("저장") { saveAddress() }
                Button(checking ? "확인 중…" : "확인") { checkAddress() }
                    .disabled(checking || address.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let checkResult {
                Text(checkResult).font(.caption).foregroundStyle(.secondary)
            }
            TextField("비서 이름", text: $assistantName)
            Picker("만료", selection: $assistantDays) {
                Text("30일").tag(30)
                Text("90일").tag(90)
                Text("1년").tag(365)
            }
            Button("비서 연결하고 토큰 만들기") { createAssistant() }
                .disabled(assistantName.trimmingCharacters(in: .whitespaces).isEmpty || registry == nil)
            DisclosureGroup("터널 만드는 법 (사용자 몫)") {
                Text(Self.tunnelHelp)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Generic recipes only: the owner runs them with their own account and domain.
    static let tunnelHelp = """
    ① cloudflared (Cloudflare 계정·도메인 필요)
      cloudflared tunnel create floaterm
      config.yml:
        tunnel: floaterm
        ingress:
          - hostname: <your-domain>
            service: http://127.0.0.1:\(FloatAPIExternal.port)
          - service: http_status:404
      cloudflared tunnel route dns floaterm <your-domain>
      cloudflared tunnel run floaterm
      (선택) Cloudflare Access 서비스 토큰을 앞에 두면 더 안전해

    ② Tailscale Funnel (Tailscale 계정 필요)
      tailscale funnel --bg \(FloatAPIExternal.port)

    공개 주소에는 https://<your-domain> 을 넣고 확인을 눌러
    """

    private var externalStatus: String {
        guard externalOn else { return "꺼짐" }
        guard apps.contains(where: { $0.tools != nil && !$0.isExpired(now: Date()) }) else { return "켜 두었지만 연결된 비서가 없어 닫혀 있어" }
        return externalListening ? "받는 중 (127.0.0.1:\(FloatAPIExternal.port))" : "열지 못했어 (포트를 다른 프로그램이 쓰는지 봐)"
    }

    private func refreshExternalStatus() {
        let server = FloatAPIServer.shared
        DispatchQueue.global(qos: .userInitiated).async {
            let on = server.isExternalListening
            DispatchQueue.main.async { externalListening = on }
        }
    }

    private func saveAddress() {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            FloatAPIExternal.address = nil
            checkResult = "공개 주소를 지웠어"
            return
        }
        guard let url = FloatAPIExternal.normalized(trimmed) else {
            checkResult = "주소는 https://호스트 꼴로 써 줘 (경로·쿼리 없이)"
            return
        }
        FloatAPIExternal.address = url
        address = url.absoluteString
        checkResult = "저장했어"
    }

    private func checkAddress() {
        guard let url = FloatAPIExternal.normalized(address) else {
            checkResult = "주소는 https://호스트 꼴로 써 줘 (경로·쿼리 없이)"
            return
        }
        checking = true
        checkResult = nil
        FloatAPIExternal.check(url) { result in
            checking = false
            checkResult = Self.checkText(result)
        }
    }

    static func checkText(_ result: FloatAPIExternal.Check) -> String {
        switch result {
        case .connected: "연결됨: 공개 주소가 외부 연결 포트에 닿아"
        case .localPort: "터널이 \(FloatAPIRegistry.port) (이 맥 전용 포트)를 가리켜. \(FloatAPIExternal.port) 로 바꿔"
        case .gate(let status): "앞에서 막았어 (\(status)). Access·방화벽을 네가 둔 거면 괜찮아"
        case .notFloaterm(let status): "Floaterm 이 아닌 곳이 답했어 (\(status)). 터널이 켜져 있는지, \(FloatAPIExternal.port) 를 가리키는지 봐"
        case .network(let why): "닿지 않았어 (\(why)). 주소·DNS·터널을 봐"
        }
    }

    private func createAssistant() {
        guard let registry else { return }
        let expiresAt = Date().addingTimeInterval(TimeInterval(assistantDays) * 86_400)
        switch store.create(name: assistantName, scopes: FloatAPIExternal.defaultScopes, expiresAt: expiresAt,
                            tools: FloatAPIExternal.defaultTools, ownTodosOnly: true, registry: registry,
                            confirmedDangerous: false) {
        case .success(let made):
            shownToken = (made.app.name, made.token)
            assistantPaste = FloatAPIExternal.pasteText(address: FloatAPIExternal.address, token: made.token)
            message = "\(made.app.name) 비서를 연결했어. 할 일 담당에서 \"비서: \(made.app.name)\" 로 맡기면 돼"
            assistantName = ""
        case .failure(let problem):
            message = text(problem)
        }
        reload()
        FloatAPIServer.shared.refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { refreshExternalStatus() }
    }

    private func create(confirmed: Bool) {
        guard let registry else { return }
        let originList = origins.split(whereSeparator: { $0 == "," || $0.isNewline }).map(String.init)
        let expiresAt = expiryDays > 0 ? Date().addingTimeInterval(TimeInterval(expiryDays) * 86_400) : nil
        switch store.create(name: name, scopes: Array(chosen), askScopes: Array(askEveryCall.intersection(chosen)),
                            allowedOrigins: originList, expiresAt: expiresAt, registry: registry, confirmedDangerous: confirmed) {
        case .success(let made):
            shownToken = (made.app.name, made.token)
            message = "\(made.app.name) 연결했어"
            name = ""
            chosen = []
            askEveryCall = []
            origins = ""
        case .failure(.dangerNotConfirmed(let scopes)):
            confirmDanger = scopes
        case .failure(let problem):
            message = text(problem)
        }
        reload()
        FloatAPIServer.shared.refresh()
    }

    private func rotate(_ app: FloatAPIApp) {
        switch store.rotate(id: app.id) {
        case .success(let token):
            // The issued file holds the old token: gone with the rotation (review L-1).
            FloatAPIIssueTool.removeIssued(id: app.id)
            shownToken = (app.name, token)
            assistantPaste = app.isAssistant ? FloatAPIExternal.pasteText(address: FloatAPIExternal.address, token: token) : nil
            message = "\(app.name) 새 토큰을 만들었어. 예전 토큰은 \(Int(FloatAPIAppStore.rotationGrace / 60))분 뒤에 안 먹어"
        case .failure(let problem):
            message = text(problem)
        }
        reload()
    }

    /// Copies a controller-issued token (concealed, cleared after a minute). A file that no longer opens this app
    /// with its current secret (rotated, edited) is not copied. `thenDelete`: the file is removed after the copy.
    private func copyIssued(_ app: FloatAPIApp, thenDelete: Bool) {
        guard let token = FloatAPIIssueTool.issuedToken(for: app, store: store) else {
            message = "\(app.name) 토큰 파일이 안 맞아 (새 토큰을 만들었으면 그 토큰을 써)"
            return
        }
        Self.copyConcealed(token)
        if thenDelete {
            message = FloatAPIIssueTool.removeIssued(id: app.id)
                ? "\(app.name) 토큰을 복사하고 파일을 지웠어 (1분 뒤 클립보드에서 지워져)"
                : "\(app.name) 토큰은 복사했는데 파일은 못 지웠어"
            reload()
        } else {
            message = "\(app.name) 토큰을 복사했어 (1분 뒤 클립보드에서 지워져)"
        }
    }

    private func revoke(_ app: FloatAPIApp) {
        // The token file goes with the app (review L-1), even when the store keeps nothing else.
        FloatAPIIssueTool.removeIssued(id: app.id)
        revoke(id: app.id, name: app.name)
        if shownToken?.name == app.name {
            shownToken = nil
            assistantPaste = nil
        }
    }

    private func revoke(id: String, name: String? = nil) {
        message = store.revoke(id: id) ? "\(name ?? id) 끊었어" : "끊지 못했어"
        reload()
        FloatAPIServer.shared.refresh()
    }

    private func text(_ problem: FloatAPIAppStore.Problem) -> String {
        switch problem {
        case .badName: "이름은 1~\(FloatAPIAppStore.maxName)자, 한 줄로 써 줘"
        case .unknownScope(let scope): "모르는 권한: \(scope)"
        case .noScopes: "권한을 하나 이상 골라 줘"
        case .dangerNotConfirmed: "위험한 권한은 확인을 거쳐야 해"
        case .badOrigin(let origin): "출처 형식이 틀렸어: \(origin) (https://host[:port] 꼴)"
        case .scopeWithOrigins(let scope): "\(scope) 권한은 출처(웹 페이지)가 있는 앱에는 줄 수 없어"
        case .badTool(let tool): "이 앱에 줄 수 없는 도구: \(tool)"
        case .tooMany: "앱은 \(FloatAPIAppStore.maxApps)개까지야"
        case .notFound: "그 앱이 없어"
        case .saveFailed: "저장하지 못했어"
        }
    }
}
