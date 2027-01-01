import SwiftUI
import UniformTypeIdentifiers

struct V2IOSSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var agents: AgentSettingsStore
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var bookshelf: BookshelfStore
    @EnvironmentObject private var notices: NoticeBus
    @State private var showingNewProfile = false
    @State private var baseURL = ""
    @State private var savedBaseURL = ""
    @State private var accessToken = ""
    @State private var savingConnection = false
    @State private var showingConnectionDiscardConfirmation = false
    @State private var showingProjectPackage = false

    var body: some View {
        NavigationStack {
            List {
                Section("角色") { V31RoleSettingsView(bookID: nil) }
                Section {
                    DisclosureGroup("服务器连接") {
                        TextField("后端地址", text: $baseURL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("访问密钥（留空则保留当前密钥）", text: $accessToken)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button(savingConnection ? "正在保存" : "保存并重新连接") { saveConnection() }
                        .disabled(savingConnection || baseURL.v2IOSTrimmed.isEmpty)
                    }
                }
                Section {
                    NavigationLink("通知记录") {
                        NoticeHistoryList().navigationTitle("通知记录")
                    }
                }
                Section("模型") {
                    ForEach(agents.profiles) { profile in
                        NavigationLink { V2IOSProfileEditor(profile: profile) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(profile.name).font(V2DeskType.control(14, weight: .medium))
                                Text(profile.modelName).font(V2DeskType.control(11)).foregroundStyle(Color.secondary)
                            }
                        }
                    }
                    Button("新增模型") { showingNewProfile = true }
                }
                Section {
                    Button("备份或恢复完整项目") { showingProjectPackage = true }
                } header: {
                    Text("资料")
                } footer: {
                    Text("完整项目包可在另一台设备或隔离环境中恢复为一本新书，不包含访问密钥与内部生成过程文本。")
                }
            }
            .v2IOSNoticeOverlay()
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成", action: attemptDismiss)
                        .disabled(savingConnection)
                }
            }
        }
        .v2IOSPage()
        .onAppear {
            baseURL = session.baseURL
            savedBaseURL = session.baseURL
        }
        .interactiveDismissDisabled(hasUnsavedConnectionChanges || savingConnection)
        .confirmationDialog("放弃未保存的连接修改？", isPresented: $showingConnectionDiscardConfirmation, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive, action: dismiss.callAsFunction)
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("后端地址或新输入的访问密钥尚未保存。")
        }
        .sheet(isPresented: $showingNewProfile) {
            NavigationStack { V2IOSProfileEditor(profile: nil) }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(V2DeskMetric.sheetCornerRadius)
        }
        .sheet(isPresented: $showingProjectPackage) {
            V2IOSProjectPackageSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(V2DeskMetric.sheetCornerRadius)
        }
    }

    private var hasUnsavedConnectionChanges: Bool {
        baseURL.v2IOSTrimmed != savedBaseURL.v2IOSTrimmed || !accessToken.v2IOSTrimmed.isEmpty
    }

    private func attemptDismiss() {
        if hasUnsavedConnectionChanges { showingConnectionDiscardConfirmation = true }
        else { dismiss() }
    }

    private func saveConnection() {
        guard !baseURL.v2IOSTrimmed.isEmpty else { return }
        let tokenToSave = accessToken.v2IOSTrimmed.isEmpty ? session.token : accessToken.v2IOSTrimmed
        guard !tokenToSave.v2IOSTrimmed.isEmpty else {
            notices.publish("请输入访问密钥后再连接。", critical: true)
            return
        }
        savingConnection = true
        session.baseURL = baseURL.v2IOSTrimmed
        session.token = tokenToSave
        session.saveConnection()
        Task {
            accessToken = ""
            savedBaseURL = session.baseURL
            notices.publish("连接设置已保存。")
            await bookshelf.load()
            await agents.load()
            savingConnection = false
        }
    }
}

struct V2IOSBookSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: AppSession
    @State private var showingGlobal = false

    var body: some View {
        NavigationStack {
            List {
                if let bookID = session.currentBook?.id {
                    Section("本书角色") { V31RoleSettingsView(bookID: bookID) }
                }
                Section {
                    Button("全局设置") { showingGlobal = true }
                } footer: {
                    Text("每个角色的模型和人格都可以分别跟随全局设置。")
                }
            }
            .v2IOSNoticeOverlay()
            .navigationTitle("本书设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } } }
        }
        .sheet(isPresented: $showingGlobal) { V2IOSSettingsView() }
    }
}

