import SwiftUI
import UIKit

/// A compact UIKit bridge allows a sheet drag to enter the same explicit
/// unsaved-changes decision as its visible Cancel action.
struct V2IOSDismissAttemptObserver: UIViewControllerRepresentable {
    let shouldDismiss: () -> Bool
    let onAttempt: () -> Void

    func makeUIViewController(context: Context) -> Controller {
        Controller(shouldDismiss: shouldDismiss, onAttempt: onAttempt)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.shouldDismiss = shouldDismiss
        controller.onAttempt = onAttempt
        controller.installPresentationDelegate()
    }

    final class Controller: UIViewController, UIAdaptivePresentationControllerDelegate {
        var shouldDismiss: () -> Bool
        var onAttempt: () -> Void

        init(shouldDismiss: @escaping () -> Bool, onAttempt: @escaping () -> Void) {
            self.shouldDismiss = shouldDismiss
            self.onAttempt = onAttempt
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            installPresentationDelegate()
        }

        func installPresentationDelegate() {
            DispatchQueue.main.async { [weak self] in
                self?.parent?.presentationController?.delegate = self
            }
        }

        func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool {
            shouldDismiss()
        }

        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
            onAttempt()
        }
    }
}

@MainActor
final class V2IOSCharacterSheetLeaveCoordinator: ObservableObject {
    @Published private(set) var isDirty = false
    @Published private(set) var isSaving = false
    private var requestLeaveAction: (() -> Void)?

    var blocksDismissal: Bool { isDirty || isSaving }

    func register(requestLeave: @escaping () -> Void) {
        requestLeaveAction = requestLeave
    }

    func update(isDirty: Bool, isSaving: Bool) {
        if self.isDirty != isDirty { self.isDirty = isDirty }
        if self.isSaving != isSaving { self.isSaving = isSaving }
    }

    func requestLeave() {
        requestLeaveAction?()
    }

    func reset() {
        requestLeaveAction = nil
        update(isDirty: false, isSaving: false)
    }
}

struct V2IOSWorldEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var workspace: WorkspaceStore
    @FocusState private var editorFocused: Bool
    @State private var text = ""
    @State private var initialText = ""
    @State private var title = ""
    @State private var saving = false
    @State private var loaded = false
    @State private var showingLeaveConfirmation = false
    @State private var loadedBookID: String?
    @State private var loadedContextID: UUID?
    @State private var loadedRevision: Int?
    @State private var submissionID: UUID?

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .disabled(saving)
                .font(V2DeskType.prose(16))
                .lineSpacing(7)
                .scrollContentBackground(.hidden)
                .focused($editorFocused)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .accessibilityLabel("世界观")
                .accessibilityHint("可编辑整本书的世界观设定")
                .v2IOSNoticeOverlay()
                .navigationTitle("世界观")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("取消", action: requestDismiss)
                            .disabled(saving)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(saving ? "保存中" : "保存", action: saveAndDismiss)
                            .disabled(saving || !isDirty)
                    }
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("完成") { editorFocused = false }
                    }
                }
        }
        .toolbar(.visible, for: .navigationBar)
        .v2IOSPage()
        .background(
            V2IOSDismissAttemptObserver(
                shouldDismiss: { !isDirty && !saving },
                onAttempt: requestDismiss
            )
        )
        .interactiveDismissDisabled(saving)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(V2DeskMetric.sheetCornerRadius)
        .confirmationDialog("保存世界观修改？", isPresented: $showingLeaveConfirmation, titleVisibility: .visible) {
            Button("保存并离开") { saveAndDismiss() }
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("离开后，未保存的世界观修改不会保留。")
        }
        .onAppear {
            guard !loaded, let book = session.currentBook else { return }
            title = book.title
            initialText = book.worldSetting
            text = initialText
            loaded = true
            loadedBookID = book.id
            loadedContextID = session.bookContextID
            loadedRevision = book.contentRevision
        }
        .onDisappear {
            submissionID = nil
            saving = false
        }
    }

    private var isDirty: Bool { loaded && text != initialText }

    private func requestDismiss() {
        guard !saving else { return }
        if isDirty { showingLeaveConfirmation = true }
        else { dismiss() }
    }

    private func saveAndDismiss() {
        guard !saving, isDirty else {
            if !isDirty { dismiss() }
            return
        }
        guard let bookID = loadedBookID, let bookContextID = loadedContextID, let revision = loadedRevision,
              session.currentBook?.id == bookID, session.bookContextID == bookContextID else { return }
        let submittedTitle = title
        let submittedText = text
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
            guard submissionID == id, session.currentBook?.id == bookID, session.bookContextID == bookContextID else { return }
            guard session.currentBook?.contentRevision == revision else {
                session.notices.publish("书籍资料已更新。当前输入仍保留，请对照最新书名和世界观后再编辑。")
                return
            }
            let saved = await workspace.saveBook(title: submittedTitle, world: submittedText,
                                                 bookID: bookID, bookContextID: bookContextID, expectedRevision: revision)
            guard submissionID == id, let saved,
                  session.currentBook?.id == bookID, session.bookContextID == bookContextID else { return }
            loadedRevision = saved.contentRevision
            title = saved.title
            initialText = saved.worldSetting
            if text == submittedText { dismiss() }
        }
    }
}

