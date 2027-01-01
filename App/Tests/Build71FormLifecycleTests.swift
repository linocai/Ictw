import Foundation
import Combine

// Actual production handlers are inserted by the runner; only transport and
// presentation boundaries are held so failure/leave races can be reproduced.
@MainActor final class Bus { var showNewBook = false, showSettings = false }
@MainActor final class Shortcut {
    enum Sheet: Equatable { case newBook, globalSettings, dirtyForm }
    let commandBus = Bus()
    var editingManuscript = false
    var sheet: Sheet?
    // BUILD71:SHORTCUTS
}
struct Book { var id = "book" }
@MainActor final class Session { var currentBook: Book? }
@MainActor final class Shelf {
    var request: (String, String)?
    var continuation: CheckedContinuation<Book?, Never>?
    func createBook(title: String, world: String) async -> Book? {
        request = (title, world)
        return await withCheckedContinuation { continuation = $0 }
    }
}
@MainActor final class Editor { func persistLocalDraftIfNeeded() -> Bool { true } }
@MainActor final class Workspace {
    var created = 0
    func createChapter() async { created += 1 }
}
@MainActor enum BookNavigation {
    static func prepare(editor: Editor, workspace: Workspace, characters: Int, inspiration: Int) -> Bool { true }
}
@MainActor final class NewBookForm {
    let editor = Editor(), bookshelf = Shelf(), session = Session()
    let workspace = Workspace(), characters = 0, inspiration = 0
    var title = "书名", world = "世界观", creating = false, dismissed = 0
    func dismiss() { dismissed += 1 }
    // BUILD71:NEW_BOOK
}
extension String { var v2IOSTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }
@main struct Build71Forms {
    @MainActor static func main() async {
        var checks = 0
        func expect(_ condition: Bool, _ message: String) { checks += 1; precondition(condition, message) }
        let shortcuts = Shortcut()
        for invoke in [shortcuts.newBookShelf, shortcuts.settingsShelf, shortcuts.newBookDesk, shortcuts.settingsDesk] {
            shortcuts.sheet = .dirtyForm; invoke(true)
            expect(shortcuts.sheet == .dirtyForm, "shortcut replaced dirty sheet")
            shortcuts.sheet = nil; invoke(true)
            expect(shortcuts.sheet != nil, "shortcut stopped opening an available sheet")
        }
        shortcuts.editingManuscript = true
        shortcuts.sheet = nil
        shortcuts.newBookDesk(true)
        shortcuts.settingsDesk(true)
        expect(shortcuts.sheet == nil, "Shortcuts must preserve unsaved manuscript edits")
        let update = RoleSettingsUpdate(personaRevision: 4, bindingRevision: 7,
            editablePersona: "单书自定义", binding: nil)
        let json = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(update)) as! [String: Any]
        expect(json["binding"] is NSNull && json["editable_persona"] as? String == "单书自定义", "model inheritance must be explicit")
        expect(json["persona_revision"] as? Int == 4 && json["binding_revision"] as? Int == 7, "both revisions are required")
        var reset = update
        reset.editablePersona = nil
        let resetBody = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(reset)) as! [String: Any]
        expect(resetBody["binding"] is NSNull && resetBody["editable_persona"] is NSNull, "reset must explicitly clear both layers")
        reset.binding = .init(llmProfileId: nil, thinkingEnabled: true)
        let follow = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(reset)) as! [String: Any]
        let binding = follow["binding"] as! [String: Any]
        expect(binding["llm_profile_id"] is NSNull && binding["thinking_enabled"] as? Bool == true, "Reader follows Writer independently of inheritance")
        let book = NewBookForm(); book.create()
        expect(book.creating, "create must freeze synchronously")
        book.title = "late input"; book.world = "late world"
        while book.bookshelf.continuation == nil { await Task.yield() }
        expect(book.bookshelf.request?.0 == "书名" && book.bookshelf.request?.1 == "世界观", "request must use submitted snapshot")
        book.bookshelf.continuation?.resume(returning: nil)
        while book.creating { await Task.yield() }
        expect(book.dismissed == 0 && book.title == "late input", "failure must keep input")
        expect(book.workspace.created == 0, "A failed book must not create a chapter")
        let created = NewBookForm()
        created.create()
        while created.bookshelf.continuation == nil { await Task.yield() }
        created.session.currentBook = Book()
        created.bookshelf.continuation?.resume(returning: created.session.currentBook)
        while created.creating { await Task.yield() }
        expect(created.workspace.created == 1 && created.dismissed == 1, "Create exactly one opening chapter")
        print("Build71 actual UI handlers: \(checks) passed")
    }
}
