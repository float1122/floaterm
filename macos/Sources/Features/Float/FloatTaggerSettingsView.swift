import SwiftUI

/// Settings ▸ 기억 ▸ 태그 모델: 내장 / 로컬 태거 / 외부 서버. The embedded choice shows download
/// progress and the model's license line; the other two take an address (and, for the external
/// server, an API key that goes straight to the Keychain and is never shown again).
struct FloatTaggerSection: View {
    @ObservedObject var tagger: FloatTagger
    @State private var settings = FloatTaggerSourceSettings.load()
    @State private var localDraft = ""
    @State private var externalDraft = ""
    @State private var keyDraft = ""
    @State private var keyStored = false
    @State private var note: String?
    @State private var health: String?
    @State private var checking = false
    private let overridden = FloatTaggerServer.userOverride(ProcessInfo.processInfo.environment) != nil

    var body: some View {
        Section {
            Picker("태그 모델", selection: Binding(get: { settings.kind }, set: choose)) {
                ForEach(FloatTaggerSourceKind.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(overridden)
            if overridden {
                Text("MEM_TAGGER_URL 환경 변수가 설정돼 있어서 그 서버가 우선이야.")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack(spacing: 10) {
                Text(tagger.state.label).font(.callout)
                Spacer()
                if showsDownloadButton {
                    Button(tagger.state == .declined || tagger.state == .needsConsent ? "받기" : "다시 받기") {
                        tagger.downloadNow()
                    }
                }
            }
            if case .downloading(let fraction) = tagger.state {
                ProgressView(value: fraction)
                Text("\(Int(fraction * 100))% · \(FloatTaggerModel.sizeLabel)").font(.caption).foregroundStyle(.secondary)
            } else if tagger.state == .verifying || tagger.state == .starting {
                ProgressView().controlSize(.small)
            }
            switch settings.kind {
            case .embedded: EmptyView()
            case .local: localFields
            case .external: externalFields
            }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            if let health { Text(health).font(.caption).foregroundStyle(healthColor(health)) }
        } header: {
            Text("태그 모델")
        } footer: {
            Text(footer).font(.caption).foregroundStyle(.secondary)
        }
        .onAppear {
            settings = FloatTaggerSourceSettings.load()
            localDraft = settings.localURL
            externalDraft = settings.externalURL
            keyStored = FloatTaggerExternalKey().isStored
        }
    }

    private var localFields: some View {
        Group {
            TextField("주소", text: $localDraft, prompt: Text("http://127.0.0.1:8081"))
                .textFieldStyle(.roundedBorder)
                .onSubmit(applyLocal)
            HStack {
                Spacer()
                Button("연결 확인", action: checkConnection).disabled(checking)
                Button("적용", action: applyLocal)
            }
        }
        .disabled(overridden)
    }

    private var externalFields: some View {
        Group {
            TextField("서버 주소", text: $externalDraft, prompt: Text("https://tagger.example.com"))
                .textFieldStyle(.roundedBorder)
            SecureField("API 키", text: $keyDraft, prompt: Text(keyStored ? "저장됨 — 바꾸려면 새로 입력" : "API 키"))
                .textFieldStyle(.roundedBorder)
                .textContentType(.password)
                .onSubmit(applyExternal)
            HStack {
                Spacer()
                Button("연결 확인", action: checkConnection).disabled(checking)
                Button("저장", action: applyExternal)
            }
        }
        .disabled(overridden)
    }

    private var footer: String {
        switch settings.kind {
        case .embedded:
            "\(FloatTaggerModel.repo) · \(FloatTaggerModel.sizeLabel) · \(FloatTaggerModel.license) (기반 \(FloatTaggerModel.baseModel)). 기억을 켤 때 Hugging Face에서 한 번 받고, 태깅은 내장 llama-server로 이 맥 안에서 돌아."
        case .local:
            "이 맥에서 직접 띄운 태거(OpenAI 호환 /v1/completions)를 써. 127.0.0.1·::1·localhost 주소만 돼. 내장 서버는 안 떠."
        case .external:
            "외부 태그 서버(OpenAI 호환 /v1/completions)를 써. https 주소만 되고, API 키는 키체인에만 저장돼. 기억 본문이 그 서버로 가니 믿는 서버만 넣어 줘. 내장 서버는 안 떠."
        }
    }

    private func healthColor(_ text: String) -> Color {
        if text.hasPrefix("연결됨") { return .green }
        return text.hasPrefix("연결 실패") ? .red : .secondary
    }

    private var showsDownloadButton: Bool {
        guard settings.kind == .embedded, !overridden else { return false }
        switch tagger.state {
        case .needsConsent, .declined, .failed: return true
        default: return false
        }
    }

    // MARK: Actions

    private func choose(_ kind: FloatTaggerSourceKind) {
        guard kind != settings.kind else { return }
        settings.kind = kind
        settings.save()
        note = nil
        health = nil
        tagger.applySource()
    }

    private func applyLocal() {
        health = nil
        switch FloatTaggerSource.checkLocal(localDraft) {
        case .invalid(let reason):
            note = reason
        case .valid(let url):
            localDraft = url
            settings.localURL = url
            settings.save()
            note = "적용했어."
            tagger.applySource()
        }
    }

    private func applyExternal() {
        health = nil
        let typedKey = keyDraft
        // Do not keep the key in view state.
        keyDraft = ""
        guard case .valid(let url) = FloatTaggerSource.checkExternal(externalDraft) else {
            if case .invalid(let reason) = FloatTaggerSource.checkExternal(externalDraft) { note = reason }
            return
        }
        if !typedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard FloatTaggerExternalKey().save(typedKey) else {
                note = "API 키를 저장하지 못했어 (한 줄로 된 키만 돼)."
                return
            }
            keyStored = true
        }
        guard keyStored else {
            note = "API 키를 넣어 줘."
            return
        }
        externalDraft = url
        settings.externalURL = url
        settings.save()
        note = "저장했어."
        tagger.applySource()
    }

    private func checkConnection() {
        note = nil
        let base: String
        var key: String?
        switch settings.kind {
        case .embedded:
            return
        case .local:
            switch FloatTaggerSource.checkLocal(localDraft) {
            case .valid(let url): base = url
            case .invalid(let reason):
                health = reason
                return
            }
        case .external:
            switch FloatTaggerSource.checkExternal(externalDraft) {
            case .valid(let url): base = url
            case .invalid(let reason):
                health = reason
                return
            }
            let typed = FloatTaggerExternalKey.normalized(keyDraft)
            guard let value = typed ?? FloatTaggerExternalKey().read() else {
                health = "API 키를 넣어 줘."
                return
            }
            key = value
        }
        checking = true
        health = "확인 중…"
        FloatTaggerSource.checkHealth(baseURL: base, key: key) { status in
            DispatchQueue.main.async {
                checking = false
                health = FloatTaggerSource.healthText(status: status)
            }
        }
    }
}