private struct V2IOSProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var agents: AgentSettingsStore
    let profile: LLMProfile?
    @State private var name: String
    @State private var baseURL: String
    @State private var model: String
    @State private var apiKey = ""
    @State private var saving = false
    @State private var showingDiscardConfirmation = false

    init(profile: LLMProfile?) {
        self.profile = profile
        _name = State(initialValue: profile?.name ?? "")
        _baseURL = State(initialValue: profile?.baseURL ?? "")
        _model = State(initialValue: profile?.modelName ?? "")
    }

    var body: some View {
        Form {
            Section {
                TextField("名称", text: $name)
                TextField("服务地址", text: $baseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("模型", text: $model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField(profile == nil ? "API Key" : "更换 API Key（可留空）", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .disabled(saving)
            if saving {
                Section { HStack { ProgressView(); Text("正在保存") } }
            }
        }
        .v2IOSNoticeOverlay()
        .v2IOSPage()
        .navigationTitle(profile == nil ? "新增模型" : "模型")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if profile == nil || hasUnsavedChanges {
                    Button("取消") { attemptDismiss() }
                        .disabled(saving)
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
                    .disabled(!canSave || saving)
            }
        }
        .interactiveDismissDisabled(hasUnsavedChanges || saving)
        .navigationBarBackButtonHidden(profile != nil && hasUnsavedChanges)
        .confirmationDialog("放弃未保存的模型修改？", isPresented: $showingDiscardConfirmation, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive, action: dismiss.callAsFunction)
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("这些修改尚未写入服务器。")
        }
    }

    private var canSave: Bool {
        !name.v2IOSTrimmed.isEmpty && !baseURL.v2IOSTrimmed.isEmpty && !model.v2IOSTrimmed.isEmpty
            && (profile != nil || !apiKey.v2IOSTrimmed.isEmpty)
    }

    private var hasUnsavedChanges: Bool {
        name != (profile?.name ?? "") || baseURL != (profile?.baseURL ?? "") || model != (profile?.modelName ?? "") || !apiKey.v2IOSTrimmed.isEmpty
    }

    private func attemptDismiss() {
        if hasUnsavedChanges { showingDiscardConfirmation = true }
        else { dismiss() }
    }

    private func save() {
        guard canSave, !saving else { return }
        saving = true
        Task {
            let saved: Bool
            if let profile {
                var value = profile
                value.name = name.v2IOSTrimmed
                value.baseURL = baseURL.v2IOSTrimmed
                value.modelName = model.v2IOSTrimmed
                saved = await agents.updateProfile(value, apiKey: apiKey.v2IOSTrimmed.isEmpty ? nil : apiKey)
            } else {
                saved = await agents.createProfile(
                    name: name.v2IOSTrimmed,
                    baseURL: baseURL.v2IOSTrimmed,
                    apiKey: apiKey,
                    model: model.v2IOSTrimmed
                )
            }
            saving = false
            if saved { dismiss() }
        }
    }
}

struct V2IOSExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var bookshelf: BookshelfStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var notices: NoticeBus
    @Environment(\.colorScheme) private var colorScheme
    let currentChapterID: String?
    @State private var content = ExportContent.prose
    @State private var scope: ExportScope
    @State private var format: ExportFormat = .plainText
    @State private var separate = false
    @State private var includeWorld = false
    @State private var includeCharacters = false
    @State private var isExporting = false
    @State private var completedChapters = 0
    @State private var totalChapters = 0
    @State private var urls: [URL] = []
    @State private var sharing = false
    @State private var exportSessionID: UUID?
    @State private var exportTask: Task<Void, Never>?

    init(currentChapterID: String?, scope: ExportScope = .all) {
        self.currentChapterID = currentChapterID
        _scope = State(initialValue: scope)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Picker("内容", selection: $content) {
                        ForEach(ExportContent.allCases) { Text($0.label).tag($0) }
                    }.pickerStyle(.segmented).disabled(isExporting)
                    if content == .prose {
                    V2IOSChoiceRow(
                        title: "范围",
                        options: ExportPresentationPolicy.availableScopes(currentChapterID: currentChapterID),
                        selection: $scope
                    ) { Text($0.label) }
                    V2IOSChoiceRow(title: "格式", options: Array(ExportFormat.allCases), selection: $format) { Text($0.label) }
                    VStack(alignment: .leading, spacing: 6) {
                        exportToggle("每章一个文件", isOn: $separate, hint: "将每个章节分别写入文件")
                        exportToggle("附世界观", isOn: $includeWorld, hint: "将本书世界观写入导出文件")
                        exportToggle("附人物设定", isOn: $includeCharacters, hint: "将人物固定设定写入导出文件")
                    }
                    } else {
                        Text("合并为一个 TXT 文件").foregroundStyle(.secondary)
                    }
                    if isExporting {
                        exportProgress
                        V2IOSSecondaryButton(title: "取消准备", action: cancelExport)
                    } else {
                        V2IOSPrimaryButton(title: "导出", action: startExport)
                    }
                    Text("导出前会核对本机修改。若有未保存、待同步或冲突内容，请先处理后再导出。正文可在章节菜单中“保存到服务器”。")
                        .font(V2DeskType.control(11.5))
                        .foregroundStyle(Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
            }
        }
        .v2IOSNoticeOverlay()
        .v2IOSPage()
        .onDisappear(perform: cancelExport)
        .sheet(isPresented: $sharing) { V2IOSShareSheet(urls: urls) }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("导出")
                .font(V2DeskType.prose(20, weight: .semibold))
            Spacer()
            Button(isExporting ? "停止" : "取消", action: close)
                .font(V2DeskType.control(13, weight: .medium))
                .frame(minWidth: V2DeskMetric.mobileTapTarget, minHeight: V2DeskMetric.mobileTapTarget)
                .buttonStyle(.plain)
                .accessibilityLabel(isExporting ? "停止准备导出" : "取消导出")
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 56)
    }

    private var exportProgress: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("正在准备")
                    .font(V2DeskType.control(13, weight: .medium))
                Spacer()
                Text(progressLabel)
                    .font(V2DeskType.control(12))
                    .foregroundStyle(Color.secondary)
                    .monospacedDigit()
            }
            ProgressView(value: Double(completedChapters), total: Double(max(totalChapters, 1)))
                .tint(V2DeskPalette.color(.accent, scheme: colorScheme))
        }
        .padding(14)
        .v2IOSPaper(.card, corner: 12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("正在准备导出，\(progressLabel)")
    }

    private var progressLabel: String {
        totalChapters == 0 ? "正在读取章节" : "\(completedChapters) / \(totalChapters) 章"
    }

    private func exportToggle(_ title: String, isOn: Binding<Bool>, hint: String) -> some View {
        Toggle(isOn: isOn) {
            Text(title).font(V2DeskType.control(13.5))
        }
        .tint(V2DeskPalette.color(.accent, scheme: colorScheme))
        .frame(minHeight: V2DeskMetric.mobileTapTarget)
        .accessibilityHint(hint)
    }

    private func startExport() {
        guard let book = session.currentBook else { return }
        do { try V2ExportDraftGuard.persist(editor.persistLocalDraftIfNeeded) }
        catch { notices.publish(error); return }
        cancelExport()
        let selectedScope = scope, selectedFormat = format
        let selectedWorld = includeWorld, selectedCharacters = includeCharacters, selectedSeparate = separate
        let requested = content
        let selection: ExportSelection = switch requested {
        case .settings: .settings
        case .bibles: .prose(scope: .all, currentChapterID: nil, includeWorldview: false, includeCharacters: false)
        case .prose: .prose(scope: selectedScope, currentChapterID: currentChapterID, includeWorldview: selectedWorld, includeCharacters: selectedCharacters)
        }
        let sessionID = UUID()
        exportSessionID = sessionID
        isExporting = true
        completedChapters = 0
        totalChapters = 0
        exportTask = Task {
            defer { finishExport(sessionID: sessionID) }
            do {
                let receipt = try bookshelf.prepareExport(bookID: book.id, selection: selection)
                guard let data = await bookshelf.exportData(book, selection: selection) else { return }
                try Task.checkCancellation()
                guard isCurrentExportSession(sessionID) else { return }
                totalChapters = data.chapters.count
                completedChapters = totalChapters
                let files: [ExportFile]
                if requested == .prose {
                    let selected = V2DeskExportComposer.chapters(for: selectedScope, in: data, currentID: currentChapterID)
                    guard !selected.isEmpty else {
                        if isCurrentExportSession(sessionID) { notices.publish("这个范围没有可导出的已保存章节。") }
                        return
                    }
                    files = V2DeskExportComposer.compose(
                        data: data,
                        chapters: selected,
                        format: selectedFormat,
                        includeWorld: selectedWorld,
                        includeCharacters: selectedCharacters,
                        separateChapters: selectedSeparate
                    )
                } else {
                    files = [try requested.supplement(from: data)]
                }
                try V2ExportDraftGuard.persist(editor.persistLocalDraftIfNeeded)
                try bookshelf.validateExport(receipt)
                let preparedURLs = try V2IOSExportFiles.write(files)
                try Task.checkCancellation()
                guard isCurrentExportSession(sessionID) else { return }
                try V2ExportDraftGuard.persist(editor.persistLocalDraftIfNeeded)
                try bookshelf.validateExport(receipt)
                urls = preparedURLs
                sharing = true
            } catch is CancellationError {
                return
            } catch {
                if isCurrentExportSession(sessionID) { notices.publish(error) }
            }
        }
    }

    private func close() {
        cancelExport()
        dismiss()
    }

    private func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
        exportSessionID = nil
        isExporting = false
    }

    private func isCurrentExportSession(_ sessionID: UUID) -> Bool {
        exportSessionID == sessionID && !Task.isCancelled
    }

    private func finishExport(sessionID: UUID) {
        guard exportSessionID == sessionID else { return }
        isExporting = false
        exportTask = nil
    }
}

