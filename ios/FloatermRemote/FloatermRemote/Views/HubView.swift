import SwiftUI

/// 「세션끼리」: what sessions send each other, one row per pair, the newest pair first.
struct HubView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        List {
            if let problem = model.hubProblem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary)
            }
            if model.hubThreads.isEmpty {
                Text("아직 세션끼리 주고받은 말이 없어").foregroundStyle(.secondary)
            }
            ForEach(model.hubThreads) { thread in
                NavigationLink {
                    HubThreadView(threadID: thread.id, fallback: thread)
                } label: {
                    HubThreadRow(thread: thread)
                }
            }
            if model.hubMore {
                Button("이전 대화 더 보기") { Task { await model.loadOlderHub() } }
                    .font(.footnote)
            }
        }
        .listStyle(.plain)
        .refreshable { await model.loadHub() }
        .task { await model.loadHub() }
    }
}

private struct HubThreadRow: View {
    let thread: RemoteHubThread

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(thread.title).font(.subheadline.bold()).lineLimit(1)
                Spacer()
                if let ts = thread.last?.ts { Text(HubTime.short(ts)).font(.caption2).foregroundStyle(.secondary) }
            }
            if let last = thread.last {
                Text(last.from + ": " + last.text).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

/// One pair's messages, oldest first, with the 「끼어들기」 box at the bottom.
struct HubThreadView: View {
    @EnvironmentObject private var model: AppModel
    let threadID: String
    let fallback: RemoteHubThread
    @State private var text = ""
    @State private var sending = false
    @State private var problem: String?
    /// The clientID of the last send that delivered nowhere for sure: reused when the same text goes again.
    @State private var retry: (text: String, clientID: String)?
    @FocusState private var focused: Bool

    private var thread: RemoteHubThread { model.hubThreads.first { $0.id == threadID } ?? fallback }
    private static let bottomID = "hub-bottom"

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                List {
                    ForEach(Array(thread.messages.enumerated()), id: \.offset) { _, message in
                        HubMessageRow(message: message)
                            .listRowSeparator(.hidden)
                    }
                    Color.clear.frame(height: 1).id(Self.bottomID).listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .onAppear { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                .onChange(of: thread.messages.count) { _, _ in proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            }
            Divider()
            composer
        }
        .navigationTitle(thread.title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.loadHub() }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let problem {
                Label(problem, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.red)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("끼어들기 → " + thread.replyTargets.joined(separator: ", "), text: $text, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                Button {
                    send()
                } label: {
                    if sending { ProgressView() } else { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                }
                .disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("끼어들기 보내기")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private func send() {
        let typed = text
        let target = thread
        let clientID = retry?.text == typed ? retry!.clientID : UUID().uuidString.lowercased()
        sending = true
        problem = nil
        Task {
            let outcome = await model.hubReply(target, text: typed, clientID: clientID)
            sending = false
            problem = outcome.problem
            if outcome.deliveredAny {
                text = ""
                retry = nil
            } else {
                retry = (typed, clientID)
            }
        }
    }
}

private struct HubMessageRow: View {
    let message: RemoteHubMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(message.from + " → " + message.to).font(.caption.bold()).lineLimit(1)
                Spacer()
                Text(HubTime.short(message.ts)).font(.caption2).foregroundStyle(.secondary)
            }
            Text(message.text).font(.callout).textSelection(.enabled)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(message.from == RemoteHub.owner ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 10))
    }
}

enum HubTime {
    /// "M/d HH:mm" in the phone's time zone; the raw text when it is not an ISO time.
    static func short(_ ts: String) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = iso.date(from: ts)
        if date == nil {
            iso.formatOptions = [.withInternetDateTime]
            date = iso.date(from: ts)
        }
        guard let date else { return ts }
        let out = DateFormatter()
        out.dateFormat = "M/d HH:mm"
        return out.string(from: date)
    }
}
