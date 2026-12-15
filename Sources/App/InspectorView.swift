import AppKit
import SwiftUI

struct InspectorView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let _ = model.stateVersion
        Group {
            if let session = model.selectedSession, !session.sessionHarness.chatOnly,
               session.workspacePath == model.config.workspacePath {
                panels.id(session.workspacePath)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Label("未选择工作区", systemImage: "folder").font(.headline)
                        Text("当前仅支持问答。请在输入框下方为此会话选择工作区，启用以下功能。")
                            .font(.callout).foregroundStyle(.secondary)
                        ForEach([InspectorTab.memory, .skills, .mcp, .workflow], id: \.self) { tab in
                            Divider()
                            Label(tab.title, systemImage: tab.icon).font(.headline)
                            Text("暂无\(tab.title)").font(.callout).foregroundStyle(.secondary)
                        }
                    }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var panels: some View {
        switch model.inspectorTab {
        case .workspace: WorkspaceOverview()
        case .changes: ChangesPanel()
        case .browser: BrowserPanel(frames: model.browserFrames, docked: true)
        case .tasks: TaskGraphPanel()
        case .memory: MemoryPanel()
        case .skills: SkillsPanel()
        case .mcp: MCPPanel()
        case .schedule: SchedulePanel()
        case .background: BackgroundPanel()
        case .team: TeamPanel()
        case .workflow: WorkflowPanel()
        case .approvals: ApprovalsPanel()
        case .activity: ActivityPanel()
        }
    }
}

struct InspectorControls: View {
    @EnvironmentObject var model: AppModel

    @State private var showingTools = false

    var body: some View {
        let toggleTitle = model.showInspector ? "收起右栏" : "展开右栏"
        HStack(spacing: 6) {
            Button {
                showingTools.toggle()
            } label: {
                VStack(spacing: 3) {
                    ForEach(0..<2) { _ in
                        HStack(spacing: 3) {
                            Circle().strokeBorder(lineWidth: 1.25).frame(width: 6, height: 6)
                            Capsule().frame(width: 9, height: 1.3)
                        }
                    }
                }
                .scaleEffect(0.86)
                .frame(width: 32, height: 30)
                .contentShape(Rectangle())
                .hoverFill(Circle())
            }
            .buttonStyle(.plain)
            .help("右栏功能")
            .accessibilityLabel("右栏功能")
            .accessibilityIdentifier("harnessstudio.inspector-menu")
            .popover(isPresented: $showingTools, arrowEdge: .bottom) {
                InspectorToolList { tab in
                    showingTools = false
                    withAnimation(.easeInOut(duration: 0.16)) { model.openInspectorTab(tab) }
                }
                .environmentObject(model)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    if model.showInspector { model.showInspector = false }
                    else { model.openInspectorTab(.workspace) }
                }
            } label: {
                ToolbarHoverIcon(title: toggleTitle, systemImage: "sidebar.right")
                    .font(.system(size: 14))
                    .frame(width: 32, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(toggleTitle)
            .accessibilityIdentifier("harnessstudio.inspector-toggle")
        }
    }
}

private struct InspectorToolList: View {
    @EnvironmentObject var model: AppModel
    let select: (InspectorTab) -> Void

    var body: some View {
        let _ = model.stateVersion
        let plans = model.pendingPlanCount
        ViewThatFits(in: .vertical) {
            rows(plans: plans).fixedSize(horizontal: false, vertical: true)
            ScrollView { rows(plans: plans) }
        }
        .frame(width: 186)
        .padding(6)
    }

    private func rows(plans: Int) -> some View {
        VStack(spacing: 2) {
            ForEach(InspectorTab.menuItems) { tab in
                let active = model.showInspector && model.inspectorTab == tab
                let count = tab == .approvals ? model.pendingApprovals.count + plans : (tab == .team ? plans : 0)
                Button {
                    select(tab)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: tab.icon).frame(width: 20)
                        Text(tab.title)
                        Spacer()
                        if count > 0 {
                            Text(String(count)).font(.caption.bold()).foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(.orange, in: Capsule())
                        }
                        if active { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(Color.accentColor.opacity(active ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 6))
                    .hoverFill(RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityIdentifier("harnessstudio.inspector-tab.\(tab.rawValue)")
            }
        }
    }
}

struct InspectorResizeDivider: View {
    @Binding var width: Double
    var maxAllowed: CGFloat
    @State private var dragStartWidth: Double?

    var body: some View {
        Divider()
            .overlay {
                ResizeCursorArea()
                    .frame(width: 8)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let base = dragStartWidth ?? width
                                if dragStartWidth == nil { dragStartWidth = width }
                                let next = base - Double(value.translation.width)
                                width = min(max(next, 300), Double(maxAllowed))
                            }
                            .onEnded { _ in
                                dragStartWidth = nil
                            }
                    )
            }
            .zIndex(1)
    }
}

private struct ResizeCursorArea: NSViewRepresentable {
    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ nsView: CursorView, context: Context) {
        nsView.window?.invalidateCursorRects(for: nsView)
    }

