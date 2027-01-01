import SwiftUI

private struct RoleSnapshot: Identifiable {
    let bookID: String?
    let role: String
    let original: RoleSettingsUpdate
    let fallbackPersona: String
    let systemRules: String
    let effective: AgentModelBindingValues
    let writerID: String?
    let model: BookModelSettingsDraft
    let profiles: [LLMProfile]
    var id: String { role }

    @MainActor
    init?(store: AgentSettingsStore, bookID: String?, role: String) {
        self.role = role
        self.bookID = bookID
        profiles = store.profiles
        guard let global = store.bindings.first(where: { $0.agentRole == role }),
              let persona = store.personas.first(where: { $0.agentRole == role }) else { return nil }
        var row: BookAgentModelBinding?
        if let bookID {
            guard store.bookPersonasBookID == bookID, store.bookModelBindingsBookID == bookID,
                  let p = store.bookPersonas.first(where: { $0.agentRole == role }),
                  let b = store.bookModelBindings.first(where: { $0.agentRole == role }) else { return nil }
            original = .init(personaRevision: p.contentRevision ?? 0, bindingRevision: b.contentRevision ?? 0,
                             editablePersona: p.bookPersona, binding: b.bookBinding)
            fallbackPersona = p.globalPersona
            systemRules = p.programProtocol
            effective = b.effectiveBinding ?? b.globalBinding ?? global.values
            writerID = store.bookModelBindings.first { $0.agentRole == "writer" }?.effectiveBinding?.llmProfileId
            row = b
        } else {
            original = .init(personaRevision: persona.contentRevision, bindingRevision: global.contentRevision,
                             editablePersona: persona.editablePersona, binding: global.values)
            fallbackPersona = persona.defaultPersona
            systemRules = persona.programProtocol
            var values = global.values
            values.llmProfileId = global.effectiveLLMProfileId
            effective = values
            writerID = store.bindings.first { $0.agentRole == "writer" }?.effectiveLLMProfileId
        }
        let raw = original.binding ?? row?.globalBinding ?? global.values
        var draft = BookModelSettingsDraft(role: role)
        draft.profileID = raw.llmProfileId ?? ""
        draft.thinking = raw.thinkingEnabled ?? effective.effectiveThinkingEnabled
        draft.effort = raw.reasoningEffort ?? ""
        draft.temperature = raw.temperature
        draft.refreshCapabilities(profiles: profiles, row: row)
        model = draft
    }

    var summary: String {
        let id = effective.llmProfileId
        let name = profiles.first { $0.id == id }?.name ?? (id == nil ? "未绑定" : "模型不可用")
        guard bookID != nil else { return name }
        let source = switch (original.binding != nil, original.editablePersona != nil) {
        case (false, false): "跟随全局"
        case (true, false): "本书模型"
        case (false, true): "本书人格"
        case (true, true): "本书自定"
        }
        return "\(name) · \(source)"
    }

    var reasoning: String {
        guard effective.effectiveThinkingEnabled ?? effective.thinkingEnabled ?? false else { return "关闭" }
        return "开启 · \(effective.effectiveReasoningEffort ?? effective.reasoningEffort ?? "模型默认")"
    }
}

struct V31RoleSettingsView: View {
    @EnvironmentObject private var agents: AgentSettingsStore
    let bookID: String?
    @State private var selection: RoleSnapshot?
    @State private var reading = false

