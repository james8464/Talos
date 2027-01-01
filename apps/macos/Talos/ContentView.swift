import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.undoManager) private var undoManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var drafts: [UUID: ComposerDraft] = [:]

    private func draft(for id: UUID) -> Binding<ComposerDraft> {
        Binding(
            get: { drafts[id] ?? ComposerDraft() },
            set: { drafts[id] = $0 }
        )
    }
    @FocusState private var composerFocused: Bool

    private func registerDeletionUndo(_ session: Session, at index: Int) {
        guard let manager = undoManager ?? NSApp.keyWindow?.undoManager else { return }
        Self.registerDeletionHistory(
            model: model,
            manager: manager,
            session: session,
            index: index,
            restoring: true
        )
    }

    private static func registerDeletionHistory(
        model: AppModel,
        manager: UndoManager,
        session: Session,
        index: Int,
        restoring: Bool
    ) {
        manager.registerUndo(withTarget: model) { target in
            MainActor.assumeIsolated {
                if restoring {
                    target.restoreDeleted(session, at: index)
                } else {
                    target.delete(session.id)
                }
                manager.setActionName("Delete chat")
                registerDeletionHistory(
                    model: target,
                    manager: manager,
                    session: session,
                    index: index,
                    restoring: !restoring
                )
            }
        }
        manager.setActionName("Delete chat")
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $model.columnVisibility) {
            ProjectSidebar(projects: model.projects)
                .navigationSplitViewColumnWidth(min: 230, ideal: 270, max: 360)
        } detail: {
            if let session = model.selected {
                TaskView(session: session, draft: draft(for: session.id).text,
                         attachments: draft(for: session.id).attachments,
                         composerFocused: $composerFocused)
                    .id(session.id)
                    .navigationTitle(session.title)
                    .navigationSubtitle(model.activeRunSessionID == session.id ? String(localized: "Working…") : "")
            } else {
                ContentUnavailableView {
                    if let icon = Brand.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 52, height: 52)
                    } else {
                        Image(systemName: "circle.hexagongrid.fill")
                            .font(.system(size: 46))
                            .foregroundStyle(Color.accentColor)
                    }
                } description: {
                    Text("Choose a task in the sidebar, or start a new one.\nPress ⌘K to search tasks and commands.")
                } actions: {
                    Button("New chat") { model.newSession() }
                        .buttonStyle(.borderedProminent)
                    Button("Review Changes…") { model.showGitPanel = true }
                }
            }
        }
        .inspector(isPresented: $model.showInspector) {
            Inspector()
                .inspectorColumnWidth(min: 230, ideal: 270, max: 340)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                ProjectMenu()
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    model.showQuickSwitcher = true
                } label: {
                    Label("Quick Switch", systemImage: "magnifyingglass")
                }
                .help("Search chats and commands (⌘K)")

                GitButton()
                if model.isStreaming {
                    Button {
                        model.stop()
                    } label: {
                        Label("Stop", systemImage: "stop.circle")
                    }
                    .help("Stop (⌘.)")
                }

                Button {
                    model.showInspector.toggle()
                } label: {
                    Label("Details", systemImage: "sidebar.right")
                }
                .help("Show or hide details (⌘⌥I)")
            }
        }
        .onAppear {
            WindowBridge.shared.openWindow = openWindow
            WindowBridge.shared.openSettings = openSettings
        }
        .environment(\.layoutDirection, resolvedLayoutDirection)
        .alert("Request Failed", isPresented: Binding(
            get: { model.error != nil },
            set: { if !$0 { model.error = nil } }
        )) {
            Button("OK", role: .cancel) { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
        .confirmationDialog(
            "Delete “\(model.deleteCandidate?.title ?? "Task")”?",
            isPresented: Binding(
                get: { model.deleteCandidate != nil },
                set: { if !$0 { model.deleteCandidate = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let session = model.deleteCandidate {
                    let index = model.sessions.firstIndex(where: { $0.id == session.id }) ?? 0
                    registerDeletionUndo(session, at: index)
                }
                model.confirmDelete()
            }
            Button("Cancel", role: .cancel) { model.deleteCandidate = nil }
        } message: {
            Text("This removes the task and its messages. You can undo this with Edit > Undo.")
        }
        .sheet(isPresented: $model.showBackgroundTasks) {
            BackgroundTasksView(workspace: model.selected?.projectPath ?? model.settings.workspacePath)
        }
        .sheet(item: Binding(get: { model.pendingQuestion }, set: { _ in })) { request in
            AgentQuestionSheet(request: request)
                .environmentObject(model)
                .environment(\.layoutDirection, resolvedLayoutDirection)
                .interactiveDismissDisabled()
        }
        .sheet(item: Binding(get: { model.pendingApproval }, set: { _ in })) { request in
            ApprovalSheet(request: request) { decision in
                guard model.pendingApproval?.id == request.id else { return }
                model.resolveApproval(decision)
            }
            .environmentObject(model)
            .environmentObject(model.settings)
            .environment(\.layoutDirection, resolvedLayoutDirection)
            .interactiveDismissDisabled()
        }
        .sheet(isPresented: $model.showRecentDocuments) {
            RecentDocumentsView()
                .environmentObject(model)
                .environment(\.layoutDirection, resolvedLayoutDirection)
        }
        .sheet(isPresented: $model.showReasoningPicker) {
            ReasoningPicker()
                .environmentObject(model)
                .environment(\.layoutDirection, resolvedLayoutDirection)
        }
        .sheet(isPresented: $model.showHelp) {
            HelpView()
                .environmentObject(model)
                .environment(\.layoutDirection, resolvedLayoutDirection)
        }
        .sheet(isPresented: $model.showQuickSwitcher, onDismiss: { model.resumeQuery = nil }) {
            QuickSwitcher(resumeQuery: model.resumeQuery)
                .environmentObject(model)
                .environmentObject(model.settings)
                .environment(\.layoutDirection, resolvedLayoutDirection)
        }
        .sheet(isPresented: $model.showBrowserText) {
            if let id = model.selectedID {
                BrowserTextSheet(sessionID: id, draft: draft(for: id).text)
                    .environmentObject(model)
            }
        }
        .sheet(isPresented: $model.showProjectBrowser) {
            ProjectBrowserView(draftForSession: { draft(for: $0).text })
                .environmentObject(model)
                .environmentObject(model.settings)
                .environmentObject(model.usage)
        }
        .task {
            if ProcessInfo.processInfo.environment["TALOS_OPEN_GIT_PANEL"] == "1" {
                model.showGitPanel = true
            }
            #if DEBUG
            // Same-process presentation seam for visual inspection; never
            // compiled into Release and never executes the depicted tool.
            for await note in NotificationCenter.default.notifications(named: Notification.Name("Talos.DebugSurface")) {
                guard !Task.isCancelled else { return }
                if let surface = note.object as? String { model.presentDebugSurface(surface) }
            }
            #endif
        }
        .sheet(isPresented: $model.showGitPanel) {
            GitPanelView(draftForSession: { draft(for: $0).text })
                .environmentObject(model)
                .environmentObject(model.settings)
        }
        .sheet(item: $model.renameTarget) { session in
            RenameSheet(session: session) { title in
                model.commitRename(session.id, title: title)
            }
        }
        .sheet(item: $model.editingProvider) { provider in
            ProviderEditor(provider: provider)
                .environmentObject(model)
                .environmentObject(model.settings)
        }
        .sheet(isPresented: $model.showWorktrees) {
            WorktreePanel()
                .environmentObject(model)
        }
        .sheet(isPresented: $model.showWorktreeSheet) {
            NewWorktreeSheet()
                .environmentObject(model)
                .environmentObject(model.settings)
        }
        .sheet(item: $model.mcpElicitation) { request in
            MCPElicitationView(request: request)
                .environmentObject(model)
        }
        .sheet(item: Binding(get: { model.pendingHookTrust }, set: { _ in })) { request in
            HookTrustView(request: request)
                .environmentObject(model)
                .interactiveDismissDisabled()
        }
        .sheet(item: $model.pendingSampling) { request in
            MCPSamplingView(request: request)
                .environmentObject(model)
        }
        .sheet(item: $model.editingMessage) { target in
            MessageEditSheet(target: target)
                .environmentObject(model)
        }
        #if DEBUG
        .sheet(item: $model.debugResource) { resource in
            MCPResourceView(resource: resource)
                .environmentObject(model)
        }
        #endif
        .sheet(item: $model.activeMCPApp) { app in
            MCPAppView(app: app)
                .environmentObject(model)
        }
    }

    private var resolvedLayoutDirection: LayoutDirection {
        switch ProcessInfo.processInfo.environment["TALOS_LAYOUT_DIRECTION"]?.lowercased() {
        case "rtl": return .rightToLeft
        case "ltr": return .leftToRight
        default:
            let preferred = Locale.preferredLanguages.first ?? "en"
            let language = Locale.Language(identifier: preferred)
            return language.characterDirection == .rightToLeft ? .rightToLeft : layoutDirection
        }
    }
}

private struct ProjectMenu: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Menu {
            Section("Projects") {
                ForEach(model.projects.sorted) { project in
                    Button {
                        model.openProject(project)
                    } label: {
                        if project.path == model.currentProject?.path {
                            Label(project.name, systemImage: "checkmark")
                        } else {
                            Text(project.name)
                        }
                    }
                }
            }
            Divider()
            Button("Open Folder…") { model.chooseProject() }
            Button("Browse Files…") { model.showProjectBrowser = true }
            Button(LocalizedStringKey(model.projectTerminal == nil ? "Project terminal" : "Close terminal")) {
                model.toggleProjectTerminal()
            }
            .disabled(model.projectTerminal == nil && !model.canOpenProjectTerminal)
            Button("New Worktree…") { model.showWorktreeSheet = true }
            Button("Manage Worktrees…") { model.showWorktrees = true }
            Button("Review Changes…") { model.showGitPanel = true }
            Divider()
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([model.projectURL])
            }
        } label: {
            Label(model.currentProject?.name ?? String(localized: "Project"), systemImage: "folder")
        }
        .help(model.projectURL.path)
    }
}

