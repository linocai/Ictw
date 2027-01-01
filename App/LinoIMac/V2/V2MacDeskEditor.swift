import SwiftUI
import UniformTypeIdentifiers

private struct V2MacDeskTaskBanner: View {
    let banner: V2DeskTaskBanner
    let primaryAction: V2DeskPrimaryAction
    let perform: (V2DeskPrimaryAction) -> Void
    @EnvironmentObject private var sync: ClientSyncStore
    @Environment(\.colorScheme) private var colorScheme

    @State private var showingDetails = false

    var body: some View {
        HStack(spacing: 10) {
            V2DeskStatusMark(marker: V2DeskMarker(kind: banner.tone == .neutral ? .hollowRing : .solidDot, tone: banner.tone), diameter: 7)
            VStack(alignment: .leading, spacing: 4) {
                Text(banner.text)
                    .font(V2DeskType.control(12.5, weight: .medium))
                    .foregroundStyle(V2DeskPalette.color(.ink, scheme: colorScheme))
                if let detail = banner.detail, !detail.isEmpty {
                    Text(detail)
                        .font(V2DeskType.control(11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if let detail = banner.detail, !detail.isEmpty {
                Button("查看原因") { showingDetails = true }
                    .buttonStyle(.plain)
                    .font(V2DeskType.control(12.5, weight: .medium))
                    .fixedSize()
                    .frame(minHeight: 32)
            }
            if let action = banner.action, action != primaryAction {
                Button(action.title) { perform(action) }
                    .buttonStyle(V2MacDeskButton(kind: banner.tone == .danger ? .secondary : .quiet, compact: true))
                    .disabled(action.requiresNetwork && !sync.networkActionsAvailable)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 9)
        .background(background)
        .overlay(alignment: .bottom) { Rectangle().fill(banner.tone.v2MacColor(scheme: colorScheme).opacity(0.28)).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .sheet(isPresented: $showingDetails) { NoticeDetailSheet(title: banner.text, message: banner.detail ?? "") }
    }

    private var background: Color {
        switch banner.tone {
        case .accent: V2DeskPalette.color(.taskWriting, scheme: colorScheme)
        case .success: V2DeskPalette.color(.taskSuccess, scheme: colorScheme)
        case .warning: V2DeskPalette.color(.taskWarning, scheme: colorScheme)
        case .danger: V2DeskPalette.color(.taskFailure, scheme: colorScheme)
        case .neutral, .stale: V2DeskPalette.color(.card, scheme: colorScheme)
        }
    }
}

struct V2MacEvidenceFace: View {
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var sync: ClientSyncStore
    @Environment(\.colorScheme) private var colorScheme

    private var snapshot: V2DeskSnapshot {
        V2DeskPresentation.make(V2DeskEditorSource(chapter: editor.currentChapter, writingPhase: editor.writingPhase, checkerResult: editor.checkerResult, checkerAppliesToVisibleDraft: editor.checkerAppliesToVisibleDraft, checkerRefreshing: editor.checkerRefreshing, staleCheckedSnapshot: editor.staleCheckedSnapshot, saveState: editor.saveState, connectionInterrupted: editor.pollingConnectionInterrupted, taskMonitoringMessage: editor.taskMonitoringMessage, checkerTarget: editor.checkerTarget, isLastChapterInBook: false))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch snapshot.evidence {
            case .none:
                Text("复查后，结论会留在这里。")
                    .font(V2DeskType.control(12))
                    .foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
            case .unavailable:
                Text("检查没有得出结论，可以复查当前正文。")
                    .font(V2DeskType.control(12))
                    .foregroundStyle(V2DeskPalette.color(.warning, scheme: colorScheme))
            case .current(let verdict, let issues):
                V2MacEvidenceHeadline(verdict: verdict, stale: false)
                V2MacEvidenceCards(issues: issues, stale: false)
            case .stale(let verdict, let issues, _):
                HStack(spacing: 8) {
                    V2MacDeskStripeBackground().frame(width: 24, height: 24).clipShape(RoundedRectangle(cornerRadius: 4))
                    Text("正文已改，以下结论已失效")
                        .font(V2DeskType.control(12, weight: .medium))
                        .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                }
                V2MacEvidenceHeadline(verdict: verdict, stale: true)
                V2MacEvidenceCards(issues: issues, stale: true)
            }
            if ChapterEditingPolicy.canEdit(editor.currentChapter),
               editor.currentChapter?.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                Button(editor.checkerRefreshing ? "正在复查…" : "复查当前正文") {
                    let chapterID = editor.currentChapter?.id
                    let sessionID = editor.editingSessionID
                    Task {
                        guard editor.currentChapter?.id == chapterID, editor.editingSessionID == sessionID else { return }
                        _ = await editor.rerunChecker()
                    }
                }
                .buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
                .disabled(!canChangeCheckerState)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var canChangeCheckerState: Bool {
        sync.networkActionsAvailable && !editor.writingPhase.isActive && !editor.checkerRefreshing && !editor.isSaving
    }

}

private struct V2MacEvidenceHeadline: View {
    let verdict: V2DeskCheckerVerdict
    let stale: Bool
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Text(verdict == .passed ? "检查通过 · 对应当前正文" : (verdict == .unavailable ? "检查暂不可用" : "检查发现问题"))
            .font(V2DeskType.control(12.5, weight: .medium))
            .foregroundStyle(stale ? V2DeskPalette.color(.metadataInk, scheme: colorScheme) : (verdict == .passed ? V2DeskPalette.color(.success, scheme: colorScheme) : V2DeskPalette.color(.warning, scheme: colorScheme)))
    }
}

private struct V2MacEvidenceCards: View {
    let issues: [V2DeskEvidenceItem]
    let stale: Bool
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        if issues.isEmpty && !stale {
            EmptyView()
        } else {
            ForEach(issues) { issue in
                VStack(alignment: .leading, spacing: 7) {
                    Text(issue.kindLabel).font(V2DeskType.control(10.5)).foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
                    Text(issue.reason).font(V2DeskType.control(12.5, weight: .medium))
                    if !issue.draftEvidence.isEmpty {
                        Text(issue.draftEvidence).font(V2DeskType.prose(12)).foregroundStyle(V2DeskPalette.color(.ink, scheme: colorScheme))
                    }
                    if !issue.bibleEvidence.isEmpty { Text(issue.bibleEvidence).font(V2DeskType.control(11.5)).foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme)) }
                    if let label = CheckerEvidenceSourcePresentation.label(for: issue.sourceKind),
                       !issue.sourceEvidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       !(issue.sourceKind == "bible" && issue.sourceEvidence == issue.bibleEvidence) {
                        Text("\(label)：\(issue.sourceEvidence)")
                            .font(V2DeskType.control(11.5))
                            .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(11)
                .background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme))
                .opacity(stale ? 0.5 : 1)
                .overlay { RoundedRectangle(cornerRadius: 7).stroke(V2DeskPalette.color(.line, scheme: colorScheme)) }
            }
        }
    }
}

struct V2MacReaderBackgroundFace: View {
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var sync: ClientSyncStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if editor.currentChapter != nil {
                HStack {
                    Button("刷新本章背景", action: refreshBackground)
                        .buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
                        .disabled(!editor.canRefreshReaderBackground || !sync.networkActionsAvailable)
                    if editor.readerBackgroundLoading { ProgressView().controlSize(.small) }
                    if editor.taskKind == "reader", editor.canCancelJob {
                        Button("取消刷新", action: cancelBackgroundRefresh)
                            .buttonStyle(V2MacDeskButton(kind: .quiet, compact: true))
                            .disabled(!sync.networkActionsAvailable)
                    }
                }
                if let error = editor.readerBackgroundError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(V2DeskType.control(12))
                        .foregroundStyle(.secondary)
                    if editor.taskKind != "reader" || !editor.writingPhase.isFailed {
                        Button("重新读取") { Task { await editor.loadReaderBackground() } }
                            .buttonStyle(V2MacDeskButton(kind: .quiet, compact: true))
                            .disabled(editor.readerBackgroundLoading || !sync.networkActionsAvailable)
                    }
                } else if !sync.networkActionsAvailable, editor.readerBackground == nil {
                    Text("联网后可查看本章背景。")
                        .font(V2DeskType.control(12)).foregroundStyle(.secondary)
                }
                if let background = editor.readerBackground {
                    if background.stale {
                        Label("前文或本章取材依据已变动，可刷新背景。", systemImage: "clock")
                            .font(V2DeskType.control(11.5))
                            .foregroundStyle(.secondary)
                    }
                    if let text = background.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(text)
                            .font(V2DeskType.prose(13))
                            .lineSpacing(5)
                            .textSelection(.enabled)
                    } else if !editor.readerBackgroundLoading {
                        Text("目前没有已整理的背景。")
                            .font(V2DeskType.control(12)).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: editor.currentChapter?.id) {
            if sync.networkActionsAvailable, editor.currentChapter != nil { await editor.loadReaderBackground() }
        }
    }

    private func refreshBackground() {
        let chapterID = editor.currentChapter?.id
        let sessionID = editor.editingSessionID
        Task {
            guard editor.currentChapter?.id == chapterID, editor.editingSessionID == sessionID else { return }
            await editor.refreshReaderBackground()
        }
    }

    private func cancelBackgroundRefresh() {
        let chapterID = editor.currentChapter?.id
        let sessionID = editor.editingSessionID
        Task {
            guard editor.currentChapter?.id == chapterID, editor.editingSessionID == sessionID,
                  editor.taskKind == "reader" else { return }
            _ = await editor.cancelWriting()
        }
    }
}

// MARK: - Chapter workspace

struct V2MacManuscriptDesk: View {
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var sync: ClientSyncStore
    @EnvironmentObject private var notices: NoticeBus
    @Environment(\.colorScheme) private var colorScheme
    let snapshot: V2DeskSnapshot
    @Binding var page: V2MacChapterPage
    @Binding var immersive: Bool
    @Binding var editingManuscript: Bool
    let locatedHit: V2MacSearchHit?
    let onOpenSheet: (V2MacDeskSheet) -> Void
    let onStartNewChapter: () -> Void
    let onNavigate: (ChapterSummary, V2MacChapterPage) -> Void
    let perform: (V2DeskPrimaryAction) -> Void
    let onAccept: () -> Void
    let onReopen: () -> Void
    let onRewrite: () -> Void
    let navigationInFlight: Bool

    @State private var modification: V31DraftEdit?
    @State private var editMode: EditMode = .paragraphs
    @State private var selection: Set<Int> = []
    @State private var draft = ""
    @State private var importing = false
    @State private var discardEdits = false

    private enum EditMode: Hashable { case paragraphs, fullText }

    var body: some View {
        VStack(spacing: 0) {
            if !sync.networkActionsAvailable && !immersive {
                V2DeskOfflineExplanation()
                    .padding(.horizontal, 24).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(V2DeskPalette.color(.taskWarning, scheme: colorScheme))
            }
            if let chapter = editor.currentChapter {
                chapterContent(chapter)
            } else if navigationInFlight || workspace.isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                V2MacDeskEmptyPrompt(title: "这本书还没有章节", actionTitle: "新建章节", action: onStartNewChapter, actionDisabled: !sync.networkActionsAvailable)
            }
        }
        .background(V2MacStyle.paper)
        .onChange(of: editor.editingSessionID) { _, _ in
            if modification != nil { finishEditing() }
        }
        .onExitCommand {
            if immersive { immersive = false }
            else if modification != nil { requestCancelEdit() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText], onCompletion: importText)
        .confirmationDialog("放弃正文编辑？", isPresented: $discardEdits, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive, action: finishEditing)
            Button("继续编辑", role: .cancel) {}
        }
    }

