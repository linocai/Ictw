import SwiftUI

// MARK: - Sheet router

struct V2MacDeskSheetHost: View {
    let sheet: V2MacDeskSheet
    var currentChapterID: String? = nil
    var locatedHit: V2MacSearchHit? = nil
    let openSearchHit: (V2MacSearchHit) -> Void

    var body: some View {
        switch sheet {
        case .newBook: V2MacNewBookSheet()
        case .world: V2MacWorldSheet(locatedHit: locatedHit)
        case .people: V2MacPeopleSheet()
        case .inspiration: V2MacInspirationSheet()
        case .references: V2MacReferenceSheet()
        case .globalSettings: V2MacSettingsSheet()
        case .bookSettings: V2MacBookSettingsSheet()
        case .export: V2MacExportSheet(currentChapterID: currentChapterID)
        case .chapterExport: V2MacExportSheet(currentChapterID: currentChapterID, scope: .current)
        case .search(let bookID): V2MacSearchSheet(bookID: bookID, onOpen: openSearchHit)
        case .projectPackage: V2MacProjectPackageSheet()
        case .background:
            V2MacSheetFrame(title: "本章背景", width: 630) {
                ScrollView { V2MacReaderBackgroundFace().padding(24) }
                    .frame(minHeight: 220, maxHeight: 490)
            }
        case .checker:
            V2MacSheetFrame(title: "检查结果", width: 630) {
                ScrollView { V2MacEvidenceFace().padding(24) }
                    .frame(minHeight: 220, maxHeight: 490)
            }
        case .authorNote: V2MacAuthorNoteSheet(locatedHit: locatedHit)
        }
    }
}

struct V2MacSheetFrame<Content: View>: View {
    let title: String
    var width: CGFloat = 520
    var dismissDisabled = false
    var hasUnsavedChanges = false
    var onDismiss: (() -> Void)? = nil
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.system(size: 17, weight: .semibold))
                Spacer()
                V2MacDeskIconButton(symbol: "xmark", label: "关闭", action: requestDismiss)
                    .disabled(dismissDisabled)
            }
            .padding(.horizontal, 22).frame(height: 48)
            .background(V2MacStyle.paper)
            V2MacDeskHairline()
            V2MacDeskToast().padding(.horizontal, 12)
            content
        }
        .frame(width: width)
        .background(V2MacStyle.paper)
        .interactiveDismissDisabled(dismissDisabled || hasUnsavedChanges)
        .onExitCommand(perform: requestDismiss)
    }

    private func requestDismiss() {
        guard !dismissDisabled else { return }
        if let onDismiss { onDismiss() } else { dismiss() }
    }
}

// MARK: - Book and world

private struct V2MacNewBookSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var bookshelf: BookshelfStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var inspiration: InspirationCreatorStore
    @State private var title = ""
    @State private var creating = false
    @State private var showingLeaveConfirmation = false
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        V2MacSheetFrame(title: "新建一本", width: 440, dismissDisabled: creating, hasUnsavedChanges: !title.isEmpty, onDismiss: requestDismiss) {
            VStack(alignment: .leading, spacing: 18) {
                V2MacDeskSectionLabel(text: "书名")
                TextField("", text: $title)
                    .textFieldStyle(.plain)
                    .font(V2DeskType.prose(17))
                    .padding(.vertical, 8)
                    .overlay(alignment: .bottom) { Rectangle().fill(V2DeskPalette.color(.strongLine, scheme: colorScheme)).frame(height: 1) }
                    .focused($focused)
                    .disabled(creating)
                    .onSubmit { Task { await create() } }
                Text("世界观可以稍后再写。")
                    .font(V2DeskType.control(12))
                    .foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
                HStack { Spacer(); Button(creating ? "正在创建" : "创建") { Task { await create() } }.buttonStyle(V2MacDeskButton(kind: .primary)).disabled(creating) }
            }
            .padding(24)
        }
        .onAppear { focused = true }
        .interactiveDismissDisabled(creating || !title.isEmpty)
        .confirmationDialog("放弃新书输入？", isPresented: $showingLeaveConfirmation) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        }
    }

    private func requestDismiss() {
        guard !creating else { return }
        if !title.isEmpty { showingLeaveConfirmation = true } else { dismiss() }
    }

    private func create() async {
        guard !creating, editor.persistLocalDraftIfNeeded() else { return }
        creating = true
        let resolvedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未命名书籍" : title
        let created = await bookshelf.createBook(title: resolvedTitle)
        creating = false
        // A failed create leaves the sheet open with the typed title intact.
        guard let created, session.currentBook?.id == created.id else { return }
        guard BookNavigation.prepare(editor: editor, workspace: workspace, characters: characters, inspiration: inspiration) else { return }
        dismiss()
    }
}

