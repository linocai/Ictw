import Foundation
import SwiftUI

@MainActor
final class AgentSettingsStore: ObservableObject {
    @Published private(set) var personas: [AgentPersona] = []
    @Published private(set) var profiles: [LLMProfile] = []
    @Published private(set) var bindings: [AgentBinding] = []
    @Published private(set) var isLoading = false
    @Published private(set) var bookPersonas: [BookAgentPersona] = []
    @Published private(set) var bookPersonasBookID: String?
    @Published private(set) var bookModelBindings: [BookAgentModelBinding] = []
    @Published private(set) var bookModelBindingsBookID: String?
    @Published private(set) var qualityPrioritySavingRoles: Set<String> = []

    private var personaReadID = UUID()
    private var modelReadID = UUID()
    private var globalModelReadID = UUID()
    private var globalReaderReadID = UUID()
    private var bookReaderReadID = UUID()
    private var settingOperations: [String: UUID] = [:]

    private let session: AppSession
    let sync: ClientSyncStore
    private var globalReadID = UUID()

    init(session: AppSession, sync: ClientSyncStore = ClientSyncStore()) {
        self.session = session
        self.sync = sync
    }

    func load() async {
        let requestID = UUID()
        globalReadID = requestID
        isLoading = true
        defer { if globalReadID == requestID { isLoading = false } }
        do {
            let allPersonas: [AgentPersona] = try await session.api.request("/agent-personas")
            let loadedProfiles: [LLMProfile] = try await session.api.request("/llm_profiles")
            guard globalReadID == requestID else { return }
            let modelReadID = UUID()
            let readerReadID = globalReaderReadID
            globalModelReadID = modelReadID
            let allBindings: [AgentBinding] = try await session.api.request("/agent-model-bindings")
            guard globalReadID == requestID else { return }
            personas = allPersonas.filter { Self.activeRoles.contains($0.agentRole) }
            profiles = loadedProfiles
            if globalModelReadID == modelReadID {
                var values = allBindings.filter { Self.activeRoles.contains($0.agentRole) }
                if readerReadID != globalReaderReadID {
                    values.removeAll { $0.agentRole == "reader" }
                    values.append(contentsOf: bindings.filter { $0.agentRole == "reader" })
                }
                bindings = values
            }
            sync.markOnline()
        } catch {
            if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
        }
    }

    /// Configuration-only read. This endpoint does not create a task or call
    /// a model, so opening a persona screen is safe by construction.
    @discardableResult
    func loadBookPersonas(bookID: String) async -> Bool {
        guard session.currentBook?.id == bookID else { return false }
        let bookContext = session.bookContextID
        let readID = UUID()
        personaReadID = readID
        if bookPersonasBookID != bookID {
            bookPersonas = []
            bookPersonasBookID = bookID
        }
        do {
            let values: [BookAgentPersona] = try await session.api.request("/books/\(bookID)/agent-personas")
            guard personaReadID == readID, session.bookContextID == bookContext, BookPersonaResponsePolicy.accepts(
                responseBookID: bookID, activeBookID: session.currentBook?.id, targetBookID: bookPersonasBookID
            ) else { return false }
            bookPersonas = values.filter { Self.activeRoles.contains($0.agentRole) }
            bookPersonasBookID = bookID
            sync.markOnline()
            return true
        } catch {
            session.notices.publish(error)
            return false
        }
    }

