import AppKit
import SwiftUI

struct SettingsView: View {
    @AppStorage("settings.selectedTab") private var tab = "models"

    var body: some View {
        TabView(selection: $tab) {
            ModelSettingsView().tabItem { Label("模型", systemImage: "cpu") }.tag("models")
            GeneralSettingsView().tabItem { Label("通用", systemImage: "gearshape") }.tag("general")
            SandboxSettingsView().tabItem { Label("权限与沙箱（全局）", systemImage: "lock.shield") }.tag("sandbox")
            MCPSettingsView().tabItem { Label("MCP", systemImage: "puzzlepiece.extension") }.tag("mcp")
            HooksSettingsView().tabItem { Label("钩子", systemImage: "link") }.tag("hooks")
            ACPSettingsView().tabItem { Label("外部智能体", systemImage: "arrow.triangle.branch") }.tag("acp")
        }
        .padding(16)
    }
}

struct ModelSettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var selection: UUID?

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                List(selection: $selection) {
                    ForEach(model.config.profiles) { p in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(p.name)
                                Text(p.kind.shortDisplayName).font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if p.id == model.config.selectedProfileID { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }.tag(p.id)
                    }
                }
                HStack {
                    Menu {
                        ForEach(ProviderProfile.presets, id: \.name) { preset in
                            Button(preset.name) { add(preset) }
                        }
                        Divider()
                        Button("ChatGPT 登录（使用 ChatGPT 套餐）") { add(ProviderProfile(name: "ChatGPT", kind: .chatGPT, baseURL: "https://api.openai.com/v1", model: "")) }
                        Divider()
                        Button("自定义 OpenAI 兼容") { add(ProviderProfile(name: "自定义", kind: .openAICompatible, baseURL: "https://", model: "")) }
                        Button("自定义 OpenAI Responses") { add(ProviderProfile(name: "自定义 Responses", kind: .openAIResponses, baseURL: "https://api.openai.com/v1", model: "")) }
                        Button("自定义 Anthropic") { add(ProviderProfile(name: "自定义 Claude", kind: .anthropic, baseURL: "https://api.anthropic.com", model: "")) }
                    } label: { Image(systemName: "plus") }
                    .menuStyle(.borderlessButton).frame(width: 30)
                    Button {
                        guard let id = selection else { return }
                        KeychainStore.delete(account: id.uuidString)
                        if model.config.profiles.first(where: { $0.id == id })?.kind == .chatGPT {
                            Task { @MainActor in
                                await ChatGPTAuthManager.shared.signOut(profileID: id)
                                ChatGPTAuthManager.shared.forget(profileID: id)
                            }
                        }
                        BalanceCredentialStore.deleteAll(profileID: id)
                        model.balances.invalidate(profileID: id)
                        model.config.profiles.removeAll { $0.id == id }
                        if model.config.selectedProfileID == id { model.config.selectedProfileID = model.config.profiles.first?.id }
                        if model.config.evaluatorProfileID == id { model.config.evaluatorProfileID = nil }
                        if model.config.lightweightProfileID == id { model.config.lightweightProfileID = nil }
                        model.saveConfig(); model.applyProvider()
                        selection = model.config.profiles.first?.id
                    } label: { Image(systemName: "minus") }
                    .buttonStyle(.borderless)
                    .disabled(selection == nil)
                    Spacer()
                }
                .padding(6)
            }
            .frame(width: 220)
            Divider()
            if let id = selection, let idx = model.config.profiles.firstIndex(where: { $0.id == id }) {
                ProfileEditor(profile: model.config.profiles[idx]) { updated in
                    model.config.profiles[idx] = updated
                    model.saveConfig()
                    model.applyProvider()
                }
                .id(id)
            } else {
                Text("选择左侧的模型配置，或点 + 从预设添加").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { selection = selection ?? model.config.selectedProfileID }
    }

    private func add(_ preset: ProviderProfile) {
        var p = preset
        p.id = UUID()
        model.config.profiles.append(p)
        model.saveConfig()
        selection = p.id
    }
}

struct ProfileEditor: View {
    @EnvironmentObject var model: AppModel
    @State var profile: ProviderProfile
    var onSave: (ProviderProfile) -> Void
    @State private var apiKey = ""
    @State private var keySaved = false
    @State private var qwenKeyID = ""
    @State private var qwenKeySecret = ""
    @State private var xaiManagementKey = ""
    @State private var balanceSaved = false
    @State private var testing = false
    @State private var testResult = ""
    @State private var useMaxTokens = false
    @State private var customMaxTokens = 32768
    @State private var useTemperature = false
    @State private var temperature = 0.7
    @State private var headersText = ""
    @State private var fetchingModels = false
    @State private var modelListMessage = ""