private struct V2IOSChoiceRow<Value: Identifiable & Hashable, Label: View>: View {
    let title: String
    let options: [Value]
    @Binding var selection: Value
    let label: (Value) -> Label
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            V2IOSSectionLabel(title: title)
            V2IOSFlowLayout(spacing: 8) {
                ForEach(options, id: \.id) { option in
                    Button { selection = option } label: {
                        label(option)
                            .font(V2DeskType.control(13, weight: .medium))
                            .padding(.horizontal, 14)
                            .frame(minHeight: V2DeskMetric.mobileTapTarget)
                            .foregroundStyle(option == selection ? V2DeskPalette.color(.accent, scheme: colorScheme) : V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                            .background(option == selection ? V2DeskPalette.color(.accent, scheme: colorScheme).opacity(0.13) : Color.clear, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .stroke(option == selection ? V2DeskPalette.color(.accent, scheme: colorScheme).opacity(0.6) : V2DeskPalette.color(.line, scheme: colorScheme), lineWidth: 1)
                            }
                    }.buttonStyle(.plain)
                        .accessibilityAddTraits(option == selection ? .isSelected : [])
                }
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
}

// MARK: - v2.1 search and project packages

/// Search is intentionally a server request rather than a download-and-filter
/// of cached manuscripts.  This keeps snippets within the Backend's visible
/// content boundary and makes the offline limitation explicit to the author.
struct V2IOSSearchSheet: View {
    let openChapter: (ChapterSummary, V2IOSChapterSearchHit?) -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var inspiration: InspirationCreatorStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var notices: NoticeBus
    @EnvironmentObject private var sync: ClientSyncStore
    @State private var query = ""
    @State private var allBooks = false
    @State private var showingWorld = false
    @State private var submittedQuery = ""
    @State private var results: [SearchResult] = []
    @State private var isSearching = false
    @State private var hasSearched = false
    @State private var openingID: String?
    @State private var openingToken = UUID()
    @State private var characterDestinationID: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        TextField("书名、章节、Bible、正文、人物、世界观或备注", text: $query)
                            .textInputAutocapitalization(.never)
                            .submitLabel(.search)
                            .onSubmit { startSearch() }
                        if isSearching { ProgressView() }
                    }
                    if session.currentBook != nil {
                        Picker("范围", selection: $allBooks) {
                            Text("本书").tag(false)
                            Text("全部书籍").tag(true)
                        }.pickerStyle(.segmented).disabled(isSearching || openingID != nil)
                        .onChange(of: allBooks) { results = []; hasSearched = false }
                    }
                    Button("搜索", action: startSearch)
                        .disabled(query.v2IOSTrimmed.isEmpty || isSearching || openingID != nil || !sync.networkActionsAvailable)
                } footer: {
                    Text("搜索已保存的内容。")
                    if !sync.networkActionsAvailable { V2DeskOfflineExplanation() }
                }