    final class CursorView: NSView {
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }
    }
}

struct PanelHeader: View {
    var title: String
    var subtitle: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline)
            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

// MARK: - Task graph (s10)

struct TaskGraphPanel: View {
    @EnvironmentObject var model: AppModel
    @State private var subject = ""
    @State private var desc = ""
    @State private var depFor: String?
    @State private var depTarget = ""

    var body: some View {
        let _ = model.stateVersion
        let store = model.harness.tasks
        let tasks = store.list()
        let depth = Self.depths(tasks)
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                PanelHeader(title: "任务图", subtitle: "保存在工作区 .tasks/，按依赖分层显示")
                HStack {
                    TextField("新任务标题", text: $subject)
                    Button("添加") {
                        _ = try? store.create(subject: subject, description: desc)
                        subject = ""; desc = ""
                    }.disabled(subject.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                TextField("描述（可选）", text: $desc)
                let maxDepth = depth.values.max() ?? 0
                ForEach(0...max(maxDepth, 0), id: \.self) { level in
                    let layer = tasks.filter { depth[$0.id] == level }
                    if !layer.isEmpty {
                        Text("第 \(level + 1) 层").font(.caption).foregroundStyle(.secondary)
                        ForEach(layer) { t in taskCard(t, store: store, all: tasks) }
                    }
                }
                if tasks.isEmpty { Text("还没有任务。智能体用 create_task 创建，也可以在这里手动添加。").foregroundStyle(.secondary).font(.callout) }
            }
            .padding(12)
        }
    }

    static func depths(_ tasks: [AgentTask]) -> [String: Int] {
        let byID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        var memo: [String: Int] = [:]
        func d(_ id: String, _ seen: Set<String>) -> Int {
            if let m = memo[id] { return m }
            guard let t = byID[id], !seen.contains(id) else { return 0 }
            let v = t.blockedBy.isEmpty ? 0 : (t.blockedBy.map { d($0, seen.union([id])) }.max() ?? 0) + 1
            memo[id] = v
            return v
        }
        for t in tasks { _ = d(t.id, []) }
        return memo
    }

    @ViewBuilder
    private func taskCard(_ t: AgentTask, store: TaskStore, all: [AgentTask]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TaskStatusIcon(status: t.status)
                Text(t.subject).bold()
                Spacer()
                Menu {
                    Button("添加依赖…") { depFor = t.id; depTarget = all.first { $0.id != t.id }?.id ?? "" }
                    Button("重置为待办") { try? store.reset(t.id) }
                    Button("复制 ID") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(t.id, forType: .string) }
                    Divider()
                    Button("删除", role: .destructive) { try? store.delete(t.id) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).frame(width: 24)
            }
            Text(t.id).font(.caption2.monospaced()).foregroundStyle(.secondary)
            if !t.description.isEmpty { Text(t.description).font(.caption) }
            if !t.blockedBy.isEmpty {
                Text("依赖：" + t.blockedBy.map { id in all.first { $0.id == id }?.subject ?? id }.joined(separator: "、")).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                if let o = t.owner { Label(o, systemImage: "person").font(.caption) }
                if let w = t.worktree { Label(w, systemImage: "folder.badge.gearshape").font(.caption) }
                if t.status == "pending" && store.canStart(t.id) { Text("可开始").font(.caption).foregroundStyle(.green) }
            }
            if depFor == t.id {
                HStack {
                    Picker("依赖", selection: $depTarget) {
                        ForEach(all.filter { $0.id != t.id }) { Text($0.subject).tag($0.id) }
                    }
                    Button("确定") {
                        do { _ = try store.addDependencies(t.id, [depTarget]) } catch { model.lastError = error.localizedDescription }
                        depFor = nil
                    }
                    Button("取消") { depFor = nil }
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
    }
}

// MARK: - Memory (s09)

struct MemoryPanel: View {
    @EnvironmentObject var model: AppModel
    @State private var selected: String?
    @State private var adding = false
    @State private var name = ""
    @State private var type = "user"
    @State private var desc = ""
    @State private var body_ = ""
    @State private var busy = false

