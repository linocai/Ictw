import SwiftUI

struct V2IOSChapterRailView: View {
    let openSearch: () -> Void

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var inspiration: InspirationCreatorStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var sync: ClientSyncStore
    @State private var showingWorld = false
    @State private var showingCharacters = false
    @State private var showingBookSettings = false
    @State private var showingExport = false
    @State private var creatingChapter = false

    var body: some View {
        VStack(spacing: 0) {
            header
            HStack(spacing: 8) {
                railAccess("人物卡", symbol: "person.2", detail: "\(characters.characters.count)") { showingCharacters = true }
                railAccess("世界观", symbol: "globe.asia.australia") { showingWorld = true }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 14)
            Divider().padding(.horizontal, 18)
            HStack {
                Text("章节").font(.headline)
                Spacer()
                Button(action: openSearch) {
                    Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
                }
                .accessibilityLabel("搜索本书")
            }
            .padding(.horizontal, 18)
            if workspace.isLoading && workspace.chapters.isEmpty {
                Spacer()
                ProgressView()
                Spacer()
            } else if workspace.chapters.isEmpty {
                Spacer()
                ContentUnavailableView("还没有章节", systemImage: "list.bullet",
                                       description: Text("新建章节后开始创作。"))
                Spacer()
            } else {
                chapterList
            }
            railFooter
        }
        .v2IOSPage()
        .task(id: session.currentBook?.id) { await refresh() }
        .sheet(isPresented: $showingWorld) { V2IOSWorldEditorView() }
        .sheet(isPresented: $showingCharacters) { V2IOSCharactersView() }
        .sheet(isPresented: $showingBookSettings) {
            V2IOSBookSettingsView()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingExport) {
            V2IOSExportSheet(currentChapterID: workspace.chapters.first(where: { $0.id == recentChapterID })?.id)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
    }

    @AppStorage("ictw.ios.recentChapter", store: DebugRuntimeConfiguration.defaults)
    private var recentChapterID = ""

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                V2IOSBackButton(action: returnToShelf, label: "书架")
                Spacer()
                Button(action: createChapter) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 20))
                        .frame(width: 44, height: 44)
                }
                .disabled(creatingChapter || !sync.networkActionsAvailable)
                .accessibilityLabel("新建章节")
            }
            if let book = session.currentBook {
                HStack(spacing: 14) {
                    V2IOSBookCover(id: book.id, width: 62)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(book.title.v2IOSTrimmed.isEmpty ? "未命名书籍" : book.title)
                            .font(.title2.weight(.bold))
                            .accessibilityAddTraits(.isHeader)
                            .lineLimit(2)
                        Text("\(max(book.chapterCount, workspace.chapters.count)) 章 · \(workspace.chapters.count(where: { $0.status == "finalized" })) 章已定稿")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 14)
    }

    private var chapterList: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(workspace.chapters.sorted(by: { $0.index > $1.index })) { chapter in
                    Button {
                        guard editor.persistLocalDraftIfNeeded() else { return }
                        workspace.replaceCurrentDestination(with: chapter)
                    } label: {
                        HStack(spacing: 13) {
                            Text(chapter.index.formatted(.number.precision(.integerLength(2...))))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 24, alignment: .leading)
                            Text(chapter.title.v2IOSTrimmed.isEmpty ? "未命名章节" : chapter.title)
                                .font(.body.weight(chapter.id == recentChapterID ? .semibold : .regular))
                                .lineLimit(2)
                            Spacer(minLength: 5)
                            if chapter.status != "finalized" {
                                Image(systemName: "pencil").font(.subheadline)
                                    .foregroundStyle(V2IOSColors.blue)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 49, alignment: .leading)
                        .padding(.horizontal, 12)
                        .foregroundStyle(chapter.id == recentChapterID ? V2IOSColors.blue : Color.primary)
                        .background(chapter.id == recentChapterID ? V2IOSColors.blue.opacity(0.11) : .clear,
                                    in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(chapter.status == "finalized" ? "已定稿" : "创作中")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .refreshable { await refresh() }
    }

    private func railAccess(_ title: String, symbol: String, detail: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol).foregroundStyle(V2IOSColors.blue)
                Text(title).foregroundStyle(.primary)
                if let detail { Text(detail).foregroundStyle(.secondary).font(.caption) }
            }
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 45)
            .background(V2IOSColors.fill, in: RoundedRectangle(cornerRadius: 11))
        }
        .buttonStyle(.plain)
    }

    private var railFooter: some View {
        HStack {
            Button { showingExport = true } label: {
                Label("导出", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity, minHeight: 44)
            }
            Button { showingBookSettings = true } label: {
                Label("本书设置", systemImage: "gear").frame(maxWidth: .infinity, minHeight: 44)
            }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.primary)
        .v2IOSDock()
    }

    private func refresh() async {
        guard let bookID = session.currentBook?.id else { return }
        let contextID = session.bookContextID
        await workspace.refreshChapters(bookId: bookID)
        guard !Task.isCancelled, session.bookContextID == contextID, session.currentBook?.id == bookID else { return }
        await characters.load(bookId: bookID)
    }

    private func returnToShelf() {
        guard BookNavigation.prepare(editor: editor, workspace: workspace, characters: characters, inspiration: inspiration) else { return }
        session.closeBook()
    }

    private func createChapter() {
        guard !creatingChapter, sync.networkActionsAvailable, editor.persistLocalDraftIfNeeded() else { return }
        creatingChapter = true
        Task {
            defer { creatingChapter = false }
            await workspace.createChapter()
        }
    }
}
