import SwiftUI

/// One temporary conversation, owned by the window and never serialized.
@MainActor
final class SideChat: ObservableObject, Identifiable {
    let id = UUID()
    let sessionID: UUID
    let choice: ModelChoice
    let destination: Data
    let context: [ChatMessage]
    @Published var includeContext = false
    @Published var draft = ""
    @Published private(set) var messages: [ChatMessage] = []
    @Published private(set) var error: String?
    @Published private(set) var streaming = false
    private var task: Task<Void, Never>?

    init(session: Session, choice: ModelChoice, destination: Data) {
        sessionID = session.id
        self.choice = choice
        self.destination = destination
        // Strip attachments, tool payloads, slash reports, system instructions
        // and unfinished replies. Only send this snapshot with explicit opt-in.
        var recent: [ChatMessage] = []
        var remaining = 8_192
        for item in session.messages.reversed() where !item.isStreaming && item.model != "Command"
            && item.model != "Hook" && (item.role == .user || item.role == .assistant) {
            let text = item.textWithoutHookContext
            guard !text.isEmpty else { continue }
            guard recent.count < 8, text.utf8.count <= remaining else { break }
            remaining -= text.utf8.count
            recent.append(ChatMessage(role: item.role, text: text))
        }
        context = Array(recent.reversed().drop(while: { $0.role != .user }))
    }

    @discardableResult
    func send(using model: AppModel) -> Bool {
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !streaming, self === model.sideChat else { return false }
        let prompt = ChatMessage(role: .user, text: question)
        let reply = ChatMessage(role: .assistant, text: "", isStreaming: true)
        let request = (includeContext ? context : []) + messages + [prompt]
        messages.append(contentsOf: [prompt, reply])
        draft = ""
        error = nil
        streaming = true
        task = Task { [weak self, weak model] in
            guard let self, let model else { return }
            do {
                let result = try await model.answerSideChat(self, messages: request) { [weak self] delta in
                    guard let self, self.messages.last?.id == reply.id else { return }
                    self.messages[self.messages.count - 1].text += delta
                }
                guard messages.last?.id == reply.id else { return }
                messages[messages.count - 1].text = result
                messages[messages.count - 1].isStreaming = false
                streaming = false
                task = nil
            } catch {
                guard messages.last?.id == reply.id else { return }
                stop()
                self.error = error.localizedDescription
            }
        }
        return true
    }

    func stop() {
        guard streaming else { return }
        task?.cancel()
        task = nil
        streaming = false
        messages.removeLast()
        draft = messages.removeLast().text
    }
}

struct SideChatView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var chat: SideChat
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Side chat", systemImage: "bubble.left.and.bubble.right").font(.headline)
                Text(chat.choice.display).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                Button("Close side chat") { model.closeSideChat() }
                    .keyboardShortcut(.cancelAction)
            }
            Text("Text only. Closing or switching chats discards this conversation. Your main task can keep running.")
                .font(.caption).foregroundStyle(.secondary)
            if model.isSmallModel(chat.choice) {
                SmallModelWarning().font(.caption)
            }
            if chat.messages.isEmpty, !chat.context.isEmpty {
                Toggle("Include recent messages from the main chat", isOn: $chat.includeContext)
                    .font(.callout)
            }
            if !chat.messages.isEmpty {
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(chat.messages) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.role == .user ? String(localized: "You") : chat.choice.id)
                                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    if item.isStreaming && item.text.isEmpty {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Text(verbatim: item.text).textSelection(.enabled)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(item.id)
                            }
                        }
                    }
                    .onChange(of: chat.messages.last?.id) {
                        if let id = chat.messages.last?.id { proxy.scrollTo(id, anchor: .top) }
                    }
                }
                .frame(minHeight: 70, idealHeight: 175, maxHeight: 235)
            }
            if let error = chat.error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack(alignment: .bottom) {
                TextField("Ask a side question…", text: $chat.draft, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($typing)
                    .disabled(chat.streaming)
                    .onSubmit { chat.send(using: model) }
                if chat.streaming {
                    Button("Stop") { chat.stop() }
                } else {
                    Button("Send") { chat.send(using: model) }
                        .buttonStyle(.borderedProminent)
                        .disabled(chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .onAppear { typing = true }
        .onChange(of: chat.streaming) { typing = !chat.streaming }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .frame(maxWidth: 680)
        .padding()
    }
}