private struct GitButton: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Button {
            model.showGitPanel = true
        } label: {
            Label("Changes", systemImage: "arrow.triangle.branch")
        }
        .help(model.gitStatus.branch.map { String(localized: "Review changes on \($0)") }
              ?? String(localized: "Review working tree changes"))
    }
}

private struct HelpView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings

    private let shortcuts: [(String, String)] = [
        (String(localized: "New chat"), "⌘N"),
        (String(localized: "New Window"), "⇧⌘N"),
        (String(localized: "Quick switch"), "⌘K / ⇧⌘P"),
        (String(localized: "Side Chat…"), "⌥⌘S"),
        (String(localized: "Next / previous chat in project"), "⌘] / ⌘["),
        (String(localized: "Next / previous chat in sidebar"), "⌥⌘→ / ⌥⌘←"),
        (String(localized: "Sidebar Chats"), "⌘1–9"),
        (String(localized: "Recent Chats"), "⌥⌘1–6"),
        (String(localized: "Next chat needing attention"), "⌥⌘A"),
        (String(localized: "Mark as read / unread"), "⇧⌘U"),
        (String(localized: "Clear all unread indicators"), "⇧Esc"),
        (String(localized: "Pin / unpin chat"), "⌥⌘P"),
        (String(localized: "Rename chat"), "⌥⌘R"),
        (String(localized: "Archive chat"), "⇧⌘A"),
        (String(localized: "Find in chat"), "⌘F"),
        (String(localized: "Find Next"), "⌘G"),
        (String(localized: "Find Previous"), "⌥⌘G"),
        (String(localized: "Send message"), "↩"),
        (String(localized: "Recall last prompt when empty"), "↑"),
        (String(localized: "Previous / next prompt"), "⌥⌘↑ / ⌥⌘↓"),
        (String(localized: "Stop response"), "⌘."),
        (String(localized: "Compact conversation"), "⇧⌘K"),
        (String(localized: "Choose model"), "⇧⌘M"),
        (String(localized: "Reasoning effort"), "⌃⇧M"),
        (String(localized: "Open folder"), "⌘O"),
        (String(localized: "Search project files"), "⌘P"),
        (String(localized: "Browse Project Files…"), "⇧⌘O"),
        (String(localized: "Copy Working Directory"), "⇧⌘C"),
        (String(localized: "Project terminal"), "⌃`"),
        (String(localized: "Review changes"), "⇧⌘G"),
        (String(localized: "Show / hide sidebar"), "⌃⌘S"),
        (String(localized: "Show / hide inspector"), "⌥⌘I"),
        (String(localized: "Transcript text size"), "⌘+ / ⌘−"),
        (String(localized: "Reset Transcript Text Size"), "⌘0"),
        (String(localized: "Settings"), "⌘,"),
        (String(localized: "Talos Help"), "⌘?"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Talos Help", systemImage: "questionmark.circle")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    section(
                        "Getting started",
                        text: "Create a task, choose a model, and describe the outcome. Talos gives the model real tools on this Mac and asks before high-impact actions."
                    )
                    section(
                        "Files and attachments",
                        text: "Attach files with the paperclip or by dragging them onto the composer. Images and PDFs are sent to vision-capable models."
                    )
                    section(
                        "Approvals",
                        text: "Shell commands, edits, terminal input, browser actions, and computer control require approval unless you allow them for the task. Patches show a per-file preview before they apply."
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Keyboard shortcuts")
                            .font(.headline)
                        ForEach(shortcuts, id: \.0) { pair in
                            HStack {
                                Text(pair.0)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(pair.1)
                                    .font(.system(.callout, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            .font(.callout)
                        }
                    }

                    section(
                        "Privacy",
                        text: "Sessions, usage, and the semantic index stay on this Mac. Provider keys live in the macOS Keychain. Only prompts and attachments go to the model provider you choose."
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Button("Open Settings…") {
                    dismiss()
                    openSettings()
                }
                Spacer()
                Text(verbatim: "Talos")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(20)
        .frame(width: 560, height: 560)
    }

    private func section(_ title: LocalizedStringKey, text: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.headline)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct QuickSwitcher: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let resuming: Bool
    @State private var query: String
    @State private var selectedResult: String?

    init(resumeQuery: String? = nil) {
        resuming = resumeQuery != nil
        _query = State(initialValue: resumeQuery ?? "")
    }
    @FocusState private var searchFocused: Bool

    private struct PaletteCommand: Identifiable {
        let id: String
        let title: String
        let detail: String
        let symbol: String
        let shortcut: String?
        let action: () -> Void
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var sessions: [Session] {
        SessionSearch.results(model.sessions, query: trimmedQuery, resuming: resuming)
    }

    private var commands: [PaletteCommand] {
        guard !resuming else { return [] }
        var list: [PaletteCommand] = [
            PaletteCommand(
                id: "new",
                title: String(localized: "New chat"),
                detail: String(localized: "Start a new chat in this project"),
                symbol: "plus.circle",
                shortcut: "⌘N"
            ) { model.newSession() },
            PaletteCommand(
                id: "changes",
                title: String(localized: "Review Changes"),
                detail: String(localized: "Open diffs, staging, commit, and pull requests"),
                symbol: "arrow.triangle.branch",
                shortcut: "⌘⇧G"
            ) { model.showGitPanel = true },
            PaletteCommand(
                id: "worktrees",
                title: String(localized: "Manage Worktrees"),
                detail: String(localized: "Create, switch, merge, or clean up task branches"),
                symbol: "square.split.2x1",
                shortcut: nil
            ) { model.showWorktrees = true },
            PaletteCommand(
                id: "compact",
                title: String(localized: "Compact Conversation"),
                detail: String(localized: "Summarize older messages to free context"),
                symbol: "arrow.down.right.and.arrow.up.left",
                shortcut: "⌘⇧K"
            ) { model.compactCurrentSession() },
            PaletteCommand(
                id: "inspector",
                title: model.showInspector
                    ? String(localized: "Hide Details Inspector")
                    : String(localized: "Show Details Inspector"),
                detail: String(localized: "Project, model, tools, plan, and token details"),
                symbol: "sidebar.right",
                shortcut: "⌘⌥I"
            ) { model.showInspector.toggle() },
            PaletteCommand(
                id: "settings",
                title: String(localized: "Settings"),
                detail: String(localized: "Models, providers, tools, hooks, MCP, and policy"),
                symbol: "gearshape",
                shortcut: "⌘,"
            ) { openSettings() },
        ]
        if model.isStreaming {
            list.insert(
                PaletteCommand(
                    id: "stop",
                    title: "Stop Response",
                    detail: "Cancel the active run",
                    symbol: "stop.circle",
                    shortcut: "⌘."
                ) { model.stop() },
                at: 0
            )
        }
        guard !trimmedQuery.isEmpty else { return list }
        return list.filter {
            $0.title.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.detail.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    var body: some View {
        let sessions = self.sessions
        let commands = self.commands
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(resuming ? String(localized: "Resume a chat") : String(localized: "Search chats and commands"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($searchFocused)
                    .onSubmit(openSelected)
                    .onKeyPress(.downArrow) { moveSelection(1); return .handled }
                    .onKeyPress(.upArrow) { moveSelection(-1); return .handled }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Clear search")
                }
                Text("esc")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if !sessions.isEmpty {
                            sectionTitle("Chats")
                            ForEach(sessions) { session in
                                Button {
                                    model.selectedID = session.id
                                    dismiss()
                                } label: {
                                    row(
                                        id: "session-\(session.id)",
                                        symbol: "bubble.left.and.text.bubble.right",
                                        title: session.title,
                                        detail: (model.projects.projects.first { $0.path == session.projectPath }?.name ?? URL(fileURLWithPath: session.projectPath).lastPathComponent) + " · " + session.preview,
                                        trailing: "\(session.messages.count)"
                                    )
                                }
                                .buttonStyle(.plain)
                                .id("session-\(session.id)")
                                .accessibilityAddTraits(selectedResult == "session-\(session.id)" ? .isSelected : [])
                            }
                        }

                        if !commands.isEmpty {
                            sectionTitle("Commands")
                            ForEach(commands) { command in
                                Button {
                                    dismiss()
                                    DispatchQueue.main.async { command.action() }
                                } label: {
                                    row(
                                        id: command.id,
                                        symbol: command.symbol,
                                        title: command.title,
                                        detail: command.detail,
                                        trailing: command.shortcut
                                    )
                                }
                                .buttonStyle(.plain)
                                .id(command.id)
                                .accessibilityAddTraits(selectedResult == command.id ? .isSelected : [])
                            }
                        }

                        if sessions.isEmpty && commands.isEmpty {
                            ContentUnavailableView.search(text: trimmedQuery)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 500)
                .onChange(of: selectedResult) {
                    if let selectedResult { proxy.scrollTo(selectedResult) }
                }
            }
            Divider()
            HStack(spacing: 12) {
                Text("↑↓ to navigate")
                Text("Return to open")
                Spacer()
                Text("Esc to close")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
        }
        .onChange(of: query) { selectedResult = resultIDs.first }
        .frame(width: 580)
        .background(reduceTransparency ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.ultraThickMaterial))
        .onExitCommand { dismiss() }
        .onAppear {
            selectedResult = resultIDs.first
            DispatchQueue.main.async { searchFocused = true }
        }
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .textCase(.uppercase)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    private func row(
        id: String,
        symbol: String,
        title: String,
        detail: String,
        trailing: String?
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selectedResult == id ? Color.accentColor.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { value in
            if value { selectedResult = id }
        }
    }

    private var resultIDs: [String] {
        sessions.map { "session-\($0.id)" } + commands.map(\.id)
    }

    private func moveSelection(_ offset: Int) {
        selectedResult = ResultSelection.move(selectedResult, by: offset, in: resultIDs)
    }

    private func openSelected() {
        let id = selectedResult ?? resultIDs.first
        if let session = sessions.first(where: { "session-\($0.id)" == id }) {
            model.selectedID = session.id
            dismiss()
        } else if let command = commands.first(where: { $0.id == id }) {
            // Close the palette before presenting another sheet.
            dismiss()
            DispatchQueue.main.async { command.action() }
        }
    }
}

// The focused window owns its search, so a command never navigates another chat.
@MainActor
private final class TranscriptFinder: ObservableObject {
    @Published var focusRequest: UUID?
    @Published var query = "" {
        didSet { results = TranscriptFindResults() }
    }
    @Published var results = TranscriptFindResults()

    func close() {
        focusRequest = nil
        query = ""
    }
}

struct TranscriptFindCommands: Commands {
    @FocusedObject private var finder: TranscriptFinder?

    var body: some Commands {
        CommandGroup(before: .textEditing) {
            Button("Find in Chat…") { finder?.focusRequest = UUID() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(finder == nil)
            Button("Find Next") { finder?.results.move(by: 1) }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(finder?.results.current == nil)
            Button("Find Previous") { finder?.results.move(by: -1) }
                .keyboardShortcut("g", modifiers: [.command, .option])
                .disabled(finder?.results.current == nil)
            Divider()
        }
    }
}

private struct TranscriptFindBar: View {
    @ObservedObject var finder: TranscriptFinder
    let messages: [ChatMessage]
    let close: () -> Void
    @FocusState private var fieldFocused: Bool
    @State private var searching = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Find in chat", text: $finder.query)
                    .accessibilityIdentifier("transcript-find")
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    .onSubmit { finder.results.move(by: 1) }
                    .onExitCommand(perform: close)
                    .task(id: finder.focusRequest) { fieldFocused = true }
                if let _ = finder.results.current {
                    Text(verbatim: "\(finder.results.index + 1) / \(finder.results.count)\(finder.results.truncated ? "+" : "")")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else if searching {
                    ProgressView().controlSize(.mini)
                } else if !finder.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("No matches").foregroundStyle(.secondary)
                }
                Group {
                    Button { finder.results.move(by: -1) } label: {
                        Label("Find Previous", systemImage: "chevron.up")
                    }
                    .help("Find Previous")
                    Button { finder.results.move(by: 1) } label: {
                        Label("Find Next", systemImage: "chevron.down")
                    }
                    .help("Find Next")
                }
                .disabled(finder.results.current == nil)
                Button(action: close) {
                    Label("Close Find", systemImage: "xmark")
                }
                .help("Close Find")
                .keyboardShortcut(.cancelAction)
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            if let match = finder.results.current {
                match.preview.font(.callout).lineLimit(1).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) { Divider() }
        .task(id: request) { await search() }
    }

    // Recheck when a response completes instead of reparsing the whole chat for each token.
    private struct Request: Equatable {
        let query: String
        let count: Int
        let tailID: UUID?
        let completedText: String?
    }

    private var request: Request {
        let tail = messages.last
        return Request(query: finder.query, count: messages.count, tailID: tail?.id,
                       completedText: tail?.isStreaming == true ? nil : tail?.text)
    }

    private func search() async {
        let query = finder.query
        searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard searching else { return }
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else { return }
        let work = Task.detached(priority: .userInitiated) { [messages] in
            TranscriptFindResults.search(query, in: messages)
        }
        var results = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard !Task.isCancelled, query == finder.query else { return }
        let index = finder.results.index
        if index < results.count { results.move(by: index) }
        finder.results = results
        searching = false
    }
}

private struct TaskView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let session: Session
    @Binding var draft: String
    @Binding var attachments: [URL]
    @State private var followsLatest = true
    @StateObject private var finder = TranscriptFinder()
    private let bottomID = "transcript-bottom"
    var composerFocused: FocusState<Bool>.Binding

    var body: some View {
        VStack(spacing: 0) {
            if finder.focusRequest != nil {
                TranscriptFindBar(finder: finder, messages: session.messages) {
                    finder.close()
                    composerFocused.wrappedValue = true
                }
            }
            RunRecoveryBar(session: session)
            if !session.plan.isEmpty {
                PlanStrip(plan: session.plan)
            }
            if session.messages.isEmpty {
                Spacer(minLength: 32)
                EmptyTask(session: session)
                ComposerView(draft: $draft, composerFocused: composerFocused, attachments: $attachments)
                Spacer(minLength: 80)
            } else {
                transcript
                AmbientSuggestionBar()
                ComposerView(draft: $draft, composerFocused: composerFocused, attachments: $attachments)
            }
            if let terminal = model.projectTerminal, terminal.chatID == session.id {
                Divider()
                ProjectTerminalPanel(terminal: terminal)
                    .onChange(of: session.projectPath) { model.closeProjectTerminal() }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .focusedSceneObject(finder)
        .task(id: session.id) {
            composerFocused.wrappedValue = false
            await Task.yield()
            composerFocused.wrappedValue = true
        }
        .onChange(of: model.pendingDraft) {
            guard let text = model.pendingDraft else { return }
            draft = text
            model.pendingDraft = nil
            composerFocused.wrappedValue = true
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(visibleMessages) { message in
                            MessageRow(
                                message: message,
                                match: finder.results.current?.messageID == message.id ? finder.results.current : nil,
                                onEdit: message.role == .user ? {
                                    model.editMessage(session.id, message.id)
                                } : nil,
                                onRetry: message.isRetryableReply ? {
                                    Task { _ = await model.retryMessage(session.id, message.id) }
                                } : nil,
                                onFork: {
                                    model.forkMessage(session.id, message.id)
                                }
                            )
                            .id(message.id)
                        }
                    }
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 28)
                    .frame(maxWidth: .infinity, alignment: .center)
                    Color.clear.frame(height: 1).id(bottomID)
                }
                .background(TranscriptScrollObserver { atBottom in
                    followsLatest = atBottom
                })
            }
            .onAppear { proxy.scrollTo(bottomID, anchor: .bottom) }
            .onChange(of: finder.results.current) { _, match in
                guard let match else { return }
                followsLatest = false
                proxy.scrollTo(match.messageID, anchor: .center)
            }
            .onChange(of: transcriptTail) { old, new in
                guard finder.results.current == nil else { return }
                if old.id != new.id && session.messages.last?.role == .user { followsLatest = true }
                if followsLatest { proxy.scrollTo(bottomID, anchor: .bottom) }
            }
            .overlay(alignment: .bottom) {
                if !followsLatest && !session.messages.isEmpty {
                    Button {
                        if finder.focusRequest != nil { finder.close() }
                        followsLatest = true
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                            proxy.scrollTo(bottomID, anchor: .bottom)
                        }
                    } label: {
                        Label("Jump to Latest", systemImage: "arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .background(.background, in: Capsule())
                    .clipShape(Capsule())
                    .padding(.bottom, 12)
                }
            }
        }
    }

    private struct TranscriptTail: Equatable {
        let id: UUID?
        let text: String?
    }

    private var transcriptTail: TranscriptTail {
        TranscriptTail(id: session.messages.last?.id, text: session.messages.last?.text)
    }

    private var visibleMessages: [ChatMessage] {
        session.messages.filter { message in
            guard message.role != .system else { return false }
            if message.role == .assistant && message.text.isEmpty && !message.isStreaming {
                return false
            }
            return true
        }
    }
}

private struct EmptyTask: View {
    @EnvironmentObject private var model: AppModel
    let session: Session

    var body: some View {
        VStack(spacing: 10) {
            Text("What should we work on?")
                .font(.system(size: 26, weight: .semibold))
                .multilineTextAlignment(.center)
            Menu {
                ForEach(model.projects.sorted) { project in
                    Button {
                        model.moveChat(session.id, to: project)
                    } label: {
                        if project.path == session.projectPath {
                            Label(project.name, systemImage: "checkmark")
                        } else {
                            Text(project.name)
                        }
                    }
                }
                Divider()
                Button("Choose Folder…") { model.chooseFolder(for: session.id) }
            } label: {
                Label(model.currentProject?.name ?? String(localized: "Project"), systemImage: "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .foregroundStyle(Color.accentColor)
            .help(model.projectURL.path)
        }
        .padding(.bottom, 4)
    }
}

private struct NewWorktreeSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = "task"
    @State private var busy = false
    @State private var error: String?

    @State private var preview: GitWorktree?
    private var inputs: [String] { [model.projectURL.path, name, settings.branchPrefix] }
    @State private var previewInputs: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Worktree")
                .font(.title3.weight(.semibold))
            Text("Create an isolated checkout for this task without disturbing the current working tree.")
                .font(.callout)
                .foregroundStyle(.secondary)

            TextField("Worktree name", text: $name)
                .textFieldStyle(.roundedBorder)

            LabeledContent("Branch", value: preview?.branch ?? "…")
            LabeledContent("Folder") {
                Text(preview?.path ?? "…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(2)
            }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button(LocalizedStringKey(busy ? "Creating…" : "Create Worktree")) { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(previewInputs != inputs)
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .task(id: inputs) {
            let current = inputs
            let result = await GitService.worktreeDestination(in: model.projectURL, name: name, branchPrefix: settings.branchPrefix)
            guard !Task.isCancelled, inputs == current else { return }
            preview = result
            previewInputs = current
        }
        .padding(20)
        .frame(width: 540)
    }

    private func create() {
        busy = true
        error = nil
        Task {
            switch await model.createWorktree(name: name) {
            case .success:
                dismiss()
            case .failure(let failure):
                error = failure.localizedDescription
            }
            busy = false
        }
    }
}

private struct MessageEditSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let target: MessageEditTarget
    @State private var text: String
    @State private var busy = false
    @State private var error: String?

    init(target: MessageEditTarget) {
        self.target = target
        _text = State(initialValue: target.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit and Resend")
                .font(.title3.weight(.semibold))
            Text("The selected message and everything after it will be replaced by a new branch.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 110)
            if !target.attachments.isEmpty {
                Text("\(target.attachments.count, specifier: "%lld") attachments kept")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button(LocalizedStringKey(busy ? "Sending…" : "Save and Resend")) {
                    busy = true
                    error = nil
                    Task {
                        let result = await model.commitEditMessage(target, text: text)
                        busy = false
                        switch result {
                        case .success:
                            dismiss()
                        case .failure(let failure):
                            error = failure.localizedDescription
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 620, height: 320)
    }
}

private struct RenameSheet: View {
    let session: Session
    let save: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String

    init(session: Session, save: @escaping (String) -> Void) {
        self.session = session
        self.save = save
        _title = State(initialValue: session.title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename chat")
                .font(.headline)
            TextField("Chat name", text: $title)
                .textFieldStyle(.roundedBorder)
                .onSubmit(submit)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Save", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func submit() {
        save(title)
        dismiss()
    }
}

private struct ApprovalSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    let request: ApprovalRequest
    let resolve: (ApprovalDecision) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Allow \(request.toolName)?", systemImage: "exclamationmark.shield")
                .font(.headline)
            if let session = model.sessions.first(where: { $0.id == request.sessionID }) {
                Text(verbatim: session.title + " · " + session.projectPath)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            // Keep the decision buttons reachable even for a long command or file.
            ViewThatFits(in: .vertical) {
                actionDetails.fixedSize(horizontal: false, vertical: true)
                ScrollView { actionDetails }
            }
            .frame(maxHeight: request.patchPreview == nil ? 290 : 70, alignment: .topLeading)

            if let preview = request.patchPreview {
                patchPreviewSection(preview)
            }

            reviewSection

            Text(request.toolName.hasPrefix("mcp__")
                 ? LocalizedStringKey("Talos will send these arguments to the connected MCP server if you allow this call.")
                 : LocalizedStringKey("Talos will run this tool only after you allow it."))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Deny", role: .cancel) { resolve(.deny) }
                Spacer()
                Button("Allow Once") { resolve(.allowOnce) }
                    .keyboardShortcut(.defaultAction)
                Button("Always Allow for This Task") { resolve(.allowForTask) }
            }
        }
        .padding(20)
        .frame(width: request.patchPreview == nil && request.proposedWrite == nil ? 540 : 760)
        .interactiveDismissDisabled()
    }

    private var actionDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let write = request.proposedWrite {
                Text(verbatim: write.path).fontWeight(.medium)
                if let oldText = write.oldText {
                    Text("Replace this exact text").font(.caption.bold())
                    Text(verbatim: oldText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.12))
                    Text("Replacement text").font(.caption.bold())
                } else {
                    Text("Write entire file").font(.caption.bold())
                }
                if write.content.isEmpty {
                    Text("Empty content").italic()
                } else {
                    Text(verbatim: write.content)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.green.opacity(0.12))
                }
            } else {
                Text(verbatim: request.summary)
            }
        }
        .font(.system(.callout, design: .monospaced))
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func patchPreviewSection(_ preview: PatchPreview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Patch preview", systemImage: "doc.on.doc")
                    .font(.callout.weight(.semibold))
                Spacer()
                Text(preview.summary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if preview.files.isEmpty {
                Text("Talos could not parse this patch into files. Review the summary above before allowing it.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(preview.files) { file in
                            patchFileSection(file)
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 340)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    @ViewBuilder
    private func patchFileSection(_ file: PatchFilePreview) -> some View {
        let rendered = file.previewHunks()
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(file.path)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if file.isNew {
                    Text("new")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                }
                if file.isDeleted {
                    Text("deleted")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.red)
                }
                Spacer()
                Text("+\(file.added) −\(file.removed)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if file.isBinary {
                Text("Binary file — contents are not shown.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(rendered.hunks) { hunk in
                Text(hunk.header)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                ForEach(hunk.lines) { line in
                    Text(prefix(for: line.kind) + line.text)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(line.kind == .context ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                        .background(lineBackground(for: line.kind))
                }
            }
            if rendered.truncated {
                Text("Preview truncated; the full patch will be applied.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func prefix(for kind: PatchLinePreview.Kind) -> String {
        switch kind {
        case .addition: return "+ "
        case .removal: return "− "
        case .context: return "  "
        }
    }

    private func lineBackground(for kind: PatchLinePreview.Kind) -> Color {
        switch kind {
        case .addition: return .green.opacity(0.12)
        case .removal: return .red.opacity(0.12)
        case .context: return .clear
        }
    }

    @ViewBuilder
    private var reviewSection: some View {
        if request.guardedKeyboardInput {
            Text("The requested app was in front. Talos will check it again before sending input.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if model.approvalReviewing {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Reviewing this action in a separate read-only context…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        } else if let review = model.approvalReview {
            VStack(alignment: .leading, spacing: 6) {
                Label(review.verdict.title, systemImage: review.verdict.symbol)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(color(for: review.verdict))
                Text(review.summary)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                if !review.reasons.isEmpty {
                    ForEach(review.reasons.prefix(5), id: \.self) { reason in
                        Text("• \(reason)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text("Risk: \(review.risk) · reviewed by \(review.model)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color(for: review.verdict).opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        } else if let error = model.approvalReviewError {
            Text("Automatic review unavailable: \(error)")
                .font(.caption)
                .foregroundStyle(.orange)
        } else if !settings.autoReviewTools {
            Text("Automatic review is off.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private func color(for verdict: ReviewVerdict) -> Color {
        switch verdict {
        case .allow: return .green
        case .caution: return .orange
        case .deny: return .red
        }
    }
}

private struct Inspector: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var usage: UsageStore
    @State private var indexStatus: SemanticIndexStatus?
    @State private var indexBusy = false

    var body: some View {
        Form {
            Section("Project") {
                LabeledContent("Name", value: model.currentProject?.name ?? String(localized: "Project"))
                LabeledContent("Folder") {
                    Text(model.projectURL.path)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                if let branch = model.gitStatus.branch {
                    LabeledContent("Branch", value: branch)
                }
                LabeledContent("Changes") {
                    Text(!model.gitStatus.isRepository ? String(localized: "No repository") : (model.gitStatus.files.isEmpty ? String(localized: "Clean") : "\(model.gitStatus.files.count)"))
                }
            }

            Section("Model") {
                LabeledContent("Model", value: model.choice.id)
                LabeledContent("Context", value: model.contextUsage.label)
                DisclosureGroup("Model details") {
                LabeledContent("Provider", value: model.choice.provider.title)
                LabeledContent("Reasoning", value: model.reasoningTitle)
                LabeledContent("Vision") {
                    Text(LocalizedStringKey(model.modelCapabilities.supportsVision ? "Images" : "Text only"))
                }
                LabeledContent("Token counting", value: model.tokenizerLabel)
                LabeledContent("Speed", value: settings.speed.title)
                LabeledContent("Endpoint") {
                    Text(LocalizedStringKey(model.choice.provider == .local ? "This Mac" : "Cloud"))
                        .foregroundStyle(.secondary)
                }
                if model.choice.provider != .local {
                    LabeledContent("API key") {
                        Text(settings.credentialStatus(for: model.choice.provider))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(model.modelCapabilities.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Section("Tools") {
                LabeledContent("Sandbox", value: settings.sandboxMode.title)
                DisclosureGroup("Tool access") {
                toolRow("Shell", symbol: "terminal", enabled: settings.enableShell)
                toolRow("File edits", symbol: "doc.badge.gearshape", enabled: settings.enableFileEdits)
                LabeledContent("Computer use") {
                    Text(!settings.enableComputerUse ? String(localized: "Off") :
                         (ToolPermission.accessibility && ToolPermission.screenRecording ? String(localized: "Enabled") : String(localized: "Needs permission")))
                        .foregroundStyle(.secondary)
                }
                toolRow("Browser", symbol: "globe", enabled: settings.enableBrowser)
                toolRow("Web", symbol: "safari", enabled: settings.enableWeb)
                toolRow("Plan", symbol: "checklist", enabled: settings.enablePlan)
                LabeledContent("Approvals") {
                    Text(LocalizedStringKey(settings.approvalPolicy == .onRequest ? "On request" : "Never"))
                }
                }
            }

            Section {
                DisclosureGroup("Codebase index") {
                if let status = indexStatus {
                    LabeledContent("Semantic search") {
                        Group {
                            if status.chunks == 0 {
                                Text("Not built")
                            } else {
                                Text("\(status.chunks) chunks · \(status.files) files")
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                    LabeledContent("Cached vectors", value: status.cachedFiles == 1
                        ? String(localized: "1 file")
                        : String(localized: "\(status.cachedFiles) files"))
                    if status.isStale {
                        Text("Stale — rebuild to include recent edits.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } else {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Checking index…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button(LocalizedStringKey(indexBusy ? "Rebuilding…" : "Rebuild Index")) {
                    rebuildIndex()
                }
                .disabled(indexBusy)
                }
            }

            if let plan = model.selected?.plan, !plan.isEmpty {
                Section("Plan") {
                    ForEach(plan) { step in
                        Label {
                            Text(step.title)
                                .strikethrough(step.status == .completed)
                        } icon: {
                            Image(systemName: step.status.symbol)
                                .foregroundStyle(step.status == .completed ? .green : .secondary)
                        }
                    }
                }
            }

            Section("Chat") {
                LabeledContent("Messages", value: "\(model.selected?.messages.count ?? 0)")
                LabeledContent("State") {
                    Text(model.activeRunSessionID == model.selectedID && model.isStreaming ? String(localized: "Running") : (model.selected?.runCheckpoint?.status.title ?? String(localized: "Idle")))
                }
                if let session = model.selected {
                    LabeledContent("Tokens", value: TokenEstimator.format(usage.tokens(for: session.id).total))
                    LabeledContent("Created") {
                        Text(session.createdAt, format: .dateTime.month().day().hour().minute())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let checkpoint = model.selected?.runCheckpoint,
               let evidence = checkpoint.evidence,
               evidence.successes > 0 || evidence.failures > 0 || checkpoint.goalModel != nil {
                Section("Tool activity") {
                    LabeledContent("Successful actions", value: String(evidence.successes))
                    if evidence.failures > 0 {
                        LabeledContent("Failed or denied", value: String(evidence.failures))
                    }
                    if let rounds = checkpoint.goalRounds {
                        LabeledContent("Goal rounds", value: "\(rounds) / \(checkpoint.roundLimit)")
                        if checkpoint.verificationGap != nil {
                            Label("Verification pending", systemImage: "clock")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Privacy") {
                Text(model.choice.provider.privacyNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Details")
        .task(id: model.projectURL) {
            indexStatus = await SemanticIndex.shared.status(workspace: model.projectURL)
        }
    }

    private func rebuildIndex() {
        indexBusy = true
        Task {
            indexStatus = try? await SemanticIndex.shared.rebuild(workspace: model.projectURL)
            indexBusy = false
        }
    }

    private func toolRow(_ name: String, symbol: String, enabled: Bool) -> some View {
        LabeledContent {
            Text(enabled ? String(localized: "Enabled") : String(localized: "Off"))
                .foregroundStyle(.secondary)
        } label: {
            Label(LocalizedStringKey(name), systemImage: symbol)
        }
    }
}

private struct AgentQuestionSheet: View {
    @EnvironmentObject private var model: AppModel
    let request: AgentQuestion
    @State private var answer = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("A question for you", systemImage: "questionmark.bubble")
                .font(.headline)
            if let session = model.sessions.first(where: { $0.id == request.sessionID }) {
                Text(verbatim: session.title + " · " + request.model)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: request.question)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(request.options, id: \.self) { option in
                        Button {
                            answer = option
                        } label: {
                            Label {
                                Text(verbatim: option).multilineTextAlignment(.leading)
                            } icon: {
                                Image(systemName: answer == option ? "checkmark.circle.fill" : "circle")
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 240)
            TextField("Your answer", text: $answer, axis: .vertical)
                .lineLimit(2...6)
                .textFieldStyle(.roundedBorder)
            Text("Your reply is saved in this chat and sent to the model. Don’t share credentials.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Skip and pause") { model.answerQuestion(request.id, answer: nil) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Text(verbatim: "\(answer.count) / 4000").font(.caption).foregroundStyle(.secondary)
                Button("Send answer") { model.answerQuestion(request.id, answer: answer) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || answer.count > 4_000)
            }
        }
        .padding(22)
        .frame(width: 480)
    }
}
