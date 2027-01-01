import SwiftUI

enum V2IOSChapterField: Hashable { case title, intent, manuscript }

struct V2IOSIntentFace: View {
    let chapter: Chapter
    var focusedField: FocusState<V2IOSChapterField?>.Binding
    let canEdit: Bool
    let searchQuery: String
    let openPeople: () -> Void
    let openBackground: () -> Void
    let openInspiration: () -> Void

    @EnvironmentObject private var editor: ChapterEditorStore
    @EnvironmentObject private var characters: CharactersStore
    @EnvironmentObject private var workspace: WorkspaceStore
    @State private var viewingSearchHit = true

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("第 \(chapter.index) 章  ·  \(status)")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.bottom, 6)
                        TextField("章节标题", text: binding(\.title))
                            .font(.title2.weight(.bold))
                            .textFieldStyle(.plain)
                            .focused(focusedField, equals: .title)
                            .submitLabel(.next)
                            .onSubmit { focusedField.wrappedValue = .intent }
                            .disabled(!canEdit)
                            .accessibilityLabel("章节标题")
                        HStack {
                            Label {
                                Text("本章剧情 Bible")
                            } icon: {
                                Image(systemName: "square.and.pencil").foregroundStyle(V2IOSColors.blue)
                            }
                                .font(.subheadline.weight(.semibold))
                                .accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 4)
                            if chapter.status == "finalized" {
                                Text("定稿 · 只读").font(.caption).foregroundStyle(.secondary)
                            } else if displaysSearchHit {
                                Button("编辑 Bible") { viewingSearchHit = false }
                                    .foregroundStyle(V2IOSColors.blue)
                                    .font(.subheadline.weight(.medium))
                                    .frame(minHeight: 44)
                            } else {
                                Button(action: openInspiration) {
                                    Label("找灵感", systemImage: "lightbulb")
                                        .foregroundStyle(V2IOSColors.blue)
                                        .font(.subheadline.weight(.medium))
                                        .frame(minHeight: 44)
                                }
                                .disabled(!canEdit)
                            }
                        }
                        .padding(.top, 8)

                        bibleEditor

                        Spacer(minLength: 19)
                        if focusedField.wrappedValue == nil { materials }
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 19)
                    .padding(.bottom, 6)
                    .frame(minHeight: geometry.size.height, alignment: .topLeading)
                }
                .scrollDismissesKeyboard(.interactively)
                .task(id: searchQuery) {
                    guard !searchQuery.isEmpty else { return }
                    viewingSearchHit = true
                    if let index = bibleLines.firstIndex(where: { containsSearchHit(String($0)) }) {
                        proxy.scrollTo("bible-hit-\(index)", anchor: .center)
                    }
                }
            }
        }
    }

    private var bibleLines: [Substring] {
        chapter.userPrompt.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }

    private var displaysSearchHit: Bool {
        viewingSearchHit && !searchQuery.isEmpty && containsSearchHit(chapter.userPrompt)
    }

    private func containsSearchHit(_ text: String) -> Bool {
        !searchQuery.isEmpty && text.range(of: searchQuery, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    @ViewBuilder private var bibleEditor: some View {
        if displaysSearchHit {
            let lines = bibleLines
            VStack(alignment: .leading, spacing: 7) {
                ForEach(lines.indices, id: \.self) { index in
                    Text(highlighted(lines[index].isEmpty ? " " : String(lines[index]), query: searchQuery))
                        .id("bible-hit-\(index)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .lineSpacing(7)
            .textSelection(.enabled)
        } else if !canEdit {
            Text(highlighted(chapter.userPrompt.isEmpty ? V2BibleWritingHint.text : chapter.userPrompt,
                             query: searchQuery))
                .foregroundStyle(chapter.userPrompt.isEmpty ? .secondary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, minHeight: 185, alignment: .topLeading)
                .lineSpacing(7)
        } else {
            // The hidden measurement lets the page scroll as one surface.
            // The editor still gets the native input, selection, and undo behavior.
            Text((chapter.userPrompt.isEmpty ? V2BibleWritingHint.text : chapter.userPrompt) + "\n ")
                .font(.body).lineSpacing(7)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 185, alignment: .topLeading)
                .hidden()
                .accessibilityHidden(true)
                .overlay(alignment: .topLeading) {
                    TextEditor(text: binding(\.userPrompt))
                        .font(.body).lineSpacing(7)
                        .scrollContentBackground(.hidden)
                        .scrollDisabled(true)
                        .padding(.horizontal, -5)
                        .padding(.vertical, -8)
                        .focused(focusedField, equals: .intent)
                        .accessibilityLabel("本章剧情 Bible")
                        .accessibilityHint(V2BibleWritingHint.text)
                    if chapter.userPrompt.isEmpty {
                        Text(V2BibleWritingHint.text)
                            .font(.body)
                            .lineSpacing(7)
                            .foregroundStyle(.secondary)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
    }

    private var materials: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Label("参考人物", systemImage: "person.2")
                    .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                Button(action: openPeople) {
                    HStack(spacing: 4) {
                        if selectedPeople.isEmpty {
                            Text(chapter.characterLinks.isEmpty ? "未选择" : "\(chapter.characterLinks.count) 位")
                                .foregroundStyle(.secondary).font(.caption)
                        }
                        ForEach(selectedPeople.prefix(2)) { character in
                            HStack(spacing: 4) {
                                V2IOSCharacterAvatar(character: character, diameter: 22)
                                if selectedPeople.count < 3 { Text(character.name).lineLimit(1) }
                            }
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .padding(4).background(V2IOSColors.fill, in: Capsule())
                        }
                        if selectedPeople.count > 2 {
                            Text("+\(selectedPeople.count - 2)").font(.caption).foregroundStyle(.secondary)
                        }
                        Image(systemName: canEdit ? "plus.circle" : "chevron.right")
                            .font(.system(size: canEdit ? 25 : 12, weight: .light))
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("本章参考人物，已选择 \(chapter.characterLinks.count) 位")
            }
            HStack(spacing: 9) {
                Label("本章背景", systemImage: "square.stack")
                    .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(backgroundSubtitle).font(.caption).foregroundStyle(.secondary)
                Button(action: openBackground) {
                    Label("查看", systemImage: "chevron.right")
                        .foregroundStyle(V2IOSColors.blue)
                        .font(.caption.weight(.medium))
                        .labelStyle(V2IOSTrailingIconLabel())
                        .frame(minWidth: 54, minHeight: 44)
                }
            }
        }
    }

    private var selectedPeople: [Character] {
        chapter.characterLinks.compactMap { link in characters.characters.first(where: { $0.id == link.characterId }) }
    }

    private var status: String {
        if chapter.status == "finalized" { return "已定稿" }
        return chapter.draftText.v2IOSTrimmed.isEmpty ? "草稿" : "待定稿"
    }

    private var backgroundSubtitle: String {
        if let background = editor.readerBackground, !background.stale,
           let text = background.text, !text.v2IOSTrimmed.isEmpty { return "已整理" }
        let earlier = workspace.chapters.count(where: { $0.index < chapter.index && $0.status == "finalized" })
        return earlier == 0 ? "暂无前文" : "前 \(earlier) 章定稿"
    }

    private func binding(_ path: WritableKeyPath<Chapter, String>) -> Binding<String> {
        Binding(get: { chapter[keyPath: path] }, set: { value in
            guard editor.currentChapter?.id == chapter.id else { return }
            editor.editString(path, value: value)
        })
    }
}

private struct V2IOSTrailingIconLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.title; configuration.icon }
    }
}

struct V2IOSManuscriptFace: View {
    let chapter: Chapter
    @ObservedObject var reading: V31ReadingStore
    let immersive: Bool
    let searchQuery: String
    let toggleImmersive: () -> Void

    @ScaledMetric(relativeTo: .body) private var fontScale = 1.0
    @State private var position = ScrollPosition(edge: .top)
    @State private var readingGeometry = ReadingGeometry(offset: 0, extent: 0, height: 1)
    @State private var offsetToRestore: Double?

    private struct ReadingGeometry: Equatable {
        let offset: CGFloat
        let extent: CGFloat
        let height: CGFloat

        var fraction: Double { extent > 0 ? Double(min(max(offset / extent, 0), 1)) : 0 }
        var progress: CGFloat { min(max((offset + height) / (extent + height), 0), 1) }
    }

    var body: some View {
        let paragraphs = chapter.draftText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        heading.padding(.bottom, 22)
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(paragraphs.indices, id: \.self) { index in
                                let paragraph = String(paragraphs[index])
                                if !paragraph.isEmpty {
                                    Text(highlighted("　　" + paragraph, query: searchQuery))
                                        .font(V2DeskType.prose(pointSize))
                                        .textSelection(.enabled)
                                        .lineSpacing(pointSize * (reading.lineSpacing.multiplier - 1.27))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.bottom, pointSize * 0.73)
                                        .id(index)
                                }
                            }
                        }
                        footer
                    }
                    .frame(maxWidth: 640)
                    .padding(.horizontal, 23)
                    .padding(.top, immersive ? 62 : 32)
                    .padding(.bottom, 42)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleImmersive)
                    .accessibilityAction(named: Text(immersive ? "退出沉浸" : "沉浸阅读"), toggleImmersive)
                }
                .scrollPosition($position)
                .onScrollGeometryChange(for: ReadingGeometry.self) { geometry in
                    ReadingGeometry(offset: geometry.contentOffset.y + geometry.contentInsets.top,
                        extent: max(0, geometry.contentSize.height + geometry.contentInsets.top
                            + geometry.contentInsets.bottom - geometry.containerSize.height),
                        height: max(1, geometry.containerSize.height))
                } action: { _, value in
                    readingGeometry = value
                    restorePosition(with: value)
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .idle { recordPosition() }
                }
                .onAppear {
                    reading.markOpened(bookID: chapter.bookId, chapterID: chapter.id)
                    offsetToRestore = reading.position(bookID: chapter.bookId, chapterID: chapter.id, text: chapter.draftText)
                    restorePosition(with: readingGeometry)
                }
                .onChange(of: reading.fontSize) { _, _ in rememberPositionForReflow() }
                .onChange(of: reading.lineSpacing) { _, _ in rememberPositionForReflow() }
                .onChange(of: chapter.draftText) { _, _ in
                    offsetToRestore = nil
                    position.scrollTo(edge: .top)
                }
                .task(id: searchQuery) {
                    guard !searchQuery.isEmpty,
                          let hit = paragraphs.firstIndex(where: {
                              $0.range(of: searchQuery, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                          }) else { return }
                    offsetToRestore = nil
                    proxy.scrollTo(hit, anchor: .center)
                }
                .onDisappear(perform: recordPosition)
            }
            GeometryReader { geometry in
                Rectangle().fill(reading.theme.ink.opacity(0.13))
                    .overlay(alignment: .leading) {
                        Rectangle().fill(reading.theme.ink.opacity(0.52))
                            .frame(width: geometry.size.width * readingGeometry.progress)
                    }
            }
            .frame(height: 3)
            .accessibilityLabel("阅读进度")
            .accessibilityValue("\(Int(readingGeometry.progress * 100))%")
        }
        .foregroundStyle(reading.theme.ink)
        .background(reading.theme.paper)
        .overlay(alignment: .topTrailing) {
            if immersive {
                Button(action: toggleImmersive) {
                    Label("退出沉浸", systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 11)
                        .frame(minHeight: 44)
                        .background(reading.theme.paper, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
            }
        }
    }

    private var pointSize: CGFloat { max(15, reading.fontSize - 2) * fontScale }

    private var heading: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Rectangle().frame(width: 26, height: 1).opacity(0.35)
                Text("第 \(chapter.index) 章").font(.caption.weight(.medium)).tracking(2)
                Rectangle().frame(width: 26, height: 1).opacity(0.35)
            }
            .opacity(0.72)
            Text(chapter.title.v2IOSTrimmed.isEmpty ? "未命名章节" : chapter.title)
                .font(V2DeskType.prose(pointSize * 1.42, weight: .bold))
                .tracking(1.2).multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                ForEach(0..<3) { index in
                    Rectangle().frame(width: index == 1 ? 6 : 4, height: index == 1 ? 6 : 4)
                        .rotationEffect(.degrees(45))
                }
            }
            .opacity(0.46)
            .padding(.top, 5)
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
    }

    private var footer: some View {
        Text(chapter.status == "finalized" ? "—  本章完  —" : "—  本章正文结束  —")
            .font(.caption)
            .opacity(0.68)
            .frame(maxWidth: .infinity)
            .padding(.top, 22)
    }

    private func rememberPositionForReflow() {
        guard readingGeometry.fraction > 0, searchQuery.isEmpty else { return }
        offsetToRestore = readingGeometry.fraction
    }

    private func restorePosition(with geometry: ReadingGeometry) {
        guard let offsetToRestore, searchQuery.isEmpty else { return }
        if offsetToRestore == 0 {
            self.offsetToRestore = nil
        } else if geometry.extent > 0 {
            self.offsetToRestore = nil
            position.scrollTo(y: geometry.extent * offsetToRestore)
        }
    }

    private func recordPosition() {
        guard offsetToRestore == nil else { return }
        reading.updatePosition(readingGeometry.fraction, bookID: chapter.bookId, chapterID: chapter.id, text: chapter.draftText)
    }
}