struct V2IOSCharactersView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var characters: CharactersStore
    @State private var path: [V2IOSCharacterRoute] = []
    @StateObject private var leaveCoordinator = V2IOSCharacterSheetLeaveCoordinator()
    let initialCharacterID: String?

    init(initialCharacterID: String? = nil) {
        self.initialCharacterID = initialCharacterID
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(spacing: 10) {
                    if characters.characters.isEmpty {
                        ContentUnavailableView(
                            "还没有人物",
                            systemImage: "person.2",
                            description: Text("新增人物后，可为章节选择参考人物。")
                        )
                        .frame(maxWidth: .infinity, minHeight: 250)
                    } else {
                        ForEach(characters.characters) { character in
                            NavigationLink(value: V2IOSCharacterRoute.existing(character)) {
                                V2IOSCharacterRow(character: character)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("打开人物设定")
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .v2IOSNoticeOverlay()
            .navigationTitle("人物卡")
            .toolbar {
                if path.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("完成", action: dismiss.callAsFunction)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("新增") { path.append(.new) }
                            .accessibilityLabel("新增人物")
                    }
                }
            }
            .navigationDestination(for: V2IOSCharacterRoute.self) { route in
                switch route {
                case .existing(let character): V2IOSCharacterDetailView(character: character)
                case .new: V2IOSNewCharacterView()
                }
            }
        }
        .toolbar(.visible, for: .navigationBar)
        .environmentObject(leaveCoordinator)
        .v2IOSPage()
        .background(
            V2IOSDismissAttemptObserver(
                shouldDismiss: { !leaveCoordinator.blocksDismissal },
                onAttempt: leaveCoordinator.requestLeave
            )
        )
        .interactiveDismissDisabled(leaveCoordinator.isSaving)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(V2DeskMetric.sheetCornerRadius)
        .onChange(of: path) { _, newPath in
            if newPath.isEmpty { leaveCoordinator.reset() }
        }
        .task(id: initialCharacterID) {
            guard let initialCharacterID,
                  path.isEmpty,
                  let character = characters.characters.first(where: { $0.id == initialCharacterID }) else { return }
            characters.selectedCharacterId = character.id
            path.append(.existing(character))
        }
    }
}

private enum V2IOSCharacterRoute: Hashable {
    case existing(Character)
    case new
}

private struct V2IOSCharacterRow: View {
    let character: Character

