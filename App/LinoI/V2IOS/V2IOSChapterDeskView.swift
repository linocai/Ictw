import SwiftUI
import UniformTypeIdentifiers

struct V2IOSChapterSearchHit: Equatable {
    enum Field: String { case bible, body, authorNote = "author_note" }

    let field: Field
    let query: String

    var face: V2DeskChapterFace { field == .body ? .manuscript : .intent }
}

@MainActor
enum V2IOSSearchDestinationRequest {
    private static var pending: (chapterID: String, navigationID: UUID, hit: V2IOSChapterSearchHit)?

    static func open(_ chapter: ChapterSummary, hit: V2IOSChapterSearchHit?, workspace: WorkspaceStore) {
        workspace.replaceCurrentDestination(with: chapter)
        guard workspace.chapterPath.last?.id == chapter.id, let hit else { return }
        pending = (chapter.id, workspace.chapterNavigationID, hit)
    }

    static func take(chapterID: String, navigationID: UUID) -> V2IOSChapterSearchHit? {
        defer { pending = nil }
        guard let pending, pending.chapterID == chapterID, pending.navigationID == navigationID else { return nil }
        return pending.hit
    }
}

struct V2IOSChapterDestinationView: View {
    let summary: ChapterSummary

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var inspiration: InspirationCreatorStore
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var characters: CharactersStore
    @StateObject private var actions = V2IOSChapterActionCoordinator()
    @StateObject private var reading = V31ReadingStore()
    @AppStorage("ictw.ios.recentBook", store: DebugRuntimeConfiguration.defaults) private var recentBookID = ""
    @AppStorage("ictw.ios.recentChapter", store: DebugRuntimeConfiguration.defaults) private var recentChapterID = ""
    @AppStorage("ictw.ios.recentChapterTitle", store: DebugRuntimeConfiguration.defaults) private var recentChapterTitle = ""
    @AppStorage("ictw.ios.recentChapterIndex", store: DebugRuntimeConfiguration.defaults) private var recentChapterIndex = 0
    @AppStorage("ictw.ios.recentChapterFinalized", store: DebugRuntimeConfiguration.defaults) private var recentChapterFinalized = false
    @State private var loadFailed = false
    @State private var readSearch: V2IOSChapterSearchHit?