struct V2IOSReadingSettings: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var reading: V31ReadingStore
    let enterImmersive: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("纸张").font(.subheadline.weight(.semibold))
                    HStack(spacing: 8) {
                        ForEach(V31ReadingTheme.allCases, id: \.self) { theme in
                            Button { reading.theme = theme } label: {
                                Text(theme.title).font(.system(.subheadline, design: .serif).weight(.semibold))
                                    .foregroundStyle(theme.ink)
                                    .frame(maxWidth: .infinity, minHeight: 54)
                                    .background(theme.paper, in: RoundedRectangle(cornerRadius: 10))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 10)
                                            .strokeBorder(reading.theme == theme ? V2IOSColors.blue : .secondary.opacity(0.25),
                                                          lineWidth: reading.theme == theme ? 2 : 1)
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(reading.theme == theme ? .isSelected : [])
                        }
                    }
                    Text("字号").font(.subheadline.weight(.semibold))
                    HStack {
                        V2IOSDeskButton("小", symbol: "minus",
                            disabled: reading.fontSize <= V31ReadingStore.fontSizeRange.lowerBound) { reading.fontSize -= 1 }
                        Spacer()
                        Text("\(Int(reading.fontSize) - 2) 磅").monospacedDigit()
                        Spacer()
                        V2IOSDeskButton("大", symbol: "plus",
                            disabled: reading.fontSize >= V31ReadingStore.fontSizeRange.upperBound) { reading.fontSize += 1 }
                    }
                    Text("行距").font(.subheadline.weight(.semibold))
                    Picker("行距", selection: $reading.lineSpacing) {
                        ForEach(V31ReadingSpacing.allCases, id: \.self) { spacing in Text(spacing.title).tag(spacing) }
                    }
                    .pickerStyle(.segmented)
                    V2IOSDeskButton("沉浸阅读", symbol: "arrow.up.left.and.arrow.down.right") {
                        dismiss()
                        enterImmersive()
                    }
                }
                .padding(20)
            }
            .v2IOSDeskSheetTitle("阅读设置")
        }
    }
}