    @ViewBuilder private func chapterContent(_ chapter: Chapter) -> some View {
        if let modification {
            let deletion = V2MacDraftDeletion(draft: draft, modification: modification)
            editToolbar
            if editMode == .paragraphs {
                selectableParagraphs(deletion.paragraphs)
            } else {
                TextEditor(text: $draft)
                    .accessibilityLabel("编辑正文")
                    .font(.system(size: 17)).lineSpacing(8)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 34).padding(.vertical, 18)
            }
            editFooter(modification, deletion: deletion)
        } else {
            if let banner = snapshot.taskBanner, banner.kind != .checking, !immersive {
                V2MacDeskTaskBanner(banner: banner, primaryAction: .none, perform: perform)
            }
            if page == .bible {
                V2MacBiblePage(chapter: chapter, locatedHit: locatedHit, openSheet: onOpenSheet)
                    .id(chapter.id)
                bibleFooter(chapter)
            } else if chapter.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                V2MacDeskEmptyPrompt(title: "还没有正文", actionTitle: "返回 Bible") { page = .bible }
                if ChapterEditingPolicy.canEdit(chapter) && !blocked {
                    Button("导入或粘贴已有稿件") { startEdit(mode: .fullText) }
                        .buttonStyle(.link).padding(.bottom, 22)
                }
            } else {
                if chapter.status != "finalized" && !immersive { checkerBar }
                V2MacProsePage(chapter: chapter, locatedHit: locatedHit, immersive: $immersive)
                    .id(chapter.id)
                if !immersive { manuscriptFooter(chapter) }
            }
        }
    }

    private var blocked: Bool {
        navigationInFlight || V2IOSChapterInteractionPolicy.blocksChapterMutation(
            phase: editor.writingPhase, saving: editor.isSaving, checking: editor.checkerRefreshing)
    }

    private var networkBlocked: Bool { blocked || !sync.networkActionsAvailable }

    private var checkerBar: some View {
        let state = snapshot.checkerStatus
        return HStack(spacing: 10) {
            Text("正文 \(editor.draftCharCount.formatted()) 字").font(.caption).foregroundStyle(.secondary)
            Spacer()
            switch state {
            case .checking:
                ProgressView().controlSize(.small)
                Text(state.title).foregroundStyle(.secondary)
            case .passed, .issues:
                Button { onOpenSheet(.checker) } label: {
                    Label(state.title, systemImage: state == .passed ? "checkmark.circle" : "exclamationmark.circle")
                        .foregroundStyle(state == .passed ? .green : .orange)
                }.buttonStyle(.plain)
            case .unchecked, .unavailable, .draftChanged, .inputsChanged:
                if let action = snapshot.taskBanner?.action, action == .openReaderBackground || action == .openSettings {
                    Button(action.title) { perform(action) }.buttonStyle(.link)
                        .disabled(action.requiresNetwork && !sync.networkActionsAvailable)
                } else {
                    Button { perform(.rerunChecker) } label: {
                        Label(state.title, systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.link)
                    .disabled(networkBlocked)
                    V2MacDeskIconButton(symbol: "info.circle", label: "检查详情") { onOpenSheet(.checker) }
                }
            }
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 25)
        .frame(height: 38)
        .background(V2MacStyle.rail(scheme: colorScheme))
        .overlay(alignment: .bottom) { V2MacDeskHairline() }
    }

    private func bibleFooter(_ chapter: Chapter) -> some View {
        HStack(spacing: 10) {
            Text("Bible \(chapter.userPrompt.filter { !$0.isWhitespace }.count.formatted()) 字")
            Text("|").foregroundStyle(.tertiary)
            Text("正文至少 4,000 字")
            Spacer()
            if chapter.status == "finalized" {
                Button("重新编辑", action: onReopen).buttonStyle(V2MacDeskButton(kind: .secondary))
                    .disabled(networkBlocked)
                Button { page = .manuscript } label: { Label("阅读正文", systemImage: "book") }
                    .buttonStyle(V2MacDeskButton(kind: .primary))
            } else if !editor.writingPhase.isActive {
                ViewThatFits {
                    HStack(spacing: 8) {
                        if chapter.draftText.isEmpty {
                            Button("导入稿件") { startEdit(mode: .fullText) }
                                .buttonStyle(V2MacDeskButton(kind: .quiet, compact: true)).disabled(blocked)
                        }
                        generationButton(chapter)
                    }
                    generationButton(chapter)
                }
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .modifier(V2MacChapterFooter())
    }

    private func generationButton(_ chapter: Chapter) -> some View {
        Button {
            if chapter.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { perform(.generate) }
            else { onRewrite() }
        } label: {
            Label(chapter.draftText.isEmpty ? "生成正文" : "重新生成", systemImage: chapter.draftText.isEmpty ? "sparkles" : "arrow.clockwise")
        }
        .buttonStyle(V2MacDeskButton(kind: .primary))
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(networkBlocked)
    }

    private func manuscriptFooter(_ chapter: Chapter) -> some View {
        HStack(spacing: 8) {
            if chapter.status == "finalized" {
                if let previous = V2DeskReadingOrder.previous(after: chapter.id, in: workspace.chapters) {
                    Button { onNavigate(previous, previous.status == "finalized" ? .manuscript : .bible) } label: {
                        Label("上一章", systemImage: "chevron.left")
                    }
                    .buttonStyle(V2MacDeskButton(kind: .secondary))
                    .disabled(navigationInFlight)
                }
                Spacer()
                Button("重新编辑", action: onReopen)
                    .buttonStyle(V2MacDeskButton(kind: .quiet)).disabled(networkBlocked)
                nextButton(chapter)
            } else {
                Button { startEdit(mode: .paragraphs) } label: { Label("删改", systemImage: "square.and.pencil") }
                    .buttonStyle(V2MacDeskButton(kind: .secondary)).disabled(blocked)
                if editor.canUndoDraftEdit {
                    V2MacDeskIconButton(symbol: "arrow.uturn.backward", label: "撤销上次删改", disabled: blocked) { _ = editor.undoDraftEdit() }
                }
                Spacer()
                Button("重新生成", action: onRewrite)
                    .buttonStyle(V2MacDeskButton(kind: .secondary)).disabled(networkBlocked)
                Button(action: onAccept) { Label("接受并定稿", systemImage: "checkmark") }
                    .buttonStyle(V2MacDeskButton(kind: .primary)).disabled(networkBlocked)
            }
        }
        .modifier(V2MacChapterFooter())
    }

    @ViewBuilder private func nextButton(_ chapter: Chapter) -> some View {
        switch V2DeskReadingOrder.next(after: chapter.id, in: workspace.chapters) {
        case .read(let next):
            Button { onNavigate(next, .manuscript) } label: { Label("下一章", systemImage: "chevron.right") }
                .buttonStyle(V2MacDeskButton(kind: .primary)).disabled(navigationInFlight)
        case .write(let next):
            Button("继续创作") { onNavigate(next, .bible) }
                .buttonStyle(V2MacDeskButton(kind: .primary)).disabled(navigationInFlight)
        case .startNewChapter:
            Button(action: onStartNewChapter) { Label("写下一章", systemImage: "plus") }
                .buttonStyle(V2MacDeskButton(kind: .primary)).disabled(networkBlocked)
        case .none:
            EmptyView()
        }
    }

    private var editToolbar: some View {
        HStack(spacing: 16) {
            Button("取消", action: requestCancelEdit).buttonStyle(.link)
                .keyboardShortcut(.cancelAction)
            Spacer()
            Picker("删改方式", selection: Binding(get: { editMode }, set: selectEditMode)) {
                Text("删段").tag(EditMode.paragraphs)
                Text("编辑全文").tag(EditMode.fullText)
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 185)
            Spacer()
            if editMode == .fullText {
                Button("导入 TXT") { importing = true }.buttonStyle(.link)
            }
        }
        .padding(.leading, 84).padding(.trailing, 24)
        .frame(height: 61)
        .overlay(alignment: .bottom) { V2MacDeskHairline() }
    }

    private func selectableParagraphs(_ paragraphs: [V31DraftParagraph]) -> some View {
        ScrollView {
            VStack(spacing: 7) {
                ForEach(paragraphs) { paragraph in
                    Toggle(isOn: Binding(get: { selection.contains(paragraph.id) }, set: { selected in
                        if selected { selection.insert(paragraph.id) } else { selection.remove(paragraph.id) }
                    })) {
                        Text(paragraph.text).font(.system(size: 17, design: .serif))
                            .lineSpacing(8).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.checkbox)
                    .padding(12)
                    .background(selection.contains(paragraph.id) ? V2MacStyle.blue.opacity(0.10) : .clear,
                                in: RoundedRectangle(cornerRadius: 7))
                }
            }
            .frame(maxWidth: 680)
            .padding(.horizontal, 22).padding(.vertical, 18)
            .frame(maxWidth: .infinity)
        }
    }

    private func editFooter(_ change: V31DraftEdit, deletion: V2MacDraftDeletion) -> some View {
        HStack {
            if editMode == .paragraphs {
                Text(selection.isEmpty ? "点选要删除的段落" : "已选 \(selection.count) 段")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("删除选中段落", role: .destructive) {
                    let applied = deletion.submit(selection) { text, original in
                        editor.applyDraftEdit(text, basedOn: original)
                    }
                    if applied { finishEditing() } else { reportEditFailure() }
                }
                .buttonStyle(V2MacDeskButton(kind: .danger))
                .disabled(deletion.body(removing: selection) == nil)
            } else {
                Spacer()
                Button("保存修改") {
                    if editor.applyDraftEdit(draft, basedOn: change) { finishEditing() }
                    else { reportEditFailure() }
                }
                .buttonStyle(V2MacDeskButton(kind: .primary))
                .disabled(!draft.contains { !$0.isWhitespace })
            }
        }
        .modifier(V2MacChapterFooter())
    }

    private func selectEditMode(_ mode: EditMode) {
        guard mode != editMode else { return }
        selection = []
        editMode = mode
    }

    private func startEdit(mode: EditMode) {
        guard let change = editor.beginDraftEdit() else { return }
        if immersive { immersive = false }
        editMode = mode
        draft = change.originalText
        selection = []
        modification = change
        editingManuscript = true
    }

    private func finishEditing() {
        modification = nil
        selection = []
        draft = ""
        editingManuscript = false
        page = .manuscript
    }

    private func requestCancelEdit() {
        if draft != modification?.originalText { discardEdits = true }
        else { finishEditing() }
    }

    private func reportEditFailure() {
        notices.publish("无法应用本次修改，请确认当前章节状态后重试。编辑内容仍留在这里。", tone: .error)
    }

    private func importText(_ result: Result<URL, any Error>) {
        guard modification != nil else { return }
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            draft = try String(contentsOf: url, encoding: .utf8)
            selectEditMode(.fullText)
        } catch {
            if (error as NSError).code != NSUserCancelledError {
                notices.publish("无法读取此稿件。请选择 UTF-8 编码的 TXT 文件。", tone: .error)
            }
        }
    }
}

private struct V2MacDraftDeletion {
    let draft: String
    let modification: V31DraftEdit

    private var paragraphSnapshot: V31DraftEdit {
        V31DraftEdit(chapterID: modification.chapterID, editorID: modification.editorID,
                     localRevision: modification.localRevision, originalText: draft)
    }

    var paragraphs: [V31DraftParagraph] { paragraphSnapshot.paragraphs }

    func body(removing ids: Set<Int>) -> String? {
        paragraphSnapshot.removingParagraphs(ids)
    }

    func submit(_ ids: Set<Int>, apply: (String, V31DraftEdit) -> Bool) -> Bool {
        guard let updated = body(removing: ids) else { return false }
        return apply(updated, modification)
    }
}

private struct V2MacChapterFooter: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 25)
            .frame(height: 72)
            .background(V2MacStyle.paper)
            .overlay(alignment: .top) { V2MacDeskHairline() }
    }
}

