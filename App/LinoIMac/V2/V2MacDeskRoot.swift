import SwiftUI
import AppKit

struct V2MacDeskRoot: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var notices: NoticeBus
    @EnvironmentObject private var sync: ClientSyncStore
    @EnvironmentObject private var bookshelf: BookshelfStore
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var agents: AgentSettingsStore
    @EnvironmentObject private var inspiration: InspirationCreatorStore
    @StateObject private var reading = V31ReadingStore()
    @AppStorage("ICTW.mac.recentBook", store: DebugRuntimeConfiguration.defaults) private var recentBookID = ""
    @State private var searchDestination: V2MacSearchHit?
    @State private var searchOpenID: UUID?

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                if session.token.isEmpty {
                    V2MacConnectionScreen()
                } else if session.currentBook == nil {
                    V2MacBookshelf(open: openBook, openSearchHit: openSearchHit, recentBookID: recentBookID)
                } else {
                    V2MacWorkspaceDesk(searchDestination: $searchDestination, openSearchHit: openSearchHit)
                        .id(session.currentBook?.id)
                }
            }
            V2MacDeskToast()
                .padding(.bottom, 18)
        }
        .frame(idealWidth: 1160, maxWidth: .infinity, idealHeight: 708, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)
        .environmentObject(reading)
        .tint(V2MacStyle.blue)
        .background(V2MacStyle.paper)
        .onChange(of: session.currentBook?.id, initial: true) { _, id in
            if let id { recentBookID = id }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await flushPendingAndRefresh() }
        }
    }

    private func openBook(_ book: Book) {
        searchOpenID = nil
        searchDestination = nil
        guard BookNavigation.prepare(editor: editor, workspace: workspace, characters: characters, inspiration: inspiration) else { return }
        Task { await bookshelf.open(book) }
    }

    private func openSearchHit(_ hit: V2MacSearchHit) {
        searchOpenID = hit.id
        if session.currentBook?.id == hit.result.bookId {
            searchDestination = hit
            return
        }
        let previousContext = session.bookContextID
        let editorContext = editor.editingSessionID
        Task {
            do {
                let book: Book = try await session.api.request("/books/\(hit.result.bookId)")
                guard !Task.isCancelled, searchOpenID == hit.id, session.bookContextID == previousContext,
                      editor.editingSessionID == editorContext,
                      book.id == hit.result.bookId,
                      BookNavigation.prepare(editor: editor, workspace: workspace, characters: characters, inspiration: inspiration) else { return }
                bookshelf.upsert(book)
                searchDestination = hit
                session.currentBook = sync.overlayBook(book)
            } catch {
                guard searchOpenID == hit.id, session.bookContextID == previousContext else { return }
                notices.publish(error)
            }
        }
    }

    private func flushPendingAndRefresh() async {
        let applied = await sync.flush(using: session.api)
        await V2DeskConflictRefresh.run(
            applied, session: session, bookshelf: bookshelf,
            workspace: workspace, editor: editor,
            characters: characters, agents: agents
        )
    }
}

private struct V2MacSyncStatusButton: View {
    @EnvironmentObject private var sync: ClientSyncStore
    let openCenter: () -> Void

    var body: some View {
        if let state {
            Button(action: openCenter) { V2DeskSyncPill(state: state, compact: true) }
                .buttonStyle(.plain)
                .help("查看同步与冲突")
        } else if sync.hasRetainedChapterDrafts {
            Button(action: openCenter) {
                Label("本机保留稿", systemImage: "doc.on.clipboard")
                    .font(V2DeskType.control(10.5))
            }
            .buttonStyle(.plain)
            .help("原章已删除，查看并复制本机保留稿")
        }
    }

    private var state: V2DeskSyncPill.State? {
        if sync.hasPersistentSyncFailure { return .persistenceFailed }
        if !sync.conflicts.isEmpty { return .conflict(sync.conflicts.count) }
        if sync.failedMutationCount > 0 { return .failed(sync.failedMutationCount) }
        if !sync.isOnline { return .offline }
        if sync.isFlushing { return .refreshing }
        if sync.pendingCount > 0 { return .pending(sync.pendingCount) }
        return nil
    }
}

