import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct SmallModelWarning: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Small model").fontWeight(.semibold)
            Text("The model’s performance is separate from Talos. Smaller models may miss steps, make mistakes or skip tools.")
        }
    }
}

struct ComposerView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var draft: String
    var composerFocused: FocusState<Bool>.Binding
    @Binding var attachments: [URL]
    @Environment(\.scenePhase) private var phase
    @State private var unavailable = false
    @State private var importing = false
    @State private var dismissedNotice = false
    @State private var promptHistory = ComposerPromptHistory()
    @StateObject private var dictation = DictationController()
    @State private var dropTargeted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var anotherChatIsRunning: Bool {
        model.selectedID.flatMap(model.conflictingSession) != nil
    }

    private var canSend: Bool {
        !model.submitting && !anotherChatIsRunning && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        if let side = model.sideChat, side.sessionID == model.selectedID {
            SideChatView(chat: side).id(side.id)
        } else {
            mainComposer
        }
    }

    @ViewBuilder private var mainComposer: some View {
        let context = model.contextUsage
        let contextColor = Self.contextColor(fraction: context.fraction)
        VStack(spacing: 0) {
            if let session = model.selected, !session.queue.isEmpty {
                QueueStrip(session: session)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }

            VStack(spacing: 8) {
                if unavailable, model.selected?.chatOnly != true, let id = model.selectedID {
                    HStack {
                        Label("Project folder unavailable", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Choose Folder…") {
                            model.chooseFolder(for: id)
                            unavailable = !WorkspacePath.isAvailable(model.projectURL)
                        }
                        .disabled(model.activeRunSessionID == id)
                    }
                    .font(.callout)
                }
                if anotherChatIsRunning {
                    HStack {
                        Text("Another chat is running.")
                        Spacer()
                        Button("Open active chat") { model.selectedID = model.selectedID.flatMap(model.conflictingSession) }
                            .buttonStyle(.borderless)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                let small = model.isSmallModel(model.choice)
                let notice = model.localAgentNotice
                if (small || notice != nil), !dismissedNotice, !model.isStreaming,
                   model.selected?.runCheckpoint?.pauseReason != .missingFileAction {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            if small {
                                SmallModelWarning()
                            }
                            if let notice, !small || notice == .unadvertised {
                                Text(notice.message)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button("Change model") { model.showModelPicker = true }
                        Button { dismissedNotice = true } label: {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel("Dismiss model warning")
                        .help("Dismiss model warning")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                if !attachments.isEmpty {
                    if attachments.contains(where: TextAttachments.isTextCandidate) {
                        Text("Up to 32 KiB of text per message is saved in this chat and sent to the selected provider.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 8) {
                            ForEach(attachments, id: \.self) { url in
                                ComposerAttachmentTile(url: url) {
                                    attachments.removeAll { $0 == url }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .frame(maxHeight: 92)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                if !slashMatches.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(slashMatches) { command in
                                Button {
                                    if command.requiresInput {
                                        draft = command.id + " "
                                        composerFocused.wrappedValue = true
                                    } else {
                                        submit(command.id)
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(command.id)
                                            .font(.system(.callout, design: .monospaced))
                                        Text(command.detail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .frame(maxHeight: 300)
                    .padding(6)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor))
                    )
                }

                TextField("Ask a question or describe a change…", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .lineLimit(2...12)
                    .focused(composerFocused)
                    .onKeyPress(keys: [.upArrow, .downArrow], phases: .down) { press in
                        let modifiers = press.modifiers.intersection([.command, .option, .control, .shift])
                        let previous = press.key == .upArrow
                        guard modifiers == [.command, .option] || (modifiers.isEmpty && previous && draft.isEmpty),
                              !dictation.isRecording, !model.submitting,
                              (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true,
                              let session = model.selected,
                              let text = promptHistory.move(previous ? .previous : .next, draft: draft,
                                                            messages: session.messages) else { return .ignored }
                        draft = text
                        return .handled
                    }
                    .help("Press ↑ when empty to recall the last prompt. Use ⌥⌘↑ and ⌥⌘↓ to browse prompts.")
                    .onChange(of: draft.isEmpty) {
                        if draft.isEmpty { promptHistory = ComposerPromptHistory() }
                    }
                    .onDisappear {
                        if let saved = promptHistory.unsentDraft(replacing: draft) { draft = saved }
                        promptHistory = ComposerPromptHistory()
                    }
                    .onSubmit(send)
                    .onChange(of: model.choice) { dismissedNotice = false }
                    .onChange(of: model.selectedID) { dismissedNotice = false }
                    .onChange(of: model.settings.localURL) { dismissedNotice = false }
                    .onChange(of: small) { dismissedNotice = false }
                    .onChange(of: notice == .unadvertised) { dismissedNotice = false }
                    .accessibilityLabel("Message")

                if let error = dictation.error {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle")
                        Text(error)
                            .lineLimit(3)
                        Spacer()
                        Button("Open Settings") {
                            DictationController.openSpeechSettings()
                        }
                        .buttonStyle(.borderless)
                    }
                    .font(.caption)
                    .foregroundStyle(.red)
                }

                if let fraction = context.fraction, fraction >= 0.75 {
                    HStack(spacing: 8) {
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color(nsColor: .separatorColor).opacity(0.6))
                                Capsule()
                                    .fill(contextColor)
                                    .frame(width: max(2, geometry.size.width * min(fraction, 1)))
                            }
                        }
                        .frame(height: 2)
                        Text(context.label)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(contextColor)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Context usage \(context.label)")
                }

                HStack(spacing: 7) {
                    Button {
                        importing = true
                    } label: {
                        Image(systemName: "paperclip")
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Attach files")
                    .accessibilityLabel("Attach files")
                    .contextMenu {
                        Button("Insert Saved Browser Text…") { model.showBrowserText = true }
                    }

                    Button {
                        toggleDictation()
                    } label: {
                        Image(systemName: dictation.isRecording ? "mic.fill" : "mic")
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(dictation.isRecording ? Color.red : Color.secondary)
                    .help(dictation.isRecording ? String(localized: "Stop dictation") : String(localized: "Dictate a message"))
                    .accessibilityLabel(dictation.isRecording ? String(localized: "Stop dictation") : String(localized: "Start dictation"))

                    Menu {
                        Picker("Mode", selection: Binding(
                            get: { model.selected?.mode ?? .agent },
                            set: { model.setMode($0) }
                        )) {
                            Label("Agent", systemImage: "terminal").tag(ConversationMode.agent)
                            Label("Plan", systemImage: "checklist").tag(ConversationMode.plan)
                            Label("Chat only", systemImage: "bubble.left").tag(ConversationMode.chat)
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Text((model.selected?.mode ?? .agent).title)
                            .font(.callout.weight(.medium))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(model.isStreaming || model.submitting || model.selected?.queue.isEmpty == false)
                    .help("Plan allows workspace inspection. Chat only disables model tools.")
                    Spacer(minLength: 8)
                    ModelPickerButton()
                    Menu {
                        ReasoningMenu()
                        SpeedMenu()
                        Divider()
                        Button("Provider Settings…") { model.openSettings(.providers) }
                        Button("Tool Settings…") { model.openSettings(.tools) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(width: 24, height: 24)
                    }
                    .menuIndicator(.hidden)
                    .menuStyle(.borderlessButton)
                    .help("Response options")
                    .accessibilityLabel("Response options")
                    sendControl
                }
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .shadow(color: .black.opacity(0.055), radius: 8, y: 3)
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(
                        dropTargeted
                            ? Color.accentColor
                            : (composerFocused.wrappedValue ? Color.accentColor.opacity(0.52) : Color(nsColor: .separatorColor)),
                        lineWidth: dropTargeted ? 2 : 1
                    )
            )

            .overlay(alignment: .top) {
                if dropTargeted {
                    Label("Drop files to attach", systemImage: "paperclip")
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.regularMaterial, in: Capsule())
                        .padding(6)
                        .transition(.opacity)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                let new = TextAttachments.additions(urls, excluding: attachments)
                attachments.append(contentsOf: new)
                for url in new { model.recentDocuments.record(url) }
                return !new.isEmpty
            } isTargeted: { value in
                dropTargeted = value
            }
            .padding(.top, 8)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: composerFocused.wrappedValue)

        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: attachments)
        .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: slashMatches.map(\.id))
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: model.selected?.queue.count)
        .frame(maxWidth: 680)
        .padding(.horizontal, 28)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .task(id: model.projectURL) {
            unavailable = !WorkspacePath.isAvailable(model.projectURL)
        }
        .onChange(of: phase) {
            if phase == .active { unavailable = !WorkspacePath.isAvailable(model.projectURL) }
        }
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                let added = TextAttachments.additions(urls, excluding: attachments)
                attachments.append(contentsOf: added)
                for url in added { model.recentDocuments.record(url) }
            }
        }
        .fileDialogConfirmationLabel("Attach")
        .onAppear {
            if attachments.isEmpty,
               let seeded = ProcessInfo.processInfo.environment["TALOS_DEMO_ATTACHMENT"] {
                let urls = seeded
                    .split(separator: "|")
                    .map { URL(fileURLWithPath: String($0)) }
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
                attachments.append(contentsOf: TextAttachments.additions(urls, excluding: attachments))
            }
        }
        .onChange(of: model.selectedID) {
            dictation.onTranscript = nil
            dictation.cancel()
        }
        .onDisappear {
            dictation.onTranscript = nil
            dictation.cancel()
        }
    }

    private func toggleDictation() {
        if dictation.isRecording {
            dictation.onTranscript = nil
            dictation.stop()
            return
        }
        var recognition = DictationText(draft: draft)
        dictation.error = nil
        dictation.onTranscript = { text in
            guard let updated = recognition.update(transcript: text, currentDraft: draft) else {
                dictation.onTranscript = nil
                dictation.cancel()
                return
            }
            draft = updated
        }
        dictation.start()
    }

    private var sendControl: some View {
        HStack(spacing: 8) {
            if model.isStreaming {
                Button {
                    model.stop()
                } label: {
                    Image(systemName: "stop.fill")
                        .frame(width: 16, height: 20)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .help("Stop (⌘.)")
                .accessibilityLabel("Stop response")
            }

            Button(action: send) {
                Image(systemName: model.isStreaming ? "text.badge.plus" : "arrow.up")
                    .font(.body.weight(.semibold))
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .frame(width: 16, height: 20)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.circle)
            .disabled(!canSend)
            .help(anotherChatIsRunning ? String(localized: "Finish the active chat before sending.")
                  : (model.isStreaming ? String(localized: "Queue message (Return)") : String(localized: "Send (Return)")))
            .accessibilityLabel(model.isStreaming ? String(localized: "Queue message") : String(localized: "Send message"))
        }
    }

    private var slashMatches: [SlashCommand] {
        guard draft.hasPrefix("/"), !draft.contains("\n"), !draft.contains(" ") else { return [] }
        if draft == "/" { return SlashCommands.all }
        return SlashCommands.all.filter { $0.id.hasPrefix(draft.lowercased()) }
    }

    private static func contextColor(fraction: Double?) -> Color {
        guard let fraction else { return .secondary }
        if fraction >= 0.9 { return .red }
        if fraction >= 0.75 { return .orange }
        return .secondary
    }

    private func send() {
        submit(draft)
    }

    private func submit(_ text: String) {
        guard canSend else { return }
        // Cancel even if still awaiting speech or microphone permission.
        dictation.onTranscript = nil
        dictation.cancel()
        let submitted = ComposerDraft(text: draft, attachments: attachments)
        guard let id = model.selectedID else { return }
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/"), !model.isStreaming {
            unavailable = !WorkspacePath.isAvailable(model.projectURL)
            guard !unavailable || model.selected?.chatOnly == true else { return }
        }
        Task {
            let accepted = await model.submitFromComposer(text, attachments: submitted.attachments.map(\.path),
                                                          sessionID: id)
            guard submitted.shouldClear(accepted: accepted, currentText: draft, currentAttachments: attachments) else { return }
            draft = ""
            attachments = []
        }
    }
}

private struct QueueStrip: View {
    @EnvironmentObject private var model: AppModel
    let session: Session
    @State private var editing: QueuedPrompt?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("Queued", systemImage: "clock.arrow.circlepath")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !model.isStreaming {
                    Button("Send next") { model.startNextQueued(session.id) }
                        .disabled(model.submitting)
                }
                Button("Clear") { model.clearQueue() }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
            ForEach(session.queue) { item in
                HStack(spacing: 6) {
                    if item.steeringRunID != nil {
                        Text("Steer").font(.caption.bold()).foregroundStyle(.secondary)
                    }
                    Text(item.text)
                        .font(.callout)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button {
                        editing = item
                    } label: {
                        Image(systemName: "pencil")
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.borderless)
                    .help("Edit queued message")
                    .accessibilityLabel("Edit queued message")
                    Button {
                        model.removeQueued(item.id)
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Remove queued message")
                    .accessibilityLabel("Remove queued message")
                }
            }
        }
        .padding(.horizontal, 26)
        .padding(.top, 8)
        .sheet(item: $editing) { item in
            QueuedMessageEditor(item: item) { text in
                model.updateQueued(item.id, text: text)
            }
        }
    }
}

private struct ComposerAttachmentTile: View {
    let url: URL
    var remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if url.pathExtension.lowercased() == "pdf" {
                        VStack(spacing: 4) {
                            Image(systemName: "doc.richtext")
                                .font(.system(size: 22))
                                .foregroundStyle(Color.accentColor)
                            Text("PDF")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 64, height: 64)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    } else if !TextAttachments.isTextCandidate(url), let image = NSImage(contentsOf: url) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 64, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    } else {
                        VStack(spacing: 4) {
                            Image(systemName: "doc")
                                .font(.system(size: 22))
                                .foregroundStyle(.secondary)
                            Text(url.pathExtension.uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .frame(width: 64, height: 64)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 1)
                )

                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.black.opacity(0.55))
                }
                .buttonStyle(.plain)
                .offset(x: 5, y: -5)
                .help("Remove attachment")
                .accessibilityLabel("Remove \(url.lastPathComponent)")
            }
            .frame(width: 64, height: 64)

            Text(url.lastPathComponent)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 64, alignment: .leading)
        }
        .help(url.path)
    }
}

struct AttachmentPill: View {
    let url: URL
    var remove: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 5) {
            if url.pathExtension.lowercased() == "pdf" {
                Image(systemName: "doc.richtext")
            } else if !TextAttachments.isTextCandidate(url), let image = NSImage(contentsOf: url) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            } else {
                Image(systemName: "doc")
            }
            Text(url.lastPathComponent)
                .lineLimit(1)
                .font(.caption)
            if let remove {
                Button {
                    remove()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove attachment")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        )
        .help(url.path)
    }
}