private struct V2MacWorldSheet: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var bookshelf: BookshelfStore
    @Environment(\.dismiss) private var dismiss
    var locatedHit: V2MacSearchHit? = nil
    @FocusState private var worldFocused: Bool
    @State private var worldSelection: TextSelection?
    @State private var title = ""
    @State private var world = ""
    @State private var loadedID: String?
    @State private var loadedContextID: UUID?
    @State private var loadedRevision: Int?
    @State private var originalTitle = ""
    @State private var originalWorld = ""
    @State private var saving = false
    @State private var showingLeaveConfirmation = false
    @State private var submissionID: UUID?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        V2MacSheetFrame(title: "世界观", width: 700, dismissDisabled: saving, hasUnsavedChanges: isDirty, onDismiss: requestDismiss) {
            VStack(alignment: .leading, spacing: 14) {
                TextField("书名", text: $title)
                    .textFieldStyle(.plain)
                    .font(V2DeskType.prose(18))
                    .padding(.bottom, 8)
                    .overlay(alignment: .bottom) { Rectangle().fill(V2DeskPalette.color(.line, scheme: colorScheme)).frame(height: 1) }
                TextEditor(text: $world, selection: $worldSelection)
                    .focused($worldFocused)
                    .scrollContentBackground(.hidden)
                    .font(V2DeskType.prose(15.5))
                    .lineSpacing(10)
                    .frame(minHeight: 430)
                    .padding(12)
                    .background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme))
                    .overlay { RoundedRectangle(cornerRadius: 8).stroke(V2DeskPalette.color(.line, scheme: colorScheme)) }
                    .accessibilityLabel("世界观")
                HStack {
                    Text("一篇长文本；标题和空行由你自己书写。")
                        .font(V2DeskType.control(11.5)).foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
                    Spacer()
                    Button(saving ? "正在保存" : "保存", action: save)
                        .buttonStyle(V2MacDeskButton(kind: .primary)).disabled(saving || !isDirty || !ownsBook)
                }
            }
            .padding(22)
            .disabled(saving)
        }
        .onAppear {
            sync()
            if locatedHit?.result.bookId == loadedID, let range = locatedHit?.range(in: world, field: "worldview") {
                worldFocused = true
                worldSelection = TextSelection(range: range)
            }
        }
        .onDisappear {
            submissionID = nil
            saving = false
        }
        .confirmationDialog("放弃世界观修改？", isPresented: $showingLeaveConfirmation) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        } message: { Text("未保存的书名和世界观将被放弃。") }
    }

    private var isDirty: Bool { title != originalTitle || world != originalWorld }
    private var ownsBook: Bool { session.currentBook?.id == loadedID && session.bookContextID == loadedContextID }

    private func requestDismiss() {
        guard !saving else { return }
        if isDirty { showingLeaveConfirmation = true } else { dismiss() }
    }

    private func sync() {
        guard loadedID == nil, let book = session.currentBook else { return }
        loadedID = book.id
        loadedContextID = session.bookContextID
        loadedRevision = book.contentRevision
        title = book.title; world = book.worldSetting
        originalTitle = title; originalWorld = world
    }
    private func save() {
        guard !saving, ownsBook, let bookID = loadedID, let bookContextID = loadedContextID,
              let revision = loadedRevision else { return }
        let submittedTitle = title
        let submittedWorld = world
        let id = UUID()
        submissionID = id
        saving = true
        Task {
            defer {
                if submissionID == id {
                    saving = false
                    submissionID = nil
                }
            }
            guard submissionID == id, ownsBook else { return }
            guard session.currentBook?.contentRevision == revision else {
                session.notices.publish("书籍资料已更新。当前输入仍保留，请对照最新书名和世界观后再编辑。")
                return
            }
            let saved = await workspace.saveBook(title: submittedTitle, world: submittedWorld,
                                                 bookID: bookID, bookContextID: bookContextID, expectedRevision: revision)
            guard submissionID == id, let saved, ownsBook else { return }
            loadedRevision = saved.contentRevision
            originalTitle = saved.title
            originalWorld = saved.worldSetting
            if let book = session.currentBook { bookshelf.upsert(book) }
            if title == submittedTitle && world == submittedWorld { dismiss() }
        }
    }
}

// MARK: - People

private struct V2MacPeopleSheet: View {
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss
    @State private var newPerson = false
    @State private var deleteTarget: Character?
    @State private var drafts = V2MacCharacterDrafts()
    @State private var deleting = false
    @State private var showingLeaveConfirmation = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        V2MacSheetFrame(title: "人物卡", width: 760, dismissDisabled: isBusy, hasUnsavedChanges: drafts.hasUnsavedChanges, onDismiss: requestDismiss) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(characters.characters) { person in
                                Button {
                                    characters.selectedCharacterId = person.id
                                } label: {
                                    HStack(spacing: 9) {
                                        V2MacPersonBadge(name: person.name).frame(width: 28, height: 28)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(person.name.isEmpty ? "未命名" : person.name).font(V2DeskType.prose(13.5))
                                            if !person.role.isEmpty {
                                                Text(person.role).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 13).frame(minHeight: 48)
                                    .background(characters.selectedCharacterId == person.id ? V2MacStyle.blue.opacity(0.12) : .clear)
                                }.buttonStyle(.plain).disabled(isBusy)
                                V2MacDeskHairline()
                            }
                        }
                    }
                    Button("新增人物") { newPerson = true }
                        .buttonStyle(V2MacDeskButton(kind: .secondary, compact: true)).padding(12).disabled(isBusy)
                }
                .frame(width: 236)
                .background(V2DeskPalette.color(.rail, scheme: colorScheme))
                V2MacDeskHairline().frame(width: 1, height: nil)
                if let person = characters.selected, let bookID = session.currentBook?.id {
                    V2MacPersonEditor(person: person, bookID: bookID, drafts: $drafts, delete: { deleteTarget = person })
                        .disabled(deleting)
                } else {
                    V2MacDeskEmptyPrompt(title: "添加第一个人物", actionTitle: "新增人物") { newPerson = true }
                }
            }
            .frame(height: 560)
        }
        .sheet(isPresented: $newPerson) { V2MacNewPersonSheet() }
        .confirmationDialog("删除这个人物？", isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })) {
            Button("删除人物", role: .destructive, action: deletePerson)
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: { Text("这个人物的设定与章节关联会一起移除。") }
        .confirmationDialog("放弃人物修改？", isPresented: $showingLeaveConfirmation) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        } message: { Text("这次编辑中尚未保存的人物设定将被放弃。") }
    }

    private var isBusy: Bool { drafts.isSaving || deleting }

    private func requestDismiss() {
        guard !isBusy else { return }
        if drafts.hasUnsavedChanges { showingLeaveConfirmation = true } else { dismiss() }
    }

    private func deletePerson() {
        guard !isBusy, let person = deleteTarget, let bookID = session.currentBook?.id else { return }
        let context = session.bookContextID
        deleteTarget = nil
        deleting = true
        Task {
            let deleted = await characters.delete(person)
            deleting = false
            if deleted, session.currentBook?.id == bookID, session.bookContextID == context {
                drafts.remove(.init(bookID: bookID, characterID: person.id))
            }
        }
    }
}

