import Foundation

struct LLMProfile: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var provider: String
    var baseURL: String
    var modelName: String
    var contentRevision: Int = 0
    var capabilities: ModelCapabilities?

    enum CodingKeys: String, CodingKey {
        case id, name, provider, capabilities
        case baseURL = "base_url"
        case modelName = "model_name"
        case contentRevision = "content_revision"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        capabilities = try container.decodeIfPresent(ModelCapabilities.self, forKey: .capabilities)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        provider = try container.decodeIfPresent(String.self, forKey: .provider) ?? "openai_compatible"
        baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        modelName = try container.decodeIfPresent(String.self, forKey: .modelName) ?? ""
        contentRevision = try container.decodeIfPresent(Int.self, forKey: .contentRevision) ?? 0
    }
}

struct AgentPersona: Codable, Identifiable, Hashable, Sendable {
    var id: String { agentRole }
    var agentRole: String
    var systemPrompt: String
    var editablePersona: String
    var defaultPersona: String
    var programProtocol: String
    var contentRevision: Int = 0

    enum CodingKeys: String, CodingKey {
        case agentRole = "agent_role"
        case systemPrompt = "system_prompt"
        case editablePersona = "editable_persona"
        case defaultPersona = "default_persona"
        case programProtocol = "program_protocol"
        case contentRevision = "content_revision"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agentRole = try container.decode(String.self, forKey: .agentRole)
        systemPrompt = try container.decodeIfPresent(String.self, forKey: .systemPrompt) ?? ""
        editablePersona = try container.decodeIfPresent(String.self, forKey: .editablePersona) ?? systemPrompt
        defaultPersona = try container.decodeIfPresent(String.self, forKey: .defaultPersona) ?? editablePersona
        programProtocol = try container.decodeIfPresent(String.self, forKey: .programProtocol) ?? ""
        contentRevision = try container.decodeIfPresent(Int.self, forKey: .contentRevision) ?? 0
    }
}

/// The resolved book-level persona exposes the source so the UI never calls a
/// book override a "default" when it really follows a user-edited global one.
struct BookAgentPersona: Codable, Identifiable, Hashable, Sendable {
    var id: String { agentRole }
    var agentRole: String
    var source: String
    var bookPersona: String?
    var globalPersona: String
    var defaultPersona: String
    var effectivePersona: String
    var programProtocol: String
    var contentRevision: Int?

    enum CodingKeys: String, CodingKey {
        case source
        case agentRole = "agent_role"
        case bookPersona = "book_persona"
        case globalPersona = "global_persona"
        case defaultPersona = "default_persona"
        case effectivePersona = "effective_persona"
        case programProtocol = "program_protocol"
        case contentRevision = "content_revision"
    }
}

struct BookAgentPersonaPayload: Encodable, Sendable {
    let editable_persona: String
}

struct AgentBinding: Codable, Identifiable, Hashable, Sendable {
    var id: String { agentRole }
    var agentRole: String
    var llmProfileId: String?
    var effectiveLLMProfileId: String?
    var thinkingEnabled: Bool?
    var reasoningEffort: String?
    var temperature: Double?
    var effectiveThinkingEnabled: Bool?
    var effectiveReasoningEffort: String?
    var effectiveTemperature: Double?
    var temperatureAdjustable: Bool
    var capabilities: ModelCapabilities
    var contentRevision: Int

    enum CodingKeys: String, CodingKey {
        case agentRole = "agent_role"
        case llmProfileId = "llm_profile_id"
        case effectiveLLMProfileId = "effective_llm_profile_id"
        case thinkingEnabled = "thinking_enabled"
        case reasoningEffort = "reasoning_effort"
        case temperature
        case effectiveThinkingEnabled = "effective_thinking_enabled"
        case effectiveReasoningEffort = "effective_reasoning_effort"
        case effectiveTemperature = "effective_temperature"
        case temperatureAdjustable = "temperature_adjustable"
        case capabilities
        case contentRevision = "content_revision"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agentRole = try container.decode(String.self, forKey: .agentRole)
        llmProfileId = try container.decodeIfPresent(String.self, forKey: .llmProfileId)
        effectiveLLMProfileId = container.contains(.effectiveLLMProfileId)
            ? try container.decodeIfPresent(String.self, forKey: .effectiveLLMProfileId)
            : llmProfileId
        thinkingEnabled = try container.decodeIfPresent(Bool.self, forKey: .thinkingEnabled)
        reasoningEffort = try container.decodeIfPresent(String.self, forKey: .reasoningEffort)
        temperature = try container.decodeIfPresent(Double.self, forKey: .temperature)
        effectiveThinkingEnabled = try container.decodeIfPresent(Bool.self, forKey: .effectiveThinkingEnabled)
        effectiveReasoningEffort = try container.decodeIfPresent(String.self, forKey: .effectiveReasoningEffort)
        effectiveTemperature = try container.decodeIfPresent(Double.self, forKey: .effectiveTemperature)
        temperatureAdjustable = try container.decodeIfPresent(Bool.self, forKey: .temperatureAdjustable) ?? false
        capabilities = try container.decodeIfPresent(ModelCapabilities.self, forKey: .capabilities) ?? .unsupported
        contentRevision = try container.decodeIfPresent(Int.self, forKey: .contentRevision) ?? 0
    }
}

