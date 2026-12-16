import SwiftUI

/// 设置 → 外部智能体（ACP）：添加、编辑、检测和测试通过 Agent Client Protocol 接入的智能体。
struct ACPSettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var selection: UUID?
    @State private var draft: ACPAgentConfig?
    @State private var argsText = ""
    @State private var envText = ""
    @State private var testResult: (ok: Bool, message: String)?
    @State private var testing = false
    @State private var detecting = false
    @State private var detectMessage = ""

    private var agents: [ACPAgentConfig] { model.config.settings.acpAgents }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                List(selection: $selection) {
                    ForEach(agents) { a in
                        VStack(alignment: .leading) {
                            Text(a.name)
                            Text(a.enabled ? a.shellCommand : "已停用").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }.tag(a.id)
                    }
                }
                HStack {
                    Button { add(ACPAgentConfig(name: uniqueName("agent"), command: "")) } label: { Image(systemName: "plus") }
                        .help("手动添加")
                    Button { remove() } label: { Image(systemName: "minus") }
                        .disabled(selection == nil)
                        .help("删除所选")
                    Spacer()
                    Button(detecting ? "检测中…" : "自动检测") { detect() }
                        .disabled(detecting)
                }
                .padding(6)
                if !detectMessage.isEmpty {
                    Text(detectMessage).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.bottom, 6)
                }
            }
            .frame(width: 220)
            Divider()
            editor.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onChange(of: selection) { _, id in load(id) }
        .onAppear { if selection == nil { selection = agents.first?.id }; load(selection) }
    }

    @ViewBuilder private var editor: some View {
        if draft != nil {
            Form {
                Section {
                    TextField("名称", text: bind(\.name))
                    TextField("命令", text: bind(\.command), prompt: Text("例如 gemini 或 /opt/homebrew/bin/claude-code-acp"))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("参数（每行一个）").font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $argsText).font(.body.monospaced()).frame(height: 54)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("环境变量（每行 KEY=VALUE，以明文保存在配置文件中，不要放密钥）").font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $envText).font(.body.monospaced()).frame(height: 54)
                    }
                    TextField("默认模式 ID（可选）", text: bind(\.defaultMode))
                    TextField("认证方式 ID（可选，需要登录时调用 authenticate）", text: bind(\.authMethodID))
                    Toggle("把本工作区的 MCP 服务器传给它", isOn: bind(\.passMCPServers))
                    Toggle("启用", isOn: bind(\.enabled))
                }
                Section {
                    HStack {
                        Button("保存") { save() }.keyboardShortcut("s", modifiers: .command)
                        Button(testing ? "测试中…" : "测试连接") { test() }.disabled(testing || (draft?.command ?? "").isEmpty)
                        Spacer()
                    }
                    if let r = testResult {
                        Text(r.message).font(.caption).foregroundStyle(r.ok ? Color.green : Color.red).textSelection(.enabled)
                    }
                    Text("外部智能体通过 ACP 协议接入（如 Gemini CLI：gemini --experimental-acp；Claude Code：claude-code-acp；Codex：codex-acp）。对话中主智能体可用 delegate_agent 或 task(agent: \"acp:名称\") 委派任务；它的文件读写、终端命令和权限请求都会经过本应用的权限设置、审批卡片和检查点。登录请先在终端里完成。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        } else {
            VStack(spacing: 8) {
                Text("还没有外部智能体").foregroundStyle(.secondary)
                Text("点「自动检测」查找已安装的 Gemini CLI、Claude Code ACP、Codex ACP 等，或点 + 手动添加。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func bind<T>(_ kp: WritableKeyPath<ACPAgentConfig, T>) -> Binding<T> {
        Binding(get: { draft![keyPath: kp] }, set: { draft![keyPath: kp] = $0 })
    }

    private func load(_ id: UUID?) {
        testResult = nil
        guard let id, let a = agents.first(where: { $0.id == id }) else { draft = nil; return }
        draft = a
        argsText = a.args.joined(separator: "\n")
        envText = a.env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
    }

    private func uniqueName(_ base: String) -> String {
        var name = base
        var i = 2
        while agents.contains(where: { $0.name.lowercased() == name.lowercased() }) { name = "\(base)-\(i)"; i += 1 }
        return name
    }

    private func commit(_ list: [ACPAgentConfig]) {
        var s = model.config.settings
        s.acpAgents = list
        model.updateSettings(s)
    }

    private func add(_ a: ACPAgentConfig) {
        commit(agents + [a])
        selection = a.id
        load(a.id)
    }

    private func remove() {
        guard let id = selection else { return }
        commit(agents.filter { $0.id != id })
        selection = agents.first?.id
    }

    private func currentDraft() -> ACPAgentConfig? {
        guard var d = draft else { return nil }
        d.name = d.name.trimmingCharacters(in: .whitespaces)
        d.command = d.command.trimmingCharacters(in: .whitespaces)
        d.args = argsText.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var env: [String: String] = [:]
        for line in envText.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = line[..<eq].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { env[k] = String(line[line.index(after: eq)...]) }
        }
        d.env = env
        return d
    }

    private func save() {
        guard let d = currentDraft() else { return }
        guard ACPAgentConfig.isValidName(d.name) else {
            testResult = (false, "名称只能包含字母、数字、点、下划线和连字符")
            return
        }
        if agents.contains(where: { $0.id != d.id && $0.name.lowercased() == d.name.lowercased() }) {
            testResult = (false, "已有同名的外部智能体")
            return
        }
        commit(agents.map { $0.id == d.id ? d : $0 })
        draft = d
        testResult = (true, "已保存")
    }

    private func test() {
        guard let d = currentDraft() else { return }
        testing = true
        testResult = nil
        Task { @MainActor in
            let r = await ACPManager.test(d, cwd: FileManager.default.homeDirectoryForCurrentUser)
            testResult = r
            testing = false
        }
    }

    private func detect() {
        detecting = true
        detectMessage = ""
        Task { @MainActor in
            let found = await ACPManager.detect()
            let new = found.filter { f in !agents.contains { $0.name.lowercased() == f.name.lowercased() } }
            if !new.isEmpty { commit(agents + new) }
            if selection == nil { selection = agents.first?.id }
            detectMessage = found.isEmpty ? "没有找到已安装的 ACP 智能体" : "找到 \(found.map(\.name).joined(separator: "、"))，新增 \(new.count) 个"
            detecting = false
        }
    }
}