private struct V2MacPersonEditor: View {
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var session: AppSession
    let person: Character
    let bookID: String
    @Binding var drafts: V2MacCharacterDrafts
    let delete: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            V2MacDeskSectionLabel(text: "人物设定")
            TextField("姓名", text: field(\.name)).textFieldStyle(.plain).font(V2DeskType.prose(17)).accessibilityLabel("人物姓名")
                .overlay(alignment: .bottom) { Rectangle().fill(V2DeskPalette.color(.line, scheme: colorScheme)).frame(height: 1) }
            TextField("身份", text: field(\.role)).textFieldStyle(.plain).font(V2DeskType.control(13)).accessibilityLabel("人物身份")
                .overlay(alignment: .bottom) { Rectangle().fill(V2DeskPalette.color(.line, scheme: colorScheme)).frame(height: 1) }
            TextEditor(text: field(\.fixedProfile)).scrollContentBackground(.hidden).font(V2DeskType.prose(13)).frame(minHeight: 120).padding(7).accessibilityLabel("人物设定")
                .background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme)).overlay { RoundedRectangle(cornerRadius: 7).stroke(V2DeskPalette.color(.line, scheme: colorScheme)) }
            HStack { Spacer(); Button(drafts.isSaving ? "正在保存" : "保存设定", action: save).buttonStyle(V2MacDeskButton(kind: .primary, compact: true)) }
            Spacer()
            Button("删除人物", action: delete).buttonStyle(V2MacDeskButton(kind: .danger, compact: true))
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .disabled(drafts.isSaving)
        .onAppear { sync() }.onChange(of: key) { _, _ in sync() }
        .onChange(of: person) { _, _ in sync() }
    }
    private var key: V2MacCharacterDrafts.Key { .init(bookID: bookID, characterID: person.id) }
    private func field(_ keyPath: WritableKeyPath<Character, String>) -> Binding<String> {
        Binding(get: { drafts.value(for: key, fallback: person)[keyPath: keyPath] },
                set: { drafts.edit(key, fallback: person, field: keyPath, value: $0) })
    }
    private func sync() { drafts.load(person, for: key) }
    private func save() {
        guard session.currentBook?.id == bookID, let submission = drafts.beginSubmit(key, fallback: person) else { return }
        let context = session.bookContextID
        Task {
            guard session.currentBook?.id == bookID, session.bookContextID == context else {
                drafts.complete(submission, succeeded: false)
                return
            }
            let saved = await characters.update(submission.character)
            drafts.complete(submission, succeeded: saved && session.currentBook?.id == bookID && session.bookContextID == context)
        }
    }
}

private struct V2MacNewPersonSheet: View {
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var role = ""
    @State private var traits = ""
    @State private var creating = false
    @State private var showingLeaveConfirmation = false
    @State private var submissionID: UUID?
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        V2MacSheetFrame(title: "新增人物", width: 480, dismissDisabled: creating, hasUnsavedChanges: isDirty, onDismiss: requestDismiss) {
            VStack(alignment: .leading, spacing: 14) {
                TextField("姓名", text: $name).textFieldStyle(.plain).padding(8).background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme)).focused($focused)
                TextField("身份", text: $role).textFieldStyle(.plain).padding(8).background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme))
                Text("人物设定").font(.subheadline)
                TextEditor(text: $traits).accessibilityLabel("人物设定").scrollContentBackground(.hidden)
                    .frame(minHeight: 106).padding(8).background(V2MacStyle.paper)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.gray.opacity(0.25)))
                HStack { Spacer(); Button(creating ? "正在创建" : "创建", action: create).buttonStyle(V2MacDeskButton(kind: .primary)).disabled(creating || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
            }.padding(22).disabled(creating)
        }.onAppear { focused = true }
        .onDisappear { submissionID = nil }
        .confirmationDialog("放弃新增人物？", isPresented: $showingLeaveConfirmation) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        } message: { Text("输入的姓名、身份和设定不会保存。") }
    }
    private var isDirty: Bool { !name.isEmpty || !role.isEmpty || !traits.isEmpty }
    private func requestDismiss() {
        guard !creating else { return }
        if isDirty { showingLeaveConfirmation = true } else { dismiss() }
    }
    private func create() {
        guard !creating, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let bookID = session.currentBook?.id else { return }
        let context = session.bookContextID
        let submittedName = name, submittedRole = role, submittedTraits = traits
        let id = UUID()
        submissionID = id
        creating = true
        Task {
            guard submissionID == id, session.currentBook?.id == bookID, session.bookContextID == context else {
                creating = false; submissionID = nil; return
            }
            let created = await characters.create(name: submittedName, role: submittedRole, fixedProfile: submittedTraits)
            guard submissionID == id else { return }
            creating = false
            submissionID = nil
            guard created != nil, session.currentBook?.id == bookID, session.bookContextID == context else { return }
            guard name == submittedName, role == submittedRole, traits == submittedTraits else { return }
            dismiss()
        }
    }
}

