import SwiftUI

enum V2IOSChapterField: Hashable { case title, intent, manuscript }

struct V2IOSIntentFace: View {
    var focusedField: FocusState<V2IOSChapterField?>.Binding
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var workspace: WorkspaceStore
    @State private var creationContext: ChapterInteractionContext?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    V2IOSSectionLabel(title: "章节标题")
                    TextField("第 \(editor.currentChapter?.index ?? 0) 章", text: title)
                        .font(V2DeskType.prose(23, weight: .semibold))
                        .textFieldStyle(.plain)
                        .padding(13).v2IOSPaper()
                        .focused(focusedField, equals: .title)
                        .submitLabel(.next)
                        .onSubmit { focusedField.wrappedValue = .intent }
                        .disabled(!canEditChapter)
                        .accessibilityLabel("章节标题")
                }
                VStack(alignment: .leading, spacing: 8) {
                    V2IOSSectionLabel(title: "本章意图")
                    TextEditor(text: intent)
                        .font(V2DeskType.prose(15))
                        .frame(minHeight: 300)
                        .padding(9)
                        .scrollContentBackground(.hidden)
                        .v2IOSPaper()
                        .overlay(alignment: .topLeading) {
                            if intent.wrappedValue.isEmpty {
                                Text(V2BibleWritingHint.text)
                                    .font(V2DeskType.prose(15))
                                    .foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 17)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .focused(focusedField, equals: .intent)
                        .disabled(!canEditChapter)
                        .accessibilityLabel("本章意图")
                        .accessibilityHint(V2BibleWritingHint.text)
                }
                VStack(alignment: .leading, spacing: 9) {
                    V2IOSSectionLabel(title: "本章出场人物")
                    V2IOSFlowLayout(spacing: 7) {
                        ForEach(characters.characters) { character in
                            Button { toggle(character) } label: {
                                HStack(spacing: 5) {
                                    if isLinked(character) { Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)) }
                                    Text(character.name)
                                }
                                .font(V2DeskType.control(13))
                                .padding(.horizontal, 15).frame(minHeight: 44)
                                .foregroundStyle(V2DeskPalette.color(isLinked(character) ? .card : .ink, scheme: colorScheme))
                                .background(isLinked(character) ? V2DeskPalette.color(.ink, scheme: colorScheme) : Color.clear, in: Capsule())
                                .overlay(Capsule().stroke(V2DeskPalette.color(.strongLine, scheme: colorScheme), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .disabled(!canEditChapter)
                            .accessibilityAddTraits(isLinked(character) ? [.isSelected] : [])
                        }
                        Button(action: createCharacter) {
                            Text("＋ 新增人物")
                                .font(V2DeskType.control(13))
                                .foregroundStyle(Color.secondary)
                                .padding(.horizontal, 15)
                                .frame(minHeight: 44)
                                .overlay(Capsule().stroke(Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        }
                        .buttonStyle(.plain)
                        .disabled(!canEditChapter)
                    }
                }
            }
            .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 16)
        }
        .sheet(item: $creationContext) { context in
            V2IOSNewChapterCharacterSheet(context: context)
        }
    }

    private var title: Binding<String> {
        Binding(get: { editor.currentChapter?.title ?? "" }, set: { editor.editString(\.title, value: $0) })
    }
    private var intent: Binding<String> {
        Binding(get: { editor.currentChapter?.userPrompt ?? "" }, set: { editor.editString(\.userPrompt, value: $0) })
    }
    private var canEditChapter: Bool { ChapterEditingPolicy.canEdit(editor.currentChapter) }
    private func createCharacter() {
        guard canEditChapter, let chapter = editor.currentChapter,
              session.currentBook?.id == chapter.bookId, workspace.chapterPath.last?.id == chapter.id else { return }
        focusedField.wrappedValue = nil
        creationContext = ChapterInteractionContext(bookID: chapter.bookId, bookContextID: session.bookContextID,
            chapterID: chapter.id, navigationID: workspace.chapterNavigationID, editorContextID: editor.editingSessionID)
    }
    private func isLinked(_ character: Character) -> Bool { editor.currentChapter?.characterLinks.contains(ChapterLink(characterId: character.id)) == true }
    private func toggle(_ character: Character) {
        guard let chapter = editor.currentChapter else { return }
        guard ChapterEditingPolicy.canEdit(chapter) else { return }
        var links = chapter.characterLinks
        if let index = links.firstIndex(of: ChapterLink(characterId: character.id)) { links.remove(at: index) } else { links.append(ChapterLink(characterId: character.id)) }
        editor.setCharacterLinks(links)
    }
}