struct V2IOSAuthorNoteSheet: View {
    @Binding var text: String
    let canEdit: Bool
    let query: String
    @State private var editing = false

    var body: some View {
        NavigationStack {
            Group {
                if canEdit && (query.isEmpty || editing) {
                    TextEditor(text: $text)
                        .accessibilityLabel("作者备注")
                        .scrollContentBackground(.hidden)
                        .padding(18)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            if text.isEmpty {
                                Text("暂无作者备注").foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(20)
                            } else {
                                let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                                VStack(alignment: .leading, spacing: 7) {
                                    ForEach(lines.indices, id: \.self) { index in
                                        Text(highlighted(lines[index].isEmpty ? " " : String(lines[index]), query: query))
                                            .id(index)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(20)
                                .textSelection(.enabled)
                                .task(id: text) {
                                    guard !query.isEmpty,
                                          let hit = lines.firstIndex(where: {
                                              $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                                          }) else { return }
                                    proxy.scrollTo(hit, anchor: .center)
                                }
                            }
                        }
                    }
                }
            }
            .v2IOSDeskSheetTitle("作者备注")
            .toolbar {
                if canEdit && !query.isEmpty && !editing {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("编辑") { editing = true }
                    }
                }
            }
        }
    }
}

private func highlighted(_ text: String, query: String) -> AttributedString {
    var result = AttributedString(text)
    guard !query.isEmpty else { return result }
    var start = text.startIndex
    while start < text.endIndex,
          let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                 range: start..<text.endIndex),
          let styledRange = Range(range, in: result) {
        result[styledRange].backgroundColor = .yellow.opacity(0.44)
        start = range.upperBound
    }
    return result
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
                evidence
                if !(editor.currentChapter?.draftText.v2IOSTrimmed.isEmpty ?? true) {
                    Button(editor.checkerRefreshing ? "正在复查…" : "复查当前正文") {
                        actions.run(editor: editor) { _ = await editor.rerunChecker() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(actions.busy || !actions.canMutate(editor: editor) || !sync.networkActionsAvailable)
                }
            }
            .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 16)
        }
    }

    @ViewBuilder private var evidence: some View {
        switch snapshot.evidence {
        case .none:
            if snapshot.checkerStatus == .unavailable {
                V2IOSEmptyEvidence(text: snapshot.taskBanner?.detail ?? "本次检查未完成，正文已保留。")
            } else {
                V2IOSEmptyEvidence(text: "还没有对应当前正文的结论")
            }
        case .unavailable:
            V2IOSEmptyEvidence(text: snapshot.taskBanner?.detail ?? snapshot.taskBanner?.text ?? "本次检查未完成，正文已保留。")
        case .current(let verdict, let issues):
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 7) {
                    V2DeskStatusMark(marker: V2DeskMarker(kind: .hollowRing, tone: verdict == .passed ? .success : .warning))
                    Text(verdict == .passed ? "检查通过 · 对应当前正文" : "检查发现需要留意的地方")
                        .font(V2DeskType.control(13, weight: .medium))
                }
                ForEach(issues) { V2IOSEvidenceCard(item: $0) }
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
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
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