    var body: some View {
        let _ = model.stateVersion
        let mem = model.harness.memory
        let records = mem.list()
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader(title: "记忆", subtitle: "工作区 .memory/：每轮前挑选相关记忆，每轮后提取，多了自动整合")
                HStack {
                    Toggle("启用记忆", isOn: Binding(get: { model.config.settings.memoryEnabled },
                                                 set: { var s = model.config.settings; s.memoryEnabled = $0; model.updateSettings(s) }))
                    Toggle("自动提取", isOn: Binding(get: { model.config.settings.autoExtractMemory },
                                                 set: { var s = model.config.settings; s.autoExtractMemory = $0; model.updateSettings(s) }))
                }
                HStack {
                    Button("新增") { adding.toggle() }
                    Button(busy ? "整合中…" : "立即整合") {
                        busy = true
                        Task { await mem.consolidate(force: true); busy = false; model.bump() }
                    }.disabled(busy || records.count < 2)
                    if let s = model.selectedSession {
                        Button("从当前会话提取") {
                            busy = true
                            Task { await mem.extract(from: s.runner.messages); busy = false; model.bump() }
                        }.disabled(busy)
                    }
                }
                if adding {
                    VStack(alignment: .leading) {
                        TextField("名称", text: $name)
                        Picker("类型", selection: $type) { ForEach(MemoryStore.types, id: \.self) { Text(memoryTypeLabel($0)) } }
                        TextField("一句话描述", text: $desc)
                        TextEditor(text: $body_).frame(height: 80).border(Color.secondary.opacity(0.3))
                        Button("保存") {
                            do { try mem.write(name: name, type: type, description: desc, body: body_); adding = false; name = ""; desc = ""; body_ = "" }
                            catch { model.lastError = error.localizedDescription }
                        }
                    }
                    .padding(8).background(Color.secondary.opacity(0.06))
                }
                if records.isEmpty { Text("暂无记忆").foregroundStyle(.secondary) }
                ForEach(records) { r in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(r.name).bold()
                            Text(memoryTypeLabel(r.type)).font(.caption2).padding(.horizontal, 5).background(Capsule().fill(Color.accentColor.opacity(0.15)))
                            Spacer()
                            Button { mem.delete(r.filename) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                        }
                        Text(r.description).font(.caption).foregroundStyle(.secondary)
                        if selected == r.filename { Text(r.body).font(.callout).textSelection(.enabled) }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
                    .onTapGesture { selected = selected == r.filename ? nil : r.filename }
                }
            }
            .padding(12)
        }
    }
}

// MARK: - Skills (s07)

struct SkillEditorSession: Identifiable, Equatable {
    let id: UUID
    let isNew: Bool
    let directoryName: String
    let fileURL: URL
    let initialText: String

    init(isNew: Bool, directoryName: String, fileURL: URL, initialText: String) {
        self.id = UUID()
        self.isNew = isNew
        self.directoryName = directoryName
        self.fileURL = fileURL
        self.initialText = initialText
    }
}

private struct DefinitionDeleteButton: View {
    let title: String
    let details: String
    let busy: Bool
    let action: () throws -> Void

    // Keep the exact source and action the user saw, even if a same-name row refreshes.
    private struct Request {
        let title: String
        let details: String
        let action: () throws -> Void
    }
    @State private var request: Request?
    @State private var errorMessage: String?