    var body: some View {
        HStack(spacing: 14) {
            V2IOSCharacterAvatar(character: character, diameter: 36)
            VStack(alignment: .leading, spacing: 5) {
                Text(character.name.v2IOSTrimmed.isEmpty ? "未命名人物" : character.name)
                    .font(V2DeskType.prose(17, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(2)
                if !character.role.v2IOSTrimmed.isEmpty {
                    Text(character.role).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 12)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.secondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: V2DeskMetric.mobileTapTarget + 20)
        .v2IOSPaper(.manuscriptPaper)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }


}

private struct V2IOSCharacterDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var sheetLeaveCoordinator: V2IOSCharacterSheetLeaveCoordinator
    @FocusState private var focusedField: V2IOSCharacterFieldID?
    @State private var original: Character
    @State private var edited: Character
    @State private var saving = false
    @State private var showingDelete = false
    @State private var showingLeaveConfirmation = false
    @State private var submissionID: UUID?

    init(character: Character) {
        _original = State(initialValue: character)
        _edited = State(initialValue: character)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                V2IOSCharacterField(label: "姓名", text: $edited.name, field: .name, focusedField: $focusedField)
                V2IOSCharacterField(label: "身份", text: $edited.role, field: .role, focusedField: $focusedField)
                V2IOSCharacterField(label: "人物设定", text: $edited.fixedProfile, field: .profile, focusedField: $focusedField, multiline: true)
                V2IOSSecondaryButton(title: "删除人物", tone: .danger) { showingDelete = true }
                    .disabled(saving)
                    .accessibilityHint("删除人物卡及其章节关联")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .disabled(saving)
        }
        .v2IOSNoticeOverlay()
        .navigationTitle(edited.name.v2IOSTrimmed.isEmpty ? "人物" : edited.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isDirty || saving)
        .toolbar {
            if isDirty {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消", action: requestDismiss)
                        .disabled(saving)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(saving ? "保存中" : "保存", action: saveAndDismiss)
                    .disabled(saving || !isDirty || edited.name.v2IOSTrimmed.isEmpty)
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focusedField = nil }
            }
        }
        .confirmationDialog("保存人物修改？", isPresented: $showingLeaveConfirmation, titleVisibility: .visible) {
            Button("保存并离开") { saveAndDismiss() }
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("离开后，未保存的人物修改不会保留。")
        }
        .confirmationDialog("删除“\(edited.name.v2IOSTrimmed.isEmpty ? "这个人物" : edited.name)”？", isPresented: $showingDelete, titleVisibility: .visible) {
            Button("删除人物", role: .destructive) { delete() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这张人物卡和它的章节关联会被移除。")
        }
        .onAppear(perform: syncSheetLeaveCoordinator)
        .onChange(of: isDirty) { _, _ in syncSheetLeaveCoordinator() }
        .onChange(of: saving) { _, _ in syncSheetLeaveCoordinator() }
        .onDisappear { submissionID = nil }
    }

    private var isDirty: Bool { edited != original }

    private func requestDismiss() {
        guard !saving else { return }
        if isDirty { showingLeaveConfirmation = true }
        else { dismiss() }
    }

    private func syncSheetLeaveCoordinator() {
        sheetLeaveCoordinator.register(requestLeave: requestDismiss)
        sheetLeaveCoordinator.update(isDirty: isDirty, isSaving: saving)
    }

    private func saveAndDismiss() {
        guard !saving, isDirty, !edited.name.v2IOSTrimmed.isEmpty else { return }
        guard session.currentBook?.id == edited.bookId else { return }
        let submitted = edited
        let context = session.bookContextID
        let id = UUID()
        submissionID = id
        saving = true
        Task {
            guard submissionID == id, session.currentBook?.id == submitted.bookId, session.bookContextID == context else {
                saving = false; submissionID = nil; return
            }
            let didSave = await characters.update(submitted)
            guard submissionID == id else { return }
            saving = false
            submissionID = nil
            guard didSave, session.currentBook?.id == submitted.bookId, session.bookContextID == context else { return }
            original = submitted
            if edited == submitted { dismiss() }
        }
    }

    private func delete() {
        guard !saving else { return }
        saving = true
        Task {
            let didDelete = await characters.delete(edited)
            saving = false
            if didDelete { dismiss() }
        }
    }
}

private enum V2IOSCharacterFieldID: Hashable {
    case name, role, profile
}

private struct V2IOSCharacterField: View {
    let label: String
    @Binding var text: String
    let field: V2IOSCharacterFieldID
    var focusedField: FocusState<V2IOSCharacterFieldID?>.Binding
    var multiline = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            V2IOSSectionLabel(title: label)
            if multiline {
                TextEditor(text: $text)
                    .font(V2DeskType.prose(15))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 142)
                    .padding(10)
                    .focused(focusedField, equals: field)
                    .v2IOSPaper()
                    .accessibilityLabel(label)
            } else {
                TextField(label, text: $text)
                    .font(V2DeskType.prose(16))
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 14)
                    .frame(minHeight: V2DeskMetric.mobileTapTarget)
                    .focused(focusedField, equals: field)
                    .v2IOSPaper()
                    .accessibilityLabel(label)
            }
        }
    }
}

