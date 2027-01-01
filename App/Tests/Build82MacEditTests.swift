import Foundation

@main
struct Build82MacEditTests {
    static func main() throws {
        let original = V31DraftEdit(chapterID: "chapter", editorID: UUID(), localRevision: 7,
                                   originalText: "甲\n乙\n丙")
        let modified = V2MacDraftDeletion(draft: "新甲\n乙\n丙", modification: original)
        try expect(modified.paragraphs.map(\.text) == ["新甲", "乙", "丙"], "段落列表应反映全文改动")
        var submissions: [(text: String, owner: V31DraftEdit)] = []
        func apply(_ text: String, _ owner: V31DraftEdit) -> Bool {
            submissions.append((text, owner))
            return true
        }
        try expect(modified.submit([1], apply: apply), "修改全文后应能删段")
        try expect(submissions.count == 1 && submissions[0].text == "新甲\n丙", "删除乙应保留新甲和丙")
        try expect(submissions[0].owner == original, "合并结果必须沿用打开时的所有权快照")

        let imported = V2MacDraftDeletion(draft: "导入首段\n\n导入中段\n导入尾段", modification: original)
        try expect(imported.paragraphs.map(\.id) == [0, 2, 3], "导入时应按当前换行计算段落 ID")
        try expect(imported.submit([2], apply: apply), "导入后应能删段")
        try expect(submissions.count == 2 && submissions[1].text == "导入首段\n\n导入尾段",
                   "删段应保留导入文本和空行")
        try expect(submissions[1].owner == original, "导入内容也必须按原所有权快照保存")

        let empty = V2MacDraftDeletion(draft: "\n \n", modification: original)
        try expect(empty.paragraphs.isEmpty, "空稿不应显示可删段落")
        try expect(!empty.submit([1], apply: apply), "空稿不得保存")
        try expect(!modified.submit([0, 1, 2], apply: apply), "不得删除全部正文")
        try expect(!modified.submit([8], apply: apply), "失效的段落 ID 不得保存")
        try expect(submissions.count == 2, "非法删除不得调用保存")

        let rejected = modified.submit([1]) { _, owner in owner.localRevision == 8 }
        try expect(!rejected, "所有权拒绝应传回界面，保留编辑内容")
        print("Build82 Mac edit tests passed")
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(message: message) }
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
