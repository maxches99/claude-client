import SwiftUI
import ClaudeRemoteCore

struct NewSessionView: View {
    /// When set (e.g. the "+" on a project group), preselects that project's path.
    var initialCwd: String? = nil
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// Selected project path, `customTag` for a typed path, or "" until the project list arrives.
    @State private var cwd = ""
    @State private var customPath = ""
    private static let customTag = "custom"
    private var isCustom: Bool { cwd == Self.customTag }
    @State private var agent: AgentKind = .claude
    @State private var modelId = "claude-opus-5-5"
    /// Empty = the CLI's own default for the model.
    @State private var claudeEffort = ""
    @State private var mode: PermissionMode = .manual
    /// Remembered: whoever wants a browser once usually wants it again.
    @AppStorage("ccremote.newSession.browser") private var browser: SessionBrowser = .none
    // Codex knobs
    @State private var codexModelId = ""
    @State private var codexEffort = ""
    @State private var approvalPolicy: CodexApprovalPolicy = .onRequest
    @State private var sandbox: CodexSandboxMode = .workspaceWrite

    static let models: [(id: String, label: String)] = [
        // Longest id first: labels are matched by prefix, and "claude-opus-5" is a prefix of "claude-opus-5-5".
        // The first entry is also the default a duel side starts on.
        ("claude-opus-5-5", "Opus 5.5"),
        ("claude-fable-5-1", "Fable 5.1"),
        ("claude-opus-5", "Opus 5"),
        ("claude-sonnet-5-5", "Sonnet 5.5"),
        ("claude-sonnet-5", "Sonnet 5"),
        ("claude-haiku-4-5", "Haiku 4.5"),
    ]

    private var codexModel: ModelOption? { model.codexModels.first { $0.id == codexModelId } }

