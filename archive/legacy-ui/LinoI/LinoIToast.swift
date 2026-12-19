import SwiftUI

struct LinoIToast: View {
    @EnvironmentObject private var bus: NoticeBus
    @State private var dismissWorkItem: DispatchWorkItem?

    var body: some View {
        Group {
            if let notice = bus.current {
                HStack(spacing: 9) {
                    #if os(iOS)
                    Circle()
                        .fill(toneColor(notice.tone))
                        .frame(width: 6, height: 6)
                    #else
                    Image(systemName: toneIcon(notice.tone))
                        .foregroundStyle(toneColor(notice.tone))
                    #endif
                    Text(notice.message)
                        .font(LinoType.ui(13.5, .medium))
                        .foregroundStyle(LinoTheme.bg)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    if !NoticeLifecyclePolicy.dismissesAutomatically(notice) {
                        Button { bus.dismiss() } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(LinoTheme.bg.opacity(0.65))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .frame(maxWidth: 460, alignment: .leading)
                #if os(iOS)
                .background(LinoTheme.ink, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
                #else
                .background(LinoTheme.ink, in: Capsule())
                .overlay(Capsule().strokeBorder(LinoTheme.line2, lineWidth: 1))
                .shadow(color: LinoTheme.hex(0x17181C, opacity: 0.16), radius: 8, y: 4)
                #endif
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .onAppear { scheduleDismiss(notice) }
                .onDisappear { dismissWorkItem?.cancel() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .linoAnimation(LinoMotion.content, value: bus.current?.id)
    }

    private func scheduleDismiss(_ notice: NoticeBus.Notice) {
        dismissWorkItem?.cancel()
        guard NoticeLifecyclePolicy.dismissesAutomatically(notice) else { return }
        let item = DispatchWorkItem { bus.dismiss(id: notice.id) }
        dismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + NoticeLifecyclePolicy.automaticDismissDelay, execute: item)
    }

    private func toneColor(_ tone: NoticeTone) -> Color {
        switch tone {
        case .info: LinoTheme.accent
        case .success: LinoTheme.success
        case .warning: LinoTheme.warning
        case .error: LinoTheme.danger
        }
    }

    private func toneIcon(_ tone: NoticeTone) -> String {
        switch tone {
        case .info: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "exclamationmark.circle.fill"
        }
    }
}