private struct V2MacBiblePage: View {
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var workspace: WorkspaceStore
    @Environment(\.colorScheme) private var colorScheme
    let chapter: Chapter
    let locatedHit: V2MacSearchHit?
    let openSheet: (V2MacDeskSheet) -> Void

    @FocusState private var focused: Focus?
    @State private var titleSelection: TextSelection?
    @State private var bibleSelection: TextSelection?
    private enum Focus { case title, bible }

    private var readOnly: Bool { chapter.status == "finalized" }
    private var references: [Character] {
        let ids = Set(chapter.characterLinks.map(\.characterId))
        return characters.characters.filter { ids.contains($0.id) }
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    title
                    HStack {
                        Label("本章剧情 Bible", systemImage: "square.and.pencil").font(.system(size: 14, weight: .semibold))
                            .symbolRenderingMode(.hierarchical)
                        Spacer()
                        if !readOnly {
                            Button { openSheet(.inspiration) } label: { Label("找灵感", systemImage: "lightbulb") }
                                .buttonStyle(.link)
                        }
                    }
                    .padding(.bottom, 16)
                    bible
                    Spacer(minLength: 18)
                    materials
                }
                .frame(maxWidth: 730)
                .padding(.horizontal, 32)
                .padding(.top, 43)
                .padding(.bottom, 27)
                .frame(minHeight: geometry.size.height, alignment: .top)
                .frame(maxWidth: .infinity)
            }
            .task(id: locatedHit?.id) { locateHit() }
        }
    }

    @ViewBuilder private var title: some View {
        if readOnly {
            Text(highlighted(chapter.title.isEmpty ? "未命名" : chapter.title, field: "chapter_title")).textSelection(.enabled)
                .font(.system(size: 29, weight: .bold))
                .padding(.bottom, 29)
        } else {
            TextField(text: field(\.title), selection: $titleSelection) { Text("章节标题") }
                .focused($focused, equals: .title)
                .font(.system(size: 29, weight: .bold))
                .textFieldStyle(.plain)
                .padding(.bottom, 29)
                .accessibilityLabel("章节标题")
        }
    }

    @ViewBuilder private var bible: some View {
        if readOnly {
            Text(highlighted(chapter.userPrompt.isEmpty ? "本章未填写 Bible" : chapter.userPrompt, field: "bible"))
                .font(.system(size: 16)).lineSpacing(11).textSelection(.enabled)
                .frame(minHeight: 110, alignment: .topLeading)
        } else {
            ZStack(alignment: .topLeading) {
                if chapter.userPrompt.isEmpty {
                    Text(V2BibleWritingHint.text)
                        .font(.system(size: 16)).lineSpacing(11)
                        .foregroundStyle(.secondary.opacity(0.72))
                        .padding(.horizontal, 3).padding(.top, 3).allowsHitTesting(false)
                }
                TextEditor(text: field(\.userPrompt), selection: $bibleSelection)
                    .accessibilityLabel("本章剧情 Bible")
                    .scrollContentBackground(.hidden)
                    .font(.system(size: 16)).lineSpacing(11)
                    .focused($focused, equals: .bible)
                    .frame(minHeight: 196)
                    .frame(maxHeight: 320)
            }
        }
    }

    private var materials: some View {
        VStack(alignment: .leading, spacing: 13) {
            V2MacDeskHairline()
            HStack(alignment: .top, spacing: 13) {
                Label("参考人物", systemImage: "person.2").frame(width: 101, alignment: .leading)
                    .padding(.top, 6)
                if references.isEmpty {
                    Text("未选择").foregroundStyle(.secondary).padding(.top, 6)
                } else {
                    V2MacFlowLayout {
                        ForEach(references) { person in
                            HStack(spacing: 6) {
                                V2MacPersonBadge(name: person.name).frame(width: 23, height: 23)
                                Text(person.name.isEmpty ? "未命名" : person.name).lineLimit(1)
                            }
                            .padding(.vertical, 3).padding(.leading, 3).padding(.trailing, 9)
                            .background(.quaternary, in: Capsule())
                        }
                    }
                }
                Spacer(minLength: 0)
                if !readOnly { materialLink("选择人物", sheet: .references) }
            }
            HStack(spacing: 13) {
                Label("本章背景", systemImage: "square.stack").frame(width: 101, alignment: .leading)
                let count = workspace.chapters.filter { $0.index < chapter.index && $0.status == "finalized" }.count
                Text(count > 0 ? "基于前 \(count) 章定稿整理" : "暂无前文").foregroundStyle(.secondary)
                Spacer()
                materialLink("查看", sheet: .background)
            }
        }
        .font(.system(size: 13, weight: .medium))
    }

    private func materialLink(_ label: String, sheet: V2MacDeskSheet) -> some View {
        Button { openSheet(sheet) } label: {
            HStack(spacing: 6) {
                Text(label)
                Image(systemName: "chevron.right").font(.caption)
            }
        }
        .buttonStyle(.link)
        .padding(.vertical, 5)
        .fixedSize()
    }

    private func field(_ keyPath: WritableKeyPath<Chapter, String>) -> Binding<String> {
        Binding(get: { editor.currentChapter?[keyPath: keyPath] ?? "" },
                set: {
                    guard editor.currentChapter?.id == chapter.id else { return }
                    editor.editString(keyPath, value: $0)
                })
    }

    private func highlighted(_ text: String, field: String) -> AttributedString {
        guard let locatedHit, locatedHit.result.chapterId == chapter.id else { return AttributedString(text) }
        return locatedHit.highlighted(text, field: field)
    }

    private func locateHit() {
        guard !readOnly, let locatedHit, locatedHit.result.chapterId == chapter.id else { return }
        if let range = locatedHit.range(in: chapter.title, field: "chapter_title") {
            focused = .title
            titleSelection = TextSelection(range: range)
        } else if let range = locatedHit.range(in: chapter.userPrompt, field: "bible") {
            focused = .bible
            bibleSelection = TextSelection(range: range)
        }
    }
}

