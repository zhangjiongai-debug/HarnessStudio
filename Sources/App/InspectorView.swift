import AppKit
import SwiftUI

struct InspectorView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let _ = model.stateVersion
        Group {
            switch model.inspectorTab {
            case .plan: PlanPanel()
            case .changes: ChangesPanel()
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
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Narrow icon-only activity rail pinned to the right edge of the window.
/// Hovering slides a floating drawer out to the left with full labels; clicking an item toggles its panel.
struct InspectorRailView: View {
    static let collapsedWidth: CGFloat = InspectorRailLayout.collapsedWidth
    static let expandedWidth: CGFloat = InspectorRailLayout.expandedWidth

    var forceExpanded: Bool = false
    @EnvironmentObject var model: AppModel
    @State private var hovering = false

    private var isExpanded: Bool {
        hovering || forceExpanded
    }

    private func badgeCount(_ tab: InspectorTab) -> Int {
        let plans = model.pendingPlanCount
        switch tab {
        case .approvals: return model.pendingApprovals.count + plans
        case .team: return plans
        default: return 0
        }
    }

    var body: some View {
        let _ = model.stateVersion
        let currentWidth = InspectorRailLayout.displayWidth(isHovered: hovering, forceExpanded: forceExpanded)
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(InspectorTab.allCases) { tab in
                    railButton(tab, isExpanded: isExpanded)
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
        }
        .frame(width: currentWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .clipped()
        .background {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                    .opacity(isExpanded ? 0.88 : 1.0)
                if isExpanded {
                    Rectangle().fill(.regularMaterial)
                } else {
                    Color.primary.opacity(0.025)
                }
            }
        }
        .background(
            RailHoverTracker { next in
                guard hovering != next else { return }
                withAnimation(.easeOut(duration: 0.16)) {
                    hovering = next
                }
            }
        )
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
        }
        .shadow(color: .black.opacity(isExpanded ? 0.16 : 0), radius: 12, x: -4, y: 0)
        .accessibilityIdentifier(InspectorRailLayout.railAccessibilityID)
    }

    @ViewBuilder
    private func railButton(_ tab: InspectorTab, isExpanded: Bool) -> some View {
        let isActive = model.showInspector && model.inspectorTab == tab
        let count = badgeCount(tab)
        let rowWidth = (isExpanded ? Self.expandedWidth : Self.collapsedWidth) - 12
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                model.toggleInspectorTab(tab)
            }
        } label: {
            HStack(spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: tab.icon)
                        .font(.system(size: tab == .team ? 11.5 : 13.5, weight: isActive ? .semibold : .regular))
                        .frame(width: 20, height: 20, alignment: .center)
                    if count > 0 && !isExpanded {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 6.5, height: 6.5)
                            .offset(x: 2.5, y: -1.5)
                    }
                }
                Text(tab.title)
                    .font(.system(size: 12.5, weight: isActive ? .semibold : .regular))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .opacity(isExpanded ? 1 : 0)
                Spacer(minLength: 0)
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange))
                        .opacity(isExpanded ? 1 : 0)
                }
            }
            .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.78))
            .padding(.horizontal, 6)
            .frame(width: rowWidth, height: 32, alignment: .leading)
            .clipped()
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isActive ? Color.accentColor.opacity(0.14) : Color.clear)
            )
            .overlay(alignment: .leading) {
                if isActive {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 2.5, height: 15)
                }
            }
            .hoverFill(RoundedRectangle(cornerRadius: 7, style: .continuous), opacity: isActive ? 0.04 : 0.08)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.title)
        .accessibilityIdentifier(InspectorRailLayout.itemAccessibilityID(tab))
    }
}

/// AppKit tracking region for the floating right rail: expands immediately on pointer entry and
/// verifies pointer exit after a brief debounce so layout animations never cause hover flicker.
private struct RailHoverTracker: NSViewRepresentable {
    var onChange: (Bool) -> Void

    func makeNSView(context: Context) -> RailTrackerView {
        let view = RailTrackerView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: RailTrackerView, context: Context) {
        view.onChange = onChange
    }