    var body: some View {
        ForEach(AgentSettingsStore.activeRoles, id: \.self) { role in
            let row = RoleSnapshot(store: agents, bookID: bookID, role: role)
            Button { selection = row } label: {
                HStack {
                    Text(role.linoAgentName).fontWeight(.medium)
                    Spacer(minLength: 10)
                    Text(row?.summary ?? (reading ? "正在读取" : "未载入"))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(row == nil || reading)
        }
        .task(id: bookID) { await load() }
        .sheet(item: $selection) { item in
            RoleEditor(snapshot: item)
        }
        if !reading, AgentSettingsStore.activeRoles.contains(where: {
            RoleSnapshot(store: agents, bookID: bookID, role: $0) == nil
        }) {
            Button("重新载入角色设置") { Task { await load() } }
        }
    }

    private func load() async {
        reading = true
        defer { reading = false }
        await agents.load()
        if let bookID, !Task.isCancelled {
            _ = await agents.loadBookPersonas(bookID: bookID)
            _ = await agents.loadBookModelBindings(bookID: bookID)
        }
    }
}

private struct RoleEditor: View {
    @EnvironmentObject private var agents: AgentSettingsStore
    @Environment(\.dismiss) private var dismiss
    let snapshot: RoleSnapshot
    @State private var model: BookModelSettingsDraft
    @State private var persona: String
    @State private var ownModel: Bool
    @State private var ownPersona: Bool
    @State private var busy = false
    @State private var confirmDiscard = false
    @State private var confirmReset = false
    @State private var failure: String?

    init(snapshot: RoleSnapshot) {
        self.snapshot = snapshot
        _model = State(initialValue: snapshot.model)
        _persona = State(initialValue: snapshot.original.editablePersona ?? snapshot.fallbackPersona)
        _ownModel = State(initialValue: snapshot.original.binding != nil)
        _ownPersona = State(initialValue: snapshot.original.editablePersona != nil)
    }

    private var isBook: Bool { snapshot.bookID != nil }
    private var followsWriter: Bool { snapshot.role == "reader" && model.profileID.isEmpty }
    private var usesDefault: Bool { model.profileID.isEmpty && (followsWriter || !isBook) }
    private var dirty: Bool {
        ownModel != (snapshot.original.binding != nil) ||
        ownPersona != (snapshot.original.editablePersona != nil) ||
        (ownModel && model != snapshot.model) ||
        (ownPersona && persona != (snapshot.original.editablePersona ?? snapshot.fallbackPersona))
    }

    private var validation: String? {
        if ownPersona && persona.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写角色人格。" }
        if ownModel && !usesDefault { return model.blockingReason }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("模型") {
                    if isBook { Toggle("使用本书模型设置", isOn: $ownModel) }
                    if ownModel { modelControls }
                    else { Text("跟随全局模型与参数").foregroundStyle(.secondary) }
                    LabeledContent("当前生效", value: snapshot.summary)
                    LabeledContent("当前深度思考", value: snapshot.reasoning)
                }
                Section("人格") {
                    if isBook { Toggle("使用本书人格", isOn: $ownPersona) }
                    if ownPersona {
                        TextEditor(text: $persona)
                            .font(.body).frame(minHeight: 165)
                            .accessibilityLabel("角色人格")
                        Button(isBook ? "填入全局人格" : "填入默认人格") { persona = snapshot.fallbackPersona }
                    } else {
                        Text(snapshot.fallbackPersona).textSelection(.enabled)
                    }
                }
                Section {
                    DisclosureGroup("系统规则 · 只读") {
                        Text(snapshot.systemRules.isEmpty ? "本角色没有附加规则。" : snapshot.systemRules)
                            .font(.callout).textSelection(.enabled)
                    }
                }
                if isBook {
                    Button("整个角色恢复跟随全局") { confirmReset = true }
                        .disabled(!ownModel && !ownPersona)
                }
            }
            .formStyle(.grouped)
            .disabled(busy)
            .safeAreaInset(edge: .bottom) {
                if let message = failure ?? validation {
                    Text(message).font(.callout).foregroundStyle(.red).padding(12)
                        .frame(maxWidth: .infinity).background(.regularMaterial)
                }
            }
            .navigationTitle(snapshot.role.linoAgentName)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { if dirty { confirmDiscard = true } else { dismiss() } }.disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "保存中" : "保存") { save() }.disabled(busy || !dirty || validation != nil)
                }
            }
            .confirmationDialog("放弃本次修改？", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("放弃修改", role: .destructive) { dismiss() }
                Button("继续编辑", role: .cancel) {}
            }
            .confirmationDialog("本书的模型和人格将同时跟随全局。", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("恢复跟随全局") { save(reset: true) }
                Button("取消", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(dirty || busy)
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 580, minHeight: 540, idealHeight: 640)
        #endif
    }

    @ViewBuilder private var modelControls: some View {
        Picker("模型", selection: Binding(get: { model.profileID }, set: { id in
            model.selectProfile(id, profiles: snapshot.profiles, row: nil)
        })) {
            if snapshot.role == "reader" { Text("自动跟随 Writer").tag("") }
            else if !isBook { Text("未绑定").tag("") }
            else if model.profileID.isEmpty { Text("请选择模型").tag("") }
            ForEach(snapshot.profiles) { Text($0.name).tag($0.id) }
        }
        if followsWriter {
            let name = snapshot.profiles.first { $0.id == snapshot.writerID }?.name ?? "尚未绑定"
            Text("跟随 Writer（\(name)），开启深度思考，默认使用支持的最高档。").foregroundStyle(.secondary)
        } else if !model.profileID.isEmpty {
            if model.thinkingAdjustable {
                Toggle("深度思考", isOn: Binding(get: { model.thinkingEnabled }, set: { model.thinking = $0 }))
            }
            if let note = model.thinkingExplanation { Text(note).foregroundStyle(.secondary) }
            if model.effortAdjustable {
                Picker("思考强度", selection: $model.effort) {
                    Text(snapshot.role == "reader" ? "自动 · 最高档" : "自动").tag("")
                    ForEach(model.effortLevels, id: \.self) { Text($0).tag($0) }
                }
            }
            if model.temperatureAdjustable {
                Toggle("自定温度", isOn: Binding(get: { model.temperature != nil },
                    set: { model.temperature = $0 ? snapshot.effective.effectiveTemperature ?? 0.7 : nil }))
                if let temperature = Binding($model.temperature) {
                    HStack {
                        Slider(value: temperature, in: 0...2, step: 0.05)
                        Text(temperature.wrappedValue, format: .number.precision(.fractionLength(2))).monospacedDigit()
                    }
                }
            } else if let note = model.temperatureExplanation {
                Text(note).foregroundStyle(.secondary)
            }
            if QualityPriorityPreset.supports(role: snapshot.role) {
                Button("应用质量优先预设") { _ = model.applyQualityPriority() }
                    .disabled(model.qualityPriority.unavailableReason != nil)
                Text(QualityPriorityPreset.explanation).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func save(reset: Bool = false) {
        guard !busy else { return }
        var update = snapshot.original
        update.editablePersona = ownPersona && !reset ? persona : nil
        if !ownModel || reset {
            update.binding = nil
        } else if model != snapshot.model || update.binding == nil {
            if usesDefault {
                update.binding = AgentModelBindingValues(llmProfileId: nil, thinkingEnabled: followsWriter ? true : nil)
            } else {
                guard let values = model.payload else { return }
                update.binding = values
            }
        }
        busy = true
        failure = nil
        Task {
            defer { busy = false }
            do {
                try await agents.saveRoleSettings(bookID: snapshot.bookID, role: snapshot.role, update: update)
                dismiss()
            } catch APIError.writeConflict {
                failure = "另一台设备已修改该角色。本次修改仍在这里，请先复制需要保留的内容，再关闭并重新载入设置。"
            } catch is CancellationError {
                failure = "当前书籍或角色已改变，请重新打开设置核实保存结果。"
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