    private var modelOptions: [CatalogModel] { ModelCatalog.displayedModels(for: profile) }

    private var maxTokensHint: String {
        switch profile.kind {
        case .openAICompatible:
            return "关闭时不发送 max_tokens / max_completion_tokens，交由服务端使用该模型的原生默认上限。"
        case .openAIResponses, .chatGPT:
            return "关闭时不发送 max_output_tokens，交由服务端使用该模型的原生默认上限。"
        case .anthropic:
            return "Anthropic Messages 协议要求必传 max_tokens；关闭时按模型自动选择默认上限。"
        }
    }

    private var modelListHint: String {
        let n = modelOptions.count
        if let at = profile.cachedModelsAt, profile.cachedModels?.isEmpty == false {
            let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateFormat = "M月d日 HH:mm"
            return "已缓存 \(n) 个模型（\(f.string(from: at)) 获取）。可从右侧列表选择，也可直接输入；保存时会去掉首尾空格。"
        }
        if n > 0 {
            return "已预填 \(n) 个常用模型。点「获取模型列表」可拉取账号下的完整列表。也可直接输入；保存时会去掉首尾空格。"
        }
        return "点「获取模型列表」拉取该接口上的模型，或直接输入模型名。保存时会去掉首尾空格。"
    }

    var body: some View {
        Form {
            TextField("名称", text: $profile.name)
            Picker("接口类型", selection: $profile.kind) {
                ForEach(ProviderKind.allCases) { Text($0.displayName).tag($0) }
            }
            if profile.kind != .chatGPT {
                TextField("Base URL", text: $profile.baseURL).font(.callout.monospaced())
                Text("请求地址：\(profile.endpointURL?.absoluteString ?? "无效")").font(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                TextField("模型名", text: $profile.model)
                    .font(.callout.monospaced())
                    .help("可从列表选择，也可直接输入。保存时会去掉首尾空格。")
                    .onSubmit { profile.model = profile.model.trimmingCharacters(in: .whitespacesAndNewlines) }
                Menu {
                    if modelOptions.isEmpty {
                        Text("暂无列表。可手动输入，或点击「获取模型列表」。")
                    }
                    ForEach(modelOptions) { m in
                        Button(m.label) { profile.model = m.id }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(modelOptions.isEmpty)
                .help("从列表中选择")
                Button(fetchingModels ? "获取中…" : "获取模型列表") { fetchModels() }
                    .disabled(fetchingModels)
            }
            if !modelListMessage.isEmpty {
                Text(modelListMessage)
                    .font(.caption)
                    .textSelection(.enabled)
                    .foregroundStyle(modelListMessage.hasPrefix("✓") ? .green : .red)
            } else {
                Text(modelListHint).font(.caption).foregroundStyle(.secondary)
            }
            if profile.kind == .chatGPT {
                ChatGPTAccountSection(profileID: profile.id,
                                      onSignedIn: { fetchModels() },
                                      onChanged: { model.applyProvider() })
            } else {
            HStack {
                SecureField("API 密钥（存入钥匙串）", text: $apiKey)
                Button(keySaved ? "已保存" : "保存密钥") {
                    KeychainStore.save(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: profile.id.uuidString)
                    NotificationCenter.default.post(name: .modelKeyChanged, object: profile.id.uuidString)
                    keySaved = true
                    model.balances.invalidate(profileID: profile.id)
                    model.applyProvider()
                }
            }
            balanceSection
            Toggle("流式输出（SSE）", isOn: $profile.stream)
            }
            if profile.kind == .openAICompatible {
                Toggle("使用 max_completion_tokens（新版 OpenAI 模型）", isOn: $profile.useMaxCompletionTokens)
            }
            if profile.kind.usesResponsesAPI {
                Picker("思考级别", selection: $profile.reasoningEffort) {
                    Text("默认（不发送）").tag(ReasoningEffort?.none)
                    ForEach(ReasoningEffort.allCases) { effort in
                        Text("\(effort.displayName)（\(effort.rawValue)）").tag(ReasoningEffort?.some(effort))
                    }
                }
                .help("随请求发送 reasoning.effort。仅推理模型（如 gpt-5 / o 系列）支持；不支持的模型请保持「默认」。")
            }
            if profile.kind != .chatGPT {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Toggle("指定单次输出上限", isOn: $useMaxTokens)
                    Spacer()
                    if useMaxTokens {
                        TextField("Tokens", value: $customMaxTokens, format: .number.grouping(.never))
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(width: 84)
                        Stepper("", value: $customMaxTokens, in: 256...262_144, step: 1024)
                            .labelsHidden()
                        Menu {
                            ForEach([4096, 8192, 16384, 32768, 65536, 131072], id: \.self) { preset in
                                Button("\(preset) tokens") { customMaxTokens = preset }
                            }
                        } label: {
                            Image(systemName: "chevron.up.chevron.down")
                        }
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("常用输出上限预设")
                    } else {
                        Text(profile.kind == .anthropic
                             ? "自动（\(ProviderProfile.defaultAnthropicMaxTokens(model: profile.model))）"
                             : "自动（不传）")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                Text(maxTokensHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Toggle("指定温度", isOn: $useTemperature)
                if useTemperature { Slider(value: $temperature, in: 0...2, step: 0.1); Text(String(format: "%.1f", temperature)).frame(width: 30) }
            }
            VStack(alignment: .leading) {
                Text("额外请求头（每行 Header: 值）").font(.caption)
                TextEditor(text: $headersText).font(.caption.monospaced()).frame(height: 44)
            }
            }
            HStack {
                Button("保存配置") { onSave(collect()) }.keyboardShortcut("s", modifiers: .command)
                Button("设为当前模型") { onSave(collect()); model.selectProfile(profile.id) }
                Button(testing ? "测试中…" : "测试连接") { test() }.disabled(testing)
            }
            if !testResult.isEmpty {
                Text(testResult).font(.caption).textSelection(.enabled).foregroundStyle(testResult.hasPrefix("✓") ? .green : .red)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            apiKey = KeychainStore.load(account: profile.id.uuidString) ?? ""
            keySaved = !apiKey.isEmpty
            loadBalanceCredentials()
            useMaxTokens = profile.maxTokens != nil
            customMaxTokens = profile.maxTokens ?? 32768
            useTemperature = profile.temperature != nil
            temperature = profile.temperature ?? 0.7
            headersText = profile.extraHeaders.map { "\($0.key): \($0.value)" }.sorted().joined(separator: "\n")
        }
        .onChange(of: apiKey) { keySaved = false }
    }

    /// Balance shown in the model picker. DeepSeek / MiniMax / GLM reuse the API key above; 千问 and xAI need
    /// their own credentials (Keychain, under a separate service).
    @ViewBuilder
    private var balanceSection: some View {
        switch BalanceProvider.detect(profile: profile) {
        case .none:
            EmptyView()
        case .some(let provider) where provider.usesModelKey:
            Text("余额：直接使用上面的 API 密钥查询（\(provider.displayName)），在输入框的模型菜单中显示。")
                .font(.caption).foregroundStyle(.secondary)
        case .some(.qwen):
            VStack(alignment: .leading, spacing: 6) {
                Text("余额查询（千问 / 阿里云百炼）").font(.caption.weight(.semibold))
                SecureField("AccessKey ID（存入钥匙串）", text: $qwenKeyID)
                SecureField("AccessKey Secret（存入钥匙串）", text: $qwenKeySecret)
                HStack {
                    Button(balanceSaved ? "已保存" : "保存余额密钥") { saveBalanceCredentials() }
                    Spacer()
                }
                Text("千问的余额要用阿里云 AccessKey 查询（与模型 API 密钥不同），显示阿里云账号余额（国内站）。建议用只授予 AliyunBSSReadOnlyAccess 的 RAM 用户。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .onChange(of: qwenKeyID) { balanceSaved = false }
            .onChange(of: qwenKeySecret) { balanceSaved = false }
        case .some(.xai):
            VStack(alignment: .leading, spacing: 6) {
                Text("余额查询（xAI）").font(.caption.weight(.semibold))
                SecureField("Management Key（存入钥匙串）", text: $xaiManagementKey)
                TextField("Team ID", text: Binding(
                    get: { profile.balanceTeamID ?? "" },
                    set: { profile.balanceTeamID = $0.isEmpty ? nil : $0 }
                ))
                .font(.callout.monospaced())
                HStack {
                    Button(balanceSaved ? "已保存" : "保存余额密钥") { saveBalanceCredentials() }
                    Spacer()
                }
                Text("xAI 的余额要用 Management Key（console.x.ai › Settings 创建，不是调用模型的 API Key）和 Team ID 查询，显示剩余额度（USD）。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .onChange(of: xaiManagementKey) { balanceSaved = false }
            .onChange(of: profile.balanceTeamID) { balanceSaved = false }
        case .some:
            EmptyView()
        }
    }

    private func loadBalanceCredentials() {
        qwenKeyID = BalanceCredentialStore.load(profileID: profile.id, field: .accessKeyId) ?? ""
        qwenKeySecret = BalanceCredentialStore.load(profileID: profile.id, field: .accessKeySecret) ?? ""
        xaiManagementKey = BalanceCredentialStore.load(profileID: profile.id, field: .managementKey) ?? ""
        balanceSaved = !qwenKeyID.isEmpty || !xaiManagementKey.isEmpty
    }

    private func saveBalanceCredentials() {
        switch BalanceProvider.detect(profile: profile) {
        case .some(.qwen):
            BalanceCredentialStore.save(qwenKeyID, profileID: profile.id, field: .accessKeyId)
            BalanceCredentialStore.save(qwenKeySecret, profileID: profile.id, field: .accessKeySecret)
        case .some(.xai):
            BalanceCredentialStore.save(xaiManagementKey, profileID: profile.id, field: .managementKey)
            // Team ID is a normal profile field: persist it together with the key.
            onSave(collect())
        default:
            break
        }
        model.balances.invalidate(profileID: profile.id)
        balanceSaved = true
    }

    private func collect() -> ProviderProfile {
        var p = profile
        p.maxTokens = useMaxTokens ? max(256, customMaxTokens) : nil
        p.temperature = useTemperature ? temperature : nil
        var h: [String: String] = [:]
        for line in headersText.components(separatedBy: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, !parts[0].isEmpty { h[parts[0]] = parts[1] }
        }
        p.extraHeaders = h
        return p.normalized()
    }

    private func test() {
        testing = true
        testResult = ""
        let p = collect()
        let provider = HTTPModelProvider(profile: p, apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
        if p.kind == .chatGPT {
            let id = p.id
            provider.accessTokenProvider = { force in try await ChatGPTAuthManager.shared.accessToken(for: id, forceRefresh: force) }
        }
        Task {
            do {
                let tool = ToolSpec(name: "ping", description: "Reply tool", inputSchema: Schema.object(["ok": Schema.boolean()]))
                let r = try await provider.complete(ModelRequest(system: "Reply with the single word OK.", messages: [.user("ping")], tools: [tool], maxTokens: 32, temperature: nil), onDelta: nil)
                testResult = "✓ 连接成功：\(r.text.isEmpty ? (r.blocks.contains { $0.isToolUse } ? "(调用了工具)" : "(空回复)") : String(r.text.prefix(80)))  · tokens \(r.usage.input)/\(r.usage.output)"
            } catch {
                testResult = "✗ \(error.localizedDescription)"
            }
            testing = false
        }
    }

    private func fetchModels() {
        fetchingModels = true
        modelListMessage = ""
        profile.model = profile.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = collect()
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let stored = KeychainStore.load(account: profile.id.uuidString) ?? ""
        let apiKeyToUse = key.isEmpty ? stored : key
        Task {
            do {
                let token = p.kind == .chatGPT ? try await ChatGPTAuthManager.shared.accessToken(for: p.id) : apiKeyToUse
                let models = try await ModelCatalog.fetch(profile: p, apiKey: token)
                profile.cachedModels = models
                if p.kind == .chatGPT, profile.model.isEmpty, let first = models.first { profile.model = first.id }
                profile.cachedModelsAt = Date()
                profile.model = profile.model.trimmingCharacters(in: .whitespacesAndNewlines)
                onSave(collect())
                modelListMessage = "✓ 已获取 \(models.count) 个模型"
            } catch {
                modelListMessage = "✗ " + ModelCatalog.chineseMessage(for: error)
            }
            fetchingModels = false
        }
    }
}

struct GeneralSettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var showNewWorkspaceSheet = false
    @State private var trashingWorkspace: String?

    private func bindingD(_ kp: WritableKeyPath<HarnessSettings, Double>) -> Binding<Double> { binding(kp) }

    private func browserSizeRow(_ title: String, width: Binding<Double>, height: Binding<Double>) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer()
            TextField("宽", value: width, format: .number.grouping(.never)).frame(width: 64).multilineTextAlignment(.trailing)
            Text("×").foregroundStyle(.secondary)
            TextField("高", value: height, format: .number.grouping(.never)).frame(width: 64).multilineTextAlignment(.trailing)
            Text("pt").foregroundStyle(.secondary)
        }
    }

    private func binding<T>(_ kp: WritableKeyPath<HarnessSettings, T>) -> Binding<T> {
        Binding(get: { model.config.settings[keyPath: kp] }, set: { var s = model.config.settings; s[keyPath: kp] = $0; model.updateSettings(s) })
    }

    var body: some View {
        Form {
            Section("工作区") {
                HStack(spacing: 8) {
                    Text("根目录").foregroundStyle(.secondary)
                    Text((model.workspacesRoot.path as NSString).abbreviatingWithTildeInPath)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("在 Finder 中打开") { model.revealWorkspacesRoot() }
                }
                ForEach(model.config.workspaces, id: \.self) { ws in
                    let active = ws == model.config.workspacePath
                    let isDefault = model.isDefaultWorkspace(ws)
                    let isManaged = model.isManagedWorkspace(ws)
                    let busy = model.isWorkspaceRunning(ws)
                    HStack(spacing: 8) {
                        Image(systemName: active ? "folder.fill" : "folder")
                            .foregroundStyle(active ? Color.accentColor : Color.secondary)
                        Text(URL(fileURLWithPath: ws).lastPathComponent)
                            .fontWeight(active ? .semibold : .regular)
                            .lineLimit(1)
                            .help((ws as NSString).abbreviatingWithTildeInPath)
                        if isDefault {
                            Text("默认").font(.caption2).foregroundStyle(.secondary)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                        } else if !isManaged {
                            Text("本地目录").font(.caption2).foregroundStyle(.secondary)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                        }
                        Spacer()
                        if active {
                            Text("当前").font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                        } else {
                            Button("切换") { model.selectWorkspace(ws) }
                        }
                        Button("打开") { model.revealWorkspace(ws) }
                        if !isDefault {
                            Button(isManaged ? "移到废纸篓…" : "从列表移除…", role: .destructive) { trashingWorkspace = ws }
                                .disabled(busy)
                        }
                    }
                }
                HStack {
                    Button("新建工作区…") { showNewWorkspaceSheet = true }
                    Button("打开本地目录…") { _ = model.chooseExternalWorkspace() }
                    Button("刷新列表") { model.refreshWorkspaces() }
                    Spacer()
                }
                Text("托管工作区位于 ~/HarnessStudio/workspaces/<名称> 下（默认工作区为 default），也可通过「打开本地目录…」直接绑定已有 Git 仓库目录作为工作区，避免跨目录沙箱阻塞。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("权限") {
                Picker("模式", selection: binding(\.permissionMode)) { ForEach(PermissionMode.allCases) { Text($0.displayName).tag($0) } }
            }
            Section("运行") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Toggle("限制交互会话最大轮数", isOn: binding(\.limitTurns))
                        Spacer()
                        if model.config.settings.limitTurns {
                            Stepper("\(model.config.settings.maxTurns) 轮", value: binding(\.maxTurns), in: 5...500, step: 5)
                                .monospacedDigit()
                        } else {
                            Text("不限（默认）")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("关闭时交互会话不设固定轮数上限，由死循环保护拦截重复空转。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("死循环保护（连续重复调用或空转时询问/暂停）", isOn: binding(\.doomLoopProtection))
                Stepper("后台定时任务轮数上限：\(model.config.settings.backgroundMaxTurns) 轮", value: binding(\.backgroundMaxTurns), in: 10...500, step: 10)
                Stepper("子智能体轮数上限：\(model.config.settings.subagentMaxTurns) 轮", value: binding(\.subagentMaxTurns), in: 5...200, step: 5)
                Stepper("子智能体超时：\(model.config.settings.subagentTimeoutSeconds / 60) 分钟", value: binding(\.subagentTimeoutSeconds), in: 60...7200, step: 60)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Toggle("自定义上下文压缩字符阈值", isOn: binding(\.customContextLimit))
                        Spacer()
                        if model.config.settings.customContextLimit {
                            Stepper("\(model.config.settings.contextCharLimit / 1000)k 字符", value: binding(\.contextCharLimit), in: 20_000...1_000_000, step: 10_000)
                                .fixedSize()
                        } else {
                            let autoTokens = model.selectedProfile.map { ProviderProfile.estimatedContextWindow(model: $0.model) } ?? 128_000
                            let rawLimit = Int(Double(autoTokens) * 0.80)
                            let cap = model.config.settings.contextSoftCapTokens
                            let effective = cap > 0 ? min(rawLimit, cap) : rawLimit
                            Text("自动（当前触发上限 \(effective / 1000)k tokens）")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !model.config.settings.customContextLimit {
                        HStack {
                            Text("上下文软上限（0 表示不限）")
                            Spacer()
                            Stepper(model.config.settings.contextSoftCapTokens > 0 ? "\(model.config.settings.contextSoftCapTokens / 1000)k tokens" : "不限",
                                    value: binding(\.contextSoftCapTokens), in: 0...400_000, step: 16_000)
                                .monospacedDigit()
                                .fixedSize()
                        }
                    }
                    Text("关闭自定义字符阈值时，按 min(模型窗口 × 80%, 软上限) 与真实 API 输入 token 触发批量压缩，避免超大窗口模型长期不清理旧工具输出。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("后台任务/团队消息完成后自动唤醒智能体", isOn: binding(\.autoWake))
                Text("单次输出 token 上限跟随每个模型独立配置（设置 → 模型，默认自动）。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("记忆与辅助模型") {
                Toggle("启用记忆", isOn: binding(\.memoryEnabled))
                Toggle("每轮结束后自动提取记忆（会多一次模型调用）", isOn: binding(\.autoExtractMemory))
                Picker("辅助模型（记忆与压缩）", selection: Binding(get: { model.config.lightweightProfileID }, set: { model.config.lightweightProfileID = $0; model.saveConfig(); model.applyProvider() })) {
                    Text("与当前模型相同").tag(UUID?.none)
                    ForEach(model.config.profiles) { Text($0.name).tag(UUID?.some($0.id)) }
                }
                Text("记忆筛选/提取/整合与上下文摘要会优先使用此低价小模型；未指定时回退主模型。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("高级工具集") {
                Toggle("启用团队协作工具（spawn_teammate / worktree 等）", isOn: binding(\.enableTeamTools))
                Toggle("启用持久化任务图工具（create_task / claim_task 等）", isOn: binding(\.enableTaskGraphTools))
                Toggle("启用定时任务工具（schedule_cron 等）", isOn: binding(\.enableScheduleTools))
                Toggle("启用工作流工具（Workflow）", isOn: binding(\.enableWorkflowTools))
                Toggle("启用 AI 浏览器（browser_* 工具，右栏/悬浮窗口实时查看和接管）", isOn: binding(\.browserEnabled))
                if model.config.settings.browserEnabled {
                    browserSizeRow("需要你介入时的悬浮窗尺寸", width: bindingD(\.browserFloatWidth), height: bindingD(\.browserFloatHeight))
                    Text("AI 操作时浏览器显示在右栏；需要登录、支付确认、接管或交接时，会放大成置顶悬浮窗并居中于主窗口，处理完交还 AI 后回到右栏。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("普通单人编码会话默认隐藏上述高级工具以减少每轮工具定义开销；若工作区已有对应资源则自动启用。单次运行内工具列表保持冻结以保护 Prompt Cache。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("目标评估") {
                Picker("评估器模型", selection: Binding(get: { model.config.evaluatorProfileID }, set: { model.config.evaluatorProfileID = $0; model.saveConfig(); model.applyProvider() })) {
                    Text("与当前模型相同").tag(UUID?.none)
                    ForEach(model.config.profiles) { Text($0.name).tag(UUID?.some($0.id)) }
                }
                Stepper("连续阻止上限：\(model.config.settings.goalBlockCap)", value: binding(\.goalBlockCap), in: 1...50)
            }
            Section("数据") {
                Button("打开配置目录") { NSWorkspace.shared.open(model.supportDir) }
                Text("会话保存在 ~/Library/Application Support/HarnessStudio/sessions；API 密钥只存在钥匙串里。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showNewWorkspaceSheet) {
            NewWorkspaceSheet()
                .environmentObject(model)
        }
        .alert(trashingWorkspace.map { model.isManagedWorkspace($0) ? "将工作区移到废纸篓？" : "从列表移除工作区？" } ?? "移除工作区",
               isPresented: Binding(get: { trashingWorkspace != nil }, set: { if !$0 { trashingWorkspace = nil } })) {
            Button("取消", role: .cancel) { trashingWorkspace = nil }
            let managed = trashingWorkspace.map { model.isManagedWorkspace($0) } ?? true
            Button(managed ? "移到废纸篓" : "从列表移除", role: .destructive) {
                if let ws = trashingWorkspace {
                    trashingWorkspace = nil
                    model.removeWorkspace(ws)
                }
            }
        } message: {
            let name = trashingWorkspace.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
            let managed = trashingWorkspace.map { model.isManagedWorkspace($0) } ?? true
            if managed {
                Text("工作区「\(name)」目录将被移入废纸篓（可随时从废纸篓找回），历史会话记录仍会保留。")
            } else {
                Text("仅从 HarnessStudio 工作区列表解除绑定，本地目录「\(name)」中的代码与文件不会被删除。")
            }
        }
    }
}


struct SandboxSettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var newAllowedPrefix = ""
    @State private var newDeniedPrefix = ""
    @State private var newWritablePath = ""

    private func binding<T>(_ kp: WritableKeyPath<HarnessSettings, T>) -> Binding<T> {
        Binding(
            get: { model.config.settings[keyPath: kp] },
            set: { var s = model.config.settings; s[keyPath: kp] = $0; model.updateSettings(s) }
        )
    }

    var body: some View {
        let _ = model.stateVersion
        Form {
            Section("权限与沙箱（全局，所有工作区共用）") {
                Text("这里的设置保存在全局配置中，修改后对所有工作区的所有会话生效。").font(.caption).foregroundStyle(.secondary)
                Picker("权限模式", selection: binding(\.permissionMode)) {
                    ForEach(PermissionMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Text(model.config.settings.permissionMode.menuDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("终端沙箱（macOS Seatbelt）") {
                Toggle("启用系统级终端沙箱（sandbox-exec）", isOn: binding(\.sandboxEnabled))
                Toggle("允许沙箱内直接联网", isOn: binding(\.sandboxAllowNetwork))
                    .disabled(!model.config.settings.sandboxEnabled)
                Toggle("文件修改前自动创建检查点（支持 Diff 审阅与一键回滚）", isOn: binding(\.checkpointsEnabled))

                VStack(alignment: .leading, spacing: 6) {
                    Text("额外允许写入的目录（默认已允许当前工作区、任务工作树与 /tmp）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(model.config.settings.sandboxAllowedWritePaths, id: \.self) { path in
                        HStack {
                            Text(path).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("移除") {
                                var s = model.config.settings
                                s.sandboxAllowedWritePaths.removeAll { $0 == path }
                                model.updateSettings(s)
                            }
                            .controlSize(.small)
                        }
                    }
                    HStack {
                        TextField("输入目录路径，如 ~/Downloads", text: $newWritablePath)
                            .font(.callout.monospaced())
                        Button("添加") { addWritablePath(newWritablePath); newWritablePath = "" }
                            .disabled(newWritablePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("选择文件夹…") { pickFolder() }
                    }
                }

                Text("参照 Antigravity 沙箱设计：默认在 Seatbelt 内隔离运行 bash（限制仅工作区与 /tmp 可写、默认禁网、自动拦截 ~/.ssh / ~/.aws / 钥匙串 / .git/hooks）。当命令确实需要联网或访问工作区外部路径时，智能体会请求 bypass_sandbox=true 并暂停等待批准。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("命令前缀规则（严格优先级：拒绝 > 询问 > 允许）") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("始终允许的命令前缀（对结构干净的单条命令生效，不含管道/重定向/子 shell）")
                        .font(.caption.weight(.semibold))
                    if model.config.settings.allowedCommandPrefixes.isEmpty {
                        Text("暂无自定义允许前缀").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(model.config.settings.allowedCommandPrefixes, id: \.self) { pfx in
                        HStack {
                            Text(pfx).font(.callout.monospaced())
                            Spacer()
                            Button("删除") {
                                var s = model.config.settings
                                s.allowedCommandPrefixes.removeAll { $0 == pfx }
                                model.updateSettings(s)
                            }
                            .controlSize(.small)
                        }
                    }
                    HStack {
                        TextField("例如 git push 或 npm install", text: $newAllowedPrefix)
                            .font(.callout.monospaced())
                        Button("添加允许前缀") {
                            let clean = CommandPrefixMatcher.normalizePrefix(newAllowedPrefix)
                            guard !clean.isEmpty else { return }
                            var s = model.config.settings
                            if !s.allowedCommandPrefixes.contains(clean) {
                                s.allowedCommandPrefixes.append(clean)
                                model.updateSettings(s)
                            }
                            newAllowedPrefix = ""
                        }
                        .disabled(CommandPrefixMatcher.normalizePrefix(newAllowedPrefix).isEmpty)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("始终拒绝的命令前缀（最高优先级，即使在「全部自动批准」模式下也会直接拦截）")
                        .font(.caption.weight(.semibold))
                    ForEach(model.config.settings.deniedCommandPrefixes, id: \.self) { pfx in
                        HStack {
                            Text(pfx).font(.callout.monospaced()).foregroundStyle(.red)
                            Spacer()
                            Button("删除") {
                                var s = model.config.settings
                                s.deniedCommandPrefixes.removeAll { $0 == pfx }
                                model.updateSettings(s)
                            }
                            .controlSize(.small)
                        }
                    }
                    HStack {
                        TextField("例如 git push --force 或 docker system prune", text: $newDeniedPrefix)
                            .font(.callout.monospaced())
                        Button("添加拒绝前缀") {
                            let clean = CommandPrefixMatcher.normalizePrefix(newDeniedPrefix)
                            guard !clean.isEmpty else { return }
                            var s = model.config.settings
                            if !s.deniedCommandPrefixes.contains(clean) {
                                s.deniedCommandPrefixes.append(clean)
                                model.updateSettings(s)
                            }
                            newDeniedPrefix = ""
                        }
                        .disabled(CommandPrefixMatcher.normalizePrefix(newDeniedPrefix).isEmpty)
                    }
                    Text("内置不可绕过黑名单：" + PermissionPolicy.denyList.joined(separator: " · "))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func addWritablePath(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let expanded = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path
        var s = model.config.settings
        if !s.sandboxAllowedWritePaths.contains(expanded) {
            s.sandboxAllowedWritePaths.append(expanded)
            model.updateSettings(s)
        }
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        addWritablePath(url.path)
    }
}

struct HooksSettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var text = ""
    @State private var problems: [String] = []
    @State private var saved = false

    var body: some View {
        let _ = model.stateVersion
        VStack(alignment: .leading, spacing: 8) {
            Toggle("启用 shell 钩子", isOn: Binding(get: { model.config.settings.shellHooksEnabled },
                                                   set: { var s = model.config.settings; s.shellHooksEnabled = $0; model.updateSettings(s) }))
            Text("在 PreToolUse / PostToolUse / UserPromptSubmit / Stop 四个时机运行你自己的 shell 命令。配置文件：\(model.hooksURL.path)（保存在工作区之外，智能体改不到）。")
                .font(.caption).foregroundStyle(.secondary)
            Text("钩子从 stdin 收到一份 JSON（hook_event_name、tool_name、tool_input、tool_output、prompt、agent、cwd），还有环境变量 AGENT_STUDIO_EVENT / _TOOL / _AGENT / _WORKSPACE。\n退出码 0 = 继续（stdout 可以是 JSON：decision=block + reason、updatedInput、updatedOutput、additionalContext；纯文本会作为上下文注入或追加到工具输出）；退出码 2 = 拦截（stderr 为原因）；其他退出码或超时只记录日志、不拦截。matcher 是匹配工具名的正则，* 或留空表示全部。")
                .font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.system(.callout, design: .monospaced))
                .frame(minHeight: 220)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                .onChange(of: text) { _, _ in saved = false }
            if !problems.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(problems, id: \.self) { Text("✗ \($0)").font(.caption).foregroundStyle(.red) }
                }
            } else if saved {
                Text("✓ 已保存并生效（共 \(model.harness.shellHooks.config.totalCount) 个钩子）").font(.caption).foregroundStyle(.green)
            }
            if !model.harness.shellHooks.errors.isEmpty {
                Text("当前配置文件有问题，钩子未加载：" + model.harness.shellHooks.errors.joined(separator: "；")).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Button("保存并生效") { problems = model.saveShellHooks(text); saved = problems.isEmpty }
                Button("重新加载") { model.reloadShellHooks(); text = model.harness.shellHooks.rawText; problems = []; saved = false }
                Button("插入示例") { text = ShellHookConfig.example; saved = false }
                Spacer()
                Text("当前已加载 \(model.harness.shellHooks.config.totalCount) 个").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .onAppear { text = model.harness.shellHooks.rawText }
    }
}
