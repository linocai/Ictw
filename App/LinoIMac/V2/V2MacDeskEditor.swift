import SwiftUI

// MARK: - Manuscript desk

struct V2MacManuscriptDesk: View {
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var sync: ClientSyncStore
    let snapshot: V2DeskSnapshot
    let onOpenContext: () -> Void
    let onOpenReader: () -> Void
    let onStartNewChapter: () -> Void
    let performAction: (V2DeskPrimaryAction) -> Void
    let onPrimary: () -> Void
    let onReopen: () -> Void
    let onRewrite: () -> Void
    let onDelete: () -> Void
    let chapterActionInFlight: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            if !sync.networkActionsAvailable {
                V2DeskOfflineExplanation()
                    .padding(.horizontal, 24)
                    .padding(.vertical, 8)
                    .background(V2DeskPalette.color(.taskWarning, scheme: colorScheme))
            }
            if let banner = snapshot.taskBanner {
                V2MacDeskTaskBanner(banner: banner, primaryAction: snapshot.primaryAction, perform: performAction)
            }
            if editor.currentChapter == nil {
                V2MacDeskEmptyPrompt(
                    title: "选择一章，或开始新一章。",
                    actionTitle: "开始新一章",
                    action: onStartNewChapter,
                    actionDisabled: !sync.networkActionsAvailable
                )
            } else {
                GeometryReader { proxy in
                    let layout = V2MacManuscriptMeasure(availableWidth: proxy.size.width)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            V2MacChapterHeading(snapshot: snapshot)
                            V2MacManuscriptText(snapshot: snapshot)
                        }
                        .frame(width: layout.measure, alignment: .leading)
                        .padding(.horizontal, layout.horizontalPadding)
                        .padding(.top, 34)
                        .padding(.bottom, 44)
                        .frame(maxWidth: .infinity, alignment: .top)
                    }
                }
                .frame(minWidth: V2DeskMetric.manuscriptMinimum + 32)
            }
            V2MacDeskActionBar(
                snapshot: snapshot,
                onOpenContext: onOpenContext,
                onOpenReader: onOpenReader,
                onPrimary: onPrimary,
                onReopen: onReopen,
                onRewrite: onRewrite,
                onDelete: onDelete,
                chapterActionInFlight: chapterActionInFlight
            )
        }
        .background(snapshot.chapterState == .accepted ? V2DeskPalette.color(.acceptedPaper, scheme: colorScheme) : V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme))
    }
}

/// Keeps the manuscript's readable measure inside the width left after the
/// chapter/context rails.  At a 600pt window the two 44pt rails leave 512pt:
/// this resolves to the contractual 480pt measure plus 16pt padding per side.
private struct V2MacManuscriptMeasure {
    let availableWidth: CGFloat

    var horizontalPadding: CGFloat {
        let progress = min(1, max(0, (availableWidth - 512) / 168))
        return 16 + 24 * progress
    }

    var measure: CGFloat {
        min(
            V2DeskMetric.manuscriptMeasure,
            max(V2DeskMetric.manuscriptMinimum, availableWidth - horizontalPadding * 2)
        )
    }
}