/// A complete model binding. Book overrides are all-or-nothing so the author
/// can always explain the effective result as either “follow global” or “this
/// book’s full override”, never a surprising mixture of two rows.
struct AgentModelBindingValues: Codable, Hashable, Sendable {
    var llmProfileId: String?
    var thinkingEnabled: Bool?
    var reasoningEffort: String?
    var temperature: Double?
    var effectiveThinkingEnabled: Bool?
    var effectiveReasoningEffort: String?
    var effectiveTemperature: Double?
    var contentRevision: Int?

    enum CodingKeys: String, CodingKey {
        case llmProfileId = "llm_profile_id"
        case thinkingEnabled = "thinking_enabled"
        case reasoningEffort = "reasoning_effort"
        case temperature
        case effectiveThinkingEnabled = "effective_thinking_enabled"
        case effectiveReasoningEffort = "effective_reasoning_effort"
        case effectiveTemperature = "effective_temperature"
        case contentRevision = "content_revision"
    }

    /// The response additionally contains effective values and a revision.
    /// A book override is a request body too, so never echo those read-only
    /// response fields back to the server.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(llmProfileId, forKey: .llmProfileId)
        try container.encode(thinkingEnabled, forKey: .thinkingEnabled)
        try container.encode(reasoningEffort, forKey: .reasoningEffort)
        try container.encode(temperature, forKey: .temperature)
    }
}

struct BookAgentModelBinding: Codable, Identifiable, Hashable, Sendable {
    var id: String { agentRole }
    var agentRole: String
    var source: String
    var bookBinding: AgentModelBindingValues?
    var globalBinding: AgentModelBindingValues?
    var effectiveBinding: AgentModelBindingValues?
    var capabilities: ModelCapabilities
    var contentRevision: Int?

    enum CodingKeys: String, CodingKey {
        case source, capabilities
        case agentRole = "agent_role"
        case bookBinding = "book_binding"
        case globalBinding = "global_binding"
        case effectiveBinding = "effective_binding"
        case contentRevision = "content_revision"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agentRole = try container.decode(String.self, forKey: .agentRole)
        source = try container.decodeIfPresent(String.self, forKey: .source) ?? "global"
        bookBinding = try container.decodeIfPresent(AgentModelBindingValues.self, forKey: .bookBinding)
        globalBinding = try container.decodeIfPresent(AgentModelBindingValues.self, forKey: .globalBinding)
        effectiveBinding = try container.decodeIfPresent(AgentModelBindingValues.self, forKey: .effectiveBinding)
        capabilities = try container.decodeIfPresent(ModelCapabilities.self, forKey: .capabilities) ?? .unsupported
        contentRevision = try container.decodeIfPresent(Int.self, forKey: .contentRevision)
    }
}

/// Shared by both book settings screens. Capability rules come from the
/// selected profile, never from the previously saved model after a switch.
struct BookModelSettingsDraft: Equatable {
    var profileID = ""
    var thinking: Bool?
    var effort = ""
    var temperature: Double?
    private(set) var role: String
    private(set) var capabilities: ModelCapabilities?
    private(set) var profileExists = false

    init(role: String, row: BookAgentModelBinding? = nil, profiles: [LLMProfile] = []) {
        self.role = role
        let values = row?.bookBinding ?? row?.effectiveBinding
        profileID = values?.llmProfileId ?? ""
        thinking = values?.thinkingEnabled ?? values?.effectiveThinkingEnabled
        effort = values?.reasoningEffort ?? values?.effectiveReasoningEffort ?? ""
        temperature = values?.temperature
        refreshCapabilities(profiles: profiles, row: row)
    }

