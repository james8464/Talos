import SwiftUI
import AppKit

struct ProjectSidebar: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @ObservedObject var projects: ProjectStore
    @State private var renameProject: Project?
    @State private var projectName = ""

    private var matchingChats: [Session] {
        let query = model.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchingPaths = Set(projects.projects.lazy.filter {
            !query.isEmpty && $0.name.localizedCaseInsensitiveContains(query)
        }.map(\.path))
        return model.sessions.filter { session in
            guard !session.archived else { return false }
            return query.isEmpty || session.title.localizedCaseInsensitiveContains(query)
                || session.preview.localizedCaseInsensitiveContains(query)
                || matchingPaths.contains(session.projectPath)
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        let chats = matchingChats
        let grouped = Dictionary(grouping: chats.filter { !$0.isPinned }, by: \.projectPath)
        let projectPaths = Set(projects.projects.map(\.path))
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
                let pinned = chats.filter(\.isPinned)
                if !pinned.isEmpty {
                    Section("Pinned") {
                        ForEach(pinned) { session in
                            ChatSidebarRow(session: session, showsProject: true)
                                .tag(session.id)
                        }
                    }
                }
                Section {
                    ForEach(projects.projects) { project in
                        let chats = grouped[project.path] ?? []
                        if model.search.isEmpty || !chats.isEmpty || project.name.localizedCaseInsensitiveContains(model.search) {
                            ProjectChatGroup(project: project, chats: chats) {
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

                let other = chats.filter { session in
                    !session.isPinned && !projectPaths.contains(session.projectPath)
                }
                if !other.isEmpty {
                    Section("Other chats") {
                        ForEach(other) { session in
                            ChatSidebarRow(session: session, showsProject: true).tag(session.id)
                        }
                    }
                }
                if model.showArchived {
                    let archived = model.sessions.filter { session in
                        session.archived && (model.search.isEmpty || session.title.localizedCaseInsensitiveContains(model.search))
                    }.sorted { $0.updatedAt > $1.updatedAt }
                    if !archived.isEmpty {
                        Section("Archived") {
                            ForEach(archived) { session in
                                ChatSidebarRow(session: session, showsProject: true).tag(session.id)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $model.search, placement: .sidebar, prompt: "Search chats")
            .overlay {
                if !model.search.isEmpty && chats.isEmpty && !model.showArchived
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
    @AppStorage("sidebarExpandedProjects") private var expandedJSON = ""
    @State private var showsAll = false
    let project: Project
    let chats: [Session]
    let rename: () -> Void

    private var expandedPaths: Set<String> {
        if expandedJSON.isEmpty { return Set([model.currentProject?.path ?? project.path]) }
        return (try? JSONDecoder().decode(Set<String>.self, from: Data(expandedJSON.utf8))) ?? []
    }

    private var expanded: Binding<Bool> {
        Binding(get: {
            expandedPaths.contains(project.path) || !model.search.isEmpty
        }, set: { value in
            var paths = expandedPaths
            if value { paths.insert(project.path) } else { paths.remove(project.path) }
            if let data = try? JSONEncoder().encode(paths), let json = String(data: data, encoding: .utf8) {
                expandedJSON = json
            }
        })
    }

    var body: some View {
        Group {
            HStack(spacing: 7) {
                if model.search.isEmpty {
                    Button {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) {
                            expanded.wrappedValue.toggle()
                        }
                    } label: {
                        Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .frame(width: 16, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(expanded.wrappedValue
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
            if expanded.wrappedValue {
                if chats.isEmpty {
                    Button("Start a chat") { model.newChat(in: project) }
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .buttonStyle(.plain)
                        .padding(.vertical, 3)
                        .padding(.leading, 23)
                } else {
                    ForEach(showsAll || !model.search.isEmpty ? chats : Array(chats.prefix(5))) { session in
                        ChatSidebarRow(session: session).padding(.leading, 23).tag(session.id)
                    }
                    if chats.count > 5 && model.search.isEmpty {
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
            if model.selected?.projectPath == project.path { expanded.wrappedValue = true }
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
                Text(session.title).lineLimit(1)
                Spacer(minLength: 0)
                if model.isRunning(session.id) {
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
