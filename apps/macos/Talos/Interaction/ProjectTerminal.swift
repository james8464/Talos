import SwiftUI

/// A user-owned PTY. Never share the agent's shell, history, input or output.
@MainActor
final class ProjectTerminal: ObservableObject, Identifiable {
    let id = UUID()
    let chatID: UUID
    let workspace: URL
    let sandbox: SandboxMode
    let network: Bool
    private let shell: TerminalSession
    private var command: Task<Void, Never>?
    private var closed = false
    private var starting = false
    private var interrupted = false
    var workspaceIsCurrent: Bool { shell.workspaceIsCurrent }
    @Published var input = ""
    @Published private(set) var output = ""
    @Published private(set) var running = false
    @Published private(set) var error: String?

    init(chatID: UUID, context: ToolContext) {
        self.chatID = chatID
        workspace = URL(fileURLWithPath: context.workspace, isDirectory: true)
        sandbox = context.sandbox
        network = context.network
        shell = TerminalSession(workspace: workspace, profile: ToolRunner(context: context).sandboxProfile())
    }

    func run() {
        let line = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !closed, !running, !line.isEmpty else { return }
        input = ""
        error = nil
        starting = true
        interrupted = false
        running = true
        append("% " + line + "\n")
        command = Task { [weak self] in
            guard let self else { return }
            defer {
                starting = false
                running = false
                command = nil
            }
            do {
                try Task.checkCancellation()
                try await shell.start()
                try Task.checkCancellation()
                starting = false
                // Ctrl-C during startup must cancel the pending command, not
                // interrupt the shell's readiness probe and run it later.
                guard !interrupted else {
                    append("[exit 130]\n")
                    return
                }
                let poll = Task {
                    var last = ""
                    while !Task.isCancelled {
                        try await Task.sleep(for: .milliseconds(250))
                        let partial = await self.shell.read()
                        guard !Task.isCancelled, !partial.isEmpty, partial != last else { continue }
                        last = partial
                        self.current = String(partial.suffix(32_768))
                    }
                }
                defer { poll.cancel(); current = "" }
                let result = try await shell.run(line, timeout: .infinity)
                guard !closed else { return }
                if !result.output.isEmpty { append(result.output + "\n") }
                if let code = result.exitCode {
                    append("[exit \(code)]\n")
                } else {
                    throw TerminalError.message(String(localized: "Shell exited. Reopen the terminal to start a new session."))
                }
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    @Published private(set) var current = ""

    private func append(_ text: String) {
        output = String((output + text).suffix(65_536))
    }

    func clear() { output = "" }

    func interrupt() {
        guard running, !closed else { return }
        if starting {
            interrupted = true
            return
        }
        Task {
            do { try await shell.interrupt() }
            catch { self.error = error.localizedDescription }
        }
    }

    func shutdown() {
        guard !closed else { return }
        closed = true
        command?.cancel()
        Task { await shell.close() }
    }
}

struct ProjectTerminalPanel: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var terminal: ProjectTerminal
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Project terminal", systemImage: "terminal").font(.headline)
                Text(terminal.workspace.path)
                    .lineLimit(1).truncationMode(.middle).help(terminal.workspace.path)
                Text(terminal.sandbox.title).foregroundStyle(.secondary)
                Spacer()
                if terminal.running {
                    Button("Interrupt") { terminal.interrupt() }
                }
                Button("Clear output") { terminal.clear() }
                    .keyboardShortcut("l", modifiers: .control)
                Button("Close terminal") { model.closeProjectTerminal() }
            }
            .font(.callout)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: terminal.output + terminal.current)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("end")
                    }
                }
                .onChange(of: terminal.output) { proxy.scrollTo("end") }
                .onChange(of: terminal.current) { proxy.scrollTo("end") }
                .frame(minHeight: 50, idealHeight: 130, maxHeight: 190)
                .padding(5)
                .background(Color(nsColor: .textBackgroundColor))
            }
            if let error = terminal.error { Text(error).foregroundStyle(.red).font(.caption) }
            HStack {
                TextField("Run a shell command…", text: $terminal.input)
                    .font(.system(.callout, design: .monospaced))
                    .focused($focused)
                    .onSubmit { model.runProjectCommand(terminal) }
                Button("Run") { model.runProjectCommand(terminal) }
                    .disabled(terminal.running || terminal.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text("Commands run directly in this folder. The model can’t see this terminal. Closing it ends the shell.")
                .foregroundStyle(.secondary).font(.caption)
        }
        .padding(10)
        .background(.bar)
        .onAppear { focused = true }
    }
}