private struct V2IOSNewChapterCharacterSheet: View {
    let context: ChapterInteractionContext
    let onCreated: (Character) -> Void
    @StateObject private var leaveCoordinator = V2IOSCharacterSheetLeaveCoordinator()

    var body: some View {
        NavigationStack { V2IOSNewCharacterView(chapterContext: context, onCreated: onCreated) }
            .environmentObject(leaveCoordinator)
            .v2IOSPage()
            .background(V2IOSDismissAttemptObserver(
                shouldDismiss: { !leaveCoordinator.blocksDismissal },
                onAttempt: leaveCoordinator.requestLeave))
            .interactiveDismissDisabled(leaveCoordinator.isSaving)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(V2DeskMetric.sheetCornerRadius)
    }
}

private struct V2IOSNewCharacterView: View {
    var chapterContext: ChapterInteractionContext? = nil
    var onCreated: ((Character) -> Void)? = nil
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var workspace: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var sheetLeaveCoordinator: V2IOSCharacterSheetLeaveCoordinator
    @FocusState private var focusedField: V2IOSCharacterFieldID?
    @State private var name = ""
    @State private var role = ""
    @State private var profile = ""
    @State private var saving = false
    @State private var showingLeaveConfirmation = false
    @State private var submissionID: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                V2IOSCharacterField(label: "姓名", text: $name, field: .name, focusedField: $focusedField)
                V2IOSCharacterField(label: "身份", text: $role, field: .role, focusedField: $focusedField)
                V2IOSCharacterField(label: "人物设定", text: $profile, field: .profile, focusedField: $focusedField, multiline: true)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .disabled(saving)
        }
        .v2IOSNoticeOverlay()
        .navigationTitle("新增人物")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isDirty || saving)
        .toolbar {
            if isDirty || chapterContext != nil {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消", action: requestDismiss)
                        .disabled(saving)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(saving ? "创建中" : (chapterContext == nil ? "创建" : "创建并选中"), action: create)
                    .disabled(saving || name.v2IOSTrimmed.isEmpty)
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focusedField = nil }
            }
        }
        .confirmationDialog("放弃新增人物？", isPresented: $showingLeaveConfirmation, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("输入的姓名、身份和设定不会保存。")
        }
        .onAppear(perform: syncSheetLeaveCoordinator)
        .onChange(of: isDirty) { _, _ in syncSheetLeaveCoordinator() }
        .onChange(of: saving) { _, _ in syncSheetLeaveCoordinator() }
        .onDisappear { submissionID = nil }
    }

    private var isDirty: Bool {
        !name.v2IOSTrimmed.isEmpty || !role.v2IOSTrimmed.isEmpty || !profile.v2IOSTrimmed.isEmpty
    }

    private func requestDismiss() {
        guard !saving else { return }
        if isDirty { showingLeaveConfirmation = true }
        else { dismiss() }
    }

    private func syncSheetLeaveCoordinator() {
        sheetLeaveCoordinator.register(requestLeave: requestDismiss)
        sheetLeaveCoordinator.update(isDirty: isDirty, isSaving: saving)
    }

    private func ownsChapterContext(_ context: ChapterInteractionContext) -> Bool {
        context.owns(bookID: session.currentBook?.id, bookContextID: session.bookContextID,
            chapterID: editor.currentChapter?.id, navigationID: workspace.chapterNavigationID,
            editorContextID: editor.editingSessionID)
            && workspace.chapterPath.last?.id == context.chapterID
            && ChapterEditingPolicy.canEdit(editor.currentChapter)
    }

    private func create() {
        guard !saving, !name.v2IOSTrimmed.isEmpty else { return }
        guard let bookID = session.currentBook?.id else { return }
        let context = session.bookContextID
        let chapterReceipt = chapterContext
        if let chapterReceipt, !ownsChapterContext(chapterReceipt) { return }
        let submittedName = name, submittedRole = role, submittedProfile = profile
        let id = UUID()
        submissionID = id
        saving = true
        Task {
            guard submissionID == id, session.currentBook?.id == bookID, session.bookContextID == context else {
                saving = false; submissionID = nil; return
            }
            if let chapterReceipt, !ownsChapterContext(chapterReceipt) {
                saving = false; submissionID = nil; return
            }
            let created = await characters.create(
                name: submittedName.v2IOSTrimmed,
                role: submittedRole.v2IOSTrimmed,
                fixedProfile: submittedProfile
            )
            guard submissionID == id else { return }
            saving = false
            submissionID = nil
            guard let created, session.currentBook?.id == bookID, session.bookContextID == context,
                  name == submittedName, role == submittedRole, profile == submittedProfile else { return }
            if let chapterReceipt {
                guard ownsChapterContext(chapterReceipt) else { return }
                onCreated?(created)
            }
            dismiss()
        }
    }
}

