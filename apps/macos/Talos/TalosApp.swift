import SwiftUI

private struct SidebarNavigationKey: FocusedValueKey {
    typealias Value = SidebarNavigation
}

extension FocusedValues {
    var sidebarNavigation: SidebarNavigation? {
        get { self[SidebarNavigationKey.self] }
        set { self[SidebarNavigationKey.self] = newValue }
    }
}

private struct ChatNavigationMenu: View {
    @FocusedValue(\.sidebarNavigation) private var navigation
    let model: AppModel

    var body: some View {
        Menu("Go to Chat") {
            if let navigation, !navigation.visible.isEmpty {
                Button("Next Chat in Sidebar") {
                    model.selectedID = navigation.adjacent(to: model.selectedID, forward: true)
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button("Previous Chat in Sidebar") {
                    model.selectedID = navigation.adjacent(to: model.selectedID, forward: false)
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Section("Sidebar Chats") {
                    shortcuts(Array(navigation.visible.prefix(9)), modifiers: .command)
                }
            }
            if let navigation, !navigation.recent.isEmpty {
                Section("Recent Chats") {
                    shortcuts(navigation.recent, modifiers: [.command, .option])
                }
            }
        }
        .disabled(navigation?.visible.isEmpty != false && navigation?.recent.isEmpty != false)
    }

    private func shortcuts(_ chats: [SidebarNavigation.Chat], modifiers: EventModifiers) -> some View {
        ForEach(Array(chats.enumerated()), id: \.element.id) { index, chat in
            Button { model.selectedID = chat.id } label: {
                Text(verbatim: String(chat.title.prefix(80)))
            }
            .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: modifiers)
        }
    }
}

private struct TranscriptZoomMenu: View {
    @ObservedObject var settings: SettingsStore

    var body: some View {
        Button("Increase Transcript Text Size") {
            settings.transcriptFontSize = min(20, settings.transcriptFontSize + 1)
        }
        .keyboardShortcut("+", modifiers: .command)
        .disabled(settings.transcriptFontSize >= 20)
        Button("Decrease Transcript Text Size") {
            settings.transcriptFontSize = max(12, settings.transcriptFontSize - 1)
        }
        .keyboardShortcut("-", modifiers: .command)
        .disabled(settings.transcriptFontSize <= 12)
        Button("Reset Transcript Text Size") { settings.transcriptFontSize = 14 }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(settings.transcriptFontSize == 14)
    }
}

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
            Button("Open Folder…") { model.chooseProject() }
                .keyboardShortcut("o", modifiers: .command)
            Button("Search Project Files…") { model.showProjectBrowser = true }
                .keyboardShortcut("p", modifiers: .command)
            Button("Insert Saved Browser Text…") { model.showBrowserText = true }
                .disabled(model.selectedID == nil || model.sideChat != nil)
            Button("Browse Project Files…") { model.showProjectBrowser = true }
                .keyboardShortcut("o", modifiers: [.command, .shift])
        }
    }
}

@MainActor
final class TalosAppDelegate: NSObject, NSApplicationDelegate {
    weak var mcp: MCPManager?
    weak var model: AppModel?

    func applicationDidFinishLaunching(_: Notification) {
        if let icon = Brand.bundledIcon { NSApp.applicationIconImage = icon }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            model?.closeProjectTerminal()
            model?.closeSideChat()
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
                delegate.model = model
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
            TranscriptFindCommands()
            RecentDocumentsCommands(store: model.recentDocuments, model: model)
            CommandMenu("Chat") {
                Button("Quick Switch…") { model.showQuickSwitcher = true }
                    .keyboardShortcut("k", modifiers: .command)
                Button("Command Palette…") { model.showQuickSwitcher = true }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Side Chat…") { model.openSideChat() }
                    .keyboardShortcut("s", modifiers: [.command, .option])
                    .disabled(model.selectedID == nil)
                Button("Next chat") { model.selectAdjacentTask(1) }
                    .keyboardShortcut("]", modifiers: .command)
                Button("Previous chat") { model.selectAdjacentTask(-1) }
                    .keyboardShortcut("[", modifiers: .command)
                ChatNavigationMenu(model: model)
                Button("Next chat needing attention") { model.selectNextAttention() }
                    .keyboardShortcut("a", modifiers: [.command, .option])
                    .disabled(model.nextAttentionID == nil)
                Button(LocalizedStringKey(model.selected?.isUnread == true ? "Mark chat as read" : "Mark chat as unread")) {
                    if let session = model.selected { model.setUnread(!session.isUnread, for: session.id) }
                }
                .keyboardShortcut("u", modifiers: [.command, .shift])
                .disabled(model.selected?.archived != false)
                Button("Clear all unread indicators") { model.clearUnread() }
                    .keyboardShortcut(.escape, modifiers: .shift)
                    .disabled(!model.hasUnread)
                Divider()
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
                Button("Copy Working Directory") {
                    let path = model.selected?.projectPath ?? ""
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path.isEmpty ? model.projectURL.path : path, forType: .string)
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                Button("Review Changes…") { model.showGitPanel = true }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                Divider()
                Button("Retry Last Turn") { model.retryLastTurn() }
                    .disabled(model.isStreaming || model.selected?.latestRetryableReply == nil)
                Button("Fork chat") {
                    if let id = model.selectedID { model.fork(id) }
                }
                Button(LocalizedStringKey(model.selected?.isPinned == true ? "Unpin chat" : "Pin chat")) {
                    if let id = model.selectedID { model.togglePin(id) }
                }
                .keyboardShortcut("p", modifiers: [.command, .option])
                .disabled(model.selected?.archived != false)
                Button("Archive chat") {
                    if let id = model.selectedID { model.archive(id) }
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(model.selected.map { $0.archived || model.busy($0.id) } ?? true)
                Button("Rename chat…") {
                    if let id = model.selectedID { model.beginRename(id) }
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(model.selectedID == nil)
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
                Button("Reasoning…") { model.showReasoningPicker = true }
                    .keyboardShortcut("m", modifiers: [.control, .shift])
                    .disabled(model.modelCapabilities.reasoningOptions.isEmpty)
                SettingsLink { Text("Model Settings…") }
            }
            CommandGroup(after: .sidebar) {
                Button(LocalizedStringKey(model.projectTerminal == nil ? "Project terminal" : "Close terminal")) {
                    model.toggleProjectTerminal()
                }
                .keyboardShortcut("`", modifiers: .control)
                .disabled(model.projectTerminal == nil && !model.canOpenProjectTerminal)
                Button(LocalizedStringKey(model.showInspector ? "Hide Inspector" : "Show Inspector")) {
                    model.showInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                Divider()
                Button(LocalizedStringKey(model.columnVisibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar")) {
                    model.columnVisibility = model.columnVisibility == .detailOnly ? .all : .detailOnly
                }
                .keyboardShortcut("s", modifiers: [.command, .control])
                Divider()
                TranscriptZoomMenu(settings: model.settings)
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
