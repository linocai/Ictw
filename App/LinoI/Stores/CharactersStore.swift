import Foundation
import SwiftUI

@MainActor
final class CharactersStore: ObservableObject {
    @Published private(set) var characters: [Character] = []
    @Published var selectedCharacterId: String?
    @Published private(set) var isLoading = false

    private let session: AppSession
    let sync: ClientSyncStore
    private var activeBookID: String?
    private var contextID = UUID()
    private var loadRequestID: UUID?

    init(session: AppSession, sync: ClientSyncStore = ClientSyncStore()) {
        self.session = session
        self.sync = sync
    }

    var selected: Character? {
        if let selectedCharacterId,
           let found = characters.first(where: { $0.id == selectedCharacterId }) {
            return found
        }
        return characters.first
    }

    func load(bookId: String) async {
        guard session.currentBook?.id == bookId else { return }
        if activeBookID != bookId {
            activeBookID = bookId
            contextID = UUID()
            selectedCharacterId = nil
        }
        characters = sync.visibleCharacters(bookID: bookId)
        ensureSelection()
        let context = contextID
        let sessionContext = session.bookContextID
        let requestID = UUID()
        loadRequestID = requestID
        isLoading = true
        defer { if loadRequestID == requestID { isLoading = false } }
        do {
            await sync.flush(using: session.api)
            guard ownsBook(bookId, context: context, sessionContext: sessionContext),
                  loadRequestID == requestID, !Task.isCancelled else { return }
            let readID = sync.cache.beginListRead(.characters(bookId))
            let values: [Character] = try await session.api.request("/books/\(bookId)/characters")
            sync.cache.saveCharacters(values, bookID: bookId, ifCurrent: readID)
            sync.markOnline()
            guard ownsBook(bookId, context: context, sessionContext: sessionContext),
                  loadRequestID == requestID, !Task.isCancelled else { return }
            characters = sync.visibleCharacters(bookID: bookId)
            ensureSelection()
        } catch {
            if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
        }
    }

    func resetBookContext() {
        contextID = UUID()
        loadRequestID = nil
        activeBookID = nil
        characters = []
        selectedCharacterId = nil
        isLoading = false
    }

    private func ownsBook(_ bookID: String, context: UUID, sessionContext: UUID) -> Bool {
        contextID == context && session.bookContextID == sessionContext
            && session.currentBook?.id == bookID && (activeBookID == nil || activeBookID == bookID)
    }

    private func refreshLocalView(bookID: String, context: UUID, sessionContext: UUID) {
        guard ownsBook(bookID, context: context, sessionContext: sessionContext) else { return }
        characters = sync.visibleCharacters(bookID: bookID)
        ensureSelection()
    }

    private func cacheCharacter(_ character: Character) {
        var values = sync.cache.characters(bookID: character.bookId)
        if let index = values.firstIndex(where: { $0.id == character.id }) { values[index] = character }
        else { values.append(character) }
        sync.cache.saveCharacters(values, bookID: character.bookId)
    }

    @discardableResult
    func create(name: String, role: String = "", fixedProfile: String = "") async -> Character? {
        guard let book = session.currentBook else { return nil }
        let context = contextID
        let sessionContext = session.bookContextID
        do {
            let payload = CharacterPatchPayload(name: name, role: role, fixed_profile: fixedProfile)
            let character: Character = try await session.api.request("/books/\(book.id)/characters", method: "POST", body: payload)
            cacheCharacter(character)
            sync.markOnline()
            guard ownsBook(book.id, context: context, sessionContext: sessionContext), !Task.isCancelled else { return nil }
            refreshLocalView(bookID: book.id, context: context, sessionContext: sessionContext)
            selectedCharacterId = character.id
            return character
        } catch {
            session.notices.publish(error)
            return nil
        }
    }

    func importCharacter(name: String, role: String, text: String) async {
        guard let book = session.currentBook else { return }
        let context = contextID
        let sessionContext = session.bookContextID
        do {
            let item = CharacterImportItem(name: name, role: role, fixed_profile: text)
            let payload = CharacterImportPayload(items: [item])
            let imported: [Character] = try await session.api.request("/books/\(book.id)/characters/import", method: "POST", body: payload)
            imported.forEach(cacheCharacter)
            guard ownsBook(book.id, context: context, sessionContext: sessionContext), !Task.isCancelled else { return }
            refreshLocalView(bookID: book.id, context: context, sessionContext: sessionContext)
            if let first = imported.first { selectedCharacterId = first.id }
        } catch {
            session.notices.publish(error)
        }
    }