enum V2IOSInspirationPresentation {
    static let compactDetent = PresentationDetent.height(230)
}

struct V2IOSInspirationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var inspiration: InspirationCreatorStore
    @EnvironmentObject private var chapterActions: V2IOSChapterActionCoordinator
    @EnvironmentObject private var sync: ClientSyncStore
    @Binding var selectedDetent: PresentationDetent
    @State private var addingID: String?

    var body: some View {
        Group {
            if needsScrolling {
                ScrollView { sheetContents }
            } else {
                sheetContents
            }
        }
        .v2IOSNoticeOverlay()
        .v2IOSPage()
        .onAppear {
            if inspiration.isLoading || !inspiration.cards.isEmpty || inspiration.errorMessage != nil {
                selectedDetent = .large
            }
        }
        .onChange(of: inspiration.cards.count) { _, count in
            if count > 0 { selectedDetent = .large }
        }
        .onChange(of: inspiration.errorMessage) { _, message in
            if message != nil { selectedDetent = .large }
        }
    }

    private var canEditChapter: Bool { ChapterEditingPolicy.canEdit(editor.currentChapter) }
    private var isStale: Bool { inspiration.isStale(comparedTo: editor.currentChapter) }
    private var needsScrolling: Bool {
        inspiration.isLoading || !inspiration.cards.isEmpty || inspiration.errorMessage != nil
    }

    private var sheetContents: some View {
        VStack(alignment: .leading, spacing: 16) {
            V2IOSSheetHeader(title: "找灵感", dismiss: dismiss.callAsFunction, dismissTitle: "完成")
            TextField("本章推进边界（可选）", text: $inspiration.pacingBoundary)
                .font(V2DeskType.prose(14)).textFieldStyle(.plain).padding(13).v2IOSPaper()
                .disabled(!canEditChapter)
            if inspiration.isLoading { ProgressView("正在找灵感").frame(maxWidth: .infinity, minHeight: 120) }
            if let error = inspiration.errorMessage {
                Text(error).font(V2DeskType.control(13)).foregroundStyle(Color.red).padding(13).v2IOSPaper(.card)
            }
            if isStale, !inspiration.cards.isEmpty {
                Text("这些方向基于修改前内容；仍可主动采用，也可按最新内容重想。")
                    .font(V2DeskType.control(12.5)).foregroundStyle(Color.secondary)
            }
            ForEach(inspiration.cards) { card in
                VStack(alignment: .leading, spacing: 12) {
                    Text(card.body).font(V2DeskType.prose(14.5)).lineSpacing(6)
                    V2IOSSecondaryButton(title: inspiration.adoptedCardIDs.contains(card.id) || addingID == card.id ? "已加入 Bible" : (isStale ? "仍追加到 Bible" : "追加到 Bible")) { add(card) }
                        .disabled(!canEditChapter || inspiration.adoptedCardIDs.contains(card.id) || addingID == card.id)
                }.padding(14).v2IOSPaper(.manuscriptPaper)
            }
            if inspiration.canUndo(chapterID: editor.currentChapter?.id ?? "", currentBible: editor.currentChapter?.userPrompt ?? "") {
                V2IOSSecondaryButton(title: "撤销这次加入", tone: .accent) { undo() }
                    .disabled(!canEditChapter)
            }
            V2IOSPrimaryButton(title: isStale ? "按最新内容重想" : (inspiration.cards.isEmpty ? "开始找灵感" : "换一批"), disabled: inspiration.isLoading || !canEditChapter || !sync.networkActionsAvailable || chapterActions.busy || !chapterActions.canMutate(editor: editor)) {
                selectedDetent = .large
                if let chapter = editor.currentChapter { inspiration.generate(for: chapter) }
            }
        }
        .padding(20)
    }

    private func add(_ card: InspirationCard) {
        guard let chapter = editor.currentChapter else { return }
        guard ChapterEditingPolicy.canEdit(chapter) else { return }
        addingID = card.id
        defer { addingID = nil }
        let before = chapter.userPrompt
        let after = before.v2IOSTrimmed.isEmpty ? card.body : "\(before)\n\n\(card.body)"
        editor.editString(\.userPrompt, value: after)
        inspiration.recordAdoption(card: card, chapterID: chapter.id, before: before, after: after)
    }
    private func undo() {
        guard let chapter = editor.currentChapter else { return }
        guard ChapterEditingPolicy.canEdit(chapter) else { return }
        guard let before = inspiration.consumeUndo(chapterID: chapter.id, currentBible: chapter.userPrompt) else { return }
        editor.editString(\.userPrompt, value: before)
    }
}