private struct V2MacSyncCenter: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var sync: ClientSyncStore
    @EnvironmentObject private var bookshelf: BookshelfStore
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var agents: AgentSettingsStore
    @EnvironmentObject private var notices: NoticeBus
    @State private var serverDecision: ContentConflict?
    @State private var localDecision: ContentConflict?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        V2MacSheetFrame(title: "同步与冲突", width: 700) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    V2DeskSyncPill(state: state)
                    Spacer()
                    if sync.isOnline, sync.automaticallyFlushableMutationCount > 0 {
                        Button(sync.isFlushing ? "正在同步" : "立即尝试同步") { Task { await flushPendingAndRefresh() } }
                            .buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
                            .disabled(sync.isFlushing)
                    }
                }
                if !sync.isOnline { V2DeskOfflineExplanation() }
                if let failure = sync.persistenceFailure {
                    Text(failure)
                        .font(V2DeskType.control(12, weight: .medium))
                        .foregroundStyle(V2DeskPalette.color(.danger, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if sync.automaticallyFlushableMutationCount > 0, !sync.hasPersistentSyncFailure {
                    Text("\(sync.automaticallyFlushableMutationCount) 项本机修改会在恢复连接后按原始编辑基线安全提交。")
                        .font(V2DeskType.control(12)).foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                }
                if sync.hasRetainedChapterDrafts {
                    V2RetainedChapterDrafts()
                }
                if !sync.failedMutations.isEmpty {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("需要处理的同步")
                            .font(V2DeskType.control(13, weight: .medium))
                        ForEach(sync.failedMutations) { mutation in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(sync.resourceLabel(for: mutation))
                                    .font(V2DeskType.control(12, weight: .medium))
                                Text(mutation.failure?.message ?? "服务器未接受这项本机修改。")
                                    .font(V2DeskType.control(11.5))
                                    .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                                    .fixedSize(horizontal: false, vertical: true)
                                if mutation.failure?.kind == .authentication {
                                    Text("请先在设置中修正连接或 Token。")
                                        .font(V2DeskType.control(11.5))
                                        .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                                }
                                Button("重试同步") {
                                    guard sync.retry(mutation) else { return }
                                    Task { await flushPendingAndRefresh() }
                                }
                                .buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
                                .disabled(sync.isFlushing || !sync.isOnline)
                            }
                            .padding(10)
                            .background(V2DeskPalette.color(.taskWarning, scheme: colorScheme), in: RoundedRectangle(cornerRadius: 7))
                        }
                    }
                }
                if sync.conflicts.isEmpty {
                    Spacer()
                    Text("没有需要决定的冲突。")
                        .font(V2DeskType.prose(16)).foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
                        .frame(maxWidth: .infinity)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(sync.conflicts) { conflict in
                                V2MacConflictCard(
                                    conflict: conflict,
                                    useServer: { serverDecision = conflict },
                                    keepLocal: { localDecision = conflict },
                                    queueMerge: { refreshAfterSubmit(conflict) }
                                )
                            }
                        }
                    }
                }
            }
            .padding(22)
            .frame(minHeight: 430)
        }
        .confirmationDialog("采用服务器版本？", isPresented: Binding(get: { serverDecision != nil }, set: { if !$0 { serverDecision = nil } })) {
            Button("采用服务器版本", role: .destructive) {
                if let conflict = serverDecision {
                    guard sync.keepServer(conflict) else {
                        notices.publish("版本已变化或本机保存失败，请重新比较后重试。", critical: true)
                        serverDecision = nil
                        return
                    }
                    editor.applyServerConflictDecision(conflict)
                    refreshFromServer(conflict)
                }
                serverDecision = nil
            }
            Button("取消", role: .cancel) { serverDecision = nil }
        } message: { Text("本机未同步的这项修改会被移除，服务器版本会成为新的基线。") }
        .confirmationDialog(localDecision?.serverChapterIsFinalized == true ? "用本机稿重新编辑已定稿章节？" : "保留本机版本并重新提交？", isPresented: Binding(get: { localDecision != nil }, set: { if !$0 { localDecision = nil } })) {
            Button(localDecision?.serverChapterIsFinalized == true ? "改回草稿并提交本机版本" : "保留本机并重新提交", role: localDecision?.serverChapterIsFinalized == true ? .destructive : nil) {
                if let conflict = localDecision {
                    guard sync.keepLocal(conflict) else {
                        notices.publish("本机未能安全保存待同步内容，请保留当前页面后重试。", critical: true)
                        localDecision = nil
                        return
                    }
                    refreshAfterSubmit(conflict)
                }
                localDecision = nil
            }
            Button("取消", role: .cancel) { localDecision = nil }
        } message: {
            Text(localDecision?.serverChapterIsFinalized == true
                 ? "本机修改会替换对应的定稿内容，章节将恢复为草稿，后续章节的背景可能需要刷新。"
                 : "将按刚才比较的服务器版本重新提交。若服务器再次更新，需要重新比较。")
        }
    }

    private var state: V2DeskSyncPill.State {
        if sync.hasPersistentSyncFailure { return .persistenceFailed }
        if !sync.conflicts.isEmpty { return .conflict(sync.conflicts.count) }
        if sync.failedMutationCount > 0 { return .failed(sync.failedMutationCount) }
        if !sync.isOnline { return .offline }
        if sync.isFlushing { return .refreshing }
        if sync.pendingCount > 0 { return .pending(sync.pendingCount) }
        return .synced
    }

    private func flushPendingAndRefresh() async {
        let applied = await sync.flush(using: session.api)
        await V2DeskConflictRefresh.run(
            applied, session: session, bookshelf: bookshelf,
            workspace: workspace, editor: editor,
            characters: characters, agents: agents
        )
    }

    private func refreshAfterSubmit(_ conflict: ContentConflict) {
        Task {
            await sync.flush(using: session.api)
            await refresh(conflict)
        }
    }

    private func refreshFromServer(_ conflict: ContentConflict) {
        Task { await refresh(conflict) }
    }

    private func refresh(_ conflict: ContentConflict) async {
        await V2DeskConflictRefresh.run(
            conflict,
            session: session,
            bookshelf: bookshelf,
            workspace: workspace,
            editor: editor,
            characters: characters,
            agents: agents
        )
    }
}

private struct V2MacConflictCard: View {
    let conflict: ContentConflict
    let useServer: () -> Void
    let keepLocal: () -> Void
    let queueMerge: () -> Void
    @State private var selection = "本机"
    @EnvironmentObject private var sync: ClientSyncStore
    @EnvironmentObject private var notices: NoticeBus
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            V2DeskConflictDecisionCard(
                title: "\(sync.resourceLabel(for: conflict))已在另一设备更新",
                detail: conflict.comparisonExplanation,
                useServer: useServer,
                keepLocal: keepLocal,
                requiresSecretReentry: conflict.requiresSecretReentry
            )
            V31LocalDraftCopyButton(conflict: conflict)
            if sync.automaticMergeCandidate(for: conflict) != nil {
                Button("合并不重叠的修改") {
                    guard sync.queueAutomaticMerge(for: conflict) else {
                        notices.publish("本机未能安全保存合并结果，请保留当前页面后重试。", critical: true)
                        return
                    }
                    queueMerge()
                }
                .buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
                .help("本机与服务器修改的是不同字段，可安全合并后再提交")
            }
            Picker("比较内容", selection: $selection) {
                Text("共同基线").tag("基线")
                Text("本机修改").tag("本机")
                Text("服务器版本").tag("服务器")
            }
            .pickerStyle(.segmented)
            ScrollView {
                Text(prettyJSON(data(for: selection)))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(height: 170)
            .background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme), in: RoundedRectangle(cornerRadius: 7))
        }
    }

    private func data(for choice: String) -> Data {
        switch choice {
        case "基线": conflict.baseSnapshot
        case "服务器": conflict.serverSnapshot
        default: conflict.localPayload
        }
    }

    private func prettyJSON(_ data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let formatted = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: formatted, encoding: .utf8) else { return "无法读取这份比较内容。" }
        return text
    }
}

struct V2MacDeskToast: View {
    @EnvironmentObject private var notices: NoticeBus
    @Environment(\.colorScheme) private var colorScheme

    @State private var detailNotice: NoticeBus.Notice?

