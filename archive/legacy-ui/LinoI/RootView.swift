import SwiftUI

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var notices: NoticeBus
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var chapterEditorStore: ChapterEditorStore

    var body: some View {
        NavigationStack(path: $workspace.chapterPath) {
            ZStack {
                LinoTheme.background.ignoresSafeArea()
                Group {
                    if session.currentBook == nil {
                        LinoIShelfView()
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .offset(y: 7)),
                                removal: .identity
                            ))
                    } else {
                        LinoIWorkspaceView()
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .offset(y: 7)),
                                removal: .identity
                            ))
                    }
                }
                .linoAnimation(LinoMotion.containerSwap, value: session.currentBook?.id)
            }
            .navigationDestination(for: ChapterSummary.self) { summary in
                LinoIChapterEditorScreen(summary: summary)
            }
            .overlay(alignment: .bottom) {
                LinoIToast()
                    .padding(.horizontal, 18)
                    .padding(.bottom, 12)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                chapterEditorStore.handleScenePhaseActive()
            case .inactive, .background:
                chapterEditorStore.persistLocalDraftIfNeeded()
            @unknown default:
                chapterEditorStore.persistLocalDraftIfNeeded()
            }
        }
    }
}