// MARK: - Inspiration

private struct V2MacInspirationSheet: View {
    @EnvironmentObject private var sync: ClientSyncStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var inspiration: InspirationCreatorStore
    @Environment(\.colorScheme) private var colorScheme
    private var canEditChapter: Bool { ChapterEditingPolicy.canEdit(editor.currentChapter) }
    private var isStale: Bool { inspiration.isStale(comparedTo: editor.currentChapter) }

    var body: some View {
        V2MacSheetFrame(title: "找灵感", width: 760) {
            VStack(alignment: .leading, spacing: 14) {
                TextField("本章推进边界（可选）", text: $inspiration.pacingBoundary)
                    .textFieldStyle(.plain).font(V2DeskType.control(12.5)).padding(10)
                    .background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme)).overlay { RoundedRectangle(cornerRadius: 7).stroke(V2DeskPalette.color(.line, scheme: colorScheme)) }
                    .disabled(!canEditChapter)
                HStack {
                    Text(inspiration.isLoading ? "正在找灵感" : "")
                        .font(V2DeskType.control(11.5)).foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
                    Spacer()
                    Button(isStale ? "按最新内容重想" : (inspiration.cards.isEmpty ? "开始找灵感" : "换一批")) { generate() }
                        .buttonStyle(V2MacDeskButton(kind: .primary)).disabled(!canEditChapter || inspiration.isLoading || !sync.networkActionsAvailable)
                }
                if isStale, !inspiration.cards.isEmpty {
                    Text("这些方向基于修改前内容；仍可主动采用，也可按最新内容重想。")
                        .font(V2DeskType.control(12)).foregroundStyle(V2DeskPalette.color(.taskWarning, scheme: colorScheme))
                }
                if let error = inspiration.errorMessage {
                    Text(error).font(V2DeskType.control(12)).foregroundStyle(V2DeskPalette.color(.danger, scheme: colorScheme))
                }
                if inspiration.isLoading { ProgressView().frame(maxWidth: .infinity).padding(.vertical, 40) }
                else if !inspiration.cards.isEmpty { cards }
                else { Text("根据已提供的资料给出三条创作方向。")
                    .font(V2DeskType.control(12)).foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme)).padding(.vertical, 24) }
            }.padding(22)
        }
    }
    private var cards: some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(inspiration.cards) { card in
                VStack(alignment: .leading, spacing: 10) {
                    Text(card.body).font(V2DeskType.prose(13.5)).lineSpacing(6).foregroundStyle(V2DeskPalette.color(.ink, scheme: colorScheme)).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button(inspiration.adoptedCardIDs.contains(card.id) ? "已追加到 Bible" : (isStale ? "仍追加到 Bible" : "追加到 Bible")) { add(card) }
                        .buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
                        .disabled(inspiration.adoptedCardIDs.contains(card.id) || !canEditChapter)
                }
                .padding(14).frame(maxWidth: .infinity, minHeight: 250, alignment: .topLeading)
                .background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme)).overlay { RoundedRectangle(cornerRadius: 8).stroke(V2DeskPalette.color(.line, scheme: colorScheme)) }
            }
        }
    }
    private func generate() { guard let chapter = editor.currentChapter, canEditChapter else { return }; inspiration.generate(for: chapter) }
    private func add(_ card: InspirationCard) {
        guard let chapter = editor.currentChapter, canEditChapter else { return }
        let before = chapter.userPrompt
        let after = before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? card.body : before + "\n\n" + card.body
        editor.editString(\.userPrompt, value: after)
        inspiration.recordAdoption(card: card, chapterID: chapter.id, before: before, after: after)
    }
}

// MARK: - Settings and personas

@MainActor
private final class V2MacSettingsEditingState: ObservableObject {
    @Published private(set) var dirtyForms: Set<String> = []
    @Published private(set) var busyForms: Set<String> = []
    var isDirty: Bool { !dirtyForms.isEmpty }
    var isBusy: Bool { !busyForms.isEmpty }
    func update(_ id: String, dirty: Bool, busy: Bool) {
        if dirty { dirtyForms.insert(id) } else { dirtyForms.remove(id) }
        if busy { busyForms.insert(id) } else { busyForms.remove(id) }
    }
}

private struct V2MacSettingsSheet: View {
    @EnvironmentObject private var agents: AgentSettingsStore
    @EnvironmentObject private var session: AppSession
    @State private var section: V2MacSettingsSection = .roles
    @State private var showingLeaveConfirmation = false
    @StateObject private var editing = V2MacSettingsEditingState()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    private enum V2MacSettingsSection: String, CaseIterable, Identifiable {
        case roles, modelProfiles, connection, notifications
        var id: String { rawValue }
        var title: String {
            switch self {
            case .roles: "创作角色"
            case .modelProfiles: "模型资料"
            case .connection: "连接"
            case .notifications: "通知"
            }
        }
    }