    var body: some View {
        Group {
            if let chapter = editor.currentChapter, chapter.id == summary.id {
                V2IOSChapterDeskView(chapter: chapter, actions: actions, reading: reading, search: readSearch)
                    .id(summary.id)
            } else {
                VStack(spacing: 14) {
                    HStack {
                        V2IOSBackButton(action: returnToDirectory, label: "目录")
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    Divider()
                    Spacer()
                    if loadFailed {
                        ContentUnavailableView("无法读取章节", systemImage: "doc.text",
                                               description: Text("请返回目录重试。"))
                    } else {
                        ProgressView("读取章节…")
                    }
                    Spacer()
                }
                .v2IOSPage()
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden()
        .v2IOSNoticeOverlay()
        .task(id: summary.id) {
            let navigationID = workspace.chapterNavigationID
            loadFailed = false
            readSearch = V2IOSSearchDestinationRequest.take(chapterID: summary.id, navigationID: navigationID)
            inspiration.clearIfChapterChanged(to: summary.id)
            if editor.currentChapter?.id != summary.id { await editor.load(summary) }
            guard !Task.isCancelled, workspace.chapterNavigationID == navigationID,
                  workspace.chapterPath.last?.id == summary.id else { return }
            guard let chapter = editor.currentChapter, chapter.id == summary.id else {
                loadFailed = true
                return
            }
            remember(chapter)
            if let book = session.currentBook, book.id == summary.bookId { await characters.load(bookId: book.id) }
        }
        .onChange(of: editor.currentChapter) { previous, chapter in
            guard let chapter, chapter.id == summary.id, workspace.chapterPath.last?.id == summary.id else { return }
            if previous?.id != chapter.id || previous?.title != chapter.title || previous?.status != chapter.status
                || previous?.contentRevision != chapter.contentRevision {
                remember(chapter)
            }
        }
        .onChange(of: workspace.chapterNavigationID) { _, _ in actions.invalidate() }
        .onDisappear { actions.invalidate() }
    }

    private func returnToDirectory() {
        guard editor.persistLocalDraftIfNeeded() else { return }
        workspace.chapterPath = []
    }

    private func remember(_ chapter: Chapter) {
        workspace.upsert(chapter)
        reading.markOpened(bookID: chapter.bookId, chapterID: chapter.id)
        recentBookID = chapter.bookId
        recentChapterID = chapter.id
        recentChapterTitle = chapter.title
        recentChapterIndex = chapter.index
        recentChapterFinalized = chapter.status == "finalized"
    }
}

struct V2IOSChapterDeskView: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var inspiration: InspirationCreatorStore
    @EnvironmentObject private var sync: ClientSyncStore
    @EnvironmentObject private var notices: NoticeBus
    @FocusState private var focusedField: V2IOSChapterField?
    @ObservedObject var reading: V31ReadingStore
    @State private var face: V2DeskChapterFace
    @State private var searchQuery = ""
    @State private var noteSearchQuery = ""
    @State private var immersive = false
    @State private var sheet: DeskSheet?
    @State private var inspirationDetent = V2IOSInspirationPresentation.compactDetent
    @State private var acceptance: Acceptance?
    @State private var showingAcceptance = false
    @State private var draftEdit: V31DraftEdit?
    @State private var editMode = EditMode.paragraphs
    @State private var selectedParagraphs: Set<Int> = []
    @State private var editedText = ""
    @State private var showingDiscard = false
    @State private var importingDraft = false
    @State private var creatingChapter = false

    let chapter: Chapter
    let search: V2IOSChapterSearchHit?
    @ObservedObject var actions: V2IOSChapterActionCoordinator

    init(chapter: Chapter, actions: V2IOSChapterActionCoordinator, reading: V31ReadingStore,
         search: V2IOSChapterSearchHit?) {
        self.chapter = chapter
        self.actions = actions
        self.reading = reading
        self.search = search
        _face = State(initialValue: search?.face ?? (chapter.draftText.v2IOSTrimmed.isEmpty ? .intent : .manuscript))
        _searchQuery = State(initialValue: search?.field == .authorNote ? "" : search?.query ?? "")
    }

    private enum DeskSheet: String, Identifiable {
        case people, background, evidence, appearance, inspiration, bookSettings, globalSettings, export, authorNote, saveDetails
        var id: Self { self }
    }

    private enum EditMode: Hashable { case paragraphs, fullText }

    private struct Acceptance {
        let chapter: Chapter
        let overrideChecker: Bool
        let allowShortDraft: Bool
        let warning: String
    }

    var body: some View {
        let snapshot = V2DeskPresentation.make(source)
        VStack(spacing: 0) {
            if draftEdit != nil {
                editHeader
                editContent
                editDock
            } else {
                if !immersive {
                    chapterHeader(snapshot)
                    if let banner = snapshot.taskBanner,
                       !(hasBody && face == .manuscript && banner.action != .openReaderBackground && banner.action != .openSettings
                            && [.checking, .checkerUnavailable, .proseUpdated].contains(banner.kind)) {
                        V2IOSTaskBanner(banner: banner, perform: perform,
                            networkActionsAvailable: sync.networkActionsAvailable && !actions.busy && !editor.isSaving)
                    }
                }
                if face == .intent {
                    V2IOSIntentFace(chapter: chapter, focusedField: $focusedField, canEdit: canEdit,
                                    searchQuery: searchQuery,
                                    openPeople: { present(.people) }, openBackground: { present(.background) },
                                    openInspiration: { present(.inspiration) })
                    if focusedField == nil { bibleDock(snapshot) }
                } else if hasBody {
                    if !immersive && !isFinalized { checkerLine(snapshot) }
                    V2IOSManuscriptFace(chapter: chapter, reading: reading, immersive: immersive,
                                        searchQuery: searchQuery, toggleImmersive: toggleImmersive)
                    if !immersive { manuscriptDock }
                } else {
                    emptyManuscript
                }
            }
        }
        .v2IOSPage()
        .sheet(item: $sheet, content: sheetView)
        .confirmationDialog("接受并定稿？", isPresented: $showingAcceptance, titleVisibility: .visible, presenting: acceptance) { item in
            Button(item.warning.isEmpty ? "确定定稿" : "仍然定稿") {
                performAcceptance(item)
            }
            Button("取消", role: .cancel) {}
        } message: { item in
            Text(item.warning.isEmpty ? "将当前正文作为第 \(item.chapter.index) 章定稿。" : item.warning)
        }
        .confirmationDialog(V2DeskRewriteConfirmation.title, isPresented: $actions.showingRewrite, titleVisibility: .visible) {
            Button("重新生成", action: confirmRegeneration)
            Button("取消", role: .cancel) { actions.invalidate() }
        } message: {
            Text(V2DeskRewriteConfirmation.message)
        }
        .confirmationDialog(V2DeskReopenConfirmation.title, isPresented: $actions.showingReopen, titleVisibility: .visible) {
            Button("重新编辑", action: confirmReopen)
            Button("取消", role: .cancel) { actions.invalidate() }
        } message: {
            Text(V2DeskReopenConfirmation.message(
                hasLaterChapters: workspace.chapters.contains(where: { $0.index > chapter.index })))
        }
        .confirmationDialog(V2DeskDeleteConfirmation.title, isPresented: $actions.showingDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive, action: confirmDelete)
            Button("取消", role: .cancel) { actions.invalidate() }
        } message: { Text(V2DeskDeleteConfirmation.message) }
        .confirmationDialog("放弃修改？", isPresented: $showingDiscard, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive, action: finishEditing)
            Button("继续编辑", role: .cancel) {}
        } message: { Text("保留进入编辑前的正文。") }
        .fileImporter(isPresented: $importingDraft, allowedContentTypes: [.plainText]) { result in
            importDraft(result)
        }
        .onChange(of: chapter.draftText) { old, new in
            guard !new.v2IOSTrimmed.isEmpty, draftEdit == nil else { return }
            if old.v2IOSTrimmed.isEmpty || editor.writingPhase.isActive && face == .intent { selectFace(.manuscript) }
        }
        .onChange(of: editMode) { _, _ in
            selectedParagraphs = []
            focusedField = nil
        }
        .onChange(of: search, initial: true) { _, search in
            guard let search else { return }
            selectFace(search.face)
            if search.field == .authorNote {
                present(.authorNote, noteQuery: search.query)
            } else {
                searchQuery = search.query
            }
        }
        .onDisappear {
            if editor.currentChapter?.id == chapter.id { editor.persistLocalDraftIfNeeded() }
        }
    }