private struct V2MacChapterHeading: View {
    @EnvironmentObject private var editor: ChapterEditorStore
    let snapshot: V2DeskSnapshot
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text("第 \(editor.currentChapter?.index ?? 0) 章")
                    .font(V2DeskType.control(11.5))
                    .foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
                if snapshot.chapterState == .accepted {
                    Text("已接受")
                        .font(V2DeskType.control(11, weight: .medium))
                        .foregroundStyle(V2DeskPalette.color(.success, scheme: colorScheme))
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .overlay { RoundedRectangle(cornerRadius: 4).stroke(V2DeskPalette.color(.success, scheme: colorScheme).opacity(0.35)) }
                } else if snapshot.chapterState == .needsRecheck {
                    Text("已改动")
                        .font(V2DeskType.control(11))
                        .foregroundStyle(V2DeskPalette.color(.accent, scheme: colorScheme))
                }
                Spacer()
                if snapshot.showsUnsavedLocalDraft {
                    Text("本地草稿")
                        .font(V2DeskType.control(10.5))
                        .foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
                }
            }
            if snapshot.isBodyReadOnly {
                Text(editor.currentChapter?.title.isEmpty == false ? (editor.currentChapter?.title ?? "") : "未命名")
                    .font(V2DeskType.prose(24, weight: .semibold))
                    .foregroundStyle(V2DeskPalette.color(.ink, scheme: colorScheme))
            } else {
                TextField("", text: titleBinding)
                    .textFieldStyle(.plain)
                    .font(V2DeskType.prose(24, weight: .semibold))
                    .foregroundStyle(V2DeskPalette.color(.ink, scheme: colorScheme))
                    .focused($titleFocused)
                    .padding(.vertical, 4)
                    .frame(minHeight: 42, alignment: .center)
                    .overlay(alignment: .bottom) { Rectangle().fill(V2DeskPalette.color(.line, scheme: colorScheme)).frame(height: 1) }
                    .accessibilityLabel("章节标题")
            }
        }
        .padding(.bottom, 25)
    }

    private var titleBinding: Binding<String> {
        Binding(get: { editor.currentChapter?.title ?? "" }, set: { editor.editString(\.title, value: $0) })
    }
}

private struct V2MacManuscriptText: View {
    @EnvironmentObject private var editor: ChapterEditorStore
    let snapshot: V2DeskSnapshot
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var bodyFocused: Bool