    @discardableResult
    func saveBookPersona(bookID: String, role: String, editablePersona: String) async -> Bool {
        guard BookPersonaResponsePolicy.accepts(
            responseBookID: bookID, activeBookID: session.currentBook?.id, targetBookID: bookPersonasBookID
        ) else { return false }
        let bookContext = session.bookContextID
        let operationKey = "personaReadID:\(bookID):\(role)"
        let operationID = UUID()
        settingOperations[operationKey] = operationID
        personaReadID = UUID()
        let payload = BookAgentPersonaPayload(editable_persona: editablePersona)
        let current = bookPersonas.first(where: { $0.agentRole == role })
        let base = BookAgentPersonaPayload(editable_persona: current?.bookPersona ?? current?.globalPersona ?? "")
        let revision = current?.contentRevision
        do {
            let saved: BookAgentPersona = try await session.api.request(
                "/books/\(bookID)/agent-personas/\(role)", method: "PUT", body: payload,
                ifMatch: revision ?? 0, allowZeroRevision: revision == nil
            )
            guard settingOperations[operationKey] == operationID, session.bookContextID == bookContext, BookPersonaResponsePolicy.accepts(
                responseBookID: bookID, activeBookID: session.currentBook?.id, targetBookID: bookPersonasBookID
            ) else { return false }
            personaReadID = UUID()
            replaceBookPersona(saved, bookID: bookID)
            return true
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(kind: .agentPersona, id: role, path: "/books/\(bookID)/agent-personas/\(role)", method: "PUT", readPath: "/books/\(bookID)/agent-personas/\(role)", readStrategy: .direct, baseRevision: revision ?? 0, payload: payload, baseSnapshot: base, error: conflict, api: session.api)
            }
            session.notices.publish(error)
            return false
        }
    }

    @discardableResult
    func resetBookPersona(bookID: String, role: String) async -> Bool {
        guard BookPersonaResponsePolicy.accepts(
            responseBookID: bookID, activeBookID: session.currentBook?.id, targetBookID: bookPersonasBookID
        ) else { return false }
        let bookContext = session.bookContextID
        let operationKey = "personaReadID:\(bookID):\(role)"
        let operationID = UUID()
        settingOperations[operationKey] = operationID
        personaReadID = UUID()
        let revision = bookPersonas.first(where: { $0.agentRole == role })?.contentRevision
        do {
            try await session.api.rawRequest("/books/\(bookID)/agent-personas/\(role)", method: "DELETE", ifMatch: revision ?? 0, allowZeroRevision: revision == nil)
            guard settingOperations[operationKey] == operationID, session.bookContextID == bookContext else { return false }
            // DELETE deliberately carries no response. Reload so source stays
            // server-authoritative instead of inferring global vs default from
            // equal text values.
            personaReadID = UUID()
            return await loadBookPersonas(bookID: bookID)
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(kind: .agentPersona, id: role, path: "/books/\(bookID)/agent-personas/\(role)", method: "DELETE", readPath: "/books/\(bookID)/agent-personas/\(role)", readStrategy: .direct, baseRevision: revision ?? 0, payload: EmptyMutationPayload(), baseSnapshot: EmptyMutationPayload(), error: conflict, api: session.api)
            }
            session.notices.publish(error)
            return false
        }
    }

    private func replaceBookPersona(_ persona: BookAgentPersona, bookID: String) {
        bookPersonasBookID = bookID
        if let index = bookPersonas.firstIndex(where: { $0.agentRole == persona.agentRole }) {
            bookPersonas[index] = persona
        } else {
            bookPersonas.append(persona)
        }
    }

    /// Configuration-only read: opening this screen cannot call a model or
    /// alter a binding. An absent book row is represented by `source=global`.
    @discardableResult
    func loadBookModelBindings(bookID: String) async -> Bool {
        guard session.currentBook?.id == bookID else { return false }
        let bookContext = session.bookContextID
        let readID = UUID()
        modelReadID = readID
        if bookModelBindingsBookID != bookID {
            bookModelBindings = []
            bookModelBindingsBookID = bookID
            bookReaderReadID = UUID()
        }
        let readerReadID = bookReaderReadID
        do {
            let values: [BookAgentModelBinding] = try await session.api.request("/books/\(bookID)/agent-model-bindings")
            guard modelReadID == readID, session.bookContextID == bookContext, session.currentBook?.id == bookID, bookModelBindingsBookID == bookID else { return false }
            var visible = values.filter { Self.activeRoles.contains($0.agentRole) }
            if readerReadID != bookReaderReadID {
                visible.removeAll { $0.agentRole == "reader" }
                visible.append(contentsOf: bookModelBindings.filter { $0.agentRole == "reader" })
            }
            bookModelBindings = visible
            sync.markOnline()
            return true
        } catch {
            if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
            return false
        }
    }

    @discardableResult
    func saveBookModelBinding(bookID: String, role: String, binding: AgentModelBindingValues) async -> Bool {
        guard session.currentBook?.id == bookID, bookModelBindingsBookID == bookID else { return false }
        let bookContext = session.bookContextID
        let operationKey = "modelReadID:\(bookID):\(role)"
        let operationID = UUID()
        settingOperations[operationKey] = operationID
        modelReadID = UUID()
        let current = bookModelBindings.first(where: { $0.agentRole == role })
        let revision = current?.contentRevision
        let base = current?.bookBinding ?? current?.globalBinding ?? binding
        do {
            let saved: BookAgentModelBinding = try await session.api.request(
                "/books/\(bookID)/agent-model-bindings/\(role)", method: "PUT", body: binding,
                ifMatch: revision ?? 0, allowZeroRevision: revision == nil
            )
            guard settingOperations[operationKey] == operationID, session.bookContextID == bookContext, session.currentBook?.id == bookID, bookModelBindingsBookID == bookID else { return false }
            modelReadID = UUID()
            if role == "reader" { bookReaderReadID = UUID() }
            replaceBookModelBinding(saved, bookID: bookID)
            sync.markOnline()
            if role == "writer" { await refreshBookReaderBinding() }
            return session.bookContextID == bookContext && settingOperations[operationKey] == operationID
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(kind: .modelBinding, id: role, path: "/books/\(bookID)/agent-model-bindings/\(role)", method: "PUT", readPath: "/books/\(bookID)/agent-model-bindings/\(role)", readStrategy: .direct, baseRevision: revision ?? 0, payload: binding, baseSnapshot: base, error: conflict, api: session.api)
            }
            if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
            return false
        }
    }

    @discardableResult
    func clearBookModelBinding(bookID: String, role: String) async -> Bool {
        guard session.currentBook?.id == bookID, bookModelBindingsBookID == bookID else { return false }
        let bookContext = session.bookContextID
        let operationKey = "modelReadID:\(bookID):\(role)"
        let operationID = UUID()
        settingOperations[operationKey] = operationID
        modelReadID = UUID()
        let revision = bookModelBindings.first(where: { $0.agentRole == role })?.contentRevision
        do {
            try await session.api.rawRequest(
                "/books/\(bookID)/agent-model-bindings/\(role)", method: "DELETE", ifMatch: revision ?? 0, allowZeroRevision: revision == nil
            )
            guard session.bookContextID == bookContext, settingOperations[operationKey] == operationID else { return false }
            modelReadID = UUID()
            if role == "reader" || role == "writer" { bookReaderReadID = UUID() }
            return await loadBookModelBindings(bookID: bookID)
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(kind: .modelBinding, id: role, path: "/books/\(bookID)/agent-model-bindings/\(role)", method: "DELETE", readPath: "/books/\(bookID)/agent-model-bindings/\(role)", readStrategy: .direct, baseRevision: revision ?? 0, payload: EmptyMutationPayload(), baseSnapshot: EmptyMutationPayload(), error: conflict, api: session.api)
            }
            if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
            return false
        }
    }

    private func replaceBookModelBinding(_ binding: BookAgentModelBinding, bookID: String) {
        bookModelBindingsBookID = bookID
        if let index = bookModelBindings.firstIndex(where: { $0.agentRole == binding.agentRole }) {
            bookModelBindings[index] = binding
        } else {
            bookModelBindings.append(binding)
        }
    }

    private func refreshBookReaderBinding() async {
        guard let bookID = session.currentBook?.id, bookModelBindingsBookID == bookID else { return }
        let context = session.bookContextID
        let readID = UUID()
        bookReaderReadID = readID
        do {
            let reader: BookAgentModelBinding = try await session.api.request("/books/\(bookID)/agent-model-bindings/reader")
            guard bookReaderReadID == readID, session.bookContextID == context,
                  bookModelBindingsBookID == bookID, reader.agentRole == "reader" else { return }
            replaceBookModelBinding(reader, bookID: bookID)
        } catch {
            guard bookReaderReadID == readID, session.bookContextID == context else { return }
            session.notices.publish(error)
        }
    }

    private func refreshGlobalReaderBinding() async {
        let readID = UUID()
        globalReaderReadID = readID
        do {
            let reader: AgentBinding = try await session.api.request("/agent-model-bindings/reader")
            guard globalReaderReadID == readID, reader.agentRole == "reader" else { return }
            replaceGlobalModelBinding(reader)
        } catch {
            guard globalReaderReadID == readID else { return }
            session.notices.publish(error)
        }
    }

    private func replaceGlobalModelBinding(_ binding: AgentBinding) {
        if let index = bindings.firstIndex(where: { $0.agentRole == binding.agentRole }) {
            bindings[index] = binding
        } else {
            bindings.append(binding)
        }
    }

    private func applyGlobalModelSave(_ binding: AgentBinding) async {
        guard bindings.first(where: { $0.agentRole == binding.agentRole })
            .map({ $0.contentRevision <= binding.contentRevision }) ?? true else { return }
        globalModelReadID = UUID()
        if binding.agentRole == "reader" { globalReaderReadID = UUID() }
        replaceGlobalModelBinding(binding)
        if binding.agentRole == "writer" {
            async let global: Void = refreshGlobalReaderBinding()
            async let book: Void = refreshBookReaderBinding()
            _ = await (global, book)
        } else if binding.agentRole == "reader" {
            await refreshBookReaderBinding()
        }
    }

    @discardableResult
    func createProfile(name: String, baseURL: String, apiKey: String, model: String) async -> Bool {
        do {
            let payload = LLMProfileCreatePayload(name: name, provider: "openai-compatible", base_url: baseURL, api_key: apiKey, model_name: model)
            let profile: LLMProfile = try await session.api.request("/llm_profiles", method: "POST", body: payload)
            profiles.append(profile)
            return true
        } catch {
            session.notices.publish(error)
            return false
        }
    }

    @discardableResult
    func updateProfile(_ profile: LLMProfile, apiKey: String?) async -> Bool {
        let payload = LLMProfilePatchPayload(profile: profile, apiKey: apiKey)
        let baseProfile = profiles.first(where: { $0.id == profile.id }) ?? profile
        // Do not queue `payload`: it may carry api_key. The conflict record is
        // intentionally author-visible configuration only.
        let conflictPayload = LLMProfileConflictPayload(profile: profile)
        let conflictBase = LLMProfileConflictPayload(profile: baseProfile)
        let includesNewAPIKey = !(apiKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        do {
            let updated: LLMProfile = try await session.api.request("/llm_profiles/\(profile.id)", method: "PATCH", body: payload, ifMatch: profile.contentRevision)
            if let idx = profiles.firstIndex(where: { $0.id == updated.id }) {
                profiles[idx] = updated
            }
            return true
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(
                    kind: .llmProfile, id: profile.id, path: "/llm_profiles/\(profile.id)", method: "PATCH",
                    readPath: "/llm_profiles/\(profile.id)", readStrategy: .direct,
                    baseRevision: profile.contentRevision, payload: conflictPayload, baseSnapshot: conflictBase,
                    // The memory-only key cannot be requeued. Endpoint
                    // changes are the mandatory re-entry case, and treating
                    // any newly supplied key the same avoids silently
                    // dropping a credential update after conflict recovery.
                    requiresSecretReentry: includesNewAPIKey,
                    error: conflict, api: session.api
                )
            }
            session.notices.publish(error)
            return false
        }
    }

    func deleteProfile(_ profile: LLMProfile) async {
        do {
            try await session.api.rawRequest("/llm_profiles/\(profile.id)", method: "DELETE", ifMatch: profile.contentRevision)
            profiles.removeAll { $0.id == profile.id }
            bindings = try await session.api.request("/agent-model-bindings")
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(
                    kind: .llmProfile, id: profile.id, path: "/llm_profiles/\(profile.id)", method: "DELETE",
                    readPath: "/llm_profiles/\(profile.id)", readStrategy: .direct,
                    baseRevision: profile.contentRevision, payload: EmptyMutationPayload(), baseSnapshot: EmptyMutationPayload(),
                    error: conflict, api: session.api
                )
            }
            session.notices.publish(error)
        }
    }

    func testProfile(_ profile: LLMProfile) async {
        do {
            try await session.api.rawRequest("/llm_profiles/\(profile.id)/test", method: "POST")
            session.notices.publish("模型连接测试成功")
        } catch {
            session.notices.publish(error)
        }
    }

    func bind(role: String, profileId: String?) async {
        let payload = AgentBindingProfilePayload(llmProfileId: profileId)
        let current = bindings.first(where: { $0.agentRole == role })
        let revision = current?.contentRevision
        let base = AgentBindingProfilePayload(llmProfileId: current?.llmProfileId)
        do {
            // Binding a profile must not restate thinking/effort/temperature.
            // The server treats an explicitly encoded `null` as "clear this
            // field", so reusing AgentBindingPayload here would wipe settings
            // the caller never intended to touch.
            let binding: AgentBinding = try await session.api.request("/agent-model-bindings/\(role)", method: "PATCH", body: payload, ifMatch: revision)
            await applyGlobalModelSave(binding)
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(
                    kind: .modelBinding, id: role, path: "/agent-model-bindings/\(role)", method: "PATCH",
                    readPath: "/agent-model-bindings/\(role)", readStrategy: .direct,
                    baseRevision: revision ?? 0, payload: payload, baseSnapshot: base, error: conflict, api: session.api
                )
            }
            session.notices.publish(error)
        }
    }

    func qualityPriorityPreset(role: String) -> QualityPriorityPreset {
        let current = bindings.first { $0.agentRole == role }
        let profile = profiles.first { $0.id == current?.llmProfileId }
        return QualityPriorityPreset(
            role: role, profileID: current?.llmProfileId, profileExists: profile != nil,
            capabilities: profile?.capabilities ?? current?.capabilities,
            temperature: current?.temperature
        )
    }

    /// A deliberate global setting action: one complete PATCH, no model call.
    @discardableResult
    func applyQualityPriority(role: String) async -> Bool {
        guard sync.networkActionsAvailable, !qualityPrioritySavingRoles.contains(role),
              let current = bindings.first(where: { $0.agentRole == role }),
              let payload = qualityPriorityPreset(role: role).payload else { return false }
        qualityPrioritySavingRoles.insert(role)
        defer { qualityPrioritySavingRoles.remove(role) }
        let base = AgentBindingPayload(
            llmProfileId: current.llmProfileId, thinkingEnabled: current.thinkingEnabled,
            reasoningEffort: current.reasoningEffort, temperature: current.temperature
        )
        do {
            let binding: AgentBinding = try await session.api.request(
                "/agent-model-bindings/\(role)", method: "PATCH", body: payload,
                ifMatch: current.contentRevision
            )
            await applyGlobalModelSave(binding)
            session.notices.publish("\(role == "writer" ? "写作" : "检查")已启用质量优先推理。")
            return true
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(
                    kind: .modelBinding, id: role, path: "/agent-model-bindings/\(role)", method: "PATCH",
                    readPath: "/agent-model-bindings/\(role)", readStrategy: .direct,
                    baseRevision: current.contentRevision, payload: payload, baseSnapshot: base,
                    error: conflict, api: session.api
                )
            }
            session.notices.publish(error)
            return false
        }
    }

    func configureThinking(role: String, enabled: Bool?, effort: String?) async {
        guard let current = bindings.first(where: { $0.agentRole == role }) else { return }
        let payload = AgentBindingPayload(
            llmProfileId: current.llmProfileId,
            thinkingEnabled: role == "reader" ? true : enabled,
            reasoningEffort: enabled == false ? nil : effort,
            temperature: enabled == true ? nil : current.temperature
        )
        let base = AgentBindingPayload(
            llmProfileId: current.llmProfileId,
            thinkingEnabled: current.thinkingEnabled,
            reasoningEffort: current.reasoningEffort,
            temperature: current.temperature
        )
        do {
            let binding: AgentBinding = try await session.api.request("/agent-model-bindings/\(role)", method: "PATCH", body: payload, ifMatch: current.contentRevision)
            await applyGlobalModelSave(binding)
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(
                    kind: .modelBinding, id: role, path: "/agent-model-bindings/\(role)", method: "PATCH",
                    readPath: "/agent-model-bindings/\(role)", readStrategy: .direct,
                    baseRevision: current.contentRevision, payload: payload, baseSnapshot: base, error: conflict, api: session.api
                )
            }
            session.notices.publish(error)
        }
    }

    func configureTemperature(role: String, temperature: Double?) async {
        guard let current = bindings.first(where: { $0.agentRole == role }) else { return }
        let payload = AgentBindingPayload(
            llmProfileId: current.llmProfileId,
            thinkingEnabled: current.thinkingEnabled,
            reasoningEffort: current.reasoningEffort,
            temperature: temperature
        )
        let base = AgentBindingPayload(
            llmProfileId: current.llmProfileId,
            thinkingEnabled: current.thinkingEnabled,
            reasoningEffort: current.reasoningEffort,
            temperature: current.temperature
        )
        do {
            let binding: AgentBinding = try await session.api.request("/agent-model-bindings/\(role)", method: "PATCH", body: payload, ifMatch: current.contentRevision)
            await applyGlobalModelSave(binding)
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(
                    kind: .modelBinding, id: role, path: "/agent-model-bindings/\(role)", method: "PATCH",
                    readPath: "/agent-model-bindings/\(role)", readStrategy: .direct,
                    baseRevision: current.contentRevision, payload: payload, baseSnapshot: base, error: conflict, api: session.api
                )
            }
            session.notices.publish(error)
        }
    }

    @discardableResult
    func savePersona(_ persona: AgentPersona) async -> Bool {
        guard personas.contains(where: { $0.agentRole == persona.agentRole }) else { return false }
        let payload = AgentPersonaPayload(editable_persona: persona.editablePersona)
        let base = AgentPersonaPayload(editable_persona: personas.first(where: { $0.agentRole == persona.agentRole })?.editablePersona ?? persona.editablePersona)
        do {
            let saved: AgentPersona = try await session.api.request("/agent-personas/\(persona.agentRole)", method: "PATCH", body: payload, ifMatch: persona.contentRevision)
            if let idx = personas.firstIndex(where: { $0.agentRole == saved.agentRole }) {
                personas[idx] = saved
            }
            return true
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(
                    kind: .agentPersona, id: persona.agentRole, path: "/agent-personas/\(persona.agentRole)", method: "PATCH",
                    readPath: "/agent-personas/\(persona.agentRole)", readStrategy: .direct,
                    baseRevision: persona.contentRevision, payload: payload, baseSnapshot: base, error: conflict, api: session.api
                )
            }
            session.notices.publish(error)
            return false
        }
    }

    @discardableResult
    func resetPersona(role: String) async -> Bool {
        guard let revision = personas.first(where: { $0.agentRole == role })?.contentRevision else { return false }
        do {
            let saved: AgentPersona = try await session.api.request("/agent-personas/\(role)/reset", method: "POST", ifMatch: revision)
            if let idx = personas.firstIndex(where: { $0.agentRole == saved.agentRole }) {
                personas[idx] = saved
            }
            return true
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(
                    kind: .agentPersona, id: role, path: "/agent-personas/\(role)/reset", method: "POST",
                    readPath: "/agent-personas/\(role)", readStrategy: .direct,
                    baseRevision: revision, payload: EmptyMutationPayload(), baseSnapshot: EmptyMutationPayload(), error: conflict, api: session.api
                )
            }
            session.notices.publish(error)
            return false
        }
    }
}