struct V2IOSSheetHeader: View {
    let title: String
    let dismiss: () -> Void
    var dismissTitle = "取消"
    var trailing: String? = nil
    var trailingAction: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 10) {
            Button(dismissTitle, action: dismiss)
                .font(V2DeskType.control(13, weight: .medium))
                .frame(minWidth: V2DeskMetric.mobileTapTarget, minHeight: V2DeskMetric.mobileTapTarget)
                .buttonStyle(.plain)
                .accessibilityLabel("关闭\(title)")
            Spacer(minLength: 4)
            Text(title)
                .font(V2DeskType.prose(18, weight: .semibold))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            if let trailing, let trailingAction {
                Button(trailing, action: trailingAction)
                    .font(V2DeskType.control(13, weight: .medium))
                    .frame(minWidth: V2DeskMetric.mobileTapTarget, minHeight: V2DeskMetric.mobileTapTarget)
                    .buttonStyle(.plain)
            } else {
                Color.clear.frame(width: V2DeskMetric.mobileTapTarget, height: V2DeskMetric.mobileTapTarget)
            }
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 52)
    }
}

struct V2IOSReferencePeopleSheet: View {
    let chapter: Chapter
    @ObservedObject var actions: V2IOSChapterActionCoordinator
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var sync: ClientSyncStore
    @EnvironmentObject private var notices: NoticeBus
    @State private var receipt: ChapterInteractionContext?
    @State private var original: [ChapterLink] = []
    @State private var selection: [ChapterLink] = []
    @State private var createContext: ChapterInteractionContext?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("所选人物卡会提供给 Writer 作参考。谁出场由 Bible 决定。")
                        .font(.subheadline).foregroundStyle(.secondary).padding(.bottom, 16)
                    if visibleCharacters.isEmpty {
                        Text(canEdit ? "还没有人物卡" : "本章没有参考人物")
                            .font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 10)
                    }
                    ForEach(visibleCharacters) { character in
                        let link = ChapterLink(characterId: character.id)
                        let selected = selection.contains(link)
                        Button {
                            if let index = selection.firstIndex(of: link) { selection.remove(at: index) }
                            else { selection.append(link) }
                        } label: {
                            HStack(spacing: 12) {
                                V2IOSCharacterAvatar(character: character, diameter: 36)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(character.name).font(.body.weight(.medium)).foregroundStyle(.primary)
                                    if !character.role.v2IOSTrimmed.isEmpty {
                                        Text(character.role).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if canEdit {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected ? V2IOSColors.blue : .secondary)
                                        .font(.title3)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!canEdit)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        Divider()
                    }
                    if canEdit {
                        Button {
                            guard sync.networkActionsAvailable, let receipt, owns(receipt) else { return }
                            createContext = receipt
                        } label: {
                            Label("新增人物", systemImage: "plus")
                                .frame(minHeight: 44)
                        }
                        .disabled(!sync.networkActionsAvailable)
                    }
                }
                .padding(20)
            }
            .v2IOSPage()
            .v2IOSNoticeOverlay()
            .navigationTitle("本章参考人物")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if canEdit {
                    ToolbarItem(placement: .cancellationAction) { Button("取消", action: dismiss.callAsFunction) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(canEdit ? "完成选择（\(selection.count)）" : "完成", action: commit)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .sheet(item: $createContext) { context in
            V2IOSNewChapterCharacterSheet(context: context) { created in
                guard owns(context) else { return }
                let link = ChapterLink(characterId: created.id)
                if !selection.contains(link) { selection.append(link) }
            }
        }
        .onAppear {
            guard receipt == nil else { return }
            receipt = actions.context(chapterID: chapter.id, bookID: chapter.bookId,
                                      editor: editor, session: session, workspace: workspace)
            original = editor.currentChapter?.id == chapter.id ? editor.currentChapter?.characterLinks ?? [] : chapter.characterLinks
            selection = original
        }
    }

    private var canEdit: Bool {
        guard let receipt, owns(receipt) else { return false }
        return ChapterEditingPolicy.canEdit(editor.currentChapter) && actions.canMutate(editor: editor) && !actions.busy
    }

    private var visibleCharacters: [Character] {
        if canEdit { return characters.characters }
        return characters.characters.filter { selection.contains(ChapterLink(characterId: $0.id)) }
    }

    private func owns(_ context: ChapterInteractionContext) -> Bool {
        actions.owns(context, editor: editor, session: session, workspace: workspace)
    }

    private func commit() {
        guard canEdit, selection != original else { dismiss(); return }
        guard editor.currentChapter?.characterLinks == original else {
            notices.publish("参考人物已在别处变化，请关闭后重新选择。")
            return
        }
        editor.setCharacterLinks(selection)
        editor.persistLocalDraftIfNeeded()
        dismiss()
    }
}