    var body: some View {
        Group {
            if snapshot.isBodyReadOnly {
                Text(editor.currentChapter?.draftText.isEmpty == false ? (editor.currentChapter?.draftText ?? "") : "")
                    .font(V2DeskType.prose())
                    .lineSpacing(V2DeskType.proseLineSpacing)
                    .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: bodyBinding)
                        .accessibilityLabel("正文")
                        .scrollContentBackground(.hidden)
                        .font(V2DeskType.prose())
                        .lineSpacing(V2DeskType.proseLineSpacing)
                        .foregroundStyle(V2DeskPalette.color(.ink, scheme: colorScheme))
                        .frame(minHeight: 390)
                        .focused($bodyFocused)
                    if editor.currentChapter?.draftText.isEmpty != false {
                        Text("还没有正文")
                            .font(V2DeskType.prose())
                            .foregroundStyle(V2DeskPalette.color(.disabledInk, scheme: colorScheme))
                            .padding(.top, 8).padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var bodyBinding: Binding<String> {
        Binding(get: { editor.currentChapter?.draftText ?? "" }, set: { editor.editString(\.draftText, value: $0) })
    }
}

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

private struct V2MacDeskActionBar: View {
    let snapshot: V2DeskSnapshot
    let onOpenContext: () -> Void
    let onOpenReader: () -> Void
    let onPrimary: () -> Void
    let onReopen: () -> Void
    let onRewrite: () -> Void
    let onDelete: () -> Void
    let chapterActionInFlight: Bool
    @EnvironmentObject private var sync: ClientSyncStore
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var session: AppSession
    @State private var saving = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 8) {
            Button("本章资料", action: onOpenContext)
                .buttonStyle(V2MacDeskButton(kind: .quiet, compact: true))
            Spacer()
            if snapshot.chapterState == .accepted {
                Button("阅读", action: onOpenReader).buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
                // Both of these now wait on a `rewrite-preview` round trip
                // before their dialog can appear. Without the disabled state
                // the button looked broken on a slow network and invited the
                // repeat taps that used to stack two dialogs.
                Button(chapterActionInFlight ? "重新编辑…" : "重新编辑", action: onReopen)
                    .buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
                    .disabled(chapterActionInFlight || !sync.networkActionsAvailable)
            }
            if snapshot.commands.canRewrite {
                Button(chapterActionInFlight ? "重写本章…" : "重写本章", action: onRewrite)
                    .buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
                    .disabled(chapterActionInFlight || !sync.networkActionsAvailable)
            }
            if snapshot.commands.canDelete || ChapterEditingPolicy.canEdit(editor.currentChapter) {
                Menu {
                    if ChapterEditingPolicy.canEdit(editor.currentChapter) {
                        Button(saving ? "正在保存" : "保存到服务器", action: save)
                            .disabled(saving || editor.isSaving || editor.writingPhase.isActive)
                    }
                    if snapshot.commands.canDelete {
                        Button("删除这一章", role: .destructive, action: onDelete)
                            .disabled(!sync.networkActionsAvailable)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .buttonStyle(V2MacDeskButton(kind: .quiet, compact: true))
                .disabled(chapterActionInFlight || saving || editor.isSaving || editor.writingPhase.isActive)
                .help("更多章节操作")
                .accessibilityLabel("更多章节操作")
            }
            if snapshot.primaryAction != .none {
                primaryButton
            }
        }
        .padding(.horizontal, 24)
        .frame(height: V2DeskMetric.actionBarHeight)
        .background(V2DeskPalette.color(.acceptedPaper, scheme: colorScheme))
        .overlay(alignment: .top) { V2MacDeskHairline() }
    }

    private func save() {
        guard !saving, !editor.isSaving, !editor.writingPhase.isActive,
              ChapterEditingPolicy.canEdit(editor.currentChapter), let chapterID = editor.currentChapter?.id else { return }
        let context = session.bookContextID
        saving = true
        Task {
            defer { saving = false }
            guard session.bookContextID == context, editor.currentChapter?.id == chapterID else { return }
            if await editor.save() != nil, session.bookContextID == context, editor.currentChapter?.id == chapterID {
                session.notices.publish("本章已保存到服务器。")
            }
        }
    }

    @ViewBuilder private var primaryButton: some View {
        switch snapshot.primaryAction {
        case .generate:
            Button(snapshot.primaryAction.title, action: onPrimary).buttonStyle(V2MacDeskButton(kind: .primary)).keyboardShortcut(.return, modifiers: [.command]).disabled(!sync.networkActionsAvailable)
        case .rerunChecker:
            Button(snapshot.primaryAction.title, action: onPrimary).buttonStyle(V2MacDeskButton(kind: .primary)).keyboardShortcut("r", modifiers: [.command]).disabled(!sync.networkActionsAvailable)
        case .accept, .acceptWithWarning:
            Button(snapshot.primaryAction.title, action: onPrimary).buttonStyle(V2MacDeskButton(kind: .primary)).keyboardShortcut("a", modifiers: [.command, .shift]).disabled(!sync.networkActionsAvailable)
        default:
            Button(snapshot.primaryAction.title, action: onPrimary).buttonStyle(V2MacDeskButton(kind: .primary)).disabled(snapshot.primaryAction.requiresNetwork && !sync.networkActionsAvailable)
        }
    }
}

// MARK: - Chapter context

struct V2MacContextPanel: View {
    @Binding var face: V2MacContextFace
    let onOpenSheet: (V2MacDeskSheet) -> Void
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var inspiration: InspirationCreatorStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                ForEach(V2MacContextFace.allCases) { candidate in
                    V2MacContextTab(candidate: candidate, selected: face == candidate) { face = candidate }
                }
                Spacer()
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            V2MacDeskHairline()
            ScrollView {
                Group {
                    switch face {
                    case .intent: V2MacIntentFace(onOpenSheet: onOpenSheet)
                    case .evidence: V2MacEvidenceFace()
                    case .background: V2MacReaderBackgroundFace()
                    }
                }
                .padding(20)
            }
        }
        .background(V2DeskPalette.color(.intentPanel, scheme: colorScheme))
    }
}

struct V2MacCollapsedContextRail: View {
    let needsAttention: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Button(action: action) {
            VStack(spacing: 10) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "sidebar.right")
                    if needsAttention {
                        V2DeskStatusMark(marker: V2DeskMarker(kind: .solidDot, tone: .accent), diameter: 5)
                            .offset(x: 4, y: -3)
                    }
                }
                Text("本章资料")
                    .font(V2DeskType.control(10.5))
                    .rotationEffect(.degrees(90))
                    .padding(.top, 24)
            }
            .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 18)
        }
        .buttonStyle(.plain)
        .background(V2DeskPalette.color(.intentPanel, scheme: colorScheme))
    }
}