private struct V2MacProsePage: View {
    @EnvironmentObject private var reading: V31ReadingStore
    let chapter: Chapter
    let locatedHit: V2MacSearchHit?
    @Binding var immersive: Bool

    @State private var scroll = ScrollPosition()
    @State private var measuredPosition = Position(distance: 0, offset: 0, viewport: 1)
    @State private var offsetToRestore: Double?

    private struct Position: Equatable {
        let distance: CGFloat
        let offset: CGFloat
        let viewport: CGFloat

        var fraction: Double { distance > 0 ? Double(min(max(offset / distance, 0), 1)) : 0 }
        var progress: Double { Double(min(max((offset + viewport) / (distance + viewport), 0), 1)) }
    }

    private var activeHit: V2MacSearchHit? {
        guard let locatedHit, locatedHit.result.chapterId == chapter.id, locatedHit.result.field == "body" else { return nil }
        return locatedHit
    }

    private var paragraphs: [String] {
        chapter.draftText.split(whereSeparator: \.isNewline).map(String.init)
    }

    private var hitIndex: Int? {
        guard let activeHit else { return nil }
        return paragraphs.firstIndex { $0.localizedCaseInsensitiveContains(activeHit.query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: reading.fontSize * 0.9) {
                        heading
                        ForEach(Array(paragraphs.enumerated()), id: \.offset) { index, text in
                            Text(index == hitIndex ? activeHit?.highlighted(text, field: "body") ?? AttributedString(text) : AttributedString(text))
                                .font(.system(size: reading.fontSize, design: .serif))
                                .lineSpacing(reading.fontSize * (reading.lineSpacing.multiplier - 1.22))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 4)
                                .background(index == hitIndex ? Color.orange.opacity(0.20) : .clear,
                                            in: RoundedRectangle(cornerRadius: 4))
                                .id(index)
                        }
                    }
                    .foregroundStyle(reading.theme.ink)
                    .frame(maxWidth: 650)
                    .padding(.horizontal, 32)
                    .padding(.top, 48)
                    .padding(.bottom, 64)
                    .frame(maxWidth: .infinity)
                }
                .scrollPosition($scroll)
                .onScrollGeometryChange(for: Position.self) { geometry in
                    Position(distance: max(0, geometry.contentSize.height + geometry.contentInsets.top
                                            + geometry.contentInsets.bottom - geometry.containerSize.height),
                             offset: geometry.contentOffset.y + geometry.contentInsets.top,
                             viewport: max(1, geometry.containerSize.height))
                } action: { _, value in
                    measuredPosition = value
                    restorePosition(value)
                }
                .onAppear {
                    reading.markOpened(bookID: chapter.bookId, chapterID: chapter.id)
                    if hitIndex == nil {
                        offsetToRestore = reading.position(bookID: chapter.bookId, chapterID: chapter.id, text: chapter.draftText)
                        restorePosition(measuredPosition)
                    }
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .idle { recordPosition() }
                }
                .onChange(of: reading.fontSize) { _, _ in prepareReflow() }
                .onChange(of: reading.lineSpacing) { _, _ in prepareReflow() }
                .task(id: activeHit?.id) {
                    if let hitIndex {
                        offsetToRestore = nil
                        proxy.scrollTo(hitIndex, anchor: .center)
                    }
                }
                .onDisappear(perform: recordPosition)
            }
            GeometryReader { geometry in
                Rectangle()
                    .fill(V2MacStyle.blue)
                    .frame(width: geometry.size.width * measuredPosition.progress, alignment: .leading)
            }
            .frame(height: 2)
            .background(reading.theme.ink.opacity(0.11))
            .accessibilityElement()
            .accessibilityLabel("阅读进度")
            .accessibilityValue(measuredPosition.progress.formatted(.percent.precision(.fractionLength(0))))
        }
        .background(reading.theme.paper)
        .overlay(alignment: .topTrailing) {
            if immersive {
                Button { immersive = false } label: {
                    Label("退出沉浸", systemImage: "arrow.down.right.and.arrow.up.left")
                }
                .buttonStyle(.bordered)
                .padding(15)
            }
        }
        .onChange(of: chapter.draftText) { _, _ in
            offsetToRestore = nil
            scroll.scrollTo(edge: .top)
        }
    }

    private var heading: some View {
        VStack(spacing: 12) {
            Text("第 \(chapter.index) 章")
                .font(.system(size: 12)).tracking(2).foregroundStyle(reading.theme.ink.opacity(0.65))
            Text(chapter.title.isEmpty ? "未命名" : chapter.title)
                .font(.system(size: 35, weight: .semibold, design: .serif))
                .multilineTextAlignment(.center)
            Image(systemName: "diamond").font(.system(size: 9)).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 14)
    }

    private func restorePosition(_ value: Position) {
        guard let offsetToRestore else { return }
        if offsetToRestore > 0 {
            guard value.distance > 0 else { return }
            scroll.scrollTo(y: offsetToRestore * value.distance)
        }
        self.offsetToRestore = nil
    }

    private func prepareReflow() {
        if offsetToRestore == nil { offsetToRestore = measuredPosition.fraction }
    }

    private func recordPosition() {
        guard offsetToRestore == nil else { return }
        reading.updatePosition(measuredPosition.fraction, bookID: chapter.bookId, chapterID: chapter.id, text: chapter.draftText)
    }
}