    var bounded: Bool { role == "extractor" || role == "inspiration_creator" }
    var thinkingEnabled: Bool {
        guard !bounded, let capabilities else { return false }
        if role == "reader" { return capabilities.thinkingRequired || capabilities.thinkingToggleSupported }
        return capabilities.thinkingRequired || (capabilities.thinkingToggleSupported && (thinking ?? true))
    }
    var thinkingAdjustable: Bool { role != "reader" && !bounded && capabilities?.thinkingToggleSupported == true }
    var effortLevels: [String] { bounded ? [] : capabilities?.reasoningEffortLevels ?? [] }
    var effortAdjustable: Bool { thinkingEnabled && !effortLevels.isEmpty }
    var temperatureAdjustable: Bool {
        guard profileExists, let capabilities else { return false }
        return !thinkingEnabled || capabilities.temperatureEffectiveWhenThinking
    }
    var blockingReason: String? {
        if !profileExists { return "请选择一个可用模型。" }
        if capabilities == nil { return "模型能力资料未载入，请重新加载；若仍不可用，请先更新后端。" }
        if bounded && capabilities?.thinkingCanDisable != true { return "这个角色需要支持关闭深度思考的模型，请更换模型。" }
        if role == "reader" && !thinkingEnabled { return "Reader 需要支持深度思考的模型，请更换模型。" }
        return nil
    }
    var thinkingExplanation: String? {
        if bounded { return "这个角色的深度思考由服务端固定关闭。" }
        if role == "reader", thinkingEnabled { return "Reader 使用深度思考，默认选择模型支持的最高档。" }
        if capabilities?.thinkingRequired == true { return "这个模型始终开启深度思考，可调整支持的思考强度。" }
        if capabilities != nil && !thinkingAdjustable { return "这个模型未声明可调的深度思考选项。" }
        return nil
    }
    var temperatureExplanation: String? {
        guard capabilities != nil, !temperatureAdjustable else { return nil }
        return capabilities?.thinkingRequired == true
            ? "这个模型不支持调整温度。"
            : "开启深度思考时温度不生效；关闭后可调整。"
    }

    var qualityPriority: QualityPriorityPreset {
        QualityPriorityPreset(role: role, profileID: profileID, profileExists: profileExists,
                              capabilities: capabilities, temperature: temperature)
    }

    @discardableResult
    mutating func applyQualityPriority() -> Bool {
        guard let values = qualityPriority.payload else { return false }
        thinking = values.thinkingEnabled
        effort = values.reasoningEffort ?? ""
        temperature = values.temperature
        return true
    }

    mutating func selectProfile(_ id: String, profiles: [LLMProfile], row: BookAgentModelBinding?) {
        guard profileID != id else { return }
        profileID = id
        thinking = nil
        effort = ""
        temperature = nil
        refreshCapabilities(profiles: profiles, row: row)
    }

    mutating func refreshCapabilities(profiles: [LLMProfile], row: BookAgentModelBinding?) {
        let profile = profiles.first { $0.id == profileID }
        profileExists = profile != nil
        capabilities = profile?.capabilities
        // Old servers can still describe an already-bound profile accurately.
        if capabilities == nil, !profileID.isEmpty, row?.effectiveBinding?.llmProfileId == profileID {
            capabilities = row?.capabilities
        }
    }

    var payload: AgentModelBindingValues? {
        guard blockingReason == nil, let capabilities else { return nil }
        return AgentModelBindingValues(
            llmProfileId: profileID,
            thinkingEnabled: bounded ? false : (capabilities.thinkingToggleSupported ? thinkingEnabled : nil),
            reasoningEffort: effortAdjustable && effortLevels.contains(effort) ? effort : nil,
            temperature: temperatureAdjustable ? temperature : nil,
            effectiveThinkingEnabled: nil, effectiveReasoningEffort: nil,
            effectiveTemperature: nil, contentRevision: nil
        )
    }
}

/// One pure capability-based choice for both platforms and both setting scopes.
/// Constructing a preset never mutates saved settings or changes the model.
struct QualityPriorityPreset {
    static let explanation = "启用当前模型的推理，可能更慢；文学效果由作者判断。"
    let role: String
    let profileID: String?
    let profileExists: Bool
    let capabilities: ModelCapabilities?
    let temperature: Double?

    static func supports(role: String) -> Bool { role == "writer" || role == "checker" }

    var unavailableReason: String? {
        guard Self.supports(role: role) else { return "此角色不提供质量优先预设。" }
        guard profileExists, let profileID, !profileID.isEmpty else { return "请先选择一个可用模型。" }
        guard let capabilities else { return "模型能力尚未载入，请重新加载设置。" }
        guard capabilities.thinkingToggleSupported || capabilities.thinkingRequired else {
            return "当前模型未声明支持推理，无法应用此预设。"
        }
        return nil
    }

    var preview: String {
        if let unavailableReason { return unavailableReason }
        return capabilities?.reasoningEffortLevels.contains("high") == true
            ? "将开启推理 · 强度高" : "将开启推理 · 模型默认强度"
    }