    var body: some View {
        Button(role: .destructive) {
            request = Request(title: title, details: details, action: action)
        } label: { Image(systemName: "trash") }
        .buttonStyle(.borderless)
        .disabled(busy)
        .help(busy ? "运行中，暂不能删除" : title)
        .accessibilityLabel(Text(title))
        .alert(request?.title ?? title, isPresented: Binding(
            get: { request != nil }, set: { if !$0 { request = nil } }
        ), presenting: request) { item in
            Button("移到废纸篓", role: .destructive) {
                do { try item.action() }
                catch { errorMessage = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        } message: { item in Text(item.details) }
        .alert("删除失败", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) { Button("好", role: .cancel) {} } message: { Text(errorMessage ?? "") }
    }
}

@MainActor
private func definitionBusy(_ model: AppModel, _ h: Harness, global: Bool = false) -> Bool {
    if global {
        return model.harnesses.values.contains { definitionBusy(model, $0) }
    }
    return model.isWorkspaceRunning(h.workspace.path) || h.workflows.isRunning
}

struct SkillsPanel: View {
    @EnvironmentObject var model: AppModel
    @State private var expanded: String?
    @State private var newName = ""
    @State private var nameError: String?
    @State private var editor: SkillEditorSession?

    var body: some View {
        let _ = model.stateVersion
        let h = model.harness
        let loader = h.skills
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader(title: "技能", subtitle: "系统提示里只放清单，用到时 load_skill 再展开全文")
                HStack {
                    Button("刷新") { loader.scan(); model.bump() }
                    Button("打开工作区技能目录") { open(model.harness.workspace.appendingPathComponent("skills")) }
                    Button("全局目录") { open(model.globalSkillsDir) }
                }
                HStack {
                    TextField("新技能名（英文）", text: $newName)
                        .onChange(of: newName) { _, _ in nameError = nil }
                    Button("新建") { startNewSkill() }.disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let nameError {
                    Text(nameError).font(.caption).foregroundStyle(.red)
                }
                if loader.all.isEmpty { Text("没有技能。点「新建」在应用内编写 skills/<名称>/SKILL.md（需带 name/description 头）。").font(.callout).foregroundStyle(.secondary) }
                ForEach(loader.all) { s in
                    let file = URL(fileURLWithPath: s.path)
                    let global = file.deletingLastPathComponent().deletingLastPathComponent().path == model.globalSkillsDir.path
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(s.name).bold()
                            if global { Text("全局").font(.caption2).foregroundStyle(.secondary) }
                            Spacer()
                            Button { editor = editSession(s) } label: { Image(systemName: "square.and.pencil") }
                                .buttonStyle(.borderless)
                                .help("在应用内编辑")
                            DefinitionDeleteButton(
                                title: "删除\(global ? "全局" : "工作区")技能「\(s.name)」？",
                                details: (global ? "此操作影响所有工作区。" : "") + "仅移走 SKILL.md，保留目录及其他文件。\n\(file.path)",
                                busy: definitionBusy(model, h, global: global)
                            ) {
                                guard model.harness === h, !definitionBusy(model, h, global: global) else {
                                    throw ToolError("工作区已切换或正在运行，请稍后重试")
                                }
                                let root = global ? model.globalSkillsDir : h.workspace.appendingPathComponent("skills")
                                try SkillDocument.trash(s, in: root)
                                for target in model.harnesses.values where global || target === h {
                                    target.skills.scan()
                                }
                                expanded = nil
                                model.bump()
                            }
                        }
                        Text(s.description).font(.caption).foregroundStyle(.secondary)
                        if expanded == s.name {
                            Text(s.content).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
                    .onTapGesture { expanded = expanded == s.name ? nil : s.name }
                }
            }.padding(12)
        }
        .sheet(item: $editor) { session in
            SkillEditorView(session: session) {
                loader.scan()
                model.bump()
            }
        }
    }

    private func open(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    private func startNewSkill() {
        nameError = nil
        let name: String
        do { name = try SkillDocument.validatedName(newName) } catch {
            nameError = error.localizedDescription
            return
        }
        let file = SkillDocument.fileURL(workspace: model.harness.workspace, name: name)
        if FileManager.default.fileExists(atPath: file.path) {
            nameError = SkillDocumentError.alreadyExists.errorDescription
            return
        }
        editor = SkillEditorSession(isNew: true, directoryName: name, fileURL: file, initialText: SkillDocument.template(name: name))
        newName = ""
    }

    private func editSession(_ s: SkillInfo) -> SkillEditorSession {
        let url = URL(fileURLWithPath: s.path)
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? s.content
        return SkillEditorSession(isNew: false, directoryName: url.deletingLastPathComponent().lastPathComponent, fileURL: url, initialText: text)
    }
}

struct SkillEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let session: SkillEditorSession
    var onSaved: () -> Void

    @State private var text: String
    @State private var error: String?
    @State private var confirmDiscard = false

    init(session: SkillEditorSession, onSaved: @escaping () -> Void) {
        self.session = session
        self.onSaved = onSaved
        _text = State(initialValue: session.initialText)
    }

    private var isDirty: Bool { text != session.initialText }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(session.isNew ? "新建技能「\(session.directoryName)」" : "编辑技能「\(session.directoryName)」")
                .font(.headline)
            Text("在下面编辑完整的 SKILL.md，包括开头的 YAML 头信息。保存后会立刻出现在技能列表里。")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text(session.fileURL.path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            TextEditor(text: $text)
                .font(.system(size: 13, design: .monospaced))
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.35)))
                .frame(minWidth: 620, minHeight: 340)
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消") { requestClose() }
                Button("保存") { save() }
                    .keyboardShortcut("s", modifiers: .command)
            }
        }
        .padding(20)
        .frame(minWidth: 680, minHeight: 500)
        .interactiveDismissDisabled(isDirty)
        .confirmationDialog("有未保存的更改，要放弃吗？", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("放弃更改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        }
    }

    private func requestClose() {
        if isDirty { confirmDiscard = true } else { dismiss() }
    }

    private func save() {
        error = nil
        do {
            try SkillDocument.save(text, to: session.fileURL, overwrite: !session.isNew)
            onSaved()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Schedule (s12)

struct SchedulePanel: View {
    @EnvironmentObject var model: AppModel
    @State private var cron = "0 9 * * 1-5"
    @State private var prompt = ""
    @State private var recurring = true
    @State private var mode: CronMode = .isolated
    @State private var expandedRun: String?

    var body: some View {
        let _ = model.stateVersion
        let sched = model.harness.cron
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader(title: "定时任务", subtitle: "5 段 cron（分 时 日 月 周，本地时间）；默认独立新上下文运行，不污染聊天会话")
                TextField("cron 表达式", text: $cron).font(.callout.monospaced())
                if let err = Cron.validate(cron) { Text(err).font(.caption).foregroundStyle(.red) }
                TextField("要执行的提示", text: $prompt)
                Picker("执行方式", selection: $mode) {
                    ForEach(CronMode.allCases) { m in Text(m.displayName).tag(m) }
                }
                Toggle("重复执行", isOn: $recurring)
                Button("添加") {
                    do {
                        let sid = mode == .session ? model.selectedSession?.id : nil
                        _ = try sched.schedule(cron: cron, prompt: prompt, recurring: recurring, mode: mode, sessionID: sid)
                        prompt = ""
                    } catch { model.lastError = error.localizedDescription }
                }.disabled(Cron.validate(cron) != nil || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Divider()
                if sched.jobs.isEmpty { Text("暂无定时任务").foregroundStyle(.secondary) }
                ForEach(sched.jobs) { j in
                    let running = model.harness.isCronRunning(j.id)
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(j.cron).font(.callout.monospaced().bold())
                                    .foregroundStyle(j.enabled ? .primary : .secondary)
                                Text(j.mode.shortLabel)
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                                if !j.enabled {
                                    Text("已禁用")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.orange.opacity(0.15)))
                                }
                                if running { ProgressView().controlSize(.small) }
                            }
                            Text(j.prompt).font(.callout)
                                .foregroundStyle(j.enabled ? .primary : .secondary)
                            Text("\(j.enabled ? "已启用" : "已禁用") · \(j.recurring ? "重复" : "一次") · \(j.durable ? "持久" : "仅本次运行") · 上次 \(j.lastFired ?? "未触发")").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        HStack(spacing: 6) {
                            if running {
                                Button("停止", role: .destructive) { model.harness.stopCronRun(j.id) }
                                    .controlSize(.small)
                            } else {
                                Button("立即运行") { model.harness.triggerCronNow(j.id) }
                                    .controlSize(.small)
                            }
                            Button(j.enabled ? "禁用" : "启用") { model.harness.setCronEnabled(j.id, enabled: !j.enabled) }
                                .controlSize(.small)
                            Button { model.harness.cancelCron(j.id) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(j.enabled ? 0.07 : 0.04)))
                }
                if !sched.runs.isEmpty {
                    Divider()
                    Text("最近执行记录").font(.subheadline.bold())
                    ForEach(sched.runs.prefix(20)) { r in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                if r.status == "running" {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: r.status == "completed" ? "checkmark.circle.fill" : r.status == "failed" ? "xmark.circle.fill" : "minus.circle")
                                        .foregroundStyle(r.status == "completed" ? .green : r.status == "failed" ? .red : .secondary)
                                }
                                Text(r.jobID).font(.caption.monospaced())
                                Text(r.mode.shortLabel).font(.caption2).foregroundStyle(.secondary)
                                Spacer()
                                Text(r.startedAt, format: .dateTime.month().day().hour().minute().second())
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            if !r.summary.isEmpty {
                                Text(r.summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(expandedRun == r.id ? nil : 2)
                                    .textSelection(.enabled)
                            }
                            if r.usage.input + r.usage.output > 0 {
                                Text("tokens \(r.usage.input)/\(r.usage.output)")
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.05)))
                        .onTapGesture { expandedRun = expandedRun == r.id ? nil : r.id }
                    }
                }
            }.padding(12)
        }
    }
}

