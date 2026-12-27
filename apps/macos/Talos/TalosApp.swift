import SwiftUI

@MainActor
final class WindowBridge {
    static let shared = WindowBridge()
    var openWindow: OpenWindowAction?
    var openSettings: OpenSettingsAction?

    func openMainWindow() {
        openWindow?(id: "secondary")
    }
}

struct RecentDocumentsCommands: Commands {
    @ObservedObject var store: RecentDocumentsStore
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Menu("Open Recent") {
                if store.items.isEmpty {
                    Text("No Recent Documents")
                } else {
                    ForEach(store.items.prefix(12)) { document in
                        Button(document.name) {
                            NSWorkspace.shared.open(document.url)
                            store.record(document.url)
                        }
                    }
                    Divider()
                }
                Button("Browse Recent Documents…") {
                    model.showRecentDocuments = true
                }
                Button("Clear Menu") {
                    store.clear()
                }
                .disabled(store.items.isEmpty)
            }
        }
    }
}

struct NewWindowCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New chat") { model.newSession() }
                .keyboardShortcut("n", modifiers: .command)
            Button("New Window") { WindowBridge.shared.openMainWindow() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Browse Project Files…") { model.showProjectBrowser = true }
                .keyboardShortcut("o", modifiers: [.command, .shift])
        }
    }
}

@MainActor
final class TalosAppDelegate: NSObject, NSApplicationDelegate {
    weak var mcp: MCPManager?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icon = Brand.bundledIcon { NSApp.applicationIconImage = icon }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await mcp?.stopAll()
            await LSPManager.shared.stopAll()
            await TerminalManager.shared.closeAll()
            await BackgroundCommands.shared.stopAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

}

@main
struct TalosApp: App {
    @NSApplicationDelegateAdaptor(TalosAppDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    @StateObject private var menuBar = MenuBarController()

    @ViewBuilder
    private var rootContent: some View {
        ContentView()
            .environmentObject(model)
            .environmentObject(model.settings)
            .environmentObject(model.usage)
            .environmentObject(model.recentDocuments)
            .preferredColorScheme(model.settings.appearance.colorScheme)
            .frame(minWidth: 900, minHeight: 600)
            .onAppear {
                delegate.mcp = model.mcp
                menuBar.configure(model: model, settings: model.settings)
                model.configureGestures()
            }
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            rootContent
        }
        .defaultSize(width: 1200, height: 780)
        .windowToolbarStyle(.unified)
        WindowGroup("Talos", id: "secondary") {
            rootContent
        }
        .defaultSize(width: 1200, height: 780)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Talos") {
                    var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
                    if let icon = Brand.icon { options[.applicationIcon] = icon }
                    NSApp.orderFrontStandardAboutPanel(options: options)
                }
            }
            NewWindowCommands(model: model)
            RecentDocumentsCommands(store: model.recentDocuments, model: model)
            CommandMenu("Chat") {
                Button("Quick Switch…") { model.showQuickSwitcher = true }
                    .keyboardShortcut("k", modifiers: .command)
                Button("Next chat") { model.selectAdjacentTask(1) }
                    .keyboardShortcut("]", modifiers: .command)
                Button("Previous chat") { model.selectAdjacentTask(-1) }
                    .keyboardShortcut("[", modifiers: .command)
                Button("Stop") { model.stop() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(!model.isStreaming)
                Button("Compact Conversation") { model.compactCurrentSession() }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                    .disabled(model.isStreaming || (model.selected?.messages.count ?? 0) < 4)
                Button("New Worktree…") { model.showWorktreeSheet = true }
                    .disabled(!model.gitStatus.isRepository)
                Button("Background Tasks…") { model.showBackgroundTasks = true }
                Button("Manage Worktrees…") { model.showWorktrees = true }
                Button("Review Changes…") { model.showGitPanel = true }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                Divider()
                Button("Retry Last Turn") { model.retryLastTurn() }
                    .disabled(model.isStreaming || model.selected?.messages.contains(where: { $0.role == .assistant }) != true)
                Button("Fork chat") {
                    if let id = model.selectedID { model.fork(id) }
                }
                Button("Archive chat") {
                    if let id = model.selectedID { model.archive(id) }
                }
                Button("Rename chat…") {
                    if let id = model.selectedID { model.beginRename(id) }
                }
                Button("Delete chat…", role: .destructive) {
                    if let id = model.selectedID { model.requestDelete(id) }
                }
            }
            CommandGroup(replacing: .help) {
                Button("Talos Help") { model.showHelp = true }
                    .keyboardShortcut("?", modifiers: .command)
            }
            CommandMenu("Model") {
                Button("Choose Model…") { model.showModelPicker = true }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                SettingsLink { Text("Model Settings…") }
            }
            CommandGroup(after: .sidebar) {
                Button(LocalizedStringKey(model.showInspector ? "Hide Inspector" : "Show Inspector")) {
                    model.showInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                Divider()
                Button(LocalizedStringKey(model.columnVisibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar")) {
                    model.columnVisibility = model.columnVisibility == .detailOnly ? .all : .detailOnly
                }
                .keyboardShortcut("s", modifiers: [.command, .control])
            }
        }
        Settings {
            SettingsView()
                .preferredColorScheme(model.settings.appearance.colorScheme)
                .environmentObject(model)
                .environmentObject(model.settings)
                .environmentObject(model.usage)
        }
    }

}
