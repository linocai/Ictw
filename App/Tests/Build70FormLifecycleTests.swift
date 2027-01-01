import Foundation

// The runner inserts the actual View methods at the markers below. This tests
// their async lifetime against a held transport without duplicating the save
// implementation. Native controls are verified separately in the Mac App.
@MainActor
final class FormSession {
    struct Book {
        var id = "book-a"
        var title = "Book"
        var worldSetting = "server world"
        var contentRevision = 1
    }
    var currentBook: Book? = Book()
    var bookContextID = UUID()
    let notices = FormNotices()
}

@MainActor
final class FormNotices {
    var messages: [String] = []
    func publish(_ message: String) { messages.append(message) }
}

@MainActor
final class HeldFormTransport {
    private let session: FormSession?
    var worldRequests: [(title: String, world: String, revision: Int)] = []
    var createRequests: [(String, String, String)] = []
    var updateRequests: [Character] = []
    private var continuation: CheckedContinuation<Bool, Never>?
    init(session: FormSession? = nil) { self.session = session }
    private func wait() async -> Bool {
        await withCheckedContinuation { continuation = $0 }
    }
    func saveBook(title: String, world: String, bookID: String, bookContextID: UUID,
                  expectedRevision: Int) async -> FormSession.Book? {
        worldRequests.append((title, world, expectedRevision))
        guard await wait() else { return nil }
        let saved = FormSession.Book(id: bookID, title: title, worldSetting: world, contentRevision: expectedRevision + 1)
        if let session, session.currentBook?.id == bookID, session.bookContextID == bookContextID,
           (session.currentBook?.contentRevision ?? 0) <= saved.contentRevision {
            session.currentBook = saved
        }
        return saved
    }
    func create(name: String, role: String, fixedProfile: String) async -> Character? {
        createRequests.append((name, role, fixedProfile))
        return await wait() ? try! testCharacter(name: name) : nil
    }
    func update(_ character: Character) async -> Bool {
        updateRequests.append(character); return await wait()
    }
    func complete(_ succeeded: Bool) { let current = continuation; continuation = nil; current?.resume(returning: succeeded) }
}

@MainActor
final class FormShelf { func upsert(_ book: FormSession.Book) {} }

@MainActor
class WorldForm {
    let session: FormSession
    let workspace: HeldFormTransport
    let bookshelf = FormShelf()
    var title = "Book", world = "author world", text = "author world", initialText = "server world"
    var originalTitle = "Book", originalWorld = "server world"
    var loaded = true, saving = false, dismissed = 0
    var loadedID: String? = "book-a", loadedBookID: String? = "book-a"
    var loadedContextID: UUID?
    var loadedRevision: Int?
    var submissionID: UUID?
    init() {
        let session = FormSession()
        self.session = session
        workspace = HeldFormTransport(session: session)
        loadedContextID = session.bookContextID
        loadedRevision = session.currentBook?.contentRevision
    }
    func dismiss() { dismissed += 1 }
}
@MainActor final class MacWorldForm: WorldForm {
    private var isDirty: Bool { title != originalTitle || world != originalWorld }
    private var ownsBook: Bool { session.currentBook?.id == loadedID && session.bookContextID == loadedContextID }
    // BUILD70:MAC_WORLD_SAVE
}
@MainActor final class IOSWorldForm: WorldForm {
    private var isDirty: Bool { loaded && text != initialText }
    // BUILD70:IOS_WORLD_SAVE
}