    var body: some View {
        Group {
            if let notice = notices.current {
                HStack(spacing: 9) {
                    V2DeskStatusMark(
                        marker: V2DeskMarker(kind: .solidDot, tone: notice.tone == .error ? .danger : .warning),
                        diameter: 7
                    )
                    Text(notice.message)
                        .font(V2DeskType.control(12))
                        .foregroundStyle(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("查看详情") { detailNotice = notice }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white)
                    Button { notices.dismiss(id: notice.id) } label: {
                        Image(systemName: "xmark").frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .accessibilityLabel("关闭提示")
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(maxWidth: 500, alignment: .leading)
                .background(V2DeskPalette.color(.ink, scheme: colorScheme))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(V2DeskPalette.color(.strongLine, scheme: colorScheme)) }
                .shadow(color: .black.opacity(0.16), radius: 8, y: 4)
            }
        }
        .frame(maxWidth: .infinity)
        .sheet(item: $detailNotice) { NoticeDetailSheet(title: "通知详情", message: $0.message) }
    }
}

// MARK: - Connection and shelf

private struct V2MacConnectionScreen: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var bookshelf: BookshelfStore
    @State private var endpoint = ""
    @State private var token = ""
    @State private var isSaving = false
    @State private var message: String?
    @FocusState private var endpointFocused: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 7) {
                Text("ICTW")
                    .font(V2DeskType.prose(27, weight: .semibold))
                    .foregroundStyle(V2DeskPalette.color(.ink, scheme: colorScheme))
                Text("从第一本开始")
                    .font(V2DeskType.control(13))
                    .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
            }
            .padding(.bottom, 10)

            VStack(alignment: .leading, spacing: 14) {
                V2MacDeskSectionLabel(text: "连接你的工作台")
                TextField("后端地址", text: $endpoint)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .padding(10)
                    .background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme))
                    .overlay { RoundedRectangle(cornerRadius: 6).stroke(V2DeskPalette.color(.strongLine, scheme: colorScheme)) }
                    .focused($endpointFocused)
                SecureField("访问密钥", text: $token)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .padding(10)
                    .background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme))
                    .overlay { RoundedRectangle(cornerRadius: 6).stroke(V2DeskPalette.color(.strongLine, scheme: colorScheme)) }
                    .onSubmit { Task { await save() } }
                if let message {
                    Text(message)
                        .font(V2DeskType.control(11.5))
                        .foregroundStyle(V2DeskPalette.color(.danger, scheme: colorScheme))
                }
                Button(isSaving ? "正在连接" : "保存并连接") { Task { await save() } }
                    .buttonStyle(V2MacDeskButton(kind: .primary))
                    .disabled(!canSave || isSaving)
            }
            .padding(22)
            .frame(width: 390)
            .background(V2DeskPalette.color(.card, scheme: colorScheme))
            .overlay { RoundedRectangle(cornerRadius: V2DeskMetric.panelCornerRadius).stroke(V2DeskPalette.color(.line, scheme: colorScheme)) }
        }
        .onAppear {
            endpoint = session.baseURL
            token = session.token
            endpointFocused = endpoint.isEmpty
        }
    }

    private var canSave: Bool {
        !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func save() async {
        let normalizedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard URL(string: normalizedEndpoint)?.scheme != nil else {
            message = "后端地址需要包含 http(s)://"
            return
        }
        isSaving = true
        session.baseURL = normalizedEndpoint
        session.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        session.saveConnection()
        await bookshelf.load()
        isSaving = false
    }
}

private struct V2MacBookshelf: View {
    @EnvironmentObject private var bookshelf: BookshelfStore
    @EnvironmentObject private var commandBus: MacCommandBus
    @EnvironmentObject private var reading: V31ReadingStore
    let open: (Book) -> Void
    let openSearchHit: (V2MacSearchHit) -> Void
    let recentBookID: String
    @State private var sheet: V2MacDeskSheet?
    @State private var showingSyncCenter = false
    @State private var deleteTarget: Book?
    @State private var pendingSearchHit: V2MacSearchHit?