    var body: some View {
        V2MacSheetFrame(title: "应用设置", width: 760, dismissDisabled: editing.isBusy, hasUnsavedChanges: editing.isDirty, onDismiss: requestDismiss) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(V2MacSettingsSection.allCases) { item in
                        Button(item.title) { section = item }
                            .buttonStyle(.plain)
                            .font(V2DeskType.control(12.5, weight: section == item ? .medium : .regular))
                            .foregroundStyle(section == item ? V2DeskPalette.color(.ink, scheme: colorScheme) : V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                            .padding(.horizontal, 15)
                            .background(section == item ? V2DeskPalette.color(.desk, scheme: colorScheme) : .clear)
                            .disabled(editing.isBusy)
                    }
                    Spacer()
                }
                .padding(.top, 14).frame(width: 168)
                .background(V2DeskPalette.color(.rail, scheme: colorScheme))
                V2MacDeskHairline().frame(width: 1, height: nil)
                ZStack(alignment: .topLeading) {
                    ForEach(V2MacSettingsSection.allCases.filter { $0 != .notifications }) { item in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 18) {
                                switch item {
                                case .connection: V2MacConnectionSettings()
                                case .modelProfiles: V2MacModelSettings()
                                case .roles: V31RoleSettingsView(bookID: nil)
                                case .notifications: EmptyView()
                                }
                            }.padding(22)
                        }
                        .opacity(section == item ? 1 : 0)
                        .allowsHitTesting(section == item)
                        .accessibilityHidden(section != item)
                    }
                    NoticeHistoryList()
                        .opacity(section == .notifications ? 1 : 0)
                        .allowsHitTesting(section == .notifications)
                        .accessibilityHidden(section != .notifications)
                }
                .frame(maxWidth: .infinity)
            }
            .frame(height: 560)
        }
        .environmentObject(editing)
        .confirmationDialog("放弃设置修改？", isPresented: $showingLeaveConfirmation) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        } message: { Text("尚未保存的连接设置将被放弃。") }
        .task { await agents.load() }
    }

    private func requestDismiss() {
        guard !editing.isBusy else { return }
        if editing.isDirty { showingLeaveConfirmation = true } else { dismiss() }
    }
}

private struct V2MacConnectionSettings: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var bookshelf: BookshelfStore
    @EnvironmentObject private var editing: V2MacSettingsEditingState
    @State private var endpoint = ""
    @State private var token = ""
    @State private var loaded = false
    @State private var saving = false
    @State private var originalEndpoint = ""
    @State private var originalToken = ""
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            V2MacDeskSectionLabel(text: "后端连接")
            Text("连接属于本机基础设施，不是模型 Profile。修改后仅在你明确保存时写入本机 Keychain。")
                .font(V2DeskType.control(12))
                .foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
            V2MacProfileField("后端地址", text: $endpoint)
                .font(.system(size: 12.5, design: .monospaced))
            SecureField("访问密钥", text: $token)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: .monospaced))
                .padding(8)
                .background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme))
                .overlay { RoundedRectangle(cornerRadius: 6).stroke(V2DeskPalette.color(.line, scheme: colorScheme)) }
            HStack {
                Text(saving ? "正在重新连接" : "")
                    .font(V2DeskType.control(11.5))
                    .foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
                Spacer()
                Button(saving ? "正在保存" : "保存并重新加载书架") { Task { await save() } }
                    .buttonStyle(V2MacDeskButton(kind: .primary))
                    .disabled(saving || !canSave)
            }
        }
        .disabled(saving)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            endpoint = session.baseURL
            token = session.token
            originalEndpoint = endpoint
            originalToken = token
            updateEditingState()
        }
        .onChange(of: endpoint) { _, _ in updateEditingState() }
        .onChange(of: token) { _, _ in updateEditingState() }
    }

    private var canSave: Bool {
        !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func save() async {
        guard !saving else { return }
        let normalizedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard URL(string: normalizedEndpoint)?.scheme != nil else {
            session.notices.publish("后端地址需要包含 http(s)://")
            return
        }
        saving = true
        updateEditingState()
        session.baseURL = normalizedEndpoint
        session.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        session.saveConnection()
        originalEndpoint = endpoint
        originalToken = token
        await bookshelf.load()
        saving = false
        updateEditingState()
    }

    private func updateEditingState() {
        editing.update("connection", dirty: loaded && (endpoint != originalEndpoint || token != originalToken), busy: saving)
    }
}

private struct V2MacModelSettings: View {
    @EnvironmentObject private var agents: AgentSettingsStore
    @State private var addProfile = false
    @State private var editingProfile: LLMProfile?
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("模型资料").font(.headline)
                Spacer()
                Button("新增模型资料") { addProfile = true }.buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
            }
            if agents.profiles.isEmpty {
                Text("还没有可用的模型。")
                    .font(V2DeskType.control(12)).foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
            } else {
                ForEach(agents.profiles) { profile in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(profile.name).font(V2DeskType.control(12.5, weight: .medium))
                            Text("\(profile.modelName) · \(profile.baseURL)").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme)).lineLimit(1)
                        }
                        Spacer()
                        Button("编辑") { editingProfile = profile }
                            .buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
                    }.padding(10).background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme)).overlay { RoundedRectangle(cornerRadius: 7).stroke(V2DeskPalette.color(.line, scheme: colorScheme)) }
                }
            }
        }
        .sheet(isPresented: $addProfile) { V2MacProfileSheet(profile: nil) }
        .sheet(item: $editingProfile) { V2MacProfileSheet(profile: $0) }
    }
}