    private var isFinalized: Bool { chapter.status == "finalized" }
    private var hasBody: Bool { !chapter.draftText.v2IOSTrimmed.isEmpty }
    private var canEdit: Bool {
        editor.currentChapter?.id == chapter.id && ChapterEditingPolicy.canEdit(editor.currentChapter)
            && actions.canMutate(editor: editor) && !actions.busy
    }
    private var canSubmit: Bool {
        canEdit && sync.networkActionsAvailable && !editor.isLoading && !editor.pollingConnectionInterrupted
    }

    private var source: V2DeskEditorSource {
        V2DeskEditorSource(
            chapter: chapter, writingPhase: editor.writingPhase, checkerResult: editor.checkerResult,
            checkerAppliesToVisibleDraft: editor.checkerAppliesToVisibleDraft,
            checkerRefreshing: editor.checkerRefreshing, staleCheckedSnapshot: editor.staleCheckedSnapshot,
            saveState: editor.saveState, connectionInterrupted: editor.pollingConnectionInterrupted,
            taskMonitoringMessage: editor.taskMonitoringMessage, preflightAcceptanceMessage: editor.preflightAcceptanceMessage,
            checkerTarget: editor.checkerTarget, taskKind: editor.taskKind, canCancelJob: editor.canCancelJob,
            isLastChapterInBook: V2DeskChapterPosition.isLastChapter(chapter.id, in: workspace.chapters)
        )
    }

