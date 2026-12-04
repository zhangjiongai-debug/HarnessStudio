import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(columnVisibility: $columnVisibility)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
        } detail: {
            if let session = model.selectedSession {
                ChatView(session: session)
                    .id(session.id)
            } else {
                Text("选择或新建一个会话").foregroundStyle(.secondary)
            }
        }
        .inspector(isPresented: $model.showInspector) {
            InspectorView()
                .inspectorColumnWidth(min: 320, ideal: 400, max: 620)
        }
        .toolbar { windowToolbar }
        .onReceive(NotificationCenter.default.publisher(for: .harnessToggleSidebar)) { _ in
            withAnimation(.easeInOut(duration: 0.18)) {
                columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
            }
        }
        .alert("提示", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("好") { model.lastError = nil }
        } message: { Text(model.lastError ?? "") }
    }

    private var settingsToolbarLink: some View {
        SettingsLink {
            ToolbarHoverIcon(title: "设置", systemImage: "gearshape")
        }
        .buttonStyle(.plain)
        .help("设置")
    }

    private var inspectorToolbarButton: some View {
        Button {
            model.showInspector.toggle()
        } label: {
            ToolbarHoverIcon(title: "检查器", systemImage: "sidebar.right")
        }
        .buttonStyle(.plain)
        .help("显示/隐藏检查器（⌥⌘I）")
    }

    @ToolbarContentBuilder
    private var windowToolbar: some ToolbarContent {
        // macOS 26+ paints a shared glass plate behind toolbar items even at rest.
        if #available(macOS 26.0, *) {
            if columnVisibility == .detailOnly {
                // Collapsed sidebar: the in-sidebar button is gone, offer the toggle here.
                ToolbarItem(placement: .navigation) { SidebarToggleButton(columnVisibility: $columnVisibility) }
                    .sharedBackgroundVisibility(.hidden)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                settingsToolbarLink
                inspectorToolbarButton
            }
            .sharedBackgroundVisibility(.hidden)
        } else if #available(macOS 15.0, *) {
            if columnVisibility == .detailOnly {
                ToolbarItem(placement: .navigation) { SidebarToggleButton(columnVisibility: $columnVisibility) }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                settingsToolbarLink
                inspectorToolbarButton
            }
        } else {
            ToolbarItemGroup(placement: .primaryAction) {
                settingsToolbarLink
                inspectorToolbarButton
            }
        }
    }
}

/// The system sidebar toggle always paints a glass plate behind the symbol, even with the
/// pointer away. Drop it and put our own hover-only button at the top of the sidebar instead.
private struct HideDefaultSidebarToggle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbar(removing: .sidebarToggle)
        } else {
            content
        }
    }
}

/// Sidebar visibility toggle shared by the in-sidebar button and the collapsed fallback.
struct SidebarToggleButton: View {
    @Binding var columnVisibility: NavigationSplitViewVisibility

    var body: some View {
        Button(action: toggle) {
            ToolbarHoverIcon(title: "侧边栏", systemImage: "sidebar.left")
        }
        .buttonStyle(.plain)
        .help("显示/隐藏侧边栏（⌃⌘S）")
    }

    private func toggle() {
        withAnimation(.easeInOut(duration: 0.18)) {
            columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
        }
    }
}

struct SidebarView: View {
    @EnvironmentObject var model: AppModel
    @Binding var columnVisibility: NavigationSplitViewVisibility
    @State private var renaming: UUID?
    @State private var renameText = ""

    var body: some View {
        let _ = model.stateVersion
        List(selection: $model.selectedSessionID) {
            Section("会话") {
                ForEach(model.sessions) { s in
                    SessionRow(session: s)
                        .tag(s.id)
                        .contextMenu {
                            Button("重命名") { renaming = s.id; renameText = s.record.title }
                            Button("复制") { model.duplicateSession(s.id) }
                            Divider()
                            Button("删除", role: .destructive) { model.deleteSession(s.id) }
                        }
                }
            }
            Section("任务图") {
                let tasks = model.harness.tasks.list()
                if tasks.isEmpty {
                    Text("暂无任务").foregroundStyle(.secondary).font(.caption)
                }
                ForEach(tasks) { t in
                    HStack(spacing: 6) {
                        TaskStatusIcon(status: t.status)
                        Text(t.subject).lineLimit(1)
                        Spacer()
                        if let o = t.owner { Text(o).font(.caption2).foregroundStyle(.secondary) }
                    }
                    .font(.callout)
                    .onTapGesture { model.inspectorTab = .tasks; model.showInspector = true }
                }
            }
            let mates = model.harness.team.all
            if !mates.isEmpty {
                Section("队友") {
                    ForEach(mates) { m in
                        HStack {
                            Circle().fill(m.status == "working" ? Color.green : (m.status == "idle" || m.status == "waiting_approval") ? Color.orange : Color.gray).frame(width: 7, height: 7)
                            Text(m.name)
                            Spacer()
                            Text(m.status == "working" ? "工作中" : m.status == "idle" ? "空闲" : m.status == "waiting_approval" ? "等待审批" : "已停止").font(.caption2).foregroundStyle(.secondary)
                        }
                        .onTapGesture { model.inspectorTab = .team; model.showInspector = true }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .toolbar {
            // Sidebar column header: our hover-only toggle replaces the system one, which
            // always paints a glass plate behind the symbol. AppKit centres a lone sidebar
            // toolbar item, so this lands next to the traffic lights.
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .primaryAction) {
                    SidebarToggleButton(columnVisibility: $columnVisibility)
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .primaryAction) {
                    SidebarToggleButton(columnVisibility: $columnVisibility)
                }
            }
        }
        .modifier(HideDefaultSidebarToggle())
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                Divider()
                Button { model.newSession() } label: { Label("新建会话", systemImage: "plus.bubble") }
                    .buttonStyle(.borderless)
                Button { model.revealWorkspace() } label: {
                    Label(URL(fileURLWithPath: model.config.workspacePath).lastPathComponent, systemImage: "folder")
                        .lineLimit(1)
                }
                .buttonStyle(.borderless)
                .help(model.config.workspacePath)
            }
            .padding(10)
        }
        .sheet(item: Binding(get: { renaming.map { IdentifiedUUID(id: $0) } }, set: { renaming = $0?.id })) { item in
            VStack(alignment: .leading, spacing: 12) {
                Text("重命名会话").font(.headline)
                TextField("名称", text: $renameText).frame(width: 300)
                HStack {
                    Spacer()
                    Button("取消") { renaming = nil }
                    Button("保存") {
                        if let s = model.sessions.first(where: { $0.id == item.id }) { s.record.title = renameText; s.save() }
                        renaming = nil
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(20)
        }
    }
}

struct IdentifiedUUID: Identifiable { let id: UUID }

struct SessionRow: View {
    @ObservedObject var session: SessionController
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.record.title).lineLimit(1)
                Text(session.record.updatedAt, format: .dateTime.month().day().hour().minute())
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            if session.isRunning { ProgressView().controlSize(.small) }
            if session.record.goal != nil { Image(systemName: "target").foregroundStyle(.orange).help("有活动目标") }
        }
    }
}

struct TaskStatusIcon: View {
    var status: String
    var body: some View {
        switch status {
        case "completed": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case "in_progress": Image(systemName: "circle.lefthalf.filled").foregroundStyle(.blue)
        default: Image(systemName: "circle").foregroundStyle(.secondary)
        }
    }
}