    final class RailTrackerView: NSView {
        var onChange: (Bool) -> Void = { _ in }
        private var exitWorkItem: DispatchWorkItem?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            ))
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.syncInitial() }
        }

        override func mouseEntered(with event: NSEvent) {
            exitWorkItem?.cancel()
            exitWorkItem = nil
            onChange(true)
        }

        override func mouseExited(with event: NSEvent) {
            exitWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if let window = self.window, window.isVisible {
                    let local = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                    if self.bounds.contains(local) { return }
                }
                self.onChange(false)
            }
            exitWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: item)
        }

        private func syncInitial() {
            guard let window, window.isVisible else { return }
            let inside = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
            if inside { onChange(true) }
        }
    }
}

/// Draggable vertical divider on the left edge of the expanded inspector panel.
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

// MARK: - Plan (s05 + s17)

struct PlanPanel: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let s = model.selectedSession {
                    PlanContent(session: s)
                }
            }
            .padding(12)
        }
    }
}

struct PlanContent: View {
    @ObservedObject var session: SessionController
    var body: some View {
        PanelHeader(title: "待办计划", subtitle: "智能体通过 todo_write 维护，同时只有一项进行中")
        if session.record.todos.isEmpty {
            Text("暂无待办").foregroundStyle(.secondary)
        }
        ForEach(session.record.todos) { t in
            HStack(alignment: .top) {
                Image(systemName: t.status == "completed" ? "checkmark.square.fill" : t.status == "in_progress" ? "arrow.right.square.fill" : "square")
                    .foregroundStyle(t.status == "completed" ? .green : t.status == "in_progress" ? .blue : .secondary)
                Text(t.content).strikethrough(t.status == "completed").foregroundStyle(t.status == "completed" ? .secondary : .primary)
            }
        }
        Divider()
        PanelHeader(title: "目标", subtitle: "独立评估器在智能体想停下时检查完成条件")
        Text(session.runner.goal.displayStatus()).font(.callout).textSelection(.enabled)
        let events = session.runner.goal.events.suffix(8)
        if !events.isEmpty {
            ForEach(Array(events.enumerated()), id: \.offset) { _, e in
                HStack(alignment: .top) {
                    Image(systemName: e.met ? "checkmark.seal.fill" : e.failed ? "xmark.seal" : e.active ? "arrow.clockwise" : "minus.circle")
                        .foregroundStyle(e.met ? .green : e.failed ? .red : .secondary)
                    Text(e.reason).font(.caption)
                }
            }
        }
        Divider()
        PanelHeader(title: "用量")
        let u = session.record.usage
        let cachePart = u.cacheRead > 0 ? "（缓存 \(u.cacheRead)）" : ""
        Text("输入 \(u.input)\(cachePart) · 输出 \(u.output) tokens · \(session.record.messages.count) 条消息")
            .font(.caption).foregroundStyle(.secondary)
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

struct SkillsPanel: View {
    @EnvironmentObject var model: AppModel
    @State private var expanded: String?
    @State private var newName = ""
    @State private var nameError: String?
    @State private var editor: SkillEditorSession?

    var body: some View {
        let _ = model.stateVersion
        let loader = model.harness.skills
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
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(s.name).bold()
                            Spacer()
                            Button { editor = editSession(s) } label: { Image(systemName: "square.and.pencil") }
                                .buttonStyle(.borderless)
                                .help("在应用内编辑")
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

// MARK: - MCP (s14)

struct MCPPanel: View {
    @EnvironmentObject var model: AppModel
    @State private var editing: MCPServerConfig?

    var body: some View {
        let _ = model.stateVersion
        let mcp = model.harness.mcp
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader(title: "MCP 服务", subtitle: "stdio 方式启动，工具以 mcp__服务__工具 名并入同一个工具池")
                Button("添加服务") { editing = MCPServerConfig(name: "", command: "npx", args: ["-y", "@modelcontextprotocol/server-filesystem", model.config.workspacePath]) }
                if model.config.mcpServers.isEmpty { Text("还没有配置 MCP 服务").foregroundStyle(.secondary) }
                ForEach(model.config.mcpServers) { cfg in
                    let state = mcp.state(cfg.name)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(cfg.name).bold()
                            Spacer()
                            if case .connected = state {
                                Button("断开") { mcp.disconnect(cfg.name) }
                            } else if state == .connecting {
                                ProgressView().controlSize(.small)
                            } else {
                                Button("连接") { Task { await mcp.connect(cfg.name) } }
                            }
                            Button { editing = cfg } label: { Image(systemName: "pencil") }.buttonStyle(.borderless)
                            Button { mcp.disconnect(cfg.name); model.setMCPServers(model.config.mcpServers.filter { $0.id != cfg.id }) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                        }
                        Text(([cfg.command] + cfg.args).joined(separator: " ")).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                        Text(state.label).font(.caption).foregroundStyle(stateColor(state))
                        ForEach(mcp.tools[cfg.name] ?? [], id: \.name) { t in
                            Text("• \(MCPNames.toolName(server: cfg.name, tool: t.name))").font(.caption.monospaced())
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
                }
            }.padding(12)
        }
        .sheet(item: $editing) { cfg in MCPEditor(config: cfg) { saved in
            var list = model.config.mcpServers
            if let i = list.firstIndex(where: { $0.id == saved.id }) { list[i] = saved } else { list.append(saved) }
            model.setMCPServers(list)
        } }
    }

    private func stateColor(_ s: MCPConnectionState) -> Color {
        switch s { case .connected: return .green; case .failed: return .red; default: return .secondary }
    }
}

struct MCPEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var config: MCPServerConfig
    var onSave: (MCPServerConfig) -> Void
    @State private var argsText = ""
    @State private var envText = ""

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
            Toggle("启动时自动连接", isOn: $config.autoConnect)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    config.args = argsText.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    var env: [String: String] = [:]
                    for line in envText.components(separatedBy: "\n") {
                        let p = line.split(separator: "=", maxSplits: 1).map(String.init)
                        if p.count == 2 { env[p[0].trimmingCharacters(in: .whitespaces)] = p[1] }
                    }
                    config.env = env
                    onSave(config)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(config.name.isEmpty || config.command.isEmpty)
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
    @EnvironmentObject var model: AppModel
    @State private var argsText = "{\n  \"changes\": \"\"\n}"
    @State private var running: String?
    @State private var output = ""

    var body: some View {
        let _ = model.stateVersion
        let rt = model.harness.workflows
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader(title: "工作流", subtitle: "保存在工作区 workflows/*.json；每步结果写入日志，失败可从断点续跑")
                Button("打开 workflows 目录") {
                    try? FileManager.default.createDirectory(at: rt.workflowsDir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(rt.workflowsDir)
                }
                Text("参数（JSON）").font(.caption)
                TextEditor(text: $argsText).font(.caption.monospaced()).frame(height: 80).border(Color.secondary.opacity(0.3))
                ForEach(rt.definitions) { d in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(d.name).bold()
                            if d.builtin == true { Text("内置").font(.caption2).foregroundStyle(.secondary) }
                            Spacer()
                            Button(running == d.name ? "运行中…" : "运行") { run(d.name, resume: nil) }.disabled(running != nil)
                        }
                        Text(d.description).font(.caption).foregroundStyle(.secondary)
                        Text(d.phases.map { "\($0.name)(\($0.steps.count))" }.joined(separator: " → ")).font(.caption.monospaced())
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
                }
                if !output.isEmpty {
                    Text("结果").font(.subheadline.bold())
                    Text(output).font(.caption.monospaced()).textSelection(.enabled)
                }
                Divider()
                Text("运行记录").font(.subheadline.bold())
                ForEach(rt.runs.prefix(20)) { r in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(r.runId).font(.caption2.monospaced()).lineLimit(1)
                            Spacer()
                            Text(r.status).font(.caption).foregroundStyle(r.status == "completed" ? .green : r.status == "failed" ? .red : .blue)
                            if r.status == "failed" { Button("续跑") { run(r.workflowName, resume: r.runId) }.disabled(running != nil) }
                        }
                        Text("新调用 \(r.agents) · 复用 \(r.cachedAgents)\(r.error.map { " · \($0)" } ?? "")").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }.padding(12)
        }
    }

    private func run(_ name: String, resume: String?) {
        running = name
        output = ""
        let args = JSONValue.parse(argsText) ?? .object([:])
        Task {
            model.applyProvider()
            do { output = try await model.harness.workflows.run(name: name, args: args, resumeFrom: resume) }
            catch { output = error.localizedDescription }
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
