import SwiftUI

enum NoticeTone: Equatable {
    case info
    case success
    case warning
    case error

    static func inferred(from message: String, critical: Bool) -> NoticeTone {
        if critical { return .error }
        if message.hasPrefix("已") || message.contains("成功") { return .success }
        let warningWords = ["请", "不能", "失败", "中断", "未能", "错误", "不存在", "离线", "尚未", "暂无"]
        if warningWords.contains(where: message.contains) { return .warning }
        return .info
    }
}

@MainActor
final class NoticeBus: ObservableObject {
    struct Notice: Identifiable, Equatable {
        let id = UUID()
        let message: String
        let isCritical: Bool
        let tone: NoticeTone
        let deduplicationKey: String?
        let timestamp = Date()

        init(message: String, isCritical: Bool, tone: NoticeTone? = nil, deduplicationKey: String? = nil) {
            self.message = message
            self.isCritical = isCritical
            self.tone = tone ?? .inferred(from: message, critical: isCritical)
            self.deduplicationKey = deduplicationKey
        }
    }

    @Published var current: Notice?
    @Published private(set) var history: [Notice] = []
    private var automaticDismissTask: Task<Void, Never>?

    func publish(
        _ message: String, critical: Bool = false, tone: NoticeTone? = nil,
        deduplicationKey: String? = nil, announce: Bool = true
    ) {
        if let deduplicationKey, history.contains(where: { $0.deduplicationKey == deduplicationKey }) { return }
        let notice = Notice(message: message, isCritical: critical, tone: tone, deduplicationKey: deduplicationKey)
        history.append(notice)
        if history.count > 30 {
            history.removeFirst(history.count - 30)
        }
        guard announce else { return }
        automaticDismissTask?.cancel()
        current = notice
        scheduleAutomaticDismiss(for: notice)
    }

    func publish(_ error: Error) {
        let presented = LinoErrorPresenter.present(error: error)
        publish(presented.message, critical: presented.critical, tone: .error)
    }

    /// The optional identifier prevents an expired timer for an older notice
    /// from clearing a newer one that replaced it.
    func dismiss(id: Notice.ID? = nil) {
        guard let current else { return }
        guard id == nil || current.id == id else { return }
        automaticDismissTask?.cancel()
        automaticDismissTask = nil
        self.current = nil
    }

    private func scheduleAutomaticDismiss(for notice: Notice) {
        guard NoticeLifecyclePolicy.dismissesAutomatically(notice) else { return }
        automaticDismissTask = Task { [weak self, noticeID = notice.id] in
            try? await Task.sleep(nanoseconds: NoticeLifecyclePolicy.automaticDismissDelayNanoseconds)
            guard let self else { return }
            guard NoticeLifecyclePolicy.canDismissExpiredNotice(
                noticeID: noticeID,
                currentNoticeID: self.current?.id,
                wasCancelled: Task.isCancelled
            ) else { return }
            self.dismiss(id: noticeID)
        }
    }
}

/// The notice timing and identity checks are deliberately kept outside of a
/// SwiftUI view so replacement behaviour stays deterministic across roots.
enum NoticeLifecyclePolicy {
    static let automaticDismissDelay: TimeInterval = 5
    static let automaticDismissDelayNanoseconds: UInt64 = 5_000_000_000

    static func dismissesAutomatically(_ notice: NoticeBus.Notice) -> Bool {
        !notice.isCritical && notice.tone != .error
    }

    static func canDismissExpiredNotice(
        noticeID: NoticeBus.Notice.ID,
        currentNoticeID: NoticeBus.Notice.ID?,
        wasCancelled: Bool
    ) -> Bool {
        !wasCancelled && noticeID == currentNoticeID
    }
}

/// Full, selectable reasons shared by both clients. Only the safe message
/// from the error presenter is accepted here, never Checker evidence fields.
struct NoticeDetailSheet: View {
    let title: String
    let message: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(message)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            .navigationTitle(title)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        #if os(macOS)
        .frame(width: 640, height: 440)
        #endif
    }
}

struct NoticeHistoryList: View {
    @EnvironmentObject private var notices: NoticeBus

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                Text("本次打开 App 的最近 30 条通知；章节当前的失败原因也可在章节内查看。")
                    .font(.caption).foregroundStyle(.secondary)
                if notices.history.isEmpty { Text("暂无通知") }
                ForEach(notices.history.reversed()) { notice in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(notice.timestamp.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                        Text(notice.message).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                }
            }.padding(16)
        }
    }
}
