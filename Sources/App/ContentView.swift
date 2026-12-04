import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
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
        // Keep this on the split view itself. 1.0.11 only applied it on SidebarView,
        // and the system toggle (left-column gray plate) came back.
        .modifier(HideDefaultSidebarToggle())
        .background(SidebarToggleInstaller { toggleSidebar() })
        .onReceive(NotificationCenter.default.publisher(for: .harnessToggleSidebar)) { _ in
            toggleSidebar()
        }
        .alert("提示", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("好") { model.lastError = nil }
        } message: { Text(model.lastError ?? "") }
    }

    private func toggleSidebar() {
        withAnimation(.easeInOut(duration: 0.18)) {
            columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
        }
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
        // The sidebar toggle is NOT a toolbar item: SwiftUI hoists sidebar-column toolbar items into
        // the middle column and duplicates them when the sidebar is hidden (1.0.12 bug). The single
        // toggle lives in a title-bar accessory (`SidebarToggleInstaller`), right of the traffic lights.
        if #available(macOS 26.0, *) {
            ToolbarItemGroup(placement: .primaryAction) {
                settingsToolbarLink
                inspectorToolbarButton
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItemGroup(placement: .primaryAction) {
                settingsToolbarLink
                inspectorToolbarButton
            }
        }
    }
}

/// The system sidebar toggle always paints a glass plate, even with the pointer away.
/// Remove it on macOS 15+ and use `SidebarToggleButton` (hover-only fill) instead.
private struct HideDefaultSidebarToggle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbar(removing: .sidebarToggle)
        } else {
            content
        }
    }
}

/// The one sidebar toggle: a hover-only button hosted in a leading title-bar accessory, so it sits
/// right of the traffic lights (inside the left column when the sidebar is shown) and stays the only
/// toggle when the sidebar is hidden.
struct SidebarToggleButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ToolbarHoverIcon(title: "侧边栏", systemImage: "sidebar.left")
        }
        .buttonStyle(.plain)
        .help("显示/隐藏侧边栏（⌃⌘S）")
        .accessibilityIdentifier(SidebarToggleLayout.accessibilityID)
        .padding(.horizontal, 2)
        .fixedSize()
    }
}

private struct SidebarToggleInstaller: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> InstallerView { InstallerView() }
    func updateNSView(_ view: InstallerView, context: Context) {
        view.action = action
        view.install()
    }

    final class InstallerView: NSView {
        var action: () -> Void = {}
        private weak var accessory: NSTitlebarAccessoryViewController?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            install()
        }

        func install() {
            // macOS 14 cannot remove the system toggle (toolbar(removing:) is macOS 15+), so there the
            // system button stays the one toggle and no accessory is added.
            guard #available(macOS 15.0, *), let window else { return }
            if let existing = window.titlebarAccessoryViewControllers.first(where: { $0.identifier?.rawValue == SidebarToggleLayout.accessoryID }) {
                (existing.view as? NSHostingView<SidebarToggleButton>)?.rootView = SidebarToggleButton(action: { [weak self] in self?.action() })
                return
            }
            let host = NSHostingView(rootView: SidebarToggleButton(action: { [weak self] in self?.action() }))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let controller = NSTitlebarAccessoryViewController()
            controller.identifier = NSUserInterfaceItemIdentifier(SidebarToggleLayout.accessoryID)
            controller.layoutAttribute = .leading
            controller.view = host
            window.addTitlebarAccessoryViewController(controller)
            accessory = controller
        }
    }
}

struct SidebarView: View {
    @EnvironmentObject var model: AppModel
    @State private var renaming: UUID?
    @State private var renameText = ""

    var body: some View {
        let _ = model.stateVersion
        List(selection: $model.selectedSessionID) {
            Section {
                ForEach(model.config.workspaces, id: \.self) { ws in
                    let active = ws == model.config.workspacePath
                    let busy = model.isWorkspaceRunning(ws)
                    let crons = model.workspaceCronCount(ws)
                    Button {
                        model.selectWorkspace(ws)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: active ? "folder.fill" : "folder")
                                .foregroundStyle(active ? Color.accentColor : Color.secondary)
                            Text(URL(fileURLWithPath: ws).lastPathComponent)
                                .fontWeight(active ? .semibold : .regular)
                                .lineLimit(1)
                            Spacer()
                            if busy {
                                ProgressView().controlSize(.small)
                            }
                            if crons > 0 {
                                HStack(spacing: 2) {
                                    Image(systemName: "clock")
                                    Text("\(crons)")
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(ws)
                    .contextMenu {
                        Button("在此工作区新建会话") { model.newSession(in: ws, select: true) }
                        Button("在 Finder 中打开") { model.revealWorkspace(ws) }
                        Divider()
                        Button("移除工作区", role: .destructive) { model.removeWorkspace(ws) }
                            .disabled(model.config.workspaces.count <= 1)
                    }
                }
            } header: {
                HStack {
                    Text("工作区")
                    Spacer()
                    Button { model.pickAndAddWorkspace() } label: { Image(systemName: "plus") }
                        .buttonStyle(.borderless)
                        .help("添加工作区")
                }
            }

            Section("会话") {
                ForEach(model.currentWorkspaceSessions) { s in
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
        // Needed on the sidebar column AND on the split view: each owns a system toggle.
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
