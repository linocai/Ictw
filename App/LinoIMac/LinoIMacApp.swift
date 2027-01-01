import SwiftUI
import AppKit

/// 让 AppKit 跟随系统 appearance；原生面板、菜单与 SwiftUI 内容因此可同样
/// 呈现 light/dark 纸墨色板。
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = nil
    }
}

/// macOS 端入口。与 iOS `LinoIApp` 一致地在 `init()` 建同一套共享 Store
/// 并注入 environment；v2 Desk 配置为隐藏原生标题栏 + 窄窗可用约束。另注入
/// macOS-only 的 `MacCommandBus`，承接 `.commands` 菜单/⌘ 快捷键派发的
/// 「设置 / 新建作品 / 新建章节」意图。
@main
struct LinoIMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var notices: NoticeBus
    @StateObject private var session: AppSession
    @StateObject private var syncStore: ClientSyncStore
    @StateObject private var bookshelfStore: BookshelfStore
    @StateObject private var workspaceStore: WorkspaceStore
    @StateObject private var charactersStore: CharactersStore
    @StateObject private var chapterEditorStore: ChapterEditorStore
    @StateObject private var inspirationCreatorStore: InspirationCreatorStore
    @StateObject private var agentSettingsStore: AgentSettingsStore
    @StateObject private var commandBus = MacCommandBus()

    init() {
        let notices = NoticeBus()
        let session = AppSession(notices: notices)
        let syncStore = ClientSyncStore(notices: notices)
        _notices = StateObject(wrappedValue: notices)
        _session = StateObject(wrappedValue: session)
        _syncStore = StateObject(wrappedValue: syncStore)
        _bookshelfStore = StateObject(wrappedValue: BookshelfStore(session: session, sync: syncStore))
        _workspaceStore = StateObject(wrappedValue: WorkspaceStore(session: session, sync: syncStore))
        _charactersStore = StateObject(wrappedValue: CharactersStore(session: session, sync: syncStore))
        _chapterEditorStore = StateObject(wrappedValue: ChapterEditorStore(session: session, sync: syncStore))
        _inspirationCreatorStore = StateObject(wrappedValue: InspirationCreatorStore(session: session))
        _agentSettingsStore = StateObject(wrappedValue: AgentSettingsStore(session: session, sync: syncStore))
    }

    var body: some Scene {
        WindowGroup {
            V2MacDeskRoot()
                .environmentObject(notices)
                .environmentObject(session)
                .environmentObject(syncStore)
                .environmentObject(bookshelfStore)
                .environmentObject(workspaceStore)
                .environmentObject(charactersStore)
                .environmentObject(chapterEditorStore)
                .environmentObject(inspirationCreatorStore)
                .environmentObject(agentSettingsStore)
                .environmentObject(commandBus)
                .frame(minWidth: 600, minHeight: 640)
                .tint(V2DeskPalette.hex(0xA0713A))
                .task {
                    await session.bootstrap()
                    await bookshelfStore.load()
                }
        }
        .defaultSize(width: 1160, height: 708)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    commandBus.showSettings = true
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .newItem) {
                Button("新建作品") {
                    commandBus.showNewBook = true
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("新建章节") {
                    commandBus.showNewChapter = true
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(session.currentBook == nil)
            }
        }
    }
}
