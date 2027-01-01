import SwiftUI

struct V2IOSBookshelfView: View {
    let openSearch: () -> Void

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var bookshelf: BookshelfStore
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var inspiration: InspirationCreatorStore
    @EnvironmentObject private var sync: ClientSyncStore
    @AppStorage("ictw.ios.recentBook", store: DebugRuntimeConfiguration.defaults) private var recentBookID = ""
    @AppStorage("ictw.ios.recentChapter", store: DebugRuntimeConfiguration.defaults) private var recentChapterID = ""
    @AppStorage("ictw.ios.recentChapterTitle", store: DebugRuntimeConfiguration.defaults) private var recentChapterTitle = ""
    @AppStorage("ictw.ios.recentChapterIndex", store: DebugRuntimeConfiguration.defaults) private var recentChapterIndex = 0
    @AppStorage("ictw.ios.recentChapterFinalized", store: DebugRuntimeConfiguration.defaults) private var recentChapterFinalized = false
    @State private var showingNewBook = false
    @State private var showingSettings = false
    @State private var showingProjectPackage = false

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("书架").font(.largeTitle.weight(.bold)).accessibilityAddTraits(.isHeader)
                        Spacer()
                        V2IOSDeskButton("搜索全部书籍", symbol: "magnifyingglass", action: openSearch)
                    }
                    if bookshelf.isLoading && bookshelf.books.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 52)
                    } else if bookshelf.books.isEmpty {
                        ContentUnavailableView("还没有书籍", systemImage: "books.vertical",
                                               description: Text("新建书籍后开始创作。"))
                    } else {
                        if let recentBook {
                            Text("最近打开").font(.headline).padding(.top, 8)
                            featured(recentBook)
                        }
                        Text("全部书籍").font(.headline).padding(.top, 10)
                        ForEach(bookshelf.books) { book in
                            Button { open(book, resume: false) } label: { bookRow(book) }
                                .buttonStyle(.plain)
                        }
                    }
                }
                .padding(18)
            }
            .refreshable { await bookshelf.load() }
        }
        .v2IOSPage()
        .sheet(isPresented: $showingNewBook) {
            V2IOSNewBookSheet()
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(V2DeskMetric.sheetCornerRadius)
        }
        .sheet(isPresented: $showingSettings) {
            V2IOSSettingsView()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingProjectPackage) {
            V2IOSProjectPackageSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private var recentBook: Book? { bookshelf.books.first(where: { $0.id == recentBookID }) }

    private var topBar: some View {
        HStack(spacing: 9) {
            Text("ICTW").font(.headline.weight(.bold))
            Spacer()
            Menu {
                Button("应用设置", systemImage: "gear") { showingSettings = true }
                Button("备份与恢复", systemImage: "externaldrive") { showingProjectPackage = true }
            } label: {
                Image(systemName: "gearshape").font(.system(size: 20))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("设置与备份")
            V2IOSDeskButton("新建书籍", symbol: "plus", style: .primary,
                            disabled: !sync.networkActionsAvailable) { showingNewBook = true }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 5)
    }

    private func featured(_ book: Book) -> some View {
        HStack(spacing: 16) {
            V2IOSBookCover(id: book.id, width: 74)
            VStack(alignment: .leading, spacing: 6) {
                Text(displayTitle(book)).font(.title3.weight(.semibold)).lineLimit(2)
                if recentChapterIndex > 0 {
                    Text("第 \(recentChapterIndex) 章  \(recentChapterTitle)")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                V2IOSDeskButton(recentChapterFinalized ? "继续阅读" : "继续创作",
                                symbol: recentChapterFinalized ? "book" : "square.and.pencil", style: .primary) {
                    open(book, resume: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(V2IOSColors.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 15))
    }

    private func bookRow(_ book: Book) -> some View {
        HStack(spacing: 13) {
            V2IOSBookCover(id: book.id, width: 43)
            VStack(alignment: .leading, spacing: 5) {
                Text(displayTitle(book)).font(.body.weight(.semibold)).lineLimit(2)
                Text("\(book.chapterCount) 章 · \(book.characterCount) 位人物")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(V2IOSColors.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary, lineWidth: 1) }
        .contentShape(Rectangle())
    }

    private func displayTitle(_ book: Book) -> String {
        book.title.v2IOSTrimmed.isEmpty ? "未命名书籍" : book.title
    }

    private func open(_ book: Book, resume: Bool) {
        guard BookNavigation.prepare(editor: editor, workspace: workspace, characters: characters, inspiration: inspiration) else { return }
        let navigationID = workspace.chapterNavigationID
        session.currentBook = sync.overlayBook(book)
        let openedContext = session.bookContextID
        if recentBookID != book.id {
            recentBookID = book.id
            recentChapterID = ""
            recentChapterTitle = ""
            recentChapterIndex = 0
            recentChapterFinalized = false
        }
        let chapterID = recentChapterID.isEmpty ? V31ReadingStore().lastChapterID(bookID: book.id) : recentChapterID
        if resume, let chapter = sync.cache.chapters(bookID: book.id).first(where: { $0.id == chapterID }) {
            workspace.replaceCurrentDestination(with: chapter)
        }
        Task {
            guard session.bookContextID == openedContext else { return }
            await bookshelf.open(book)
            guard resume, let chapterID, session.bookContextID == openedContext,
                  workspace.chapterNavigationID == navigationID, workspace.chapterPath.isEmpty else { return }
            await workspace.refreshChapters(bookId: book.id)
            guard !Task.isCancelled, session.bookContextID == openedContext,
                  workspace.chapterNavigationID == navigationID, workspace.chapterPath.isEmpty else { return }
            if let chapter = workspace.chapters.first(where: { $0.id == chapterID }) {
                workspace.replaceCurrentDestination(with: chapter)
            }
        }
    }
}

private struct V2IOSNewBookSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var bookshelf: BookshelfStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var inspiration: InspirationCreatorStore
    @State private var title = ""
    @State private var world = ""
    @State private var creating = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Capsule().fill(Color.secondary.opacity(0.22)).frame(width: 38, height: 4).frame(maxWidth: .infinity)
            HStack {
                Text("新建书籍").font(.title3.weight(.semibold))
                Spacer()
                Button("取消") { dismiss() }.frame(minHeight: 44).buttonStyle(.plain).disabled(creating)
            }
            VStack(alignment: .leading, spacing: 8) {
                V2IOSSectionLabel(title: "书名")
                TextField("书名", text: $title)
                    .disabled(creating)
                    .textFieldStyle(.plain)
                    .padding(13)
                    .v2IOSPaper()
            }
            VStack(alignment: .leading, spacing: 8) {
                V2IOSSectionLabel(title: "世界观")
                TextEditor(text: $world)
                    .disabled(creating)
                    .font(V2DeskType.prose(15))
                    .frame(minHeight: 124)
                    .padding(8)
                    .v2IOSPaper()
                    .overlay(alignment: .topLeading) {
                        if world.isEmpty {
                            Text("可以稍后再写")
                                .font(V2DeskType.prose(15))
                                .foregroundStyle(Color.secondary)
                                .padding(.horizontal, 14).padding(.vertical, 15)
                                .allowsHitTesting(false)
                        }
                    }
            }
            V2IOSPrimaryButton(title: creating ? "正在创建" : "创建", disabled: creating) {
                guard editor.persistLocalDraftIfNeeded() else { return }
                let submittedTitle = title.v2IOSTrimmed.isEmpty ? "未命名书籍" : title.v2IOSTrimmed
                let submittedWorld = world
                creating = true
                Task {
                    // One request carries both fields, so an empty book title
                    // can no longer be overwritten by a follow-up PATCH, and a
                    // failed create keeps the sheet open with the input intact.
                    let created = await bookshelf.createBook(title: submittedTitle, world: submittedWorld)
                    defer { creating = false }
                    guard let created, session.currentBook?.id == created.id else { return }
                    guard BookNavigation.prepare(editor: editor, workspace: workspace, characters: characters, inspiration: inspiration) else { return }
                    await workspace.createChapter()
                    dismiss()
                }
            }
        }
        .padding(20)
        .v2IOSPage()
        .interactiveDismissDisabled(creating)
    }
}
