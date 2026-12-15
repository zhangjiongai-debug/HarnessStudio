import SwiftUI

struct MCPPanel: View {
    var body: some View {
        ScrollView {
            WorkspaceMCPSection().padding(12)
        }
    }
}

struct WorkspaceMCPSection: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @AppStorage("settings.selectedTab") private var settingsTab = "models"

    var body: some View {
        let path = model.config.workspacePath
        let enabled = model.enabledMCP(in: path)
        let available = model.config.mcpServers.filter { !enabled.contains($0) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("MCP").font(.headline)
                Spacer()
                Menu {
                    ForEach(available) { cfg in
                        Button(cfg.name) { model.setMCPEnabled(cfg.id, enabled: true, in: path) }
                    }
                    if !available.isEmpty { Divider() }
                    Button("管理全局 MCP 服务…") {
                        settingsTab = "mcp"
                        openSettings()
                    }
                } label: {
                    Label("添加", systemImage: "plus")
                }.fixedSize()
            }
            if enabled.isEmpty {
                Text(model.config.mcpServers.isEmpty ? "请先在设置中添加 MCP 服务。" : "当前工作区尚未添加 MCP 服务。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(enabled) { cfg in
                serverRow(cfg, path: path, manager: model.harness.mcp)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func serverRow(_ cfg: MCPServerConfig, path: String, manager: MCPManager) -> some View {
        let state = manager.state(cfg.name)
        let tools = manager.tools[cfg.name] ?? []
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(cfg.name).bold().lineLimit(1)
                Spacer()
                switch state {
                case .connecting: ProgressView().controlSize(.small)
                case .disconnected, .failed: Button("重试") { manager.retry(cfg.name) }
                case .connected: EmptyView()
                }
                Button("移除") { model.setMCPEnabled(cfg.id, enabled: false, in: path) }
                    .help("断开连接，仅从当前工作区移除")
            }.controlSize(.small)
            Text(state.label).font(.caption).foregroundStyle(stateColor(state))
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if !tools.isEmpty {
                DisclosureGroup("工具列表") {
                    ForEach(tools, id: \.name) { tool in
                        Text(MCPNames.toolName(server: cfg.name, tool: tool.name))
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.font(.caption)
            }
        }
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func stateColor(_ s: MCPConnectionState) -> Color {
        switch s { case .connected: return .green; case .failed: return .red; default: return .secondary }
    }
}

struct MCPSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var editing: MCPServerConfig?
    @State private var deleting: MCPServerConfig?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("全局 MCP 服务").font(.headline)
                Spacer()
                Button { editing = MCPServerConfig(name: "", command: "npx") } label: {
                    Label("添加服务", systemImage: "plus")
                }
            }
            Text("在这里配置 stdio 服务，再按工作区添加。已添加的服务会随工作区自动连接。")
                .foregroundStyle(.secondary)
            List(model.config.mcpServers) { cfg in
                HStack {
                    VStack(alignment: .leading) {
                        Text(cfg.name).bold()
                        Text(cfg.command).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text("\(model.config.workspaceMCP.values.filter { $0.contains(cfg.id) }.count) 个工作区")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("编辑") { editing = cfg }
                    Button("删除", role: .destructive) { deleting = cfg }
                }.buttonStyle(.borderless).padding(.vertical, 4)
            }
            .overlay {
                if model.config.mcpServers.isEmpty { Text("尚未配置 MCP 服务").foregroundStyle(.secondary) }
            }
        }
        .sheet(item: $editing) { cfg in
            MCPEditor(config: cfg) { saved in
                var servers = model.config.mcpServers
                if let i = servers.firstIndex(where: { $0.id == saved.id }) { servers[i] = saved }
                else { servers.append(saved) }
                model.setMCPServers(servers)
            }
        }
        .alert("删除全局 MCP 服务？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { cfg in
            Button("删除", role: .destructive) {
                model.setMCPServers(model.config.mcpServers.filter { $0.id != cfg.id })
            }
            Button("取消", role: .cancel) {}
        } message: { cfg in
            Text("将从所有工作区移除并断开「\(cfg.name)」。")
        }
    }
}

struct MCPEditor: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel
    @State var config: MCPServerConfig
    var onSave: (MCPServerConfig) -> Void
    @State private var argsText = ""
    @State private var envText = ""

    private var name: String { config.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameConflict: Bool {
        model.config.mcpServers.contains {
            $0.id != config.id && MCPNames.normalize($0.name) == MCPNames.normalize(name)
        }
    }

    var body: some View {
        Form {
            TextField("名称", text: $config.name)
            TextField("命令", text: $config.command)
            VStack(alignment: .leading) {
                Text("参数（每行一个）").font(.caption)
                TextEditor(text: $argsText).font(.callout.monospaced()).frame(height: 80)
            }
            VStack(alignment: .leading) {
                Text("环境变量（每行 KEY=VALUE）").font(.caption)
                TextEditor(text: $envText).font(.callout.monospaced()).frame(height: 60)
            }
            if nameConflict { Text("服务名称与已有 MCP 工具前缀冲突").foregroundStyle(.red) }
            Text("保存后，已启用此服务的工作区将自动应用更改。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    config.name = name
                    config.command = config.command.trimmingCharacters(in: .whitespacesAndNewlines)
                    config.args = argsText.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    var env: [String: String] = [:]
                    for line in envText.components(separatedBy: "\n") {
                        let p = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                        if p.count == 2, !p[0].trimmingCharacters(in: .whitespaces).isEmpty { env[p[0].trimmingCharacters(in: .whitespaces)] = p[1] }
                    }
                    config.env = env
                    onSave(config)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || nameConflict || config.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            argsText = config.args.joined(separator: "\n")
            envText = config.env.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "\n")
        }
    }
}