// MARK: - Background (s11)

struct BackgroundPanel: View {
    @EnvironmentObject var model: AppModel
    @State private var expanded: String?
    var body: some View {
        let _ = model.stateVersion
        let bg = model.harness.background
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader(title: "后台任务", subtitle: "bash(run_in_background) 启动；完成后结果在下一次模型调用前注入")
                if bg.all.isEmpty { Text("暂无后台任务").foregroundStyle(.secondary) }
                ForEach(bg.all.reversed()) { j in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(j.id).font(.caption.monospaced())
                            Text(j.status).font(.caption).foregroundStyle(j.status == "completed" ? .green : j.status == "running" ? .blue : .red)
                            Spacer()
                            if j.status == "running" {
                                ProgressView().controlSize(.small)
                                Button("取消") { bg.cancel(j.id) }
                            }
                        }
                        Text(j.command).font(.callout.monospaced()).lineLimit(3)
                        if expanded == j.id && !j.output.isEmpty {
                            ScrollView { Text(j.output).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 240)
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
                    .onTapGesture { expanded = expanded == j.id ? nil : j.id }
                }
            }.padding(12)
        }
    }
}

// MARK: - Team (s13)

struct TeamPanel: View {
    @EnvironmentObject var model: AppModel
    @State private var name = ""
    @State private var role = ""
    @State private var prompt = ""
    @State private var message = ""
    @State private var to = "lead"
    @State private var requirePlan = false