    private var recent: Book? { bookshelf.books.first { $0.id == recentBookID } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("ICTW").font(.headline)
                Spacer()
                V2MacSyncStatusButton(openCenter: { showingSyncCenter = true })
                V2MacDeskIconButton(symbol: "archivebox", label: "备份或恢复项目") { sheet = .projectPackage }
                V2MacDeskIconButton(symbol: "gearshape", label: "应用设置") { sheet = .globalSettings }
                Button { sheet = .newBook } label: { Label("新建书籍", systemImage: "plus") }
                    .buttonStyle(V2MacDeskButton(kind: .primary))
            }
            .padding(.leading, 84).padding(.trailing, 26)
            .frame(height: 60)
            V2MacDeskHairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    HStack {
                        Text("书架").font(.system(size: 34, weight: .bold))
                        Spacer()
                        Button { sheet = .search(nil) } label: { Label("搜索全部书籍", systemImage: "magnifyingglass") }
                            .buttonStyle(V2MacDeskButton(kind: .secondary))
                    }
                    if let recent {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("最近打开").font(.headline)
                            recentBook(recent)
                        }
                    }
                    if !bookshelf.books.isEmpty {
                        Text("全部书籍").font(.headline)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 14)], spacing: 14) {
                            ForEach(bookshelf.books) { book in
                                Button { open(book) } label: { bookTile(book) }
                                    .buttonStyle(.plain)
                                    .contextMenu { Button("删除书籍", role: .destructive) { deleteTarget = book } }
                            }
                        }
                    } else if bookshelf.isLoading {
                        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 70)
                    } else {
                        V2MacDeskEmptyPrompt(title: "还没有书籍", actionTitle: "新建书籍") { sheet = .newBook }
                            .frame(minHeight: 260)
                    }
                }
                .frame(maxWidth: 862)
                .padding(36)
                .frame(maxWidth: .infinity)
            }
        }
        .task { await bookshelf.load() }
        .sheet(isPresented: $showingSyncCenter) { V2MacSyncCenter() }
        .onChange(of: commandBus.showNewBook) { _, requested in
            guard requested else { return }
            commandBus.showNewBook = false
            if sheet == nil { sheet = .newBook }
        }
        .onChange(of: commandBus.showSettings) { _, requested in
            guard requested else { return }
            commandBus.showSettings = false
            if sheet == nil { sheet = .globalSettings }
        }
        .sheet(item: $sheet, onDismiss: openPendingSearchHit) { destination in
            V2MacDeskSheetHost(sheet: destination, openSearchHit: { hit in
                pendingSearchHit = hit
                sheet = nil
            })
        }
        .confirmationDialog("删除书籍？", isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }), presenting: deleteTarget) { book in
            Button("删除这本书", role: .destructive) { Task { await bookshelf.delete(book) } }
            Button("取消", role: .cancel) {}
        } message: { book in
            Text("《\(book.title)》的章节、人物和世界观会一起删除。")
        }
    }

    private func openPendingSearchHit() {
        guard let hit = pendingSearchHit else { return }
        pendingSearchHit = nil
        openSearchHit(hit)
    }

    private func recentBook(_ book: Book) -> some View {
        let lastID = reading.lastChapterID(bookID: book.id)
        let chapter = bookshelf.sync.cache.chapters(bookID: book.id).first { $0.id == lastID }
        return HStack(spacing: 18) {
            V2MacBookCover(title: book.title).frame(width: 68, height: 92)
            VStack(alignment: .leading, spacing: 8) {
                Text(book.title.isEmpty ? "未命名书籍" : book.title).font(.title2.bold()).lineLimit(1)
                if let chapter {
                    Text("第 \(chapter.index) 章 · \(chapter.title)").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Button { open(book) } label: {
                    Label(chapter?.status == "finalized" ? "继续阅读" : "继续创作", systemImage: chapter?.status == "finalized" ? "book" : "square.and.pencil")
                }
                .buttonStyle(V2MacDeskButton(kind: .primary))
            }
            Spacer()
        }
        .padding(18)
        .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 12))
    }

    private func bookTile(_ book: Book) -> some View {
        HStack(spacing: 12) {
            V2MacBookCover(title: book.title).frame(width: 44, height: 60)
            VStack(alignment: .leading, spacing: 6) {
                Text(book.title.isEmpty ? "未命名书籍" : book.title).font(.headline).lineLimit(1)
                Text("\(book.chapterCount) 章 · \(book.characterCount) 位人物").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(.quaternary.opacity(0.38), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }
}

enum V2MacChapterPage: Hashable {
    case bible, manuscript
}

struct V2MacSearchHit: Equatable {
    let id = UUID()
    let result: SearchResult
    let query: String

    func range(in text: String, field: String) -> Range<String.Index>? {
        guard result.field == field, !query.isEmpty else { return nil }
        return text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
    }

    func highlighted(_ text: String, field: String) -> AttributedString {
        var styled = AttributedString(text)
        if let hit = range(in: text, field: field), let range = Range(hit, in: styled) {
            styled[range].backgroundColor = .orange.opacity(0.25)
        }
        return styled
    }
}

struct V2MacWorkspaceDesk: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var inspiration: InspirationCreatorStore
    @EnvironmentObject private var commandBus: MacCommandBus
    @EnvironmentObject private var sync: ClientSyncStore
    @EnvironmentObject private var reading: V31ReadingStore
    @Environment(\.colorScheme) private var colorScheme
    @Binding var searchDestination: V2MacSearchHit?
    let openSearchHit: (V2MacSearchHit) -> Void

    @State private var selectedChapterID: String?
    @State private var chapterNavigationID = UUID()
    @State private var loadedBookID: String?
    @State private var railCollapsed = false
    @State private var sheet: V2MacDeskSheet?
    @State private var showingSyncCenter = false
    @State private var showReopenConfirmation = false
    @State private var showAcceptWarning = false
    @State private var acceptance: (draft: Chapter, overrideChecker: Bool, allowShortDraft: Bool, message: String)?
    @State private var showRewriteConfirmation = false
    @State private var showDeleteConfirmation = false
    @State private var pendingActionChapter: Chapter?
    @State private var chapterLoadID: String?
    @State private var creatingChapter = false
    @State private var page: V2MacChapterPage = .bible
    @State private var immersive = false
    @State private var editingManuscript = false
    @State private var locatedHit: V2MacSearchHit?
    @State private var pendingSearchHit: V2MacSearchHit?
    @State private var saving = false

    var body: some View {
        desk
        .task(id: session.currentBook?.id) { await loadBook() }
        .onChange(of: searchDestination) { _, value in
            guard let value, loadedBookID == value.result.bookId else { return }
            Task { await openDestination(value) }
        }
        .onChange(of: chapterLoadID) { _, pendingID in
            guard pendingID == nil, let destination = searchDestination, loadedBookID == destination.result.bookId else { return }
            Task { await openDestination(destination) }
        }
        .onChange(of: editor.currentChapter) { old, chapter in
            guard let chapter, chapter.bookId == session.currentBook?.id else { return }
            workspace.upsert(chapter)
            selectChapterID(chapter.id)
            if editor.taskKind == "write", old?.id == chapter.id,
               old?.contentRevision != chapter.contentRevision,
               old?.draftText != chapter.draftText, !chapter.draftText.isEmpty {
                page = .manuscript
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await editor.refreshActiveJobIfNeeded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            editor.persistLocalDraftIfNeeded()
        }
        .onDisappear { editor.persistLocalDraftIfNeeded() }
        .onChange(of: commandBus.showNewBook) { _, requested in
            guard requested else { return }
            commandBus.showNewBook = false
            if sheet == nil && !editingManuscript { sheet = .newBook }
        }
        .onChange(of: commandBus.showSettings) { _, requested in
            guard requested else { return }
            commandBus.showSettings = false
            if sheet == nil && !editingManuscript { sheet = .globalSettings }
        }
        .onChange(of: commandBus.showNewChapter) { _, requested in
            guard requested else { return }
            commandBus.showNewChapter = false
            createChapter()
        }
        .sheet(item: $sheet, onDismiss: openPendingSearchHit) { destination in
            V2MacDeskSheetHost(sheet: destination, currentChapterID: selectedChapterID, locatedHit: locatedHit, openSearchHit: { hit in
                pendingSearchHit = hit
                sheet = nil
            })
        }
        .sheet(isPresented: $showingSyncCenter) { V2MacSyncCenter() }
        .confirmationDialog(V2DeskReopenConfirmation.title, isPresented: $showReopenConfirmation, titleVisibility: .visible) {
            Button("保留正文并重新编辑") { reopen() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(V2DeskReopenConfirmation.message(hasLaterChapters: workspace.chapters.contains { item in
                item.index > (pendingActionChapter?.index ?? Int.max)
            }))
        }
        .confirmationDialog("接受并定稿？", isPresented: $showAcceptWarning, titleVisibility: .visible, presenting: acceptance) { confirmation in
            Button(confirmation.overrideChecker || confirmation.allowShortDraft ? "仍然接受并定稿" : "确定定稿") {
                guard editor.currentChapter == confirmation.draft else { return }
                accept(overrideChecker: confirmation.overrideChecker, allowShortDraft: confirmation.allowShortDraft)
            }
            Button("取消", role: .cancel) {}
        } message: { confirmation in
            Text(confirmation.message)
        }
        .confirmationDialog(V2DeskRewriteConfirmation.title, isPresented: $showRewriteConfirmation, titleVisibility: .visible) {
            Button("重新生成", role: .destructive) { rewrite() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(V2DeskRewriteConfirmation.message)
        }
        .confirmationDialog(V2DeskDeleteConfirmation.title, isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
            Button("删除", role: .destructive) { deleteChapter() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(V2DeskDeleteConfirmation.message)
        }
    }

    private var desk: some View {
        HStack(spacing: 0) {
            if !railCollapsed && !immersive {
                V2MacChapterRail(
                    selectedID: selectedChapterID,
                    onCollapse: { railCollapsed = true },
                    onCloseBook: closeBook,
                    onOpenSheet: { sheet = $0 },
                    onSelect: { chapter in Task { await navigate(to: chapter) } },
                    onCreate: createChapter
                )
                .frame(width: 250)
                .disabled(editingManuscript)
                Rectangle().fill(V2DeskPalette.color(.line, scheme: colorScheme)).frame(width: 1)
            }
            VStack(spacing: 0) {
                if !immersive && !editingManuscript { chapterToolbar }
                manuscript
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var manuscript: some View {
        V2MacManuscriptDesk(
            snapshot: snapshot, page: $page, immersive: $immersive,
            editingManuscript: $editingManuscript, locatedHit: locatedHit,
            onOpenSheet: { sheet = $0 },
            onStartNewChapter: createChapter,
            onNavigate: { chapter, target in Task { await navigate(to: chapter, target: target) } },
            perform: runAction,
            onAccept: askForAcceptance,
            onReopen: startReopenFlow,
            onRewrite: startRewriteFlow,
            navigationInFlight: chapterLoadID != nil || creatingChapter
        )
    }

    private func openPendingSearchHit() {
        guard let hit = pendingSearchHit else { return }
        pendingSearchHit = nil
        openSearchHit(hit)
    }

    private var snapshot: V2DeskSnapshot {
        V2DeskPresentation.make(V2DeskEditorSource(
            chapter: editor.currentChapter,
            writingPhase: editor.writingPhase,
            checkerResult: editor.checkerResult,
            checkerAppliesToVisibleDraft: editor.checkerAppliesToVisibleDraft,
            checkerRefreshing: editor.checkerRefreshing,
            staleCheckedSnapshot: editor.staleCheckedSnapshot,
            saveState: editor.saveState,
            connectionInterrupted: editor.pollingConnectionInterrupted,
            taskMonitoringMessage: editor.taskMonitoringMessage,
            preflightAcceptanceMessage: editor.preflightAcceptanceMessage,
            checkerTarget: editor.checkerTarget,
            taskKind: editor.taskKind,
            canCancelJob: editor.canCancelJob,
            isLastChapterInBook: V2DeskChapterPosition.isLastChapter(editor.currentChapter?.id, in: workspace.chapters)
        ))
    }

    private func loadBook() async {
        guard let book = session.currentBook else { return }
        let contextID = session.bookContextID
        await workspace.load(bookId: book.id)
        guard !Task.isCancelled, session.bookContextID == contextID, session.currentBook?.id == book.id else { return }
        await characters.load(bookId: book.id)
        guard !Task.isCancelled, session.bookContextID == contextID, session.currentBook?.id == book.id else { return }
        loadedBookID = book.id
        if let destination = searchDestination, destination.result.bookId == book.id {
            await openDestination(destination)
        }
        if let chapter = editor.currentChapter, chapter.bookId == book.id,
           workspace.chapters.contains(where: { $0.id == chapter.id }) {
            selectChapterID(chapter.id)
        }
        if selectedChapterID == nil || !workspace.chapters.contains(where: { $0.id == selectedChapterID }) {
            let recent = reading.lastChapterID(bookID: book.id)
            if let first = workspace.chapters.first(where: { $0.id == recent }) ?? workspace.chapters.max(by: { $0.index < $1.index }) {
                await navigate(to: first)
            } else {
                selectChapterID(nil)
                _ = editor.resetBookContext()
                inspiration.clearIfChapterChanged(to: nil)
            }
        }
    }

    /// All rail and reader selection converges here.  Keeping one in-flight
    /// load prevents repeated reader taps from racing the editor and leaving
    /// the selected rail row out of sync with the visible manuscript.
    private func navigate(to summary: ChapterSummary, target: V2MacChapterPage? = nil, allowsDuringCreation: Bool = false) async {
        guard summary.bookId == session.currentBook?.id, !editingManuscript else { return }
        guard !creatingChapter || allowsDuringCreation else { return }
        guard chapterLoadID == nil else { return }
        if selectedChapterID == summary.id, editor.currentChapter?.id == summary.id {
            if let target { page = target }
            return
        }

        let previousEditorChapterID = editor.currentChapter?.id
        let contextID = session.bookContextID
        chapterNavigationID = UUID()
        chapterLoadID = summary.id
        defer { if chapterLoadID == summary.id { chapterLoadID = nil } }
        selectChapterID(summary.id)
        inspiration.clearIfChapterChanged(to: summary.id)
        await editor.load(summary)
        guard !Task.isCancelled, session.bookContextID == contextID, session.currentBook?.id == summary.bookId else { return }

        // `editor.load` deliberately keeps the current chapter on a network
        // failure.  Restore the rail to that same visible chapter instead of
        // leaving a newly selected row beside an older manuscript.
        guard editor.currentChapter?.id == summary.id else {
            selectChapterID(editor.currentChapter?.id ?? previousEditorChapterID)
            inspiration.clearIfChapterChanged(to: selectedChapterID)
            return
        }
        page = target ?? (editor.currentChapter?.draftText.isEmpty == false ? .manuscript : .bible)
        if page == .bible { immersive = false }
        if let chapter = editor.currentChapter { rememberChapter(chapter) }
    }

    private func rememberChapter(_ chapter: Chapter) {
        reading.markOpened(bookID: chapter.bookId, chapterID: chapter.id)
    }

    private func openDestination(_ hit: V2MacSearchHit) async {
        let result = hit.result
        guard searchDestination?.id == hit.id, session.currentBook?.id == result.bookId,
              chapterLoadID == nil, !editingManuscript else { return }
        searchDestination = nil
        if result.field == "worldview" {
            locatedHit = hit
            sheet = .world
        } else if let characterID = result.characterId {
            guard characters.characters.contains(where: { $0.id == characterID }) else {
                session.notices.publish("人物已不存在")
                return
            }
            characters.selectedCharacterId = characterID
            sheet = .people
        } else if let chapterID = result.chapterId,
                  let chapter = workspace.chapters.first(where: { $0.id == chapterID }) {
            await navigate(to: chapter, target: result.field == "body" ? .manuscript : .bible)
            guard editor.currentChapter?.id == chapterID, session.currentBook?.id == result.bookId else { return }
            locatedHit = hit
            if result.field == "author_note" { sheet = .authorNote }
        }
    }

    private func closeBook() {
        guard !editingManuscript, BookNavigation.prepare(editor: editor, workspace: workspace, characters: characters, inspiration: inspiration) else { return }
        session.closeBook()
    }

    private func selectChapterID(_ id: String?) {
        if selectedChapterID != id {
            chapterNavigationID = UUID()
            showAcceptWarning = false
            acceptance = nil
            if locatedHit?.result.chapterId != nil { locatedHit = nil }
            pendingActionChapter = nil
        }
        selectedChapterID = id
    }

    private func createChapter() {
        guard sync.networkActionsAvailable, !creatingChapter, !editingManuscript, chapterLoadID == nil,
              editor.persistLocalDraftIfNeeded() else { return }
        creatingChapter = true
        Task {
            defer { creatingChapter = false }
            if let chapter = await workspace.createChapter() {
                await navigate(to: chapter, target: .bible, allowsDuringCreation: true)
            }
        }
    }

    private func runAction(_ action: V2DeskPrimaryAction) {
        guard (!action.requiresNetwork || sync.networkActionsAvailable),
              chapterLoadID == nil, !creatingChapter, !editingManuscript else { return }
        let owner = chapterNavigationID
        let editorOwner = editor.editingSessionID
        let bookContext = session.bookContextID
        let ownsAction: @MainActor @Sendable () -> Bool = {
            chapterNavigationID == owner && editor.editingSessionID == editorOwner && session.bookContextID == bookContext
        }
        switch action {
        case .generate, .retryGeneration:
            if editor.currentChapter?.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                startRewriteFlow()
            } else {
                Task {
                    guard ownsAction() else { return }
                    _ = await editor.generate(continuationIsCurrent: ownsAction)
                }
            }
        case .cancelGeneration: Task { if ownsAction() { _ = await editor.cancelWriting() } }
        case .rerunChecker: Task { if ownsAction() { _ = await editor.rerunChecker() } }
        case .accept, .acceptWithWarning: askForAcceptance()
        case .refreshTaskStatus: Task { if ownsAction() { _ = await editor.refreshTaskStatus() } }
        case .startNewChapter: createChapter()
        case .openSettings: sheet = .bookSettings
        case .openReaderBackground: sheet = .background
        case .none: break
        }
    }

    private func askForAcceptance() {
        guard sync.networkActionsAvailable, let draft = editor.currentChapter, draft.id == selectedChapterID,
              draft.status != "finalized", !editor.writingPhase.isActive, !editor.isSaving,
              !draft.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let needsShortConfirmation = editor.requiresShortDraftConfirmation || editor.preflightAcceptanceMessage != nil
        let overrideChecker = !editor.checkerAppliesToVisibleDraft || editor.checkerResult?.displayVerdict != "passed"
        let shortWarning = needsShortConfirmation ? editor.preflightAcceptanceMessage ?? "正文不足 4,000 字。" : nil
        let checkerWarning: String? = switch snapshot.checkerStatus {
        case .issues: "尚有审稿疑点。"
        case .unavailable: "本次检查未完成。"
        case .draftChanged: "正文已改，原检查已失效。"
        case .inputsChanged: "资料已改，原检查已失效。"
        case .unchecked, .checking, .passed: overrideChecker ? "当前正文暂无有效的检查结论。" : nil
        }
        let message = [checkerWarning, shortWarning, "将当前正文作为第 \(draft.index) 章定稿。"]
            .compactMap { $0 }.joined(separator: "\n\n")
        acceptance = (draft, overrideChecker, needsShortConfirmation, message)
        showAcceptWarning = true
    }

    private func accept(overrideChecker: Bool = false, allowShortDraft: Bool = false) {
        guard let draft = editor.currentChapter, draft.id == selectedChapterID, draft.bookId == session.currentBook?.id else { return }
        let navigationID = chapterNavigationID
        Task {
            guard chapterNavigationID == navigationID, editor.currentChapter == draft else { return }
            if let chapter = await editor.accept(
                overrideChecker: overrideChecker, allowShortDraft: allowShortDraft
            ) { workspace.upsert(chapter) }
        }
    }

    private func startReopenFlow() {
        guard sync.networkActionsAvailable, !editor.writingPhase.isActive, !editor.isSaving,
              let chapter = editor.currentChapter, chapter.id == selectedChapterID, chapter.status == "finalized" else { return }
        pendingActionChapter = chapter
        showReopenConfirmation = true
    }

    private func reopen() {
        guard let chapter = pendingActionChapter, editor.currentChapter == chapter,
              session.currentBook?.id == chapter.bookId else { return }
        let owner = chapterNavigationID
        Task {
            guard chapterNavigationID == owner, editor.currentChapter == chapter else { return }
            if await editor.reopen() != nil, chapterNavigationID == owner, editor.currentChapter?.id == chapter.id {
                page = .bible
                immersive = false
            }
        }
    }

    private func startRewriteFlow() {
        guard sync.networkActionsAvailable, !editor.writingPhase.isActive, !editor.isSaving,
              !editor.pollingConnectionInterrupted, let chapter = editor.currentChapter,
              chapter.id == selectedChapterID, chapter.status != "finalized" else { return }
        pendingActionChapter = chapter
        showRewriteConfirmation = true
    }

    private func rewrite() {
        guard let chapter = pendingActionChapter, editor.currentChapter == chapter,
              session.currentBook?.id == chapter.bookId else { return }
        let owner = chapterNavigationID
        let editorOwner = editor.editingSessionID
        let bookContext = session.bookContextID
        Task {
            guard chapterNavigationID == owner, editor.currentChapter == chapter, session.bookContextID == bookContext else { return }
            _ = await editor.generate(continuationIsCurrent: {
                chapterNavigationID == owner && editor.editingSessionID == editorOwner && session.bookContextID == bookContext
            })
        }
    }

    private func startDeleteFlow() {
        guard sync.networkActionsAvailable, !editor.writingPhase.isActive,
              let chapter = editor.currentChapter, chapter.id == selectedChapterID else { return }
        pendingActionChapter = chapter
        showDeleteConfirmation = true
    }

    private func deleteChapter() {
        guard let chapter = pendingActionChapter, editor.currentChapter == chapter,
              let bookID = session.currentBook?.id, bookID == chapter.bookId else { return }
        let deletedID = chapter.id
        let receipt = V2ChapterDeletionNavigation(
            bookID: bookID, bookContextID: session.bookContextID,
            chapterID: deletedID, navigationID: chapterNavigationID
        )
        guard receipt.canBeginDeletion(
            currentBookID: session.currentBook?.id, currentBookContextID: session.bookContextID,
            currentNavigationID: chapterNavigationID,
            selectedChapterID: selectedChapterID, editorChapterID: editor.currentChapter?.id
        ) else { return }
        Task {
            guard !Task.isCancelled, receipt.canBeginDeletion(
                currentBookID: session.currentBook?.id, currentBookContextID: session.bookContextID,
                currentNavigationID: chapterNavigationID,
                selectedChapterID: selectedChapterID, editorChapterID: editor.currentChapter?.id
            ) else { return }
            let deleted = await editor.deleteCurrentChapter()
            guard !Task.isCancelled, receipt.ownsBook(
                currentBookID: session.currentBook?.id, currentBookContextID: session.bookContextID
            ) else { return }
            if deleted { workspace.removeChapter(id: receipt.chapterID) }
            await workspace.refreshChapters(bookId: receipt.bookID)
            guard deleted, !Task.isCancelled, receipt.canNavigateAfterDeletion(
                currentBookID: session.currentBook?.id, currentBookContextID: session.bookContextID,
                currentNavigationID: chapterNavigationID,
                selectedChapterID: selectedChapterID, editorChapterID: editor.currentChapter?.id
            ) else { return }
            if let last = workspace.chapters.max(by: { $0.index < $1.index }) {
                await navigate(to: last)
            } else {
                selectChapterID(nil)
            }
        }
    }

    private var chapterToolbar: some View {
        ViewThatFits(in: .horizontal) {
            toolbar(compact: false)
            toolbar(compact: true)
        }
        .padding(.leading, railCollapsed ? 82 : 22)
        .padding(.trailing, 22)
        .frame(height: 61)
        .background(V2MacStyle.paper)
        .overlay(alignment: .bottom) { V2MacDeskHairline() }
    }

    private func toolbar(compact: Bool) -> some View {
        HStack(spacing: compact ? 5 : 9) {
            HStack(spacing: 7) {
                if railCollapsed {
                    V2MacDeskIconButton(symbol: "sidebar.left", label: "显示目录") { railCollapsed = false }
                }
                if let chapter = editor.currentChapter {
                    Text("第 \(chapter.index) 章").font(.subheadline.weight(.semibold)).fixedSize()
                    if !compact {
                        Text(chapter.status == "finalized" ? "已定稿" : (chapter.draftText.isEmpty ? "草稿" : "待定稿"))
                            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                            .fixedSize()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if editor.currentChapter != nil { pagePicker(compact: compact) }
            HStack(spacing: compact ? 4 : 8) {
                if !compact { V2MacSyncStatusButton(openCenter: { showingSyncCenter = true }) }
                if page == .manuscript, editor.currentChapter?.draftText.isEmpty == false {
                    V2MacReaderPreferencesButton(immersive: $immersive)
                    if !compact {
                        V2MacDeskIconButton(symbol: "arrow.up.left.and.arrow.down.right", label: "沉浸阅读") { immersive = true }
                    }
                }
                if editor.currentChapter != nil, page == .bible || editor.saveState != .synced {
                    saveIndicator(compact: compact)
                }
                chapterMenu
            }
            .fixedSize()
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func pagePicker(compact: Bool) -> some View {
        HStack(spacing: 2) {
            pageButton("Bible", icon: "pencil", target: .bible, compact: compact)
            pageButton("正文", icon: "book", target: .manuscript, compact: compact)
        }
        .padding(3)
        .background(V2MacStyle.rail(scheme: colorScheme), in: RoundedRectangle(cornerRadius: 10))
        .fixedSize()
        .disabled(chapterLoadID != nil)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("章节页面")
    }

    private func pageButton(_ title: String, icon: String, target: V2MacChapterPage, compact: Bool) -> some View {
        Button { page = target } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                if !compact { Text(title).fixedSize() }
            }
            .font(.subheadline.weight(page == target ? .semibold : .regular))
            .foregroundStyle(page == target ? .primary : .secondary)
            .frame(width: compact ? 31 : 87, height: 27)
            .background(page == target ? V2MacStyle.paper : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(page == target ? .isSelected : [])
    }

    private func saveIndicator(compact: Bool) -> some View {
        let label: String
        let icon: String
        switch editor.saveState {
        case .synced:
            label = sync.networkActionsAvailable ? "已同步" : "离线"
            icon = sync.networkActionsAvailable ? "checkmark.icloud" : "icloud.slash"
        case .unsaved:
            label = "未保存"
            icon = "circle.dotted"
        case .savingLocally, .savingRemotely:
            label = "正在保存"
            icon = "arrow.trianglehead.clockwise.rotate.90"
        case .localDraft, .restoredLocalDraft:
            label = "本机暂存"
            icon = "internaldrive"
        case .localSaveFailed, .remoteSaveFailed:
            label = "保存有异常"
            icon = "exclamationmark.circle"
        }
        return Button {
            if editor.saveState == .unsaved || editor.saveState == .localDraft || editor.saveState == .restoredLocalDraft {
                save()
            } else {
                showingSyncCenter = true
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                if !compact { Text(label) }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help(editor.saveState.label)
        .accessibilityLabel(label)
    }

    private var chapterMenu: some View {
        Menu {
            Button("同步与冲突") { showingSyncCenter = true }
            if railCollapsed {
                Button("返回书架", action: closeBook)
                Button("搜索本书") { sheet = .search(session.currentBook?.id) }
                Button("本书设置") { sheet = .bookSettings }
            }
            Button("备份或恢复项目") { sheet = .projectPackage }
            if editor.currentChapter != nil {
                Button("本章背景") { sheet = .background }
                Button("作者备注") { sheet = .authorNote }
                if ChapterEditingPolicy.canEdit(editor.currentChapter) {
                    Button(sync.networkActionsAvailable ? "保存到服务器" : "暂存到本机", action: save)
                        .disabled(saving || editor.isSaving || editor.writingPhase.isActive)
                }
                if editor.currentChapter?.draftText.isEmpty == false {
                    Button("导出本章正文") { sheet = .chapterExport }
                }
                if snapshot.commands.canDelete {
                    Button("删除本章", role: .destructive, action: startDeleteFlow)
                        .disabled(!sync.networkActionsAvailable)
                }
            }
        } label: {
            Label("更多章节操作", systemImage: "ellipsis.circle").labelStyle(.iconOnly).font(.system(size: 16))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("更多章节操作")
        .accessibilityLabel("更多章节操作")
    }

    private func save() {
        guard !saving, !editor.isSaving, !editor.writingPhase.isActive,
              ChapterEditingPolicy.canEdit(editor.currentChapter), let chapter = editor.currentChapter else { return }
        let context = session.bookContextID
        let owner = editor.editingSessionID
        if !sync.networkActionsAvailable {
            if editor.persistLocalDraftIfNeeded() { session.notices.publish("本章草稿已暂存到本机。") }
            return
        }
        saving = true
        Task {
            defer { saving = false }
            guard session.bookContextID == context, editor.editingSessionID == owner, editor.currentChapter?.id == chapter.id else { return }
            if await editor.save() != nil, session.bookContextID == context, editor.editingSessionID == owner {
                session.notices.publish("本章已保存到服务器。")
            }
        }
    }
}

enum V2MacDeskSheet: Identifiable {
    case newBook, world, people, references, inspiration, globalSettings, bookSettings, export, chapterExport, search(String?), projectPackage, background, checker, authorNote

    var id: String {
        switch self {
        case .newBook: "newBook"
        case .world: "world"
        case .people: "people"
        case .references: "references"
        case .inspiration: "inspiration"
        case .globalSettings: "globalSettings"
        case .bookSettings: "bookSettings"
        case .export: "export"
        case .chapterExport: "chapterExport"
        case .search(let id): "search-\(id ?? "all")"
        case .projectPackage: "projectPackage"
        case .background: "background"
        case .checker: "checker"
        case .authorNote: "authorNote"
        }
    }
}

private struct V2MacChapterRail: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var sync: ClientSyncStore
    @Environment(\.colorScheme) private var colorScheme
    let selectedID: String?
    let onCollapse: () -> Void
    let onCloseBook: () -> Void
    let onOpenSheet: (V2MacDeskSheet) -> Void
    let onSelect: (ChapterSummary) -> Void
    let onCreate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer()
                V2MacDeskIconButton(symbol: "sidebar.left", label: "收起目录", action: onCollapse)
            }
            .padding(.horizontal, 14).frame(height: 61)
            VStack(alignment: .leading, spacing: 14) {
                Button(action: onCloseBook) { Label("书架", systemImage: "chevron.left") }
                    .buttonStyle(.link)
                if let book = session.currentBook {
                    HStack(spacing: 13) {
                        V2MacBookCover(title: book.title).frame(width: 54, height: 73)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(book.title.isEmpty ? "未命名书籍" : book.title).font(.system(size: 18, weight: .bold)).lineLimit(2)
                            Text("\(workspace.chapters.count) 章 · \(workspace.chapters.filter { $0.status == "finalized" }.count) 章已定稿")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 19).padding(.vertical, 10)
            railButton("人物卡", symbol: "person.2", trailing: String(characters.characters.count), accented: true) { onOpenSheet(.people) }
            railButton("世界观", symbol: "globe", accented: true) { onOpenSheet(.world) }
            V2MacDeskHairline().padding(.horizontal, 17).padding(.top, 13)

            HStack {
                Text("章节").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                V2MacDeskIconButton(symbol: "magnifyingglass", label: "搜索本书") { onOpenSheet(.search(session.currentBook?.id)) }
                V2MacDeskIconButton(symbol: "plus", label: "新建章节", disabled: !sync.networkActionsAvailable, action: onCreate)
            }
            .padding(.horizontal, 19).padding(.vertical, 8)
            ScrollViewReader { proxy in
                ScrollView {
                    // Native accessibility scrolling requires materialized row identities.
                    VStack(spacing: 2) {
                        ForEach(workspace.chapters.sorted { $0.index > $1.index }) { chapter in
                            V2MacChapterRailRow(chapter: chapter, selected: chapter.id == selectedID) { onSelect(chapter) }
                                .id(chapter.id)
                        }
                    }
                    .padding(.horizontal, 11)
                }
                .scrollIndicators(.hidden)
                .onChange(of: selectedID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            V2MacDeskHairline()
            VStack(spacing: 0) {
                railButton("导出", symbol: "square.and.arrow.up") { onOpenSheet(.export) }
                railButton("本书设置", symbol: "gearshape") { onOpenSheet(.bookSettings) }
            }
            .padding(.vertical, 7)
        }
        .background(V2MacStyle.rail(scheme: colorScheme))
    }

    private func railButton(_ title: String, symbol: String, trailing: String? = nil, accented: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 17).foregroundStyle(accented ? V2MacStyle.blue : .secondary)
                Text(title)
                Spacer()
                if let trailing { Text(trailing).font(.caption).foregroundStyle(.secondary) }
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 22)
            .frame(minHeight: 39)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct V2MacChapterRailRow: View {
    let chapter: ChapterSummary
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(String(format: "%02d", chapter.index))
                    .monospacedDigit().font(.caption)
                    .foregroundStyle(selected ? V2MacStyle.blue : .secondary)
                    .frame(width: 22, alignment: .leading)
                Text(chapter.title.isEmpty ? "未命名" : chapter.title)
                    .font(.subheadline.weight(selected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if chapter.status != "finalized" { Image(systemName: "pencil").font(.caption) }
            }
            .foregroundStyle(selected ? V2MacStyle.blue : .primary)
            .padding(.horizontal, 11)
            .frame(minHeight: 39)
            .background(selected ? V2MacStyle.blue.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("第 \(chapter.index) 章，\(chapter.title)")
        .accessibilityValue(chapter.status == "finalized" ? "已定稿" : "创作中")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
