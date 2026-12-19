import SwiftUI

/// 菜单与快捷键由当前书架或工作台消费，避免直接操作页面的本地状态。
@MainActor
final class MacCommandBus: ObservableObject {
    @Published var showNewBook = false
    @Published var showNewChapter = false
    @Published var showSettings = false
}