    var body: some View {
        let _ = model.stateVersion
        let team = model.harness.team!
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader(title: "团队", subtitle: "常驻队友自动认领可开始的任务；绑定工作树的任务在独立目录里做")
                DisclosureGroup("手动创建队友") {
                    TextField("名字（英文）", text: $name)
                    TextField("角色", text: $role)
                    TextField("第一条指示", text: $prompt)
                    Toggle("先提交计划，批准后才能改文件/执行命令", isOn: $requirePlan)
                    Button("创建") {
                        let r = team.spawn(name: name, role: role, prompt: prompt.isEmpty ? "Introduce yourself briefly, then wait for tasks." : prompt, requirePlan: requirePlan)
                        if r.hasPrefix("Error") { model.lastError = r } else { name = ""; role = ""; prompt = "" }
                    }.disabled(name.isEmpty || role.isEmpty)
                }
                PlanReviewSection()
                if team.all.isEmpty { Text("暂无队友。智能体可用 spawn_teammate 创建。").foregroundStyle(.secondary) }
                ForEach(team.all) { m in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(m.name).bold()
                            Text(m.role).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if team.gate(m.name) != "not_required" { Text("计划：" + planGateLabel(team.gate(m.name))).font(.caption2).padding(.horizontal, 5).background(Capsule().fill(Color.orange.opacity(0.18))) }
                            Text(m.status == "working" ? "工作中" : m.status == "idle" ? "空闲" : m.status == "waiting_approval" ? "等待审批" : "已停止").font(.caption)
                            if m.status != "stopped" { Button("停止") { _ = team.requestShutdown(m.name) } }
                        }
                        if let t = m.currentTask { Text("任务 \(t)").font(.caption.monospaced()) }
                        if !m.lastResult.isEmpty { Text(m.lastResult).font(.caption).lineLimit(4).foregroundStyle(.secondary) }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
                }
                if !team.all.isEmpty {
                    HStack {
                        Picker("发给", selection: $to) {
                            Text("lead").tag("lead")
                            ForEach(team.all) { Text($0.name).tag($0.name) }
                        }.frame(width: 140)
                        TextField("消息", text: $message)
                        Button("发送") { team.bus.send(from: "user", to: to, content: message); message = "" }.disabled(message.isEmpty)
                    }
                }
                Divider()
                Text("邮箱记录").font(.subheadline.bold())
                ForEach(team.bus.history.suffix(40).reversed()) { m in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(m.from) → \(m.to) · \(messageTypeLabel(m.type))").font(.caption.bold())
                        Text(m.content).font(.caption).lineLimit(5).textSelection(.enabled)
                    }
                }
            }.padding(12)
        }
    }
}

// MARK: - Workflow (s16)

struct WorkflowPanel: View {
    var workflowName: String? = nil
    @EnvironmentObject var model: AppModel
    @State private var argsText = ""
    @State private var running: String?
    @State private var output = ""
    @State private var outputFailed = false