struct V2MacFloatingContext: View {
    @Binding var face: V2MacContextFace
    let dismiss: () -> Void
    let onOpenSheet: (V2MacDeskSheet) -> Void
    var body: some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.16).onTapGesture(perform: dismiss)
            VStack(spacing: 0) {
                HStack { Spacer(); V2MacDeskIconButton(symbol: "xmark", label: "关闭") { dismiss() } }.padding(8)
                V2MacContextPanel(face: $face, onOpenSheet: onOpenSheet)
            }
            .frame(width: V2DeskMetric.contextPanel)
            .frame(maxHeight: .infinity)
            .shadow(color: .black.opacity(0.16), radius: 14, x: -4)
        }
    }
}

private struct V2MacContextTab: View {
    let candidate: V2MacContextFace
    let selected: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Button(candidate.title, action: action)
            .buttonStyle(.plain)
            .font(V2DeskType.control(11.5, weight: selected ? .medium : .regular))
            .foregroundStyle(selected ? V2DeskPalette.color(.ink, scheme: colorScheme) : V2DeskPalette.color(.metadataInk, scheme: colorScheme))
            .overlay(alignment: .bottom) {
                if selected {
                    Rectangle()
                        .fill(candidate == .evidence ? V2DeskPalette.color(.success, scheme: colorScheme) : V2DeskPalette.color(.accent, scheme: colorScheme))
                        .frame(height: 2)
                        .offset(y: 7)
                }
            }
    }
}

private struct V2MacIntentFace: View {
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var characters: CharactersStore
    @Environment(\.colorScheme) private var colorScheme
    let onOpenSheet: (V2MacDeskSheet) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            V2MacDeskSectionLabel(text: "本章意图")
            TextEditor(text: Binding(get: { editor.currentChapter?.userPrompt ?? "" }, set: { editor.editString(\.userPrompt, value: $0) }))
                .scrollContentBackground(.hidden)
                .font(V2DeskType.prose(12.5))
                .lineSpacing(8)
                .frame(minHeight: 320)
                .padding(8)
                .background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme))
                .overlay { RoundedRectangle(cornerRadius: 7).stroke(V2DeskPalette.color(.line, scheme: colorScheme)) }
                .overlay(alignment: .topLeading) {
                    if editor.currentChapter?.userPrompt.isEmpty ?? true {
                        Text(V2BibleWritingHint.text)
                            .font(V2DeskType.prose(12.5))
                            .lineSpacing(8)
                            .foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 13)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("本章意图")
                .accessibilityHint(V2BibleWritingHint.text)
                .disabled(editor.currentChapter?.status == "finalized")
            Button("✦ 找方向") { onOpenSheet(.inspiration) }
                .buttonStyle(V2MacDeskButton(kind: .secondary))
            V2MacDeskSectionLabel(text: "本章出场人物")
            if characters.characters.isEmpty {
                Button("添加人物") { onOpenSheet(.people) }.buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
            } else {
                V2MacCharacterChips()
            }
        }
    }
}

private struct V2MacCharacterChips: View {
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var characters: CharactersStore
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        V2MacFlowLayout(spacing: 7) {
            ForEach(characters.characters) { person in
                let selected = editor.currentChapter?.characterLinks.contains(where: { $0.characterId == person.id }) == true
                Button(person.name) {
                    guard var current = editor.currentChapter else { return }
                    if selected { current.characterLinks.removeAll { $0.characterId == person.id } }
                    else { current.characterLinks.append(ChapterLink(characterId: person.id)) }
                    editor.setCharacterLinks(current.characterLinks)
                }
                .buttonStyle(.plain)
                .font(V2DeskType.control(11.5))
                .foregroundStyle(selected ? V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme) : V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(selected ? V2DeskPalette.color(.ink, scheme: colorScheme) : .clear, in: Capsule())
                .overlay { Capsule().stroke(V2DeskPalette.color(.strongLine, scheme: colorScheme)) }
                .disabled(editor.currentChapter?.status == "finalized")
            }
        }
    }
}