private struct V2MacProfileSheet: View {
    @EnvironmentObject private var agents: AgentSettingsStore
    @Environment(\.dismiss) private var dismiss
    let profile: LLMProfile?
    @State private var name: String
    @State private var endpoint: String
    @State private var model: String
    // Secrets live only in this form, and are never read from the server.
    @State private var key = ""
    @State private var saving = false
    @State private var showingLeaveConfirmation = false
    @Environment(\.colorScheme) private var colorScheme

    init(profile: LLMProfile?) {
        self.profile = profile
        _name = State(initialValue: profile?.name ?? "")
        _endpoint = State(initialValue: profile?.baseURL ?? "")
        _model = State(initialValue: profile?.modelName ?? "")
    }

    private var canSave: Bool {
        ![name, endpoint, model].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            && (profile != nil || !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var isDirty: Bool {
        name != (profile?.name ?? "") || endpoint != (profile?.baseURL ?? "")
            || model != (profile?.modelName ?? "") || !key.isEmpty
    }

    var body: some View {
        V2MacSheetFrame(title: profile == nil ? "新增 Profile" : "编辑 Profile", width: 480, dismissDisabled: saving, hasUnsavedChanges: isDirty, onDismiss: requestDismiss) {
            VStack(alignment: .leading, spacing: 10) {
                V2MacProfileField("名称", text: $name)
                V2MacProfileField("Base URL", text: $endpoint)
                SecureField(profile == nil ? "API Key" : "更换 API Key（留空保留）", text: $key).textFieldStyle(.plain).padding(8).background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme))
                V2MacProfileField("模型名称", text: $model)
                if profile != nil {
                    Text("留空保留现有密钥；输入新密钥后更新当前配置，角色绑定继续沿用。")
                        .font(V2DeskType.control(11.5)).foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
                }
                HStack {
                    if saving { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(saving ? "正在保存" : (profile == nil ? "创建" : "保存")) { Task { await save() } }
                        .buttonStyle(V2MacDeskButton(kind: .primary)).disabled(!canSave || saving)
                }
            }.padding(22)
                .disabled(saving)
        }
        .interactiveDismissDisabled(saving || isDirty)
        .confirmationDialog("放弃 Profile 修改？", isPresented: $showingLeaveConfirmation) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        } message: { Text("未保存的模型资料和本次输入的密钥将被放弃。") }
    }

    private func requestDismiss() {
        guard !saving else { return }
        if isDirty { showingLeaveConfirmation = true } else { dismiss() }
    }

    private func save() async {
        guard canSave, !saving else { return }
        saving = true
        defer { saving = false }
        let saved: Bool
        if var value = profile {
            value.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            value.baseURL = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            value.modelName = model.trimmingCharacters(in: .whitespacesAndNewlines)
            saved = await agents.updateProfile(value, apiKey: key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : key)
        } else {
            saved = await agents.createProfile(name: name, baseURL: endpoint, apiKey: key, model: model)
        }
        if saved { dismiss() }
    }
}

private struct V2MacProfileField: View {
    let label: String; @Binding var text: String
    @Environment(\.colorScheme) private var colorScheme
    init(_ label: String, text: Binding<String>) { self.label = label; _text = text }
    var body: some View { TextField(label, text: $text).textFieldStyle(.plain).padding(8).background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme)) }
}

private struct V2MacBookSettingsSheet: View {
    @EnvironmentObject private var session: AppSession
    @State private var showingWorld = false
    @State private var showingPeople = false

    var body: some View {
        V2MacSheetFrame(title: "本书设置", width: 620) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let book = session.currentBook {
                        Text(book.title.isEmpty ? "未命名书籍" : book.title).font(.title2.bold())
                        V31RoleSettingsView(bookID: book.id).id(book.id)
                        V2MacDeskHairline()
                        Button("书籍信息与世界观") { showingWorld = true }.buttonStyle(.link)
                        Button("人物卡") { showingPeople = true }.buttonStyle(.link)
                    }
                }
                .padding(22).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 370, maxHeight: 520)
        }
        .sheet(isPresented: $showingWorld) { V2MacWorldSheet() }
        .sheet(isPresented: $showingPeople) { V2MacPeopleSheet() }
    }
}

private struct V2MacReferenceSheet: View {
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var notices: NoticeBus
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String> = []
    @State private var initialLinks: [ChapterLink] = []
    @State private var chapterID: String?
    @State private var editingSessionID: UUID?
    @State private var addingPerson = false

    var body: some View {
        V2MacSheetFrame(title: "本章参考人物", width: 510) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Writer 会参考你选中的人物卡。人物是否出场由 Bible 决定。")
                    .font(.subheadline).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(characters.characters) { person in
                            Toggle(isOn: Binding(get: { selection.contains(person.id) }, set: { selected in
                                if selected { selection.insert(person.id) } else { selection.remove(person.id) }
                            })) {
                                HStack(spacing: 10) {
                                    V2MacPersonBadge(name: person.name).frame(width: 28, height: 28)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(person.name.isEmpty ? "未命名" : person.name)
                                        if !person.role.isEmpty { Text(person.role).font(.caption).foregroundStyle(.secondary) }
                                    }
                                    Spacer()
                                }
                            }
                            .toggleStyle(.checkbox)
                            .padding(7)
                        }
                    }
                }
                .frame(minHeight: 60, maxHeight: 310)
                HStack {
                    Button { addingPerson = true } label: { Label("新增人物", systemImage: "plus") }
                        .buttonStyle(.link)
                    Spacer()
                    Button("完成选择（\(selection.count)）", action: save)
                        .buttonStyle(V2MacDeskButton(kind: .primary))
                }
            }
            .padding(22)
        }
        .onAppear {
            guard chapterID == nil, let chapter = editor.currentChapter else { return }
            chapterID = chapter.id
            editingSessionID = editor.editingSessionID
            initialLinks = chapter.characterLinks
            selection = Set(initialLinks.map(\.characterId))
        }
        .sheet(isPresented: $addingPerson) { V2MacNewPersonSheet() }
    }

    private func save() {
        let next = characters.characters.compactMap { selection.contains($0.id) ? ChapterLink(characterId: $0.id) : nil }
        guard editor.currentChapter?.id == chapterID, editor.editingSessionID == editingSessionID,
              ChapterEditingPolicy.canEdit(editor.currentChapter),
              editor.currentChapter?.characterLinks == initialLinks || editor.currentChapter?.characterLinks == next else {
            notices.publish("本章参考人物已变动，请重新打开后再选。", tone: .error)
            return
        }
        editor.setCharacterLinks(next)
        if editor.persistLocalDraftIfNeeded() { dismiss() }
    }
}