private struct LLMProfileCreatePayload: Encodable, Sendable {
    let name: String
    let provider: String
    let base_url: String
    let api_key: String
    let model_name: String
}

private struct LLMProfilePatchPayload: Encodable, Sendable {
    let profile: LLMProfile
    let apiKey: String?

    enum CodingKeys: String, CodingKey {
        case name, provider
        case baseURL = "base_url"
        case apiKey = "api_key"
        case modelName = "model_name"
    }

    init(profile: LLMProfile, apiKey: String?) {
        self.profile = profile
        self.apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true ? nil : apiKey
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(profile.name, forKey: .name)
        try container.encode(profile.provider, forKey: .provider)
        try container.encode(profile.baseURL, forKey: .baseURL)
        try container.encode(profile.modelName, forKey: .modelName)
        if let apiKey {
            try container.encode(apiKey, forKey: .apiKey)
        }
    }
}

/// Deliberately separate from the network PATCH body. Pending mutations and
/// three-way conflict records are persisted, so an API key must never be
/// representable by their profile payload.
private struct LLMProfileConflictPayload: Encodable, Sendable {
    let name: String
    let provider: String
    let base_url: String
    let model_name: String

    init(profile: LLMProfile) {
        name = profile.name
        provider = profile.provider
        base_url = profile.baseURL
        model_name = profile.modelName
    }
}