@MainActor
class NewPersonForm {
    let session = FormSession()
    let characters = HeldFormTransport()
    var name = "Author person", role = "Author role", traits = "Author profile", profile = "Author profile"
    var creating = false, saving = false, dismissed = 0
    var submissionID: UUID?
    func dismiss() { dismissed += 1 }
}
@MainActor final class MacNewPersonForm: NewPersonForm {
    // BUILD70:MAC_PERSON_CREATE
}
@MainActor final class FormChapterEditor {
    var currentChapter: Chapter? = try! formChapter()
    var editingSessionID = UUID()
    func setCharacterLinks(_ links: [ChapterLink]) { currentChapter?.characterLinks = links }
}
@MainActor final class FormChapterWorkspace {
    struct Route { var id: String }
    var chapterPath = [Route(id: "chapter-a")]
    var chapterNavigationID = UUID()
}
@MainActor final class IOSNewPersonForm: NewPersonForm {
    let editor = FormChapterEditor()
    let workspace = FormChapterWorkspace()
    var chapterContext: ChapterInteractionContext?
    var onCreated: ((Character) -> Void)?
    var selection: [ChapterLink] = []
    func attachToChapter() {
        onCreated = { [weak self] created in
            guard let self else { return }
            // BUILD70:JOIN
        }
        chapterContext = ChapterInteractionContext(bookID: "book-a", bookContextID: session.bookContextID,
            chapterID: "chapter-a", navigationID: workspace.chapterNavigationID,
            editorContextID: editor.editingSessionID)
    }
    // BUILD70:IOS_PERSON_CONTEXT
    // BUILD70:IOS_PERSON_CREATE
}
func formChapter() throws -> Chapter {
    let value: [String: Any] = ["id": "chapter-a", "book_id": "book-a", "index": 1, "title": "Title", "status": "draft_ready",
        "draft_text": "Author draft", "user_prompt": "Intent", "summary": "", "source": "manual", "updated_at": "2026-10-01T00:00:00Z", "character_links": [], "content_revision": 1]
    return try JSONDecoder().decode(Chapter.self, from: JSONSerialization.data(withJSONObject: value))
}
@MainActor final class IOSPersonForm {
    let session = FormSession()
    let characters = HeldFormTransport()
    var original = try! testCharacter(name: "Server name")
    var edited = try! testCharacter(name: "Author name")
    var saving = false, dismissed = 0
    var submissionID: UUID?
    private var isDirty: Bool { edited != original }
    func dismiss() { dismissed += 1 }
    // BUILD70:IOS_PERSON_SAVE
}

func testCharacter(name: String) throws -> Character {
    let value: [String: Any] = ["id": "person-a", "book_id": "book-a", "name": name]
    return try JSONDecoder().decode(Character.self, from: JSONSerialization.data(withJSONObject: value))
}
extension String { var v2IOSTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }

@main
struct Build70FormLifecycleTests {
    @MainActor static func main() async throws {
        var checks = 0
        func expect(_ condition: Bool, _ message: String) throws {
            checks += 1; guard condition else { throw Failure(message: message) }
        }
        func settle() async { for _ in 0..<20 { await Task.yield() } }

        let mac = MacWorldForm()
        mac.save(); mac.save()
        try expect(mac.saving, "Mac world save must lock synchronously before spawning a Task")
        await settle()
        try expect(mac.workspace.worldRequests.count == 1 && mac.workspace.worldRequests[0].revision == 1,
                   "Two world submits must send one request using the opening revision")
        mac.world = "later input"
        mac.workspace.complete(true); await settle()
        try expect(mac.originalWorld == "author world" && mac.world == "later input" && mac.dismissed == 0, "Mac success may confirm only its submitted snapshot")
        mac.save(); await settle(); mac.workspace.complete(false); await settle()
        try expect(!mac.saving && mac.world == "later input" && mac.dismissed == 0, "Mac failure must unlock and retain input")
        try expect(mac.workspace.worldRequests.map { $0.revision } == [1, 2], "Pending Mac input must use its own acknowledged revision")
        mac.save(); await settle(); mac.workspace.complete(true); await settle()
        try expect(mac.dismissed == 1, "A normal retry should save and close once")

        let ios = IOSWorldForm()
        ios.saveAndDismiss(); await settle()
        ios.text = "later iOS input"
        ios.workspace.complete(true); await settle()
        try expect(ios.initialText == "author world" && ios.text == "later iOS input" && ios.dismissed == 0, "iOS world must retain input beyond the submitted snapshot")
        ios.saveAndDismiss(); await settle(); ios.workspace.complete(false); await settle()
        try expect(!ios.saving && ios.text == "later iOS input", "iOS world failure must leave retryable input")
        try expect(ios.workspace.worldRequests.map { $0.revision } == [1, 2], "Pending iOS input must use its own acknowledged revision")

        let macContext = MacWorldForm()
        macContext.save(); await settle(); macContext.session.bookContextID = UUID()
        macContext.workspace.complete(true); await settle()
        try expect(macContext.dismissed == 0 && macContext.originalWorld == "server world", "Late Mac success cannot settle a reopened book context")
        let iosContext = IOSWorldForm()
        iosContext.saveAndDismiss(); await settle(); iosContext.session.currentBook?.id = "book-b"
        iosContext.workspace.complete(true); await settle()
        try expect(iosContext.dismissed == 0 && iosContext.initialText == "server world", "Late iOS success cannot acknowledge another book")
        let switchedBeforeStart = MacWorldForm()
        switchedBeforeStart.save(); switchedBeforeStart.session.bookContextID = UUID(); await settle()
        try expect(switchedBeforeStart.workspace.worldRequests.isEmpty && !switchedBeforeStart.saving, "A changed context before Task execution must not send the old input to the new book")

        let updatedBook = FormSession.Book(title: "Updated server title", worldSetting: "updated server world", contentRevision: 2)
        let staleMac = MacWorldForm()
        staleMac.title = "Author title"
        staleMac.session.currentBook = updatedBook
        staleMac.save(); await settle()
        try expect(staleMac.workspace.worldRequests.isEmpty && staleMac.session.notices.messages.count == 1,
                   "A late same-book read must block the Mac save and explain why")
        try expect(staleMac.title == "Author title" && staleMac.world == "author world" &&
                   staleMac.session.currentBook?.title == updatedBook.title && !staleMac.saving && staleMac.dismissed == 0,
                   "Mac must retain its form input and leave the refreshed book intact")

        let staleIOS = IOSWorldForm()
        staleIOS.saveAndDismiss()
        staleIOS.session.currentBook = updatedBook
        await settle()
        try expect(staleIOS.workspace.worldRequests.isEmpty && staleIOS.session.notices.messages.count == 1,
                   "A late same-book read before the iOS Task runs must block the save")
        try expect(staleIOS.text == "author world" && staleIOS.session.currentBook?.title == updatedBook.title &&
                   !staleIOS.saving && staleIOS.dismissed == 0, "iOS must keep author input without restoring the old title")

        let newerRead = MacWorldForm()
        newerRead.save(); await settle()
        newerRead.world = "more author input"
        newerRead.session.currentBook = .init(title: "Revision three", contentRevision: 3)
        newerRead.workspace.complete(true); await settle()
        try expect(newerRead.loadedRevision == 2 && newerRead.session.currentBook?.contentRevision == 3,
                   "A form can advance only to the revision from its own save")
        newerRead.save(); await settle()
        try expect(newerRead.workspace.worldRequests.count == 1 && newerRead.world == "more author input" &&
                   newerRead.dismissed == 0 && newerRead.session.notices.messages.count == 1,
                   "A newer server read must block a second save while retaining the rest of the draft")

        let newMac = MacNewPersonForm()
        newMac.create(); newMac.create()
        try expect(newMac.creating, "Mac create must lock before any await")
        await settle()
        try expect(newMac.characters.createRequests.count == 1, "Repeated Mac create must send one POST")
        let sent = newMac.characters.createRequests[0]
        try expect(sent.0 == newMac.name && sent.1 == newMac.role && sent.2 == newMac.traits, "One POST must carry all three author fields")
        newMac.characters.complete(false); await settle()
        try expect(!newMac.creating && newMac.dismissed == 0 && newMac.name == "Author person", "Failed create must keep input and unlock")
        newMac.create(); await settle(); newMac.characters.complete(true); await settle()
        try expect(newMac.characters.createRequests.count == 2 && newMac.dismissed == 1, "Explicit retry must send one new POST and close on success")

        let newIOS = IOSNewPersonForm()
        newIOS.create(); newIOS.create(); await settle()
        try expect(newIOS.characters.createRequests.count == 1, "iOS create must remain single-flight")
        newIOS.profile = "newer profile"; newIOS.characters.complete(true); await settle()
        try expect(newIOS.dismissed == 0 && newIOS.profile == "newer profile", "iOS create success must not discard a different current input")
        let joined = IOSNewPersonForm(); joined.attachToChapter()
        joined.create(); joined.create(); await settle()
        joined.selection = [ChapterLink(characterId: "selected-during-request")]
        joined.characters.complete(true); await settle()
        try expect(joined.dismissed == 1 && joined.characters.createRequests.count == 1,
            "Chapter create must be single-flight and close on owned success")
        try expect(joined.selection.map(\.characterId) == ["selected-during-request", "person-a"],
            "Returned person ID must merge into the latest chapter selection")
        try expect(joined.editor.currentChapter?.characterLinks.isEmpty == true, "Only confirming the picker may write chapter links")
        let duplicate = IOSNewPersonForm(); duplicate.attachToChapter()
        duplicate.selection = [ChapterLink(characterId: "person-a")]
        duplicate.create(); await settle(); duplicate.characters.complete(true); await settle()
        try expect(duplicate.selection.count == 1, "Joining an already selected ID must not duplicate it")
        let failedJoin = IOSNewPersonForm(); failedJoin.attachToChapter()
        failedJoin.create(); await settle(); failedJoin.characters.complete(false); await settle()
        try expect(!failedJoin.saving && failedJoin.dismissed == 0 && failedJoin.name == "Author person"
            && failedJoin.editor.currentChapter?.characterLinks.isEmpty == true, "Failed chapter create must keep fields and selection")
        for mutation in 0..<5 {
            let stale = IOSNewPersonForm(); stale.attachToChapter()
            stale.create(); await settle()
            switch mutation {
            case 0: stale.session.bookContextID = UUID()
            case 1: stale.workspace.chapterPath = [.init(id: "chapter-b")]
            case 2: stale.workspace.chapterNavigationID = UUID() // leave and reenter same chapter
            case 3: stale.editor.editingSessionID = UUID()
            default: stale.editor.currentChapter?.status = "finalized"
            }
            stale.characters.complete(true); await settle()
            try expect(stale.dismissed == 0 && stale.selection.isEmpty && stale.editor.currentChapter?.characterLinks.isEmpty == true,
                "A stale visit or finalized chapter cannot receive created person or dismiss a newer sheet")
        }
        let staleBeforeStart = IOSNewPersonForm(); staleBeforeStart.attachToChapter()
        staleBeforeStart.create(); staleBeforeStart.workspace.chapterNavigationID = UUID(); await settle()
        try expect(staleBeforeStart.characters.createRequests.isEmpty && !staleBeforeStart.saving,
            "Chapter context must be checked again before issuing POST")
        let changedMac = MacNewPersonForm()
        changedMac.create(); await settle(); changedMac.session.currentBook?.id = "book-b"
        changedMac.characters.complete(true); await settle()
        try expect(changedMac.dismissed == 0, "Old-book create success cannot dismiss the current form")
        let inactive = MacNewPersonForm()
        inactive.create(); await settle(); inactive.submissionID = nil
        inactive.characters.complete(true); await settle()
        try expect(inactive.dismissed == 0, "Disappeared form must ignore its response")

        let person = IOSPersonForm()
        person.saveAndDismiss(); person.saveAndDismiss(); await settle()
        try expect(person.characters.updateRequests.count == 1, "Person save must be single-flight")
        person.edited.role = "new author role"
        person.characters.complete(true); await settle()
        try expect(person.original.name == "Author name" && person.original.role.isEmpty && person.edited.role == "new author role" && person.dismissed == 0, "Saved person baseline must reflect the submitted fields, not newer input")
        person.saveAndDismiss(); await settle(); person.characters.complete(false); await settle()
        try expect(!person.saving && person.edited.role == "new author role", "Person failure must preserve input for retry")
        person.saveAndDismiss(); await settle(); person.characters.complete(true); await settle()
        try expect(person.dismissed == 1 && person.original == person.edited, "Successful person retry should settle and close normally")
        print("Build70 actual View form lifecycle: \(checks) checks passed")
    }
    struct Failure: Error { let message: String }
}