private struct V2MacAuthorNoteSheet: View {
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var notices: NoticeBus
    @Environment(\.dismiss) private var dismiss
    let locatedHit: V2MacSearchHit?
    @FocusState private var noteFocused: Bool
    @State private var selection: TextSelection?
    @State private var text = ""
    @State private var original = ""
    @State private var chapterID: String?
    @State private var editingSessionID: UUID?
    @State private var confirmDismiss = false

    private var readOnly: Bool { !ChapterEditingPolicy.canEdit(editor.currentChapter) }

    var body: some View {
        V2MacSheetFrame(title: "作者备注", width: 520, hasUnsavedChanges: text != original, onDismiss: {
            if text != original { confirmDismiss = true } else { dismiss() }
        }) {
            VStack(alignment: .leading, spacing: 14) {
                if readOnly {
                    ScrollView {
                        Text(locatedHit?.result.chapterId == chapterID
                             ? locatedHit?.highlighted(text, field: "author_note") ?? AttributedString(text)
                             : AttributedString(text.isEmpty ? "暂无作者备注" : text))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    TextEditor(text: $text, selection: $selection)
                        .focused($noteFocused)
                        .accessibilityLabel("作者备注")
                        .scrollContentBackground(.hidden)
                        .font(.body)
                    HStack {
                        Spacer()
                        Button("保存", action: save).buttonStyle(V2MacDeskButton(kind: .primary))
                            .disabled(text == original)
                    }
                }
            }
            .padding(22)
            .frame(height: 230)
        }
        .onAppear {
            guard chapterID == nil, let chapter = editor.currentChapter else { return }
            chapterID = chapter.id
            editingSessionID = editor.editingSessionID
            original = chapter.authorNote
            text = original
            if locatedHit?.result.chapterId == chapterID, let range = locatedHit?.range(in: text, field: "author_note") {
                noteFocused = true
                selection = TextSelection(range: range)
            }
        }
        .confirmationDialog("放弃作者备注修改？", isPresented: $confirmDismiss, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        }
    }

    private func save() {
        guard editor.currentChapter?.id == chapterID, editor.editingSessionID == editingSessionID, !readOnly,
              editor.currentChapter?.authorNote == original || editor.currentChapter?.authorNote == text else {
            notices.publish("作者备注已变动，请重新打开后再编辑。", tone: .error)
            return
        }
        editor.editString(\.authorNote, value: text)
        if editor.persistLocalDraftIfNeeded() { dismiss() }
    }
}

private struct V2MacExportSheet: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var bookshelf: BookshelfStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var sync: ClientSyncStore
    @Environment(\.dismiss) private var dismiss
    let currentChapterID: String?
    @State private var scope: ExportScope
    @State private var content: ExportContent = .prose
    @State private var format: ExportFormat = .plainText
    @State private var separate = false
    @State private var includeWorld = false
    @State private var includeCharacters = false
    @State private var exporting = false

    init(currentChapterID: String?, scope: ExportScope = .all) {
        self.currentChapterID = currentChapterID
        _scope = State(initialValue: scope)
    }

    var body: some View {
        V2MacSheetFrame(title: "导出", width: 520, dismissDisabled: exporting) {
            VStack(alignment: .leading, spacing: 15) {
                Picker("内容", selection: $content) {
                    ForEach(ExportContent.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented)
                if content == .prose {
                    Picker("范围", selection: $scope) {
                        if currentChapterID != nil { Text("本章").tag(ExportScope.current) }
                        Text("全书").tag(ExportScope.all)
                        Text("已定稿").tag(ExportScope.accepted)
                    }.pickerStyle(.segmented)
                    Picker("格式", selection: $format) {
                        ForEach(ExportFormat.allCases) { Text($0.label).tag($0) }
                    }.pickerStyle(.segmented)
                    Toggle("每章一个文件", isOn: $separate).disabled(scope == .current)
                    Toggle("附世界观", isOn: $includeWorld)
                    Toggle("附人物设定", isOn: $includeCharacters)
                } else {
                    Text("TXT 纯文本").foregroundStyle(.secondary)
                }
                if !sync.networkActionsAvailable { V2DeskOfflineExplanation() }
                HStack {
                    Spacer()
                    Button(exporting ? "正在导出" : "导出") { Task { await export() } }
                        .buttonStyle(V2MacDeskButton(kind: .primary))
                        .disabled(!sync.networkActionsAvailable || exporting || (content == .prose && scope == .current && currentChapterID == nil))
                }
            }
            .padding(22).disabled(exporting)
        }
    }

    private func export() async {
        guard !exporting, sync.networkActionsAvailable, let book = session.currentBook else { return }
        exporting = true
        let succeeded: Bool
        if content == .prose {
            succeeded = await MacExportSaver.exportComposed(
                book: book, session: session, bookshelf: bookshelf, editor: editor,
                scope: scope, currentChapterID: currentChapterID, format: format, includeWorld: includeWorld,
                includeCharacters: includeCharacters, separateChapters: separate && scope != .current
            )
        } else {
            succeeded = await MacExportSaver.exportSupplement(book: book, session: session, bookshelf: bookshelf, editor: editor, content: content)
        }
        exporting = false
        if succeeded { dismiss() }
    }
}

private struct V2MacSearchSheet: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var sync: ClientSyncStore
    @State private var query = ""
    @State private var results: [SearchResult] = []
    @State private var searching = false
    @State private var completedQuery: String?
    @FocusState private var focused: Bool
    let bookID: String?
    let onOpen: (V2MacSearchHit) -> Void