struct V2MacReaderPreferencesButton: View {
    @EnvironmentObject private var reading: V31ReadingStore
    @Binding var immersive: Bool
    @State private var showingPreferences = false

    var body: some View {
        Button { showingPreferences.toggle() } label: {
            Text("Aa").font(.system(size: 19, weight: .medium, design: .serif))
        }
        .buttonStyle(.plain).help("阅读设置").accessibilityLabel("阅读设置")
        .popover(isPresented: $showingPreferences) {
            VStack(alignment: .leading, spacing: 14) {
                Text("阅读设置").font(.headline)
                HStack(spacing: 7) {
                    ForEach(V31ReadingTheme.allCases, id: \.self) { theme in
                        Button { reading.theme = theme } label: {
                            Text(theme.title).font(.caption.weight(.medium))
                                .padding(.vertical, 9).padding(.horizontal, 10)
                                .foregroundStyle(theme.ink)
                                .background(theme.paper, in: RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(reading.theme == theme ? V2MacStyle.blue : .gray.opacity(0.3)))
                        }.buttonStyle(.plain)
                            .accessibilityAddTraits(reading.theme == theme ? .isSelected : [])
                    }
                }
                Stepper("字号 \(Int(reading.fontSize))", value: $reading.fontSize,
                        in: V31ReadingStore.fontSizeRange)
                Picker("行距", selection: $reading.lineSpacing) {
                    ForEach(V31ReadingSpacing.allCases, id: \.self) { spacing in Text(spacing.title).tag(spacing) }
                }.pickerStyle(.segmented)
                Button("沉浸阅读") {
                    showingPreferences = false
                    immersive = true
                }.buttonStyle(.link)
            }
            .padding(18).frame(width: 296)
        }
    }
}
