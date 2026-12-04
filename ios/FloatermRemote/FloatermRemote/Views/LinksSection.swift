import SafariServices
import SwiftUI

/// 「내 링크」 on the dashboard: the owner's own services and admin pages. Tap opens it in the app
/// (SFSafariViewController); swipe to delete, long-press or 편집 to change.
struct LinksSection: View {
    @ObservedObject var store: OwnerLinkStore
    @State private var editing: LinkDraft?
    @State private var opened: OwnerLink?

    var body: some View {
        Section {
            if store.links.isEmpty {
                Text("자주 여는 서비스나 어드민 주소를 넣어 두면 눌러서 바로 열려").foregroundStyle(.secondary)
            }
            ForEach(store.links) { link in
                Button { if OwnerLinks.isOpenable(link.url) { opened = link } } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "safari").foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(link.name).foregroundStyle(.primary)
                            Text(link.url.host() ?? link.url.absoluteString).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .contextMenu {
                    Button("고치기", systemImage: "pencil") { editing = LinkDraft(link) }
                    Button("지우기", systemImage: "trash", role: .destructive) { store.delete(link.id) }
                }
                .swipeActions(edge: .trailing) {
                    Button("지우기", role: .destructive) { store.delete(link.id) }
                    Button("고치기") { editing = LinkDraft(link) }.tint(.gray)
                }
            }
            .onMove { store.move(from: $0, to: $1) }
        } header: {
            HStack {
                Text("내 링크")
                Spacer()
                Button { editing = LinkDraft() } label: { Label("추가", systemImage: "plus") }
                    .font(.subheadline)
                    .textCase(nil)
            }
        }
        .sheet(item: $editing) { draft in LinkEditor(store: store, draft: draft) }
        .fullScreenCover(item: $opened) { link in
            if OwnerLinks.isOpenable(link.url) {
                SafariView(url: link.url).ignoresSafeArea()
            } else {
                // Never reached with the store's links (checked on load and save); kept so a bad URL cannot crash.
                Button("이 주소는 열 수 없어. 닫기") { opened = nil }
            }
        }
    }
}

struct LinkDraft: Identifiable {
    let id = UUID()
    var linkID: UUID?
    var name = ""
    var address = "https://"

    init() {}

    init(_ link: OwnerLink) {
        linkID = link.id
        name = link.name
        address = link.url.absoluteString
    }
}

struct LinkEditor: View {
    @ObservedObject var store: OwnerLinkStore
    @Environment(\.dismiss) private var dismiss
    @State var draft: LinkDraft
    @State private var problem: OwnerLinkProblem?

    var body: some View {
        NavigationStack {
            Form {
                TextField("이름 (예: 어드민)", text: $draft.name)
                TextField("https://example.com", text: $draft.address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if let problem { Text(problem.message).font(.footnote).foregroundStyle(.red) }
                Text("https 주소만 돼. http 는 Tailscale 주소와 localhost 만. 주소는 이 폰에만 저장돼.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(draft.linkID == nil ? "링크 추가" : "링크 고치기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") {
                        problem = store.save(name: draft.name, address: draft.address, id: draft.linkID)
                        if problem == nil { dismiss() }
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

/// In-app browser (Safari's own view: its cookies and autofill, no access from this app).
struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