struct V2IOSManuscriptFace: View {
    let snapshot: V2DeskSnapshot
    var focusedField: FocusState<V2IOSChapterField?>.Binding
    @EnvironmentObject private var editor: ChapterEditorStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if snapshot.isBodyReadOnly {
                ScrollView {
                    VStack(alignment: .leading, spacing: 17) {
                        chapterTitle
                        Text(editor.currentChapter?.draftText ?? "")
                            .font(V2DeskType.prose())
                            .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                            .lineSpacing(V2DeskType.proseLineSpacing)
                            .textSelection(.enabled)
                    }
                    .padding(.horizontal, 22).padding(.top, 22).padding(.bottom, 20)
                }
            } else {
                VStack(spacing: 0) {
                    chapterTitle.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 22).padding(.top, 18)
                    if editor.currentChapter?.draftText.v2IOSTrimmed.isEmpty != false {
                        HStack {
                            Text("还没有正文").font(V2DeskType.prose(16.5)).foregroundStyle(Color.secondary)
                            Rectangle().fill(V2DeskPalette.color(.accent, scheme: colorScheme)).frame(width: 1.5, height: 19)
                            Spacer()
                        }.padding(.horizontal, 22).padding(.top, 32)
                    }
                    TextEditor(text: draftTextBinding)
                        .font(V2DeskType.prose())
                        .lineSpacing(V2DeskType.proseLineSpacing)
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 16).padding(.top, 10)
                        .focused(focusedField, equals: .manuscript)
                        .accessibilityLabel("正文")
                }
                .background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme))
            }
        }
    }

    private var chapterTitle: some View {
        Text(editor.currentChapter?.title.v2IOSTrimmed.isEmpty == false ? editor.currentChapter!.title : "第 \(editor.currentChapter?.index ?? 0) 章")
            .font(V2DeskType.prose(23, weight: .semibold))
    }
    private var draftTextBinding: Binding<String> { Binding(get: { editor.currentChapter?.draftText ?? "" }, set: { editor.editString(\.draftText, value: $0) }) }
}