private struct V2MacEvidenceFace: View {
    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var sync: ClientSyncStore
    @Environment(\.colorScheme) private var colorScheme

    private var snapshot: V2DeskSnapshot {
        // This face renders `evidence` only and never reads `commands`, so the
        // chapter's position is genuinely irrelevant here. Stated explicitly
        // because the initialiser has no default -- see the note on
        // `V2DeskEditorSource.isLastChapterInBook`.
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
                checkerContextLimitations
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
            nameClarification.disabled(!canChangeCheckerState)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var canChangeCheckerState: Bool {
        sync.networkActionsAvailable && !editor.writingPhase.isActive && !editor.checkerRefreshing && !editor.isSaving
    }

    @ViewBuilder private var checkerContextLimitations: some View {
        let limitations = editor.checkerResult?.contextLimitations ?? []
        if !limitations.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text("本次检查仅依据已提供的资料")
                    .font(V2DeskType.control(11.5, weight: .medium))
                ForEach(limitations) { item in
                    Text("第 \(item.index) 章：\(item.reason)")
                        .font(V2DeskType.control(11.5))
                        .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                }
            }
            .padding(9)
            .background(V2DeskPalette.color(.rail, scheme: colorScheme))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    @ViewBuilder private var nameClarification: some View {
        let issues = editor.visibleIdentityIssues
        if !issues.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("请澄清姓名")
                    .font(V2DeskType.control(12.5, weight: .medium))
                Text("请明确选择出场人物，或标为本章普通词豁免。保存失败会保留当前选择。")
                    .font(V2DeskType.control(11.5))
                    .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                ForEach(issues) { issue in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(issue.name).font(V2DeskType.control(12, weight: .medium))
                        if issue.candidates.isEmpty {
                            Text("请到「本章意图」选择出场人物，或将它标为普通词。")
                                .font(V2DeskType.control(11.5))
                                .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                        } else {
                            ForEach(issue.candidates) { candidate in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(candidate.name).font(V2DeskType.control(11.5, weight: .medium))
                                    if !candidate.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        Text(candidate.role).font(V2DeskType.control(11))
                                            .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                                    }
                                    if !candidate.fixedProfile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        Text(candidate.fixedProfile).lineLimit(2).font(V2DeskType.control(11))
                                            .foregroundStyle(V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                                    }
                                    Button("选为这位人物") {
                                        Task { _ = await editor.saveNameClarification(selectedCharacterIDs: [candidate.characterId]) }
                                    }
                                    .buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
                                }
                                .padding(7)
                                .background(V2DeskPalette.color(.manuscriptPaper, scheme: colorScheme))
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                        }
                        Button("标为普通词") {
                            Task { _ = await editor.saveNameClarification(exemptedNames: [issue.name]) }
                        }
                        .buttonStyle(V2MacDeskButton(kind: .secondary, compact: true))
                    }
                }
            }
            .padding(10)
            .background(V2DeskPalette.color(.rail, scheme: colorScheme))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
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

private struct V2MacReaderBackgroundFace: View {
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
                if let archive = editor.currentChapter?.archive {
                    legacyArchive(archive)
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

    @ViewBuilder private func legacyArchive(_ archive: ChapterArchive) -> some View {
        if !archive.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !archive.facts.isEmpty
            || archive.inactivePreview != nil || !archive.attentionDiagnostics.isEmpty {
            DisclosureGroup("旧归档资料") {
                VStack(alignment: .leading, spacing: 8) {
                    if !archive.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { Text(archive.summary) }
                    ForEach(archive.facts) { Text($0.text) }
                    if let preview = archive.inactivePreview, !preview.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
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
                .font(V2DeskType.prose(12))
                .textSelection(.enabled)
                .padding(.top, 7)
            }
            .font(V2DeskType.control(12, weight: .medium))
        }
    }
}