    private func chapterHeader(_ snapshot: V2DeskSnapshot) -> some View {
        HStack(spacing: 4) {
            V2IOSBackButton(action: returnToDirectory, label: "目录")
                .frame(maxWidth: .infinity, alignment: .leading)
            Picker("章节页面", selection: Binding(get: { face }, set: selectFace)) {
                Text("Bible").tag(V2DeskChapterFace.intent)
                Text("正文").tag(V2DeskChapterFace.manuscript)
            }
            .pickerStyle(.segmented)
            .frame(width: 142)
            HStack(spacing: 0) {
                if focusedField != nil {
                    Button("完成") { focusedField = nil }
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                } else {
                    if face == .manuscript && hasBody {
                        Button { present(.appearance) } label: {
                            Text("Aa").font(.system(size: 17, weight: .semibold, design: .serif))
                                .frame(minWidth: 40, minHeight: 44)
                        }
                        .accessibilityLabel("阅读设置")
                    }
                    chapterMenu(snapshot)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 51)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func chapterMenu(_ snapshot: V2DeskSnapshot) -> some View {
        Menu {
            if face == .manuscript && hasBody {
                Button("沉浸阅读", systemImage: "arrow.up.left.and.arrow.down.right", action: toggleImmersive)
                if editor.canUndoDraftEdit && !isFinalized {
                    Button("撤销上次删改", systemImage: "arrow.uturn.backward", action: undoEdit).disabled(!canEdit)
                }
                Button("本章背景", systemImage: "square.stack") { present(.background) }
                if !isFinalized {
                    if let previous = V2DeskReadingOrder.previous(after: chapter.id, in: workspace.chapters) {
                        Button("上一章", systemImage: "chevron.left") { navigate(to: previous) }
                    }
                    if let next = V2DeskReadingOrder.next(after: chapter.id, in: workspace.chapters) {
                        switch next {
                        case .read(let chapter), .write(let chapter):
                            Button("下一章", systemImage: "chevron.right") { navigate(to: chapter) }
                        case .startNewChapter:
                            EmptyView()
                        }
                    }
                }
            }
            Button("作者备注", systemImage: "note.text") { present(.authorNote) }
            if !isFinalized {
                Button("导入已有正文", systemImage: "square.and.arrow.down") { importingDraft = true }
                    .disabled(!canEdit)
                if let title = V2IOSChapterInteractionPolicy.saveTitle(state: editor.saveState, online: sync.networkActionsAvailable) {
                    Button(title, systemImage: "square.and.arrow.down", action: saveChapter).disabled(!canEdit)
                }
            } else {
                Button("重新编辑", systemImage: "square.and.pencil") { requestReopen() }
                    .disabled(!sync.networkActionsAvailable || actions.busy || !actions.canMutate(editor: editor))
            }
            if hasBody { Button("导出本章正文", systemImage: "square.and.arrow.up") { present(.export) } }
            Button("本书设置", systemImage: "gear") { present(.bookSettings) }
            if snapshot.commands.canDelete {
                Button("删除本章", systemImage: "trash", role: .destructive) { actions.showingDelete = true }
                    .disabled(!sync.networkActionsAvailable || actions.busy || !actions.canMutate(editor: editor))
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(V2IOSColors.blue)
                .font(.system(size: 25, weight: .light))
                .frame(minWidth: 36, minHeight: 44)
        }
        .accessibilityLabel("更多章节操作")
    }

    private func bibleDock(_ snapshot: V2DeskSnapshot) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Bible \(chapter.userPrompt.filter { !$0.isWhitespace }.count) 字")
                if editor.saveState.failureMessage != nil {
                    Button { present(.saveDetails) } label: {
                        Label(editor.saveState.label, systemImage: "exclamationmark.circle")
                    }
                } else {
                    Label(editor.saveState.label, systemImage: editor.saveState == .synced ? "checkmark.icloud" : "icloud")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if isFinalized {
                V2IOSDeskButton("阅读正文", symbol: "book", style: .primary) { selectFace(.manuscript) }
            } else if !editor.writingPhase.isActive {
                V2IOSDeskButton(hasBody ? "重新生成" : "生成正文", symbol: hasBody ? "arrow.clockwise" : "sparkles",
                                style: .primary, minimumWidth: 136,
                                disabled: !canSubmit || chapter.userPrompt.v2IOSTrimmed.isEmpty) {
                    if hasBody { requestRegeneration() } else { perform(.generate) }
                }
            } else if snapshot.taskBanner?.action == nil, editor.canCancelJob {
                V2IOSDeskButton("取消生成", style: .outline) { perform(.cancelGeneration) }
            }
        }
        .v2IOSDock()
    }

    private func checkerLine(_ snapshot: V2DeskSnapshot) -> some View {
        let check = checkerPresentation(snapshot)
        return HStack(spacing: 8) {
            Text("\(chapter.draftText.filter { !$0.isWhitespace }.count) 字")
                .foregroundStyle(.secondary)
            if check.isRunning {
                ProgressView().controlSize(.small)
                Text(check.title).foregroundStyle(.secondary)
            } else {
                Button {
                    if check.opensEvidence { present(.evidence) } else { perform(.rerunChecker) }
                } label: {
                    Label(check.title, systemImage: check.icon)
                        .fontWeight(.medium).foregroundStyle(check.color)
                        .frame(minHeight: 39)
                }
                .buttonStyle(.plain)
                .disabled(!check.opensEvidence && !canSubmit)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, minHeight: 40)
        .background(check.color.opacity(check.opensEvidence ? 0.08 : 0.035))
        .overlay(alignment: .bottom) { Divider() }
    }

    private func checkerPresentation(_ snapshot: V2DeskSnapshot) -> (title: String, icon: String, color: Color, opensEvidence: Bool, isRunning: Bool) {
        let status = snapshot.checkerStatus
        switch status {
        case .checking:
            return (status.title, "clock", .secondary, false, true)
        case .passed:
            return (status.title, "checkmark.circle", .green, true, false)
        case .issues:
            return (status.title, "info.circle", .orange, true, false)
        case .unavailable:
            return ("检查未完成 · 查看", "exclamationmark.circle", .red, true, false)
        case .draftChanged, .inputsChanged, .unchecked:
            return (status.title, "arrow.clockwise", V2IOSColors.blue, false, false)
        }
    }

    private var manuscriptDock: some View {
        HStack(spacing: 8) {
            if isFinalized {
                if let previous = V2DeskReadingOrder.previous(after: chapter.id, in: workspace.chapters) {
                    V2IOSDeskButton("上一章", symbol: "chevron.left", style: .outline) { navigate(to: previous) }
                } else {
                    V2IOSDeskButton("目录", symbol: "list.bullet", style: .outline, action: returnToDirectory)
                }
                Spacer(minLength: 0)
                if let next = V2DeskReadingOrder.next(after: chapter.id, in: workspace.chapters) {
                    switch next {
                    case .read(let chapter), .write(let chapter):
                        V2IOSDeskButton("下一章", symbol: "chevron.right", style: .primary) { navigate(to: chapter) }
                    case .startNewChapter:
                        V2IOSDeskButton("写下一章", symbol: "plus", style: .primary,
                                       disabled: creatingChapter || !sync.networkActionsAvailable, action: createNextChapter)
                    }
                }
            } else {
                V2IOSDeskButton("删改", symbol: "square.and.pencil", disabled: !canEdit) { beginEditing(.paragraphs) }
                Spacer(minLength: 0)
                V2IOSDeskButton("重新生成", style: .outline, disabled: !canSubmit) { requestRegeneration() }
                V2IOSDeskButton("接受并定稿", style: .primary, disabled: !canSubmit, action: requestAcceptance)
            }
        }
        .v2IOSDock()
    }

    private var emptyManuscript: some View {
        VStack(spacing: 17) {
            Spacer()
            Image(systemName: "book").font(.system(size: 35, weight: .light)).foregroundStyle(V2IOSColors.blue)
            Text("还没有正文").font(.title2.weight(.semibold))
            Text("写好本章 Bible，生成后就可以在这里阅读。")
                .font(.subheadline).foregroundStyle(.secondary)
            V2IOSDeskButton("返回 Bible", symbol: "square.and.pencil", style: .primary) { selectFace(.intent) }
            if !isFinalized {
                Button("编辑或粘贴已有正文") { beginEditing(.fullText) }
                    .frame(minHeight: 44).disabled(!canEdit)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
    }

    private var editedParagraphs: V31DraftEdit? {
        guard let draftEdit else { return nil }
        return V31DraftEdit(chapterID: draftEdit.chapterID, editorID: draftEdit.editorID,
            localRevision: draftEdit.localRevision, originalText: editedText)
    }

    private var editHeader: some View {
        HStack(spacing: 10) {
            Button("取消", action: cancelEdit).frame(minWidth: 44, minHeight: 44)
            Spacer(minLength: 0)
            Picker("删改方式", selection: $editMode) {
                Text("删段").tag(EditMode.paragraphs)
                Text("编辑全文").tag(EditMode.fullText)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 174)
            .disabled(editedText.v2IOSTrimmed.isEmpty)
            Spacer(minLength: 0)
            Button("完成", action: commitEdit)
                .fontWeight(.semibold)
                .frame(minWidth: 44, minHeight: 44)
                .disabled(!selectedParagraphs.isEmpty ||
                    (editedText.v2IOSTrimmed.isEmpty && editedText != draftEdit?.originalText))
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 51)
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder private var editContent: some View {
        if editMode == .fullText {
            TextEditor(text: $editedText)
                .font(.system(.body, design: .serif))
                .lineSpacing(7)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 18).padding(.vertical, 10)
                .focused($focusedField, equals: .manuscript)
                .accessibilityLabel("编辑正文")
        } else if let editedParagraphs {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(editedParagraphs.paragraphs) { paragraph in
                        let isSelected = selectedParagraphs.contains(paragraph.id)
                        Button {
                            if isSelected { selectedParagraphs.remove(paragraph.id) }
                            else { selectedParagraphs.insert(paragraph.id) }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(isSelected ? Color.red : .secondary)
                                Text(paragraph.text).font(.system(.body, design: .serif)).lineSpacing(6)
                                    .foregroundStyle(isSelected ? Color.red : .primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(10)
                            .background(isSelected ? Color.red.opacity(0.09) : .clear,
                                        in: RoundedRectangle(cornerRadius: 10))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(20)
            }
        }
    }

    private var editDock: some View {
        HStack {
            if editMode == .paragraphs {
                Text(selectedParagraphs.isEmpty ? "点选要删除的段落" : "已选 \(selectedParagraphs.count) 段")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                V2IOSDeskButton("删除选中段落", symbol: "trash", style: .danger,
                    disabled: selectedParagraphs.isEmpty || selectedParagraphs.count == editedParagraphs?.paragraphs.count,
                    action: commitDeletion)
            } else {
                Spacer(minLength: 0)
                V2IOSDeskButton("保存修改", symbol: "checkmark", style: .primary,
                    disabled: editedText.v2IOSTrimmed.isEmpty, action: commitEdit)
            }
        }
        .v2IOSDock()
    }

    @ViewBuilder private func sheetView(_ sheet: DeskSheet) -> some View {
        switch sheet {
        case .people:
            V2IOSReferencePeopleSheet(chapter: chapter, actions: actions)
        case .background:
            NavigationStack {
                V2IOSReaderBackgroundFace(actions: actions, cancelRefresh: { perform(.cancelGeneration) })
                    .v2IOSDeskSheetTitle("本章背景")
            }
            .task(id: chapter.id) {
                guard sync.networkActionsAvailable, editor.currentChapter?.id == chapter.id else { return }
                await editor.loadReaderBackground()
            }
        case .evidence:
            NavigationStack {
                V2IOSEvidenceFace(snapshot: V2DeskPresentation.make(source), actions: actions)
                    .v2IOSDeskSheetTitle("检查结果")
            }
        case .appearance:
            V2IOSReadingSettings(reading: reading, enterImmersive: toggleImmersive)
                .presentationDetents([.medium, .large])
        case .inspiration:
            V2IOSInspirationSheet(selectedDetent: $inspirationDetent)
                .environmentObject(actions)
                .presentationDetents([V2IOSInspirationPresentation.compactDetent, .large], selection: $inspirationDetent)
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(V2DeskMetric.sheetCornerRadius)
        case .bookSettings:
            V2IOSBookSettingsView()
        case .globalSettings:
            V2IOSSettingsView()
        case .export:
            V2IOSExportSheet(currentChapterID: chapter.id, scope: .current)
        case .authorNote:
            V2IOSAuthorNoteSheet(text: Binding(get: { editor.currentChapter?.authorNote ?? "" }, set: { value in
                guard canEdit else { return }
                editor.editString(\.authorNote, value: value)
            }), canEdit: canEdit, query: noteSearchQuery)
            .onDisappear { if editor.currentChapter?.id == chapter.id { editor.persistLocalDraftIfNeeded() } }
        case .saveDetails:
            NoticeDetailSheet(title: editor.saveState.label, message: editor.saveState.failureMessage ?? "")
        }
    }

    private func present(_ sheet: DeskSheet, noteQuery: String = "") {
        focusedField = nil
        if sheet == .authorNote { noteSearchQuery = noteQuery }
        if sheet == .inspiration { inspirationDetent = V2IOSInspirationPresentation.compactDetent }
        self.sheet = sheet
    }

    private func selectFace(_ face: V2DeskChapterFace) {
        focusedField = nil
        searchQuery = ""
        self.face = face
        immersive = false
    }

    private func toggleImmersive() {
        guard face == .manuscript, hasBody, draftEdit == nil else { return }
        immersive.toggle()
    }

    private func returnToDirectory() {
        guard editor.persistLocalDraftIfNeeded() else { return }
        workspace.chapterPath = []
    }

    private func navigate(to summary: ChapterSummary) {
        guard editor.persistLocalDraftIfNeeded() else { return }
        workspace.replaceCurrentDestination(with: summary)
    }

    private func createNextChapter() {
        guard !creatingChapter, sync.networkActionsAvailable, editor.persistLocalDraftIfNeeded() else { return }
        creatingChapter = true
        Task {
            defer { creatingChapter = false }
            await workspace.createChapter(replacingCurrentDestination: true)
        }
    }

    private func saveChapter() {
        focusedField = nil
        guard canEdit else { return }
        if sync.networkActionsAvailable {
            runOwned { _ in if let chapter = await editor.save() { workspace.upsert(chapter) } }
        } else {
            editor.persistLocalDraftIfNeeded()
        }
    }

    private func requestAcceptance() {
        guard canSubmit, hasBody, let current = editor.currentChapter else { return }
        let checkerWarning = !editor.checkerAppliesToVisibleDraft || editor.checkerResult?.displayVerdict != "passed"
        let isShort = editor.requiresShortDraftConfirmation
        let warning = [
            checkerWarning ? "当前正文没有有效的通过结论。" : nil,
            isShort ? "正文不足 4,000 字，请确认仍要定稿。" : nil
        ].compactMap { $0 }.joined(separator: "\n")
        acceptance = Acceptance(chapter: current, overrideChecker: checkerWarning, allowShortDraft: isShort, warning: warning)
        showingAcceptance = true
    }

    private func performAcceptance(_ item: Acceptance) {
        let currentRequiresOverride = !editor.checkerAppliesToVisibleDraft || editor.checkerResult?.displayVerdict != "passed"
        guard editor.currentChapter == item.chapter, canSubmit,
              item.overrideChecker || !currentRequiresOverride else { return }
        runOwned { _ in
            guard editor.currentChapter == item.chapter else { return }
            if let chapter = await editor.accept(overrideChecker: item.overrideChecker, allowShortDraft: item.allowShortDraft) {
                workspace.upsert(chapter)
            }
        }
    }

    private func requestRegeneration() {
        guard canSubmit, hasBody else { return }
        guard !chapter.userPrompt.v2IOSTrimmed.isEmpty else {
            selectFace(.intent)
            focusedField = .intent
            return
        }
        actions.requestConfirmation(reopen: false, chapter: chapter, editor: editor, session: session, workspace: workspace)
    }

    private func requestReopen() {
        actions.requestConfirmation(reopen: true, chapter: chapter, editor: editor, session: session, workspace: workspace)
    }

    private func confirmRegeneration() {
        actions.confirm(reopen: false, editor: editor, session: session, workspace: workspace)
    }

    private func confirmReopen() {
        actions.confirm(reopen: true, editor: editor, session: session, workspace: workspace) {
            selectFace(.intent)
        }
    }

    private func beginEditing(_ mode: EditMode) {
        guard canEdit, let edit = editor.beginDraftEdit() else { return }
        draftEdit = edit
        editedText = edit.originalText
        editMode = mode
        selectedParagraphs = []
    }

    private func commitEdit() {
        guard let draftEdit, selectedParagraphs.isEmpty else { return }
        if editedText == draftEdit.originalText {
            finishEditing()
            return
        }
        guard !editedText.v2IOSTrimmed.isEmpty, draftIsCurrent(draftEdit) else { return }
        if editor.applyDraftEdit(editedText, basedOn: draftEdit) { didEdit() }
    }

    private func commitDeletion() {
        guard let draftEdit, let editedParagraphs, draftIsCurrent(draftEdit) else { return }
        if editedText == draftEdit.originalText {
            if editor.deleteDraftParagraphs(selectedParagraphs, basedOn: draftEdit) { didEdit() }
        } else if let body = editedParagraphs.removingParagraphs(selectedParagraphs),
                  editor.applyDraftEdit(body, basedOn: draftEdit) {
            didEdit()
        }
    }

    private func draftIsCurrent(_ draft: V31DraftEdit) -> Bool {
        guard editor.beginDraftEdit() == draft else {
            notices.publish("当前正文或资料已变化，请核对后重新打开删改。")
            return false
        }
        return true
    }

    private func undoEdit() {
        guard canEdit, editor.undoDraftEdit() else { return }
        notices.publish("已还原修改前的正文。")
    }

    private func didEdit() {
        finishEditing()
        selectFace(.manuscript)
        notices.publish("正文修改已保存在本机，可重新检查。")
    }

    private func cancelEdit() {
        if editedText != draftEdit?.originalText { showingDiscard = true }
        else { finishEditing() }
    }

    private func finishEditing() {
        focusedField = nil
        draftEdit = nil
        selectedParagraphs = []
        editedText = ""
    }

    private func importDraft(_ result: Result<URL, any Error>) {
        guard case .success(let url) = result, canEdit, let edit = editor.beginDraftEdit() else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard !text.v2IOSTrimmed.isEmpty else { notices.publish("文件中没有正文。"); return }
            draftEdit = edit
            editedText = text
            selectedParagraphs = []
            editMode = .fullText
        } catch {
            notices.publish("无法读取正文，请选用 UTF-8 编码的文本文件。")
        }
    }

    private func perform(_ action: V2DeskPrimaryAction) {
        guard editor.currentChapter?.id == chapter.id, !actions.busy, !editor.isSaving,
              !action.requiresNetwork || sync.networkActionsAvailable else { return }
        switch action {
        case .generate, .retryGeneration:
            if hasBody { requestRegeneration(); return }
            if chapter.userPrompt.v2IOSTrimmed.isEmpty { selectFace(.intent); return }
            guard canSubmit else { return }
            runOwned { context in
                if let generated = await editor.generate(continuationIsCurrent: {
                    actions.owns(context, editor: editor, session: session, workspace: workspace)
                }), actions.owns(context, editor: editor, session: session, workspace: workspace) {
                    workspace.upsert(generated)
                }
            }
        case .cancelGeneration:
            runOwned { _ in if let chapter = await editor.cancelWriting() { workspace.upsert(chapter) } }
        case .rerunChecker:
            guard canSubmit else { return }
            runOwned { _ in _ = await editor.rerunChecker() }
        case .accept, .acceptWithWarning: requestAcceptance()
        case .startNewChapter: createNextChapter()
        case .refreshTaskStatus:
            runOwned { _ in if let chapter = await editor.refreshTaskStatus() { workspace.upsert(chapter) } }
        case .openSettings: present(.globalSettings)
        case .openReaderBackground: present(.background)
        case .none: break
        }
    }
    private func runOwned(_ operation: @escaping @MainActor (ChapterInteractionContext) async -> Void) {
        guard let context = actions.context(chapterID: chapter.id, bookID: chapter.bookId,
                                            editor: editor, session: session, workspace: workspace) else { return }
        actions.run(editor: editor) {
            guard actions.owns(context, editor: editor, session: session, workspace: workspace) else { return }
            await operation(context)
        }
    }

    /// Refreshing a deleted/rejected row never owns navigation. Returning to
    /// the rail additionally requires the original path and the Store's
    /// cleared editor; a late DELETE must leave a newer chapter in place.
    private func confirmDelete() {
        guard sync.networkActionsAvailable, actions.canMutate(editor: editor),
              V2DeskChapterPosition.isLastChapter(chapter.id, in: workspace.chapters) else { return }
        let bookID = chapter.bookId
        let chapterID = chapter.id
        let receipt = V2ChapterDeletionNavigation(
            bookID: bookID, bookContextID: session.bookContextID,
            chapterID: chapterID, navigationID: workspace.chapterNavigationID
        )
        guard receipt.canBeginDeletion(
            currentBookID: session.currentBook?.id, currentBookContextID: session.bookContextID,
            currentNavigationID: workspace.chapterNavigationID,
            selectedChapterID: workspace.chapterPath.last?.id, editorChapterID: editor.currentChapter?.id
        ) else { return }
        actions.showingDelete = false
        actions.run(editor: editor) {
            guard !Task.isCancelled, receipt.canBeginDeletion(
                currentBookID: session.currentBook?.id, currentBookContextID: session.bookContextID,
                currentNavigationID: workspace.chapterNavigationID,
                selectedChapterID: workspace.chapterPath.last?.id, editorChapterID: editor.currentChapter?.id
            ) else { return }
            let deleted = await editor.deleteCurrentChapter()
            guard !Task.isCancelled, receipt.ownsBook(
                currentBookID: session.currentBook?.id, currentBookContextID: session.bookContextID
            ) else { return }
            if deleted { workspace.removeChapter(id: receipt.chapterID) }
            await workspace.refreshChapters(bookId: receipt.bookID)
            guard deleted, !Task.isCancelled, receipt.canNavigateAfterDeletion(
                currentBookID: session.currentBook?.id, currentBookContextID: session.bookContextID,
                currentNavigationID: workspace.chapterNavigationID,
                selectedChapterID: workspace.chapterPath.last?.id, editorChapterID: editor.currentChapter?.id
            ) else { return }
            workspace.chapterPath = []
        }
    }
}


@MainActor
final class V2IOSChapterActionCoordinator: ObservableObject {
    @Published var showingRewrite = false
    @Published var showingReopen = false
    @Published var showingDelete = false
    @Published private(set) var running = false
    private var receipt: ChapterInteractionContext?
    private var confirmedChapter: Chapter?
    private var requestID: UUID?

    var busy: Bool { running || showingRewrite || showingReopen || showingDelete }

    func invalidate() {
        requestID = nil
        receipt = nil
        confirmedChapter = nil
        running = false
        showingRewrite = false
        showingReopen = false
        showingDelete = false
    }

    func owns(_ context: ChapterInteractionContext, editor: ChapterEditorStore,
              session: AppSession, workspace: WorkspaceStore) -> Bool {
        context.owns(bookID: session.currentBook?.id, bookContextID: session.bookContextID,
                     chapterID: editor.currentChapter?.id, navigationID: workspace.chapterNavigationID,
                     editorContextID: editor.editingSessionID)
            && workspace.chapterPath.last?.id == context.chapterID
            && editor.currentChapter?.bookId == context.bookID
    }

    func context(chapterID: String, bookID: String, editor: ChapterEditorStore,
                 session: AppSession, workspace: WorkspaceStore) -> ChapterInteractionContext? {
        let context = ChapterInteractionContext(bookID: bookID, bookContextID: session.bookContextID,
            chapterID: chapterID, navigationID: workspace.chapterNavigationID, editorContextID: editor.editingSessionID)
        return owns(context, editor: editor, session: session, workspace: workspace) ? context : nil
    }

    func canMutate(editor: ChapterEditorStore) -> Bool {
        !V2IOSChapterInteractionPolicy.blocksChapterMutation(
            phase: editor.writingPhase, saving: editor.isSaving, checking: editor.checkerRefreshing)
    }

    func requestConfirmation(reopen: Bool, chapter: Chapter, editor: ChapterEditorStore,
                             session: AppSession, workspace: WorkspaceStore) {
        guard !busy, editor.sync.networkActionsAvailable, canMutate(editor: editor),
              editor.currentChapter == chapter,
              (chapter.status == "finalized") == reopen,
              reopen || (!chapter.draftText.v2IOSTrimmed.isEmpty && !chapter.userPrompt.v2IOSTrimmed.isEmpty),
              let context = context(chapterID: chapter.id, bookID: chapter.bookId, editor: editor,
                                    session: session, workspace: workspace) else { return }
        receipt = context
        confirmedChapter = chapter
        if reopen { showingReopen = true } else { showingRewrite = true }
    }

    func confirm(reopen: Bool, editor: ChapterEditorStore, session: AppSession, workspace: WorkspaceStore,
                 didReopen: @escaping @MainActor () -> Void = {}) {
        guard !running else { return }
        guard let receipt, let chapter = confirmedChapter, editor.currentChapter == chapter,
              (chapter.status == "finalized") == reopen,
              editor.sync.networkActionsAvailable, canMutate(editor: editor),
              owns(receipt, editor: editor, session: session, workspace: workspace) else { invalidate(); return }
        invalidate()
        run(editor: editor) {
            guard self.owns(receipt, editor: editor, session: session, workspace: workspace),
                  editor.currentChapter == chapter, self.canMutate(editor: editor) else { return }
            if reopen {
                guard let reopened = await editor.reopen(),
                      self.owns(receipt, editor: editor, session: session, workspace: workspace) else { return }
                workspace.upsert(reopened)
                didReopen()
            } else if let generated = await editor.generate(continuationIsCurrent: {
                self.owns(receipt, editor: editor, session: session, workspace: workspace)
            }), self.owns(receipt, editor: editor, session: session, workspace: workspace) {
                workspace.upsert(generated)
            }
        }
    }

    /// Lock synchronously before dispatching, including explicit save.
    func run(editor: ChapterEditorStore, operation: @escaping @MainActor () async -> Void) {
        guard !busy, !editor.isSaving, editor.sync.networkActionsAvailable else { return }
        let id = UUID()
        requestID = id
        running = true
        let editingSessionID = editor.editingSessionID
        let chapterID = editor.currentChapter?.id
        Task {
            defer { if requestID == id { running = false; requestID = nil } }
            guard requestID == id, editor.editingSessionID == editingSessionID,
                  editor.currentChapter?.id == chapterID else { return }
            await operation()
        }
    }
}
private struct V2IOSTaskBanner: View {
    let banner: V2DeskTaskBanner
    let perform: (V2DeskPrimaryAction) -> Void
    let networkActionsAvailable: Bool
    @Environment(\.colorScheme) private var colorScheme

    @State private var showingDetails = false

    var body: some View {
        HStack(spacing: 9) {
            V2DeskStatusMark(marker: marker, diameter: 7)
            VStack(alignment: .leading, spacing: 4) {
                Text(banner.text).font(V2DeskType.control(12.5, weight: .medium)).lineLimit(2)
                if let detail = banner.detail, !detail.isEmpty {
                    Text(detail).font(V2DeskType.control(11.5)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 6)
            if let detail = banner.detail, !detail.isEmpty {
                Button("查看原因") { showingDetails = true }
                    .buttonStyle(.plain)
                    .font(V2DeskType.control(12.5, weight: .medium))
                    .fixedSize()
                    .frame(minHeight: 32)
            }
            if let action = banner.action {
                Button(action.title) { perform(action) }
                    .font(V2DeskType.control(12.5, weight: .medium))
                    .foregroundStyle(banner.tone == .danger ? V2DeskPalette.color(.danger, scheme: colorScheme) : V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                    .frame(minWidth: 44, minHeight: 32)
                    .buttonStyle(.plain)
                    .disabled(action.requiresNetwork && !networkActionsAvailable)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 9)
        .background(background)
        .overlay(alignment: .bottom) { Rectangle().fill(markerColor.opacity(0.26)).frame(height: 1) }
        .sheet(isPresented: $showingDetails) { NoticeDetailSheet(title: banner.text, message: banner.detail ?? "") }
    }

    private var marker: V2DeskMarker { V2DeskMarker(kind: banner.kind == .cancelled ? .hollowRing : .solidDot, tone: banner.tone) }
    private var markerColor: Color { switch banner.tone { case .accent: V2DeskPalette.color(.accent, scheme: colorScheme); case .success: V2DeskPalette.color(.success, scheme: colorScheme); case .warning: V2DeskPalette.color(.warning, scheme: colorScheme); case .danger: V2DeskPalette.color(.danger, scheme: colorScheme); case .neutral, .stale: V2DeskPalette.color(.tertiaryInk, scheme: colorScheme) } }
    private var background: Color { switch banner.tone { case .accent: V2DeskPalette.color(.taskWriting, scheme: colorScheme); case .success: V2DeskPalette.color(.taskSuccess, scheme: colorScheme); case .warning: V2DeskPalette.color(.taskWarning, scheme: colorScheme); case .danger: V2DeskPalette.color(.taskFailure, scheme: colorScheme); case .neutral, .stale: V2DeskPalette.color(.card, scheme: colorScheme) } }
}
