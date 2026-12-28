import SwiftUI
import AppKit

struct ProjectBrowserView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let draftForSession: (UUID) -> Binding<String>

    @State private var tree: [FileNode] = []
    @State private var selected: URL?
    @State private var loading = true
    @State private var refreshID = UUID()
    @State private var showNewFile = false
    @State private var sessionID: UUID?
    @State private var query = ""
    @State private var search = ProjectFileSearch()
    @State private var results: ProjectFileSearch.Results?
    @State private var highlighted: String?
    @State private var unavailable = false
    @FocusState private var searchFocused: Bool

    private var root: URL {
        model.projectURL
    }

    private var searching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var candidate: URL? {
        if searching { return highlighted.map { root.appendingPathComponent($0, isDirectory: false) } }
        return selected?.hasDirectoryPath == false ? selected : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(model.currentProject?.name ?? String(localized: "Project"), systemImage: "folder").font(.headline)
                Spacer()
                Button("Refresh") { refresh() }
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([root]) }
                Button("New File") { showNewFile = true }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            HSplitView {
                VStack(spacing: 0) {
                    searchField
                    Divider()
                    if searching { matches } else { outline }
                }
                .frame(minWidth: 280, idealWidth: 330)
                FilePreview(url: selected, root: root)
                    .id(refreshID)
                    .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if unavailable {
                    Text("File unavailable. Refresh the file list.").foregroundStyle(.secondary)
                } else if searching {
                    Text("↑↓ to navigate")
                    Text("Return to preview")
                }
                Spacer()
                Button("Add Path to Chat", action: insertPath)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(candidate == nil || sessionID == nil)
                    .help("Add the relative path to the current draft without attaching the file.")
            }
            .padding(12)
        }
        .sheet(isPresented: $showNewFile) {
            NewFileSheet(root: root) { url in
                query = ""
                refresh()
                selected = url
            }
        }
        .onAppear {
            sessionID = model.selectedID
            refresh()
            DispatchQueue.main.async { searchFocused = true }
        }
        .onChange(of: root) { dismiss() }
        .onChange(of: model.selectedID) { dismiss() }
        .onChange(of: selected) { _, url in
            if let url, !url.hasDirectoryPath {
                model.recentDocuments.record(url)
            }
        }
        .frame(minWidth: 820, minHeight: 540)
    }

    private var searchField: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Find files by name or path", text: Binding(get: { query }, set: setQuery))
                .accessibilityIdentifier("project-file-search")
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit { if searching { selected = candidate } }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
            if !query.isEmpty {
                Button {
                    setQuery("")
                    searchFocused = true
                } label: {
                    Label("Clear search", systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private var outline: some View {
        if loading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if tree.isEmpty {
            ContentUnavailableView("No Files", systemImage: "folder",
                                   description: Text("The project folder is empty."))
        } else {
            List(selection: $selected) {
                OutlineGroup(tree, children: \.children) { node in
                    Label(node.url.lastPathComponent,
                          systemImage: node.isDirectory ? "folder" : fileSymbol(node.url))
                        .tag(node.url)
                }
            }
            .listStyle(.inset)
        }
    }

    private var matches: some View {
        VStack(spacing: 0) {
            if let results {
                if results.paths.isEmpty {
                    ContentUnavailableView("No matching files", systemImage: "doc.text.magnifyingglass")
                } else {
                    ScrollViewReader { proxy in
                        List(results.paths, id: \.self, selection: $highlighted) { path in
                            let file = root.appendingPathComponent(path, isDirectory: false)
                            Button {
                                highlighted = path
                                selected = file
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Label(file.lastPathComponent, systemImage: fileSymbol(file))
                                    Text(verbatim: path).font(.caption).foregroundStyle(.secondary)
                                }
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .tag(path)
                        }
                        .listStyle(.inset)
                        .onChange(of: highlighted) {
                            if let highlighted { proxy.scrollTo(highlighted) }
                        }
                    }
                }
                if results.partial || results.hasMore {
                    Text(results.partial ? String(localized: "Only part of this project could be searched.")
                         : String(localized: "Showing the first 100 matches. Refine your search."))
                        .font(.caption).foregroundStyle(.secondary).padding(8)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: query) {
            let term = query
            let id = refreshID
            do {
                try await Task.sleep(for: .milliseconds(120))
                let found = try await search.results(in: root, matching: term)
                guard !Task.isCancelled, id == refreshID, term == query else { return }
                results = found
                highlighted = found.paths.first
            } catch {
                guard !Task.isCancelled, id == refreshID, term == query else { return }
                results = .init(paths: [], partial: true, hasMore: false)
            }
        }
        .id(refreshID)
    }

    private func setQuery(_ term: String) {
        guard term != query else { return }
        query = term
        results = nil
        selected = nil
        highlighted = nil
        unavailable = false
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard let paths = results?.paths, !paths.isEmpty else { return .ignored }
        highlighted = ResultSelection.move(highlighted, by: step, in: paths)
        selected = nil
        return .handled
    }

    private func insertPath() {
        guard let sessionID, model.selected?.id == sessionID, let candidate else { return }
        let draft = draftForSession(sessionID)
        guard let text = ProjectFileTree.insertingReference(to: candidate, in: root, draft: draft.wrappedValue) else {
            unavailable = true
            return
        }
        draft.wrappedValue = text
        dismiss()
    }

    private func refresh() {
        search = ProjectFileSearch()
        results = nil
        highlighted = nil
        unavailable = false
        loading = true
        let id = UUID()
        refreshID = id
        let root = self.root
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                ProjectFileTree.build(root: root)
            }.value
            guard id == refreshID, root == self.root else { return }
            tree = result
            loading = false
        }
    }

    private func fileSymbol(_ url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "tiff":
            return "photo"
        case "swift": return "swift"
        case "md", "txt", "rtf": return "doc.text"
        case "json", "yaml", "yml", "toml": return "curlybraces"
        case "html", "css", "js", "ts", "tsx", "jsx": return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }
}

private struct FilePreview: View {
    let url: URL?
    let root: URL
    @State private var preview: Preview?

    private enum Preview {
        case image(NSImage)
        case text(String)
        case unavailable
    }

    var body: some View {
        Group {
            if let url {
                if url.hasDirectoryPath {
                    folderPreview(url)
                } else {
                    filePreview(url)
                        .task(id: url) {
                            preview = nil
                            let workspace = root
                            let result = await Task.detached(priority: .userInitiated) {
                                Self.load(url, root: workspace)
                            }.value
                            if !Task.isCancelled { preview = result }
                        }
                }
            } else {
                ContentUnavailableView(
                    "Select a File",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("Choose a file to preview it.")
                )
            }
        }
    }

    private func folderPreview(_ url: URL) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text(url.lastPathComponent)
                .font(.title3.weight(.semibold))
            Text(ProjectFileTree.relativePath(of: url, in: root))
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            HStack {
                Button("Open in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    @ViewBuilder
    private func filePreview(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(url.lastPathComponent)
                        .font(.headline)
                    Text(ProjectFileTree.relativePath(of: url, in: root))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button("Open") { NSWorkspace.shared.open(url) }
                    .buttonStyle(.borderless)
                Button("Reveal") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .buttonStyle(.borderless)
            }
            .padding(12)

            Divider()

            switch preview {
            case .none:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .image(let image):
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 900)
                        .padding()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .text(let text):
                ScrollView {
                    Text(text)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .unavailable:
                ContentUnavailableView(
                    "Preview Unavailable",
                    systemImage: "doc",
                    description: Text("Open the file in its default app.")
                )
            }
        }
    }

    private nonisolated static func load(_ url: URL, root: URL) -> Preview {
        guard WorkspacePath.contains(url, in: root),
              let attributes = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              attributes.isRegularFile == true, let size = attributes.fileSize,
              size <= 10_000_000, let handle = try? FileHandle(forReadingFrom: url) else { return .unavailable }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: size + 1), bytes.count == size else { return .unavailable }
        if let image = NSImage(data: bytes) { return .image(image) }
        if bytes.count <= 500_000, let text = String(data: bytes, encoding: .utf8) { return .text(text) }
        return .unavailable
    }
}

private struct NewFileSheet: View {
    let root: URL
    var created: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = "Untitled"
    @State private var format = "md"
    @State private var content = "# Untitled\n\n"
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New File")
                .font(.title3.weight(.semibold))

            HStack(spacing: 8) {
                TextField("File name", text: $name)
                    .textFieldStyle(.roundedBorder)
                Picker("Format", selection: $format) {
                    ForEach(DocumentWriter.formats, id: \.self) { format in
                        Text(format.uppercased()).tag(format)
                    }
                }
                .labelsHidden()
                .frame(width: 100)
            }

            TextEditor(text: $content)
                .font(.system(size: 12, design: .monospaced))
                .frame(minHeight: 260)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                )

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Text("Saved in \(root.lastPathComponent)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Create") { create() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 620, height: 460)
        .onChange(of: format) { old, new in
            if content == template(old) { content = template(new) }
        }
    }

    private func template(_ format: String) -> String {
        switch format {
        case "html": return "<!doctype html>\n<html>\n<body>\n\n</body>\n</html>\n"
        case "csv": return "Column 1,Column 2\n"
        case "json": return "{}\n"
        case "txt", "rtf", "docx": return ""
        default: return "# Untitled\n\n"
        }
    }

    private func create() {
        do {
            let url = try DocumentWriter.create(name: name, format: format, content: content, in: root)
            created(url)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