    @discardableResult
    func update(_ character: Character) async -> Bool {
        let context = contextID
        let sessionContext = session.bookContextID
        let payload = CharacterPatchPayload(character)
        let baseCharacter = sync.cache.characters(bookID: character.bookId).first(where: { $0.id == character.id }) ?? character
        let base = CharacterPatchPayload(baseCharacter)
        let receipt = sync.beginDirectMutation(kind: .character, id: character.id, path: "/characters/\(character.id)", method: "PATCH", baseRevision: character.contentRevision, payload: payload, baseSnapshot: base)
        defer { sync.finishDirectMutation(receipt) }
        do {
            let updated: Character = try await session.api.request("/characters/\(character.id)", method: "PATCH", body: payload, ifMatch: character.contentRevision)
            cacheCharacter(updated)
            sync.acknowledge(receipt, response: updated)
            sync.markOnline()
            refreshLocalView(bookID: character.bookId, context: context, sessionContext: sessionContext)
            guard ownsBook(character.bookId, context: context, sessionContext: sessionContext), !Task.isCancelled else { return false }
            return true
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(kind: .character, id: character.id, path: "/characters/\(character.id)", method: "PATCH", baseRevision: character.contentRevision, payload: payload, baseSnapshot: base, receipt: receipt, error: conflict, api: session.api)
                if sync.conflict(for: .character, id: character.id) != nil { session.notices.publish(error) }
            } else if !sync.enqueueDirectFailure(
                error, kind: .character, id: character.id, path: "/characters/\(character.id)", method: "PATCH",
                baseRevision: character.contentRevision, payload: payload, baseSnapshot: base, receipt: receipt
            ) {
                session.notices.publish("人物修改未能安全进入同步队列，请保留当前页面后重试。", critical: true)
            }
            refreshLocalView(bookID: character.bookId, context: context, sessionContext: sessionContext)
            return false
        }
    }

    @discardableResult
    func delete(_ character: Character) async -> Bool {
        let context = contextID
        let sessionContext = session.bookContextID
        do {
            try await session.api.rawRequest("/characters/\(character.id)", method: "DELETE", ifMatch: character.contentRevision)
            for event in character.events { sync.confirmDeletion(kind: .characterEvent, id: event.id) }
            sync.confirmDeletion(kind: .character, id: character.id)
            var values = sync.cache.characters(bookID: character.bookId)
            values.removeAll { $0.id == character.id }
            sync.cache.saveCharacters(values, bookID: character.bookId)
            sync.markOnline()
            refreshLocalView(bookID: character.bookId, context: context, sessionContext: sessionContext)
            guard ownsBook(character.bookId, context: context, sessionContext: sessionContext), !Task.isCancelled else { return false }
            return true
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(kind: .character, id: character.id, path: "/characters/\(character.id)", method: "DELETE", baseRevision: character.contentRevision, payload: EmptyMutationPayload(), baseSnapshot: character, error: conflict, api: session.api)
            } else if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
            return false
        }
    }

    func replace(_ character: Character) {
        cacheCharacter(character)
        guard session.currentBook?.id == character.bookId, activeBookID == nil || activeBookID == character.bookId else { return }
        characters = sync.visibleCharacters(bookID: character.bookId)
        ensureSelection()
    }

    @discardableResult
    func updateEvent(_ event: CharacterEvent, text: String) async -> Bool {
        let context = contextID
        let sessionContext = session.bookContextID
        let payload = CharacterEventPatchPayload(event_text: text)
        let base = CharacterEventPatchPayload(event_text: event.eventText)
        let receipt = sync.beginDirectMutation(kind: .characterEvent, id: event.id, path: "/character-events/\(event.id)", method: "PATCH", baseRevision: event.contentRevision, payload: payload, baseSnapshot: base)
        defer { sync.finishDirectMutation(receipt) }
        do {
            let updated: CharacterEvent = try await session.api.request("/character-events/\(event.id)", method: "PATCH", body: payload, ifMatch: event.contentRevision)
            cacheEventUpdate(updated)
            sync.acknowledge(receipt, response: updated)
            sync.markOnline()
            refreshLocalView(bookID: event.bookId, context: context, sessionContext: sessionContext)
            guard ownsBook(event.bookId, context: context, sessionContext: sessionContext), !Task.isCancelled else { return false }
            return true
        } catch {
            if let conflict = error as? APIError,
               case .writeConflict = conflict {
                await sync.recordWriteConflict(
                    kind: .characterEvent, id: event.id, path: "/character-events/\(event.id)", method: "PATCH",
                    readPath: "/character-events/\(event.id)", readStrategy: .direct,
                    baseRevision: event.contentRevision, payload: payload, baseSnapshot: base, receipt: receipt, error: conflict, api: session.api
                )
                refreshLocalView(bookID: event.bookId, context: context, sessionContext: sessionContext)
                if sync.conflict(for: .characterEvent, id: event.id) != nil { session.notices.publish(error) }
                return false
            }
            guard sync.enqueueDirectFailure(
                error, kind: .characterEvent, id: event.id,
                path: "/character-events/\(event.id)", method: "PATCH",
                baseRevision: event.contentRevision,
                payload: payload, baseSnapshot: base, receipt: receipt
            ) else {
                session.notices.publish("人物记录未能安全保存在本机，请保留编辑框后重试。", critical: true)
                return false
            }
            refreshLocalView(bookID: event.bookId, context: context, sessionContext: sessionContext)
            guard ownsBook(event.bookId, context: context, sessionContext: sessionContext), !Task.isCancelled else { return false }
            if case APIError.transport = error {
                session.notices.publish("当前离线，人物记录已保存在本机，恢复网络后会安全同步。")
                return true
            }
            return false
        }
    }

    func deleteEvent(_ event: CharacterEvent) async {
        let context = contextID
        let sessionContext = session.bookContextID
        guard sync.networkActionsAvailable else {
            session.notices.publish("离线时不能删除人物记录；恢复连接后再试。")
            return
        }
        do {
            try await session.api.rawRequest("/character-events/\(event.id)", method: "DELETE", ifMatch: event.contentRevision)
            sync.confirmResourceDeletion(kind: .characterEvent, id: event.id)
            removeEvent(event)
            sync.markOnline()
            refreshLocalView(bookID: event.bookId, context: context, sessionContext: sessionContext)
        } catch {
            if case APIError.transport = error { sync.markOffline() }
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(
                    kind: .characterEvent, id: event.id, path: "/character-events/\(event.id)", method: "DELETE",
                    readPath: "/character-events/\(event.id)", readStrategy: .direct,
                    baseRevision: event.contentRevision, payload: EmptyMutationPayload(), baseSnapshot: EmptyMutationPayload(), error: conflict, api: session.api
                )
            }
            session.notices.publish(error)
        }
    }

    private func cacheEventUpdate(_ event: CharacterEvent) {
        var values = sync.cache.characters(bookID: event.bookId)
        guard let charIdx = values.firstIndex(where: { $0.id == event.characterId }),
              let eventIdx = values[charIdx].events.firstIndex(where: { $0.id == event.id }) else { return }
        values[charIdx].events[eventIdx] = event
        sync.cache.saveCharacters(values, bookID: event.bookId)
    }

    private func removeEvent(_ event: CharacterEvent) {
        var values = sync.cache.characters(bookID: event.bookId)
        guard let charIdx = values.firstIndex(where: { $0.id == event.characterId }) else { return }
        values[charIdx].events.removeAll { $0.id == event.id }
        sync.cache.saveCharacters(values, bookID: event.bookId)
    }

    func ensureSelection() {
        if selectedCharacterId == nil || !characters.contains(where: { $0.id == selectedCharacterId }) {
            selectedCharacterId = characters.first?.id
        }
    }
}

private struct CharacterImportItem: Encodable, Sendable {
    let name: String
    let role: String
    let fixed_profile: String
}

private struct CharacterImportPayload: Encodable, Sendable {
    let items: [CharacterImportItem]
}

private struct CharacterEventPatchPayload: Encodable, Sendable {
    let event_text: String
}

private struct CharacterPatchPayload: Encodable, Sendable {
    var name: String
    var role: String
    var fixed_profile: String

    init(name: String, role: String, fixed_profile: String) {
        self.name = name
        self.role = role
        self.fixed_profile = fixed_profile
    }

    init(_ character: Character) {
        name = character.name
        role = character.role
        fixed_profile = character.fixedProfile
    }
}