    var body: some View {
        let _ = model.stateVersion
        let h = model.harness
        let rt = h.workflows
        let scan = rt.scan()
        let entries = scan.entries
        let visible = entries.filter { workflowName == nil || $0.id == workflowName }
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader(title: "工作流", subtitle: "保存在工作区 workflows/*.json；每步结果写入日志，失败可从断点续跑")
                HStack {
                    Button("刷新") { rt.loadRuns(); model.bump() }
                    Button("新建模板") {
                        do {
                            let url = try rt.createTemplate()
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                            model.bump()
                        } catch { output = error.localizedDescription; outputFailed = true }
                    }.disabled(running != nil)
                    Button("打开 workflows 目录") {
                        try? FileManager.default.createDirectory(at: rt.workflowsDir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(rt.workflowsDir)
                    }
                }
                if entries.isEmpty && scan.issues.isEmpty {
                    Text("还没有工作流。点「新建模板」生成一个可编辑的 JSON，或把工作流 JSON 放进 workflows/ 目录。在设置里开启工作流工具后，AI 也可以调用。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(scan.issues) { issue in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("无法使用：\(issue.file.lastPathComponent)").font(.caption.bold()).foregroundStyle(.red)
                        Text(issue.message).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if !entries.isEmpty {
                    Text("参数（JSON 对象，留空表示不传）").font(.caption)
                    TextEditor(text: $argsText).font(.caption.monospaced()).frame(height: 80).border(Color.secondary.opacity(0.3))
                }
                if visible.isEmpty && !entries.isEmpty { Text("未找到该工作流。").foregroundStyle(.secondary) }
                ForEach(visible) { entry in
                    let d = entry.definition
                    let required = WorkflowRuntime.requiredArgs(d)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(d.name).bold()
                            Spacer()
                            Button(running == d.name ? "运行中…" : "运行") { run(d.name, resume: nil) }.disabled(running != nil)
                            DefinitionDeleteButton(
                                title: "删除工作流「\(d.name)」？",
                                details: "仅移走工作流定义，保留运行记录和日志。\n\(entry.file.path)",
                                busy: running != nil || definitionBusy(model, h)
                            ) {
                                guard model.harness === h, running == nil, !definitionBusy(model, h) else {
                                    throw ToolError("工作区已切换或正在运行，请稍后重试")
                                }
                                try rt.trash(entry)
                                output = ""
                                model.bump()
                            }
                        }
                        Text(d.description).font(.caption).foregroundStyle(.secondary)
                        Text(d.phases.map { "\($0.name)(\($0.steps.count))" }.joined(separator: " → ")).font(.caption.monospaced())
                        if !required.isEmpty {
                            HStack {
                                Text("需要参数：\(required.joined(separator: ", "))").font(.caption2).foregroundStyle(.secondary)
                                Button("填入参数模板") {
                                    argsText = JSONValue.object(Dictionary(uniqueKeysWithValues: required.map { ($0, JSONValue.string("")) })).jsonString(pretty: true)
                                }.buttonStyle(.link).font(.caption2)
                            }
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
                }
                if !output.isEmpty {
                    Text(outputFailed ? "失败" : "结果").font(.subheadline.bold()).foregroundStyle(outputFailed ? .red : .primary)
                    Text(output).font(.caption.monospaced()).textSelection(.enabled)
                }
                Divider()
                Text("运行记录").font(.subheadline.bold())
                if rt.runs.isEmpty { Text("暂无").font(.caption).foregroundStyle(.secondary) }
                ForEach(rt.runs.prefix(20)) { r in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(r.runId).font(.caption2.monospaced()).lineLimit(1)
                            Spacer()
                            Text(r.status).font(.caption).foregroundStyle(r.status == "completed" ? .green : r.status == "failed" ? .red : .blue)
                            if r.status == "failed", entries.contains(where: { $0.id == r.workflowName }) { Button("续跑") { run(r.workflowName, resume: r.runId) }.disabled(running != nil) }
                        }
                        Text("新调用 \(r.agents) · 复用 \(r.cachedAgents)\(r.error.map { " · \($0)" } ?? "")").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }.padding(12)
        }
    }

    private func run(_ name: String, resume: String?) {
        // Resuming reuses the original run's arguments; the panel's text only applies to a new run.
        var args = JSONValue.object([:])
        let text = argsText.trimmingCharacters(in: .whitespacesAndNewlines)
        if resume == nil, !text.isEmpty {
            guard let parsed = JSONValue.parse(text), parsed.objectValue != nil else {
                output = "参数不是有效的 JSON 对象，例如 {\"changes\": \"…\"}"
                outputFailed = true
                return
            }
            args = parsed
        }
        running = name
        output = ""
        outputFailed = false
        Task {
            model.applyProvider()
            do {
                let raw = try await model.harness.workflows.run(name: name, args: args, resumeFrom: resume)
                output = JSONValue.parse(raw)?["result"]?.stringValue ?? raw
            } catch {
                output = error.localizedDescription
                outputFailed = true
            }
            running = nil
        }
    }
}

// MARK: - Approvals (s03)

struct ApprovalsPanel: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let _ = model.stateVersion
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader(title: "审批", subtitle: "优先级：禁止规则 > 风险/越界询问 > 前缀白名单")
                Picker("权限模式", selection: Binding(get: { model.config.settings.permissionMode },
                                                  set: { var s = model.config.settings; s.permissionMode = $0; model.updateSettings(s) })) {
                    ForEach(PermissionMode.allCases) { Text($0.displayName).tag($0) }
                }
                Toggle("启用系统级终端沙箱（sandbox-exec）", isOn: Binding(
                    get: { model.config.settings.sandboxEnabled },
                    set: { var s = model.config.settings; s.sandboxEnabled = $0; model.updateSettings(s) }
                ))
                .font(.callout)
                if model.pendingApprovals.isEmpty { Text("没有待审批的操作").foregroundStyle(.secondary) }
                ForEach(model.pendingApprovals) { ApprovalCard(pending: $0) }
                PlanReviewSection()
                Divider()
                Text("始终允许的命令前缀").font(.subheadline.bold())
                let prefixes = model.config.settings.allowedCommandPrefixes
                if prefixes.isEmpty { Text("无（可在审批卡片点击「始终允许前缀」或前往 设置 → 沙箱与权限 添加）").foregroundStyle(.secondary).font(.caption) }
                ForEach(prefixes, id: \.self) { pfx in
                    HStack {
                        Text(pfx).font(.caption.monospaced())
                        Spacer()
                        Button("撤销") {
                            var s = model.config.settings
                            s.allowedCommandPrefixes.removeAll { $0 == pfx }
                            model.updateSettings(s)
                        }
                    }
                }
                Divider()
                Text("本次运行始终允许的工具").font(.subheadline.bold())
                let allowed = model.harness.alwaysAllowed.sorted()
                if allowed.isEmpty { Text("无").foregroundStyle(.secondary).font(.caption) }
                ForEach(allowed, id: \.self) { t in
                    HStack {
                        Text(t).font(.caption.monospaced())
                        Spacer()
                        Button("撤销") { model.harness.alwaysAllowed.remove(t); model.bump() }
                    }
                }
                Divider()
                Text("禁止列表").font(.subheadline.bold())
                let customDenied = model.config.settings.deniedCommandPrefixes
                Text((PermissionPolicy.denyList + customDenied).joined(separator: "  ·  "))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
            }.padding(12)
        }
    }
}