    var body: some View {
        NavigationStack {
            Form {
                if model.hasBothAgents {
                    Section {
                        Picker("Agent", selection: $agent) {
                            ForEach([AgentKind.claude, .codex], id: \.self) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                }
                Section("Project") {
                    Picker("Recent", selection: $cwd) {
                        Text("Custom path…").tag(Self.customTag)
                        ForEach(model.projects) { p in
                            HStack {
                                Text("\(p.name)  (\(ToolSummary.shortPath(p.path)))")
                                if agent == .codex, p.inCodexApp == true {
                                    Spacer()
                                    Image(systemName: "macwindow").foregroundStyle(CDS.agentCodex)
                                        .accessibilityLabel("In the Codex app")
                                }
                            }
                            .tag(p.path)
                        }
                    }
                    .longListPickerStyle()
                    if isCustom {
                        TextField("/Users/you/project", text: $customPath)
                            .noAutocapitalization().autocorrectionDisabled()
                    }
                    if let desktopHint {
                        Text(desktopHint).font(.footnote).foregroundStyle(CDS.textSecondary)
                    }
                }
                if agent == .codex { codexSections } else { claudeSections }
            }
            .scrollContentBackground(.hidden)
            .background(CDS.surface0)
            .navigationTitle("New session")
            .inlineNavigationTitle()
            .navigationBarBackground(CDS.surface0)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") {
                        let path = isCustom ? customPath.trimmingCharacters(in: .whitespaces) : cwd
                        model.rememberAgent(agent)
                        model.create(options(cwd: path))
                        dismiss()
                    }
                    .disabled(cwd.isEmpty || (isCustom && customPath.trimmingCharacters(in: .whitespaces).isEmpty))
                }
            }
            .onAppear {
                // Default to the most recent project once; "Custom path…" must survive coming back from the picker.
                agent = model.defaultAgent
                if cwd.isEmpty, let initialCwd, !initialCwd.isEmpty { cwd = initialCwd }
                if cwd.isEmpty, let first = model.projects.first { cwd = first.path }
                if model.projects.isEmpty { model.refresh() }
                if model.hasCodex, model.codexModels.isEmpty { model.requestCodexModels() }
                pickCodexDefaults(model.codexModels)
            }
            .onChange(of: model.projects) { _, projects in
                if cwd.isEmpty, let first = projects.first { cwd = first.path }
            }
            .onChange(of: model.codexModels) { _, models in pickCodexDefaults(models) }
            .onChange(of: codexModelId) { _, _ in
                // Efforts differ per model; keep the choice if the new model has it, else its default.
                if let m = codexModel, !m.efforts.contains(codexEffort) { codexEffort = m.defaultEffort ?? m.efforts.first ?? "" }
            }
        }
    }

    /// Whether the session will also be visible in the agent's own app on the Mac.
    private var desktopHint: String? {
        let mirrors = model.host?.mirrorsToDesktopApps == true
        switch agent {
        case .claude:
            return mirrors ? "Also shows up in Claude Desktop on the Mac the next time Desktop is opened." : nil
        case .codex:
            // Hosts that don't report Codex projects leave every flag nil — say nothing then.
            guard model.projects.contains(where: { $0.inCodexApp != nil }) else { return nil }
            if isCustom || model.projects.first(where: { $0.path == cwd })?.inCodexApp != true {
                return mirrors
                    ? "Not a project in the Codex app yet — the Mac adds it (as soon as the Codex app is closed)."
                    : "Not a project in the Codex app — the thread won't appear in its sidebar. Folders marked with the Mac icon are."
            }
            return "Shows up in the Codex app on the Mac under this project."
        case .zcode:
            return nil
        }
    }

    private func options(cwd: String) -> NewSessionOptions {
        switch agent {
        case .claude:
            let offered = model.host?.browsers ?? []
            return NewSessionOptions(cwd: cwd, model: modelId, permissionMode: mode.rawValue, effort: claudeEffort.isEmpty ? nil : claudeEffort,
                                     browser: offered.contains(browser) && browser != .none ? browser : nil)
        case .codex:
            return NewSessionOptions(cwd: cwd, model: codexModelId.isEmpty ? nil : codexModelId, permissionMode: approvalPolicy.rawValue,
                                     effort: codexEffort.isEmpty ? nil : codexEffort, agent: .codex, sandbox: sandbox.rawValue)
        case .zcode:
            return NewSessionOptions(cwd: cwd, agent: .zcode)
        }
    }

    private func pickCodexDefaults(_ models: [ModelOption]) {
        guard codexModelId.isEmpty, let m = models.first(where: { $0.isDefault }) ?? models.first else { return }
        codexModelId = m.id
        codexEffort = m.defaultEffort ?? m.efforts.first ?? ""
    }

    // MARK: Claude

    @ViewBuilder
    private var claudeSections: some View {
        Section("Model") {
            Picker("Model", selection: $modelId) {
                ForEach(NewSessionView.models, id: \.id) { m in Text(m.label).tag(m.id) }
            }
            .pickerStyle(.segmented)
            let efforts = ClaudeEffort.levels(model: modelId)
            if !efforts.isEmpty {
                Picker("Effort", selection: $claudeEffort) {
                    Text("Default").tag("")
                    ForEach(efforts, id: \.self) { Text($0.capitalized).tag($0) }
                }
            }
        }
        .onChange(of: modelId) { _, id in
            if !ClaudeEffort.levels(model: id).contains(claudeEffort) { claudeEffort = "" }
        }
        Section("Permissions") {
            Picker("Mode", selection: $mode) {
                ForEach(PermissionMode.allCases, id: \.self) { m in Text(m.label).tag(m) }
            }
            Text(modeHint).font(.footnote).foregroundStyle(CDS.textSecondary)
        }
        if let offered = model.host?.browsers, offered.count > 1 {
            Section("Browser") {
                Picker("Browser", selection: $browser) {
                    ForEach(offered, id: \.self) { Text($0.label).tag($0) }
                }
                Text(browserHint).font(.footnote).foregroundStyle(CDS.textSecondary)
            }
        }
    }

    private var browserHint: String {
        switch browser {
        case .none: return "Claude Desktop's built-in browser stays in the app; a session started here has none unless you pick one."
        case .chrome: return "Works in Chrome on the Mac through the Claude extension — signed in as you there. Chrome must be running with the extension on."
        case .playwright: return "A headless browser of its own on the Mac. Its screenshots come back into the chat. The first start downloads it."
        }
    }

    private var modeHint: String {
        switch mode {
        case .manual: return "Every tool that needs permission shows up here for approval."
        case .acceptEdits: return "File edits run without asking; commands still ask."
        case .plan: return "Read-only exploration and planning."
        case .auto: return "A classifier approves routine actions; the rest come to you."
        case .dontAsk: return "Anything that would prompt is denied automatically."
        case .bypassPermissions: return "No prompts at all. Only for sandboxes."
        }
    }

    // MARK: Codex

    @ViewBuilder
    private var codexSections: some View {
        Section("Model") {
            if model.codexModels.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Asking the Mac for models…").font(.footnote).foregroundStyle(CDS.textSecondary)
                }
            } else {
                Picker("Model", selection: $codexModelId) {
                    ForEach(model.codexModels) { m in Text(m.label).tag(m.id) }
                }
                if let m = codexModel, !m.efforts.isEmpty {
                    Picker("Reasoning", selection: $codexEffort) {
                        ForEach(m.efforts, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                }
                if let description = codexModel?.description, !description.isEmpty {
                    Text(description).font(.footnote).foregroundStyle(CDS.textSecondary)
                }
            }
        }
        Section("Approvals") {
            Picker("Ask", selection: $approvalPolicy) {
                ForEach(CodexApprovalPolicy.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Text(approvalPolicy.hint).font(.footnote).foregroundStyle(CDS.textSecondary)
        }
        Section("Sandbox") {
            Picker("Access", selection: $sandbox) {
                ForEach(CodexSandboxMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Text(sandbox.hint).font(.footnote).foregroundStyle(CDS.textSecondary)
        }
    }
}

extension CodexSandboxMode {
    var hint: String {
        switch self {
        case .workspaceWrite: return "Commands may write inside the project; anything else asks."
        case .readOnly: return "Commands can only read. Writes ask first."
        case .dangerFullAccess: return "No sandbox at all. Only for throwaway machines."
        }
    }

    var symbol: String {
        switch self {
        case .workspaceWrite: return "folder"
        case .readOnly: return "eye"
        case .dangerFullAccess: return "shield.slash"
        }
    }
}

extension CodexApprovalPolicy {
    var shortLabel: String {
        switch self {
        case .onRequest: return "On request"
        case .untrusted: return "Untrusted"
        case .never: return "Never ask"
        }
    }

    var symbol: String {
        switch self {
        case .onRequest: return "hand.raised"
        case .untrusted: return "exclamationmark.shield"
        case .never: return "bell.slash"
        }
    }
}

/// Choose the agent and model before opening a tool-less chat.
struct NewChatView: View {
    var initialAgent: AgentKind? = nil
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var agent: AgentKind = .claude
    @State private var codexModel = ""
    @State private var codexEffort = ""
    @State private var claudeModel = ""

    private var selectedCodexModel: ModelOption? { model.codexModels.first { $0.id == codexModel } }

    var body: some View {
        NavigationStack {
            Form {
                Section("Agent") {
                    if model.hasBothAgents {
                        Picker("Agent", selection: $agent) {
                            Text("Claude").tag(AgentKind.claude)
                            Text("Codex").tag(AgentKind.codex)
                        }
                        .pickerStyle(.segmented)
                    } else {
                        LabeledContent("Agent", value: agent.label)
                    }
                    if !model.hasCodex {
                        Text("Codex is not available on this host.").font(.footnote).foregroundStyle(CDS.textSecondary)
                    }
                }
                Section("Model") {
                    if agent == .codex {
                        Picker("Model", selection: $codexModel) {
                            Text("Codex default").tag("")
                            ForEach(model.codexModels) { option in Text(option.label).tag(option.id) }
                        }
                        if model.codexModels.isEmpty {
                            Button("Load Codex models") { model.requestCodexModels() }
                            Text("You can start with the Codex default while models load.")
                                .font(.footnote).foregroundStyle(CDS.textSecondary)
                        }
                        if let option = selectedCodexModel, !option.efforts.isEmpty {
                            Picker("Reasoning", selection: $codexEffort) {
                                Text("Default").tag("")
                                ForEach(option.efforts, id: \.self) { Text($0.capitalized).tag($0) }
                            }
                        }
                    } else {
                        Picker("Model", selection: $claudeModel) {
                            Text("Claude default").tag("")
                            ForEach(NewSessionView.models, id: \.id) { option in Text(option.label).tag(option.id) }
                        }
                    }
                }
                Section {
                    Text("A quick chat has no project or tools.").font(.footnote).foregroundStyle(CDS.textSecondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(CDS.surface0)
            .navigationTitle("New chat")
            .inlineNavigationTitle()
            .navigationBarBackground(CDS.surface0)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") {
                        model.rememberAgent(agent)
                        let selected = agent == .codex ? codexModel : claudeModel
                        model.create(.chat(agent: agent, model: selected.isEmpty ? nil : selected,
                                           effort: agent == .codex && !codexEffort.isEmpty ? codexEffort : nil))
                        dismiss()
                    }
                    .disabled(!model.isConnected || (agent == .codex && !model.hasCodex) || (agent == .claude && !model.hasClaude))
                }
            }
            .onAppear {
                agent = model.resolvedAgent(initialAgent ?? model.defaultAgent)
                if model.hasCodex && model.codexModels.isEmpty { model.requestCodexModels() }
            }
            .onChange(of: codexModel) { _, _ in
                if let option = selectedCodexModel, !option.efforts.contains(codexEffort) { codexEffort = "" }
            }
        }
    }
}