/// Profile-only binding patch. Encodes exactly one key so the server's
/// `model_fields_set` check leaves thinking, effort and temperature alone.
private struct AgentBindingProfilePayload: Encodable, Sendable {
    let llmProfileId: String?

    enum CodingKeys: String, CodingKey {
        case llmProfileId = "llm_profile_id"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let llmProfileId { try container.encode(llmProfileId, forKey: .llmProfileId) }
        else { try container.encodeNil(forKey: .llmProfileId) }
    }
}

private struct AgentBindingPayload: Encodable, Sendable {
    let llmProfileId: String?
    let thinkingEnabled: Bool?
    let reasoningEffort: String?
    let temperature: Double?

    enum CodingKeys: String, CodingKey {
        case llmProfileId = "llm_profile_id"
        case thinkingEnabled = "thinking_enabled"
        case reasoningEffort = "reasoning_effort"
        case temperature
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(llmProfileId, forKey: .llmProfileId)
        try container.encode(thinkingEnabled, forKey: .thinkingEnabled)
        try container.encode(reasoningEffort, forKey: .reasoningEffort)
        try container.encode(temperature, forKey: .temperature)
    }
}

private struct AgentPersonaPayload: Encodable, Sendable {
    let editable_persona: String
}

extension AgentSettingsStore {
    static let activeRoles = ["reader", "writer", "checker", "inspiration_creator"]