                if hasSearched {
                    Section(results.isEmpty ? "没有找到结果" : "结果") {
                        ForEach(results) { result in
                            Button { Task { await open(result) } } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 7) {
                                        Image(systemName: resultSymbol(result))
                                            .foregroundStyle(V2DeskPalette.color(.accent, scheme: .light))
                                            .frame(width: 16)
                                        Text(result.title.v2IOSTrimmed.isEmpty ? resultType(result) : result.title)
                                            .font(V2DeskType.control(14, weight: .medium))
                                            .lineLimit(1)
                                        Spacer()
                                        if openingID == result.id { ProgressView() }
                                    }
                                    if let snippet = result.snippet, !snippet.v2IOSTrimmed.isEmpty {
                                        Text(snippet)
                                            .font(V2DeskType.prose(12.5))
                                            .foregroundStyle(Color.secondary)
                                            .lineLimit(3)
                                    }
                                    Text(resultType(result))
                                        .font(V2DeskType.control(10.5))
                                        .foregroundStyle(Color.secondary)
                                }
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(openingID != nil || !sync.networkActionsAvailable)
                        }
                    }
                }
            }
            .v2IOSNoticeOverlay()
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成", action: dismiss.callAsFunction) }
            }
        }
        .v2IOSPage()
        .sheet(isPresented: Binding(
            get: { characterDestinationID != nil },
            set: { if !$0 { characterDestinationID = nil } }
        )) {
            V2IOSCharactersView(initialCharacterID: characterDestinationID)
        }
        .sheet(isPresented: $showingWorld) { V2IOSWorldEditorView() }
        .onDisappear { openingToken = UUID() }
    }

    private func startSearch() {
        guard !query.v2IOSTrimmed.isEmpty, !isSearching, openingID == nil else { return }
        isSearching = true
        submittedQuery = query.v2IOSTrimmed
        let bookID = allBooks ? nil : session.currentBook?.id
        results = []
        hasSearched = true
        Task {
            defer { isSearching = false }
            do {
                results = try await session.api.search(query: submittedQuery, bookID: bookID)
                    .items
            } catch {
                results = []
                notices.publish(error)
            }
        }
    }

    private func open(_ result: SearchResult) async {
        guard openingID == nil else { return }
        let token = UUID()
        openingToken = token
        let previousContext = session.bookContextID
        let previousNavigation = workspace.chapterNavigationID
        let query = submittedQuery
        var ownedContext = previousContext
        openingID = result.id
        defer { if openingToken == token { openingID = nil } }
        do {
            let book: Book = try await session.api.request("/books/\(result.bookId)")
            guard book.id == result.bookId, !Task.isCancelled, openingToken == token,
                  session.bookContextID == previousContext, workspace.chapterNavigationID == previousNavigation else { return }
            let chapter: Chapter?
            if let chapterID = result.chapterId {
                let value: Chapter = try await session.api.request("/chapters/\(chapterID)")
                guard value.id == chapterID, value.bookId == book.id else { return }
                chapter = value
            } else {
                chapter = nil
            }
            guard !Task.isCancelled, openingToken == token, session.bookContextID == previousContext,
                  workspace.chapterNavigationID == previousNavigation else { return }
            if session.currentBook?.id != book.id {
                guard BookNavigation.prepare(editor: editor, workspace: workspace, characters: characters, inspiration: inspiration) else { return }
            }
            session.currentBook = sync.overlayBook(book)
            let contextID = session.bookContextID
            ownedContext = contextID
            if result.field == "worldview" { showingWorld = true; return }
            if let characterID = result.characterId {
                await characters.load(bookId: book.id)
                guard !Task.isCancelled, openingToken == token, session.bookContextID == contextID else { return }
                guard characters.characters.contains(where: { $0.id == characterID }) else {
                    throw APIError.http(404, "人物已不存在")
                }
                characters.selectedCharacterId = characterID
                characterDestinationID = characterID
                return
            }
            if let chapter {
                let summary = ChapterSummary(
                    id: chapter.id, bookId: chapter.bookId, index: chapter.index, title: chapter.title,
                    status: chapter.status, source: chapter.source, updatedAt: chapter.updatedAt,
                    contentRevision: chapter.contentRevision
                )
                let hit = V2IOSChapterSearchHit.Field(rawValue: result.field ?? "").map {
                    V2IOSChapterSearchHit(field: $0, query: query)
                }
                openChapter(summary, hit)
            }
            dismiss()
        } catch {
            guard openingToken == token, session.bookContextID == ownedContext else { return }
            notices.publish(error)
        }
    }

    private func resultType(_ result: SearchResult) -> String { result.fieldLabel }

    private func resultSymbol(_ result: SearchResult) -> String {
        switch result.type {
        case "book": "books.vertical"
        case "chapter": "doc.text"
        case "character": "person"
        default: "magnifyingglass"
        }
    }
}