    private var needle: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var groups: [String] { Array(Set(results.map(\.fieldLabel))).sorted() }

    var body: some View {
        V2MacSheetFrame(title: bookID == nil ? "搜索全部书籍" : "搜索本书", width: 625) {
            VStack(alignment: .leading, spacing: 14) {
                TextField("书名、章节、Bible、正文、人物或世界观", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("搜索内容")
                    .focused($focused)
                if !sync.networkActionsAvailable { V2DeskOfflineExplanation() }
                if searching {
                    ProgressView("正在搜索").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if completedQuery == needle && !needle.isEmpty && results.isEmpty {
                    Text("没有找到相关内容").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if completedQuery == needle {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 15) {
                            ForEach(groups, id: \.self) { group in
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(group).font(.headline).padding(.bottom, 5)
                                    ForEach(results.filter { $0.fieldLabel == group }) { result in
                                        resultRow(result)
                                        V2MacDeskHairline()
                                    }
                                }
                            }
                        }
                    }
                } else {
                    Spacer(minLength: 0)
                }
            }
            .padding(22)
            .frame(height: 395)
        }
        .onAppear { focused = true }
        .task(id: needle) { await search(needle) }
    }

    private func resultRow(_ result: SearchResult) -> some View {
        Button {
            let hit = V2MacSearchHit(result: result, query: needle)
            onOpen(hit)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(result.title.isEmpty ? result.fieldLabel : result.title).font(.subheadline.weight(.medium))
                if let snippet = result.snippet, !snippet.isEmpty {
                    Text(snippet).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!sync.networkActionsAvailable)
    }

    private func search(_ value: String) async {
        guard !value.isEmpty, sync.networkActionsAvailable else {
            results = []; searching = false; completedQuery = nil
            return
        }
        searching = true
        let context = session.bookContextID
        defer { if value == needle && !Task.isCancelled { searching = false } }
        do {
            try await Task.sleep(for: .milliseconds(220))
            let response = try await session.api.search(query: value, bookID: bookID)
            guard !Task.isCancelled, value == needle, session.bookContextID == context else { return }
            results = response.items.filter { $0.type != "archive" }
            completedQuery = value
        } catch {
            guard !Task.isCancelled, value == needle, session.bookContextID == context else { return }
            results = []
            completedQuery = value
            session.notices.publish(error)
        }
    }
}

private struct V2MacProjectPackageSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var bookshelf: BookshelfStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var sync: ClientSyncStore
    @State private var working = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        V2MacSheetFrame(title: "项目备份与恢复", width: 520, dismissDisabled: working) {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    V2MacDeskSectionLabel(text: "完整备份")
                    Text("备份当前书的正文、人物、关联、世界观、人格和模型覆盖。项目包不包含访问密钥、全局模型设置或内部生成过程文本。")
                        .font(V2DeskType.control(12)).foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                    Text("备份前须保存本书修改、完成同步并处理冲突。正文可在“更多章节操作”中保存到服务器。")
                        .font(V2DeskType.control(12)).foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                    HStack { Spacer(); Button(working ? "正在准备" : "备份当前书") { Task { await export() } }.buttonStyle(V2MacDeskButton(kind: .primary)).disabled(working || session.currentBook == nil || !sync.networkActionsAvailable) }
                }
                V2MacDeskHairline()
                VStack(alignment: .leading, spacing: 6) {
                    V2MacDeskSectionLabel(text: "恢复为新书")
                    Text("恢复会先验证格式、清单和文件完整性，随后创建一本新书；绝不覆盖已有书籍。")
                        .font(V2DeskType.control(12)).foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                    HStack { Spacer(); Button(working ? "正在恢复" : "选择 .ictwbook 文件") { Task { await importProject() } }.buttonStyle(V2MacDeskButton(kind: .secondary)).disabled(working || !sync.networkActionsAvailable) }
                }
                if !sync.networkActionsAvailable { V2DeskOfflineExplanation() }
                if working { HStack { ProgressView(); Text("正在与服务器核验项目包") }.font(V2DeskType.control(11.5)).foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme)) }
            }
            .padding(22)
        }
    }

    private func export() async {
        guard !working else { return }
        working = true
        if let book = session.currentBook { await MacExportSaver.exportProject(book, session: session, bookshelf: bookshelf, editor: editor) }
        working = false
    }

    private func importProject() async {
        guard !working else { return }
        working = true
        await MacExportSaver.importProject(session: session, bookshelf: bookshelf)
        working = false
        dismiss()
    }
}