// MARK: - Activity (s04 hooks + everything)

struct ActivityPanel: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PanelHeader(title: "活动日志", subtitle: "子智能体、队友、后台、定时、压缩、记忆等事件").padding([.horizontal, .top], 12)
            Text("已注册钩子：" + model.harness.hooks.registeredNames.map { "\($0.0.rawValue):\($0.1)" }.joined(separator: "  "))
                .font(.caption2.monospaced()).foregroundStyle(.secondary).padding(.horizontal, 12)
            List(model.activity.reversed()) { e in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(e.source).font(.caption.bold())
                        Spacer()
                        Text(e.date, format: .dateTime.hour().minute().second()).font(.caption2).foregroundStyle(.secondary)
                    }
                    Text(e.text).font(.caption).textSelection(.enabled)
                }
            }
        }
    }
}


func memoryTypeLabel(_ t: String) -> String {
    switch t {
    case "user": return "用户"
    case "feedback": return "反馈"
    case "project": return "项目"
    case "reference": return "参考"
    default: return t
    }
}


func planGateLabel(_ g: String) -> String {
    switch g {
    case "required": return "需先提交"
    case "pending": return "待审批"
    case "approved": return "已批准"
    case "rejected": return "已驳回"
    default: return g
    }
}

func messageTypeLabel(_ t: String) -> String {
    switch t {
    case "message": return "消息"
    case "result": return "结果"
    case "shutdown_request": return "请求关闭"
    case "plan_request": return "要求提交计划"
    case "plan_approval_request": return "计划待审批"
    case "plan_approval_response": return "计划审批结果"
    default: return t
    }
}

// MARK: - Teammate plan approval (s13)

struct PlanReviewSection: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let _ = model.stateVersion
        let team = model.harness.team!
        let pending = team.pendingPlans
        let decided = team.planRequests.filter { $0.status != "pending" }.suffix(8).reversed()
        VStack(alignment: .leading, spacing: 8) {
            Text("队友计划审批" + (pending.isEmpty ? "" : "（\(pending.count) 待处理）")).font(.subheadline.bold())
            if pending.isEmpty { Text("没有待审批的计划").font(.caption).foregroundStyle(.secondary) }
            ForEach(pending) { PlanReviewCard(request: $0) }
            if !decided.isEmpty {
                DisclosureGroup("最近的审批记录") {
                    ForEach(Array(decided)) { r in
                        HStack(alignment: .top) {
                            Image(systemName: r.status == "approved" ? "checkmark.circle.fill" : r.status == "rejected" ? "xmark.circle.fill" : "minus.circle")
                                .foregroundStyle(r.status == "approved" ? .green : r.status == "rejected" ? .red : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(r.teammate) · \(r.id)").font(.caption.monospaced())
                                Text(r.plan).font(.caption).lineLimit(3).foregroundStyle(.secondary)
                                if !r.feedback.isEmpty { Text("意见：\(r.feedback)").font(.caption) }
                            }
                        }
                    }
                }.font(.caption)
            }
        }
    }
}

struct PlanReviewCard: View {
    @EnvironmentObject var model: AppModel
    let request: PlanRequest
    @State private var feedback = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "list.clipboard").foregroundStyle(.orange)
                Text("\(request.teammate) 提交了计划").bold()
                Spacer()
                if let t = request.taskID { Text(t).font(.caption2.monospaced()).foregroundStyle(.secondary) }
            }
            ScrollView { Text(request.plan).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 180)
            TextField("给队友的意见（可选；驳回时建议填写）", text: $feedback)
            HStack {
                Spacer()
                Button("驳回", role: .destructive) { review(false) }
                Button("批准") { review(true) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.1)))
    }

    private func review(_ approve: Bool) {
        let r = model.harness.team.reviewPlan(id: request.id, approve: approve, feedback: feedback)
        if r.hasPrefix("Request") { model.lastError = r }
        model.bump()
    }
}