struct V2IOSEvidenceFace: View {
    let snapshot: V2DeskSnapshot
    @ObservedObject var actions: V2IOSChapterActionCoordinator
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var sync: ClientSyncStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                V2IOSSectionLabel(title: "检查结果")
                evidence
                if !(editor.currentChapter?.draftText.v2IOSTrimmed.isEmpty ?? true) {
                    Button(editor.checkerRefreshing ? "正在复查…" : "复查当前正文") {
                        actions.run(editor: editor) { _ = await editor.rerunChecker() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(actions.busy || !actions.canMutate(editor: editor) || !sync.networkActionsAvailable)
                }
                nameClarification.disabled(actions.busy || !actions.canMutate(editor: editor) || !sync.networkActionsAvailable)
            }
            .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 16)
        }
    }

    @ViewBuilder private var nameClarification: some View {
        let issues = editor.visibleIdentityIssues
        if !issues.isEmpty {
            VStack(alignment: .leading, spacing: 9) {
                Text("请澄清姓名")
                    .font(V2DeskType.control(12.5, weight: .medium))
                Text("以下姓名尚未能安全判定。请明确选择出场人物，或标为本章普通词豁免；保存失败会保留此处选择。")
                    .font(V2DeskType.control(11.5)).foregroundStyle(Color.secondary)
                ForEach(issues) { issue in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(issue.name).font(V2DeskType.control(12, weight: .medium))
                        if issue.candidates.isEmpty {
                            Text("请到「本章意图」选择出场人物，或将它标为普通词。")
                                .font(V2DeskType.control(11.5)).foregroundStyle(Color.secondary)
                        } else {
                            ForEach(issue.candidates) { candidate in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(candidate.name).font(V2DeskType.control(11.5, weight: .medium))
                                    if !candidate.role.v2IOSTrimmed.isEmpty {
                                        Text(candidate.role).font(V2DeskType.control(11)).foregroundStyle(Color.secondary)
                                    }
                                    if !candidate.fixedProfile.v2IOSTrimmed.isEmpty {
                                        Text(candidate.fixedProfile).lineLimit(2)
                                            .font(V2DeskType.control(11)).foregroundStyle(Color.secondary)
                                    }
                                    Button("选为这位人物") {
                                        actions.run(editor: editor) { _ = await editor.saveNameClarification(selectedCharacterIDs: [candidate.characterId]) }
                                    }
                                    .buttonStyle(.bordered)
                                }
                                .padding(8)
                                .v2IOSPaper(.rail)
                            }
                        }
                        Button("标为普通词") {
                            actions.run(editor: editor) { _ = await editor.saveNameClarification(exemptedNames: [issue.name]) }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(12)
            .v2IOSPaper(.card)
        }
    }

    @ViewBuilder private var evidence: some View {
        switch snapshot.evidence {
        case .none:
            V2IOSEmptyEvidence(text: "还没有对应当前正文的结论")
        case .unavailable:
            V2IOSEmptyEvidence(text: "这次没能检查")
        case .current(let verdict, let issues):
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 7) {
                    V2DeskStatusMark(marker: V2DeskMarker(kind: .hollowRing, tone: verdict == .passed ? .success : .warning))
                    Text(verdict == .passed ? "检查通过 · 对应当前正文" : "检查发现需要留意的地方")
                        .font(V2DeskType.control(13, weight: .medium))
                }
                ForEach(issues) { V2IOSEvidenceCard(item: $0) }
                checkerContextLimitations
            }
        case .stale(let verdict, let issues, _):
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 7) {
                    V2DeskStatusMark(marker: .unreliable)
                    Text("正文已改，以下结论已失效")
                        .font(V2DeskType.control(13, weight: .medium))
                }
                .padding(11)
                .background { V2IOSStripedSurface().opacity(0.65).clipShape(RoundedRectangle(cornerRadius: 8)) }
                Text(verdict == .passed ? "此前检查通过" : "此前的检查结论")
                    .font(V2DeskType.control(12)).foregroundStyle(Color.secondary)
                ForEach(issues) { V2IOSEvidenceCard(item: $0).opacity(0.52).grayscale(1) }
            }
        }
    }

    @ViewBuilder private var checkerContextLimitations: some View {
        let limitations = editor.checkerResult?.contextLimitations ?? []
        if !limitations.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text("本次检查仅依据已提供的资料")
                    .font(V2DeskType.control(11.5, weight: .medium))
                ForEach(limitations) { item in
                    Text("第 \(item.index) 章：\(item.reason)")
                        .font(V2DeskType.control(11.5)).foregroundStyle(Color.secondary)
                }
            }
            .padding(10)
            .v2IOSPaper(.card)
        }
    }

}

struct V2IOSReaderBackgroundFace: View {
    @ObservedObject var actions: V2IOSChapterActionCoordinator
    var cancelRefresh: (() -> Void)? = nil
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var sync: ClientSyncStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    if editor.readerBackgroundLoading { ProgressView().controlSize(.small) }
                    Button("刷新本章背景") {
                        actions.run(editor: editor) { await editor.refreshReaderBackground() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(actions.busy || !editor.canRefreshReaderBackground || !sync.networkActionsAvailable)
                    if let cancelRefresh, editor.taskKind == "reader", editor.canCancelJob {
                        Button("取消刷新", action: cancelRefresh)
                            .disabled(actions.busy || !sync.networkActionsAvailable)
                    }
                }
                if let error = editor.readerBackgroundError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(V2DeskType.control(13))
                        .foregroundStyle(.secondary)
                    if editor.taskKind != "reader" || !editor.writingPhase.isFailed {
                        Button("重新读取") { Task { await editor.loadReaderBackground() } }
                            .disabled(editor.readerBackgroundLoading || !sync.networkActionsAvailable)
                    }
                } else if !sync.networkActionsAvailable, editor.readerBackground == nil {
                    Text("联网后可查看本章背景。")
                        .font(V2DeskType.control(13)).foregroundStyle(.secondary)
                }
                if let background = editor.readerBackground {
                    if background.stale {
                        Label("前文或本章取材依据已变动，可刷新背景。", systemImage: "clock")
                            .font(V2DeskType.control(12.5))
                            .foregroundStyle(.secondary)
                    }
                    if let text = background.text, !text.v2IOSTrimmed.isEmpty {
                        Text(text)
                            .font(V2DeskType.prose(14))
                            .lineSpacing(5)
                            .textSelection(.enabled)
                    } else if !editor.readerBackgroundLoading {
                        Text("目前没有已整理的背景。")
                            .font(V2DeskType.control(13)).foregroundStyle(.secondary)
                    }
                }
                if let archive = editor.currentChapter?.archive {
                    legacyArchive(archive)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }

    @ViewBuilder private func legacyArchive(_ archive: ChapterArchive) -> some View {
        if !archive.summary.v2IOSTrimmed.isEmpty || !archive.facts.isEmpty
            || archive.inactivePreview != nil || !archive.attentionDiagnostics.isEmpty {
            DisclosureGroup("旧归档资料") {
                VStack(alignment: .leading, spacing: 10) {
                    if !archive.summary.v2IOSTrimmed.isEmpty { Text(archive.summary) }
                    ForEach(archive.facts) { Text($0.text) }
                    if let preview = archive.inactivePreview, !preview.summary.v2IOSTrimmed.isEmpty {
                        Text("旧版摘要 · 仅供查阅").foregroundStyle(.secondary)
                        Text(preview.summary)
                    }
                    ForEach(archive.attentionDiagnostics) { item in
                        DisclosureGroup(ArchiveDiagnosticPresentation.title(for: item)) {
                            Text(item.message)
                            ForEach(Array(item.variants.enumerated()), id: \.offset) { _, variant in
                                Text(ArchiveDiagnosticPresentation.variantLabel(variant))
                            }
                        }
                    }
                }
                .font(V2DeskType.prose(13))
                .textSelection(.enabled)
                .padding(.top, 8)
            }
            .font(V2DeskType.control(12, weight: .medium))
        }
    }
}

private struct V2IOSEmptyEvidence: View {
    let text: String
    var body: some View { Text(text).font(V2DeskType.control(13)).foregroundStyle(Color.secondary).frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading).padding(14).v2IOSPaper(.card) }
}

private struct V2IOSEvidenceCard: View {
    let item: V2DeskEvidenceItem
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !item.kindLabel.isEmpty {
                Text(item.kindLabel).font(V2DeskType.control(11.5)).foregroundStyle(Color.secondary)
            }
            Text(item.reason).font(V2DeskType.control(13, weight: .medium))
            if !item.draftEvidence.v2IOSTrimmed.isEmpty { Text(item.draftEvidence).font(V2DeskType.prose(14)).lineSpacing(5) }
            if !item.bibleEvidence.v2IOSTrimmed.isEmpty { Text("意图：\(item.bibleEvidence)").font(V2DeskType.control(11.5)).foregroundStyle(Color.secondary) }
            if let label = CheckerEvidenceSourcePresentation.label(for: item.sourceKind),
               !item.sourceEvidence.v2IOSTrimmed.isEmpty,
               !(item.sourceKind == "bible" && item.sourceEvidence == item.bibleEvidence) {
                Text("\(label)：\(item.sourceEvidence)")
                    .font(V2DeskType.control(11.5)).foregroundStyle(Color.secondary)
            }
        }.padding(13).v2IOSPaper(.card)
    }
}

struct V2IOSFlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0; var y: CGFloat = 0; var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth, x > 0 { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing; rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var point = bounds.origin; var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if point.x + size.width > bounds.maxX, point.x > bounds.minX { point.x = bounds.minX; point.y += rowHeight + spacing; rowHeight = 0 }
            subview.place(at: point, proposal: ProposedViewSize(size)); point.x += size.width + spacing; rowHeight = max(rowHeight, size.height)
        }
    }
}
