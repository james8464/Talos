import SwiftUI
import AppKit

struct ProjectSidebar: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @ObservedObject var projects: ProjectStore
    @State private var renameProject: Project?
    @State private var projectName = ""
    @AppStorage("sidebarExpandedProjects") private var expandedJSON = ""
    @State private var showingAll: Set<String> = []

    private var expandedPaths: Set<String> {
        if expandedJSON.isEmpty {
            if let current = model.currentProject { return [current.path] }
            return Set(projects.projects.map(\.path))
        }
        return (try? JSONDecoder().decode(Set<String>.self, from: Data(expandedJSON.utf8))) ?? []
    }

    private func expansion(for path: String, in expanded: Set<String>) -> Binding<Bool> {
        Binding(get: { expanded.contains(path) || !model.search.isEmpty }, set: { value in
            var paths = expandedPaths
            if value { paths.insert(path) } else { paths.remove(path) }
            if let data = try? JSONEncoder().encode(paths) {
                expandedJSON = String(decoding: data, as: UTF8.self)
            }
        })
    }

    var body: some View {
        let expanded = expandedPaths
        let rows = SidebarChats(sessions: model.sessions, projects: projects.projects, search: model.search,
                                showArchived: model.showArchived, expanded: expanded, showingAll: showingAll)
        VStack(spacing: 0) {
            HStack {
                Button { model.search = ""; model.newSession() } label: {
                    Label("New chat", systemImage: "square.and.pencil")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.body.weight(.medium))
                .help("New chat (⌘N)")
                Menu {
                    Toggle("Show previews", isOn: $settings.sidebarShowPreviews)
                    Toggle("Show message counts", isOn: $settings.sidebarShowCounts)
                    Toggle("Show archived chats", isOn: $model.showArchived)
                    Divider()
                    Button("Next chat needing attention") { model.selectNextAttention() }
                        .disabled(model.nextAttentionID == nil)
                    Button("Clear all unread indicators") { model.clearUnread() }
                        .disabled(!model.hasUnread)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Sidebar options")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            List(selection: Binding(get: { model.selectedID }, set: { id in
                guard let id, id != model.selectedID else { return }
                DispatchQueue.main.async { model.selectedID = id }
            })) {
                if !rows.pinned.isEmpty {
                    Section("Pinned") {
                        ForEach(rows.pinned) { session in
                            ChatSidebarRow(session: session, showsProject: true)
                                .tag(session.id)
                        }
                    }
                }
                Section {
                    ForEach(projects.projects) { project in
                        let chats = rows.grouped[project.path] ?? []
                        if model.search.isEmpty || !chats.isEmpty || project.name.localizedCaseInsensitiveContains(model.search) {
                            ProjectChatGroup(expanded: expansion(for: project.path, in: expanded),
                                             showingAll: $showingAll, project: project, chats: chats) {
                                projectName = project.name
                                renameProject = project
                            }
                        }
                    }
                    Button { model.chooseProject() } label: {
                        Label("Add project…", systemImage: "plus")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 4)
                } header: {
                    Text("Projects")
                }

                if !rows.other.isEmpty {
                    Section("Other chats") {
                        ForEach(rows.other) { session in
                            ChatSidebarRow(session: session, showsProject: true).tag(session.id)
                        }
                    }
                }
                if !rows.archived.isEmpty {
                    Section("Archived") {
                        ForEach(rows.archived) { session in
                            ChatSidebarRow(session: session, showsProject: true).tag(session.id)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $model.search, placement: .sidebar, prompt: "Search chats")
            .overlay {
                if !model.search.isEmpty && rows.navigation.visible.isEmpty
                    && !projects.projects.contains(where: { $0.name.localizedCaseInsensitiveContains(model.search) }) {
                    ContentUnavailableView.search(text: model.search)
                        .allowsHitTesting(false)
                }
            }

            HStack {
                Button { model.openSettings() } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                Spacer()
            }
            .font(.caption)
            .padding(14)
        }
        .focusedSceneValue(\.sidebarNavigation, rows.navigation)
        .navigationTitle("Talos")
        .alert("Rename project", isPresented: Binding(
            get: { renameProject != nil }, set: { if !$0 { renameProject = nil } }
        )) {
            TextField("Project name", text: $projectName)
            Button("Save") {
                if let project = renameProject { model.renameProject(project, to: projectName) }
                renameProject = nil
            }
            .disabled(projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { renameProject = nil }
        }
    }
}

private struct ProjectChatGroup: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var expanded: Bool
    @Binding var showingAll: Set<String>
    let project: Project
    let chats: [Session]
    let rename: () -> Void

    private var showsAll: Bool {
        get { showingAll.contains(project.path) }
        nonmutating set {
            if newValue { showingAll.insert(project.path) } else { showingAll.remove(project.path) }
        }
    }

    var body: some View {
        Group {
            HStack(spacing: 7) {
                if model.search.isEmpty {
                    Button {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) {
                            expanded.toggle()
                        }
                    } label: {
                        Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .frame(width: 16, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(expanded
                        ? Text("Collapse chats in \(project.name)")
                        : Text("Expand chats in \(project.name)"))
                }
                Button { model.openProject(project) } label: {
                    Label(project.name, systemImage: "folder")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(project.path)
                if !expanded, chats.contains(where: \.needsAttention) {
                    AttentionIndicator(awaitingUser: chats.contains(where: \.awaitingUser))
                }
                Button { model.newChat(in: project) } label: {
                    Image(systemName: "plus").font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(Text("New chat in \(project.name)"))
                .accessibilityLabel("New chat in \(project.name)")
            }
            .padding(.vertical, 3)
            .accessibilityElement(children: .contain)
            .contextMenu {
                Button("New chat") { model.newChat(in: project) }
                Button("Rename project…", action: rename)
                Button("Browse Files…") { model.openProject(project); model.showProjectBrowser = true }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.path)])
                }
            }
            if expanded {
                if chats.isEmpty {
                    Button("Start a chat") { model.newChat(in: project) }
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .buttonStyle(.plain)
                        .padding(.vertical, 3)
                        .padding(.leading, 23)
                } else {
                    ForEach(showsAll || !model.search.isEmpty ? chats : Array(chats.prefix(SidebarChats.previewLimit))) { session in
                        ChatSidebarRow(session: session).padding(.leading, 23).tag(session.id)
                    }
                    if chats.count > SidebarChats.previewLimit && model.search.isEmpty {
                        Button(LocalizedStringKey(showsAll ? "Show fewer" : "Show more")) {
                            withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) { showsAll.toggle() }
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .padding(.leading, 23)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onChange(of: model.selectedID) {
            guard let index = chats.firstIndex(where: { $0.id == model.selectedID }) else { return }
            expanded = true
            if index >= SidebarChats.previewLimit { showsAll = true }
        }
    }
}

private struct AttentionIndicator: View {
    let awaitingUser: Bool

    var body: some View {
        if awaitingUser {
            Image(systemName: "exclamationmark.bubble.fill")
                .foregroundStyle(.orange)
                .accessibilityLabel("Needs attention")
                .help("Needs attention")
        } else {
            Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                .accessibilityLabel("Unread")
                .help("Unread")
        }
    }
}

private struct ChatSidebarRow: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    let session: Session
    var showsProject = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(session.title).lineLimit(1).bold(session.isUnread)
                Spacer(minLength: 0)
                if session.needsAttention {
                    AttentionIndicator(awaitingUser: session.awaitingUser)
                }
                if model.isRunning(session.id) && !session.awaitingUser {
                    ProgressView().controlSize(.mini).accessibilityLabel("Running")
                } else if session.isPinned {
                    Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(.tertiary)
                }
                if settings.sidebarShowCounts && !session.messages.isEmpty {
                    Text(session.messages.count, format: .number)
                        .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                }
            }
            if showsProject {
                Text(model.projects.projects.first(where: { $0.path == session.projectPath })?.name
                     ?? URL(fileURLWithPath: session.projectPath).lastPathComponent)
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            if settings.sidebarShowPreviews && !session.messages.isEmpty {
                Text(session.preview).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .font(.callout)
        .padding(.vertical, 4)
        .opacity(session.archived ? 0.65 : 1)
        .accessibilityElement(children: .combine)
        .help(session.updatedAt.formatted(date: .abbreviated, time: .shortened))
        .contextMenu {
            if !session.archived {
                Button(LocalizedStringKey(session.isUnread ? "Mark chat as read" : "Mark chat as unread")) {
                    model.setUnread(!session.isUnread, for: session.id)
                }
            }
            Button(LocalizedStringKey(session.isPinned ? "Unpin chat" : "Pin chat")) { model.togglePin(session.id) }
            Button("Rename…") { model.beginRename(session.id) }
            Menu("Move to project") {
                ForEach(model.projects.projects) { project in
                    Button(project.name) { model.moveChat(session.id, to: project) }
                        .disabled(session.projectPath == project.path)
                }
            }
            .disabled(model.busy(session.id))
            Button("Fork") { model.fork(session.id) }
            Button(LocalizedStringKey(session.archived ? "Unarchive" : "Archive")) {
                if session.archived { model.unarchive(session.id) } else { model.archive(session.id) }
            }
            .disabled(model.busy(session.id))
            Divider()
            Button("Delete", role: .destructive) { model.requestDelete(session.id) }
                .disabled(model.busy(session.id))
        }
    }
}