    var payload: AgentModelBindingValues? {
        guard unavailableReason == nil, let capabilities else { return nil }
        return AgentModelBindingValues(
            llmProfileId: profileID,
            thinkingEnabled: capabilities.thinkingToggleSupported ? true : nil,
            reasoningEffort: capabilities.reasoningEffortLevels.contains("high") ? "high" : nil,
            temperature: capabilities.temperatureEffectiveWhenThinking ? temperature : nil,
            effectiveThinkingEnabled: nil, effectiveReasoningEffort: nil,
            effectiveTemperature: nil, contentRevision: nil
        )
    }
}

extension AgentBinding {
    var reasoningStateLabel: String {
        let enabled = effectiveThinkingEnabled ?? thinkingEnabled ?? capabilities.thinkingRequired
        guard enabled else { return "当前推理：关闭" }
        let effort = effectiveReasoningEffort ?? reasoningEffort
        let label = effort == "high" ? "高" : (effort ?? "模型默认")
        return "当前推理：开启 · \(label)"
    }
}

struct ModelCapabilities: Codable, Hashable, Sendable {
    var thinkingToggleSupported: Bool
    var thinkingCanDisable: Bool
    var thinkingRequired: Bool
    var reasoningEffortLevels: [String]
    var temperatureEffectiveWhenThinking: Bool

    static let unsupported = ModelCapabilities(
        thinkingToggleSupported: false,
        thinkingCanDisable: false,
        thinkingRequired: false,
        reasoningEffortLevels: [],
        temperatureEffectiveWhenThinking: true
    )

    enum CodingKeys: String, CodingKey {
        case thinkingToggleSupported = "thinking_toggle_supported"
        case thinkingCanDisable = "thinking_can_disable"
        case thinkingRequired = "thinking_required"
        case reasoningEffortLevels = "reasoning_effort_levels"
        case temperatureEffectiveWhenThinking = "temperature_effective_when_thinking"
    }

    init(
        thinkingToggleSupported: Bool,
        thinkingCanDisable: Bool,
        thinkingRequired: Bool,
        reasoningEffortLevels: [String],
        temperatureEffectiveWhenThinking: Bool
    ) {
        self.thinkingToggleSupported = thinkingToggleSupported
        self.thinkingCanDisable = thinkingCanDisable
        self.thinkingRequired = thinkingRequired
        self.reasoningEffortLevels = reasoningEffortLevels
        self.temperatureEffectiveWhenThinking = temperatureEffectiveWhenThinking
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        thinkingToggleSupported = try container.decodeIfPresent(Bool.self, forKey: .thinkingToggleSupported) ?? false
        thinkingCanDisable = try container.decodeIfPresent(Bool.self, forKey: .thinkingCanDisable) ?? false
        thinkingRequired = try container.decodeIfPresent(Bool.self, forKey: .thinkingRequired) ?? false
        reasoningEffortLevels = try container.decodeIfPresent([String].self, forKey: .reasoningEffortLevels) ?? []
        temperatureEffectiveWhenThinking = try container.decodeIfPresent(Bool.self, forKey: .temperatureEffectiveWhenThinking) ?? true
    }
}

enum BookPersonaResponsePolicy {
    static func accepts(responseBookID: String, activeBookID: String?, targetBookID: String?) -> Bool {
        responseBookID == activeBookID && responseBookID == targetBookID
    }
}

/// The two revisions belong to the snapshot opened by the author. A reload
/// elsewhere must never substitute a newer revision under their pending edits.
struct RoleSettingsUpdate: Encodable, Equatable, Sendable {
    let personaRevision: Int
    let bindingRevision: Int
    var editablePersona: String?
    var binding: AgentModelBindingValues?

    enum CodingKeys: String, CodingKey {
        case personaRevision = "persona_revision", bindingRevision = "binding_revision"
        case editablePersona = "editable_persona", binding
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(personaRevision, forKey: .personaRevision)
        try c.encode(bindingRevision, forKey: .bindingRevision)
        // Explicit null means inherit, omission is a malformed partial save.
        try c.encode(editablePersona, forKey: .editablePersona)
        try c.encode(binding, forKey: .binding)
    }
}

struct RoleSettingsResult<P: Decodable & Sendable, B: Decodable & Sendable>: Decodable, Sendable {
    let persona: P
    let binding: B
}

extension AgentBinding {
    var values: AgentModelBindingValues {
        .init(llmProfileId: llmProfileId, thinkingEnabled: thinkingEnabled,
              reasoningEffort: reasoningEffort, temperature: temperature,
              effectiveThinkingEnabled: effectiveThinkingEnabled,
              effectiveReasoningEffort: effectiveReasoningEffort,
              effectiveTemperature: effectiveTemperature, contentRevision: contentRevision)
    }
}