    func saveRoleSettings(bookID: String?, role: String, update: RoleSettingsUpdate) async throws {
        guard Self.activeRoles.contains(role) else { throw APIError.http(400, "角色不可用") }
        let context = session.bookContextID
        let key = "combined:\(bookID ?? "global"):\(role)"
        guard settingOperations[key] == nil else { throw APIError.http(409, "该角色正在保存") }
        settingOperations[key] = UUID()
        defer { settingOperations[key] = nil }
        if let bookID {
            guard session.currentBook?.id == bookID, bookPersonasBookID == bookID,
                  bookModelBindingsBookID == bookID else { throw CancellationError() }
            let result: RoleSettingsResult<BookAgentPersona, BookAgentModelBinding> = try await session.api.request(
                "/books/\(bookID)/agent-settings/\(role)", method: "PUT", body: update)
            guard session.bookContextID == context, session.currentBook?.id == bookID,
                  bookPersonasBookID == bookID, bookModelBindingsBookID == bookID,
                  result.persona.agentRole == role, result.binding.agentRole == role else { throw CancellationError() }
            personaReadID = UUID()
            modelReadID = UUID()
            if role == "reader" { bookReaderReadID = UUID() }
            replaceBookPersona(result.persona, bookID: bookID)
            replaceBookModelBinding(result.binding, bookID: bookID)
            if role == "writer" { await refreshBookReaderBinding() }
        } else {
            let result: RoleSettingsResult<AgentPersona, AgentBinding> = try await session.api.request(
                "/agent-settings/\(role)", method: "PUT", body: update)
            guard result.persona.agentRole == role, result.binding.agentRole == role else { throw CancellationError() }
            globalReadID = UUID()
            isLoading = false
            if let index = personas.firstIndex(where: { $0.agentRole == role }) {
                personas[index] = result.persona
            } else {
                personas.append(result.persona)
            }
            await applyGlobalModelSave(result.binding)
            if let id = session.currentBook?.id, bookPersonasBookID == id {
                _ = await loadBookPersonas(bookID: id)
                _ = await loadBookModelBindings(bookID: id)
            }
        }
        sync.markOnline()
    }
}