struct V2IOSProjectPackageSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var bookshelf: BookshelfStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var notices: NoticeBus
    @EnvironmentObject private var sync: ClientSyncStore
    @State private var preparingExport = false
    @State private var importing = false
    @State private var showingImporter = false
    @State private var sharingURL: URL?
    @State private var showingShare = false

    var body: some View {
        NavigationStack {
            List {
                Section("完整备份") {
                    Text("备份当前书的章节、Bible、正文、世界观、人物卡及关联，以及本书的人格与模型设置。访问密钥、全局模型设置和内部生成过程文本不会写入项目包。")
                        .font(V2DeskType.control(12.5))
                        .foregroundStyle(Color.secondary)
                    Text("备份前须保存并同步本书修改、处理冲突；正文可在章节菜单中“保存到服务器”。")
                        .font(V2DeskType.control(12.5)).foregroundStyle(Color.secondary)
                    Button(preparingExport ? "正在准备备份" : "备份当前书") { Task { await exportCurrentBook() } }
                        .disabled(preparingExport || importing || session.currentBook == nil || !sync.networkActionsAvailable)
                }
                Section("恢复为新书") {
                    Text("恢复永远新建一本书，不会覆盖服务器上已有的内容。导入会先校验格式、清单和每个文件的完整性。")
                        .font(V2DeskType.control(12.5))
                        .foregroundStyle(Color.secondary)
                    Button(importing ? "正在验证并恢复" : "选择 .ictwbook 文件") { showingImporter = true }
                        .disabled(preparingExport || importing || !sync.networkActionsAvailable)
                }
                if preparingExport || importing {
                    Section { HStack { ProgressView(); Text(preparingExport ? "正在生成并校验项目包" : "正在验证并恢复项目") } }
                }
                if !sync.networkActionsAvailable {
                    Section { V2DeskOfflineExplanation() }
                }
            }
            .v2IOSNoticeOverlay()
            .navigationTitle("项目备份与恢复")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成", action: dismiss.callAsFunction).disabled(preparingExport || importing) } }
        }
        .v2IOSPage()
        .interactiveDismissDisabled(preparingExport || importing)
        .sheet(isPresented: $showingShare) {
            if let sharingURL { V2IOSShareSheet(urls: [sharingURL]) }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.ictwProjectPackage], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task { await importProject(from: url) }
        }
    }

    private func exportCurrentBook() async {
        guard !preparingExport, !importing else { return }
        do { try V2ExportDraftGuard.persist(editor.persistLocalDraftIfNeeded) }
        catch { notices.publish(error); return }
        guard let book = session.currentBook else {
            notices.publish("请先打开一本书再备份。")
            return
        }
        preparingExport = true
        defer { preparingExport = false }
        do {
            let receipt = try bookshelf.prepareExport(bookID: book.id, selection: .project)
            guard let data = await bookshelf.exportProject(book) else { return }
            try V2ExportDraftGuard.persist(editor.persistLocalDraftIfNeeded)
            try bookshelf.validateExport(receipt)
            let filename = sanitizedFilename(book.title) + ".ictwbook"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
            try data.write(to: url, options: .atomic)
            try V2ExportDraftGuard.persist(editor.persistLocalDraftIfNeeded)
            try bookshelf.validateExport(receipt)
            sharingURL = url
            showingShare = true
        } catch {
            notices.publish(error)
        }
    }

    private func importProject(from url: URL) async {
        guard !preparingExport, !importing else { return }
        importing = true
        defer { importing = false }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard let imported = await bookshelf.importProject(data) else { return }
            let warning = imported.warnings.isEmpty ? "" : "\n\(imported.warnings.map(\.message).joined(separator: "\n"))"
            notices.publish("已恢复《\(imported.title)》为新书。\(warning)")
            dismiss()
        } catch {
            notices.publish(error)
        }
    }

    private func sanitizedFilename(_ title: String) -> String {
        let trimmed = title.v2IOSTrimmed.isEmpty ? "ICTW-项目备份" : title.v2IOSTrimmed
        return trimmed.replacingOccurrences(of: "/", with: "-")
    }
}

private extension UTType {
    static let ictwProjectPackage = UTType(filenameExtension: "ictwbook") ?? .zip
}
