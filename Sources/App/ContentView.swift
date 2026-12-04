import AppKit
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
        // Keep this on the split view itself. 1.0.11 only applied it on SidebarView,
        // and the system toggle (left-column gray plate) came back.
        .modifier(HideDefaultSidebarToggle())
        .background(SystemSidebarToggleHider())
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
        // No sidebar toggle in the middle column while the sidebar is open.
        // When the sidebar is collapsed, its own button is gone, so offer one here.
        let showReopen = SidebarToggleLayout.showReopenControl(sidebarHidden: columnVisibility == .detailOnly)
        if #available(macOS 26.0, *) {
            if showReopen {
                ToolbarItem(placement: .navigation) { SidebarToggleButton(columnVisibility: $columnVisibility) }
                    .sharedBackgroundVisibility(.hidden)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                settingsToolbarLink
                inspectorToolbarButton
            }
            .sharedBackgroundVisibility(.hidden)
        } else if #available(macOS 15.0, *) {
            if showReopen {
                ToolbarItem(placement: .navigation) { SidebarToggleButton(columnVisibility: $columnVisibility) }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                settingsToolbarLink
                inspectorToolbarButton
            }
        } else {
            if showReopen {
                ToolbarItem(placement: .navigation) { SidebarToggleButton(columnVisibility: $columnVisibility) }
            }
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

/// Shared by the in-sidebar button and the collapsed-sidebar fallback in the detail toolbar.
struct SidebarToggleButton: View {
    @Binding var columnVisibility: NavigationSplitViewVisibility

    var body: some View {
        Button(action: toggle) {
            ToolbarHoverIcon(title: "侧边栏", systemImage: "sidebar.left")
                .accessibilityIdentifier(SidebarToggleLayout.accessibilityID)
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

/// Hides a leftover system sidebar toggle that `toolbar(removing:)` sometimes leaves in the
/// title bar on macOS 26+, without touching our own hover-only button.
private struct SystemSidebarToggleHider: NSViewRepresentable {
    func makeNSView(context: Context) -> SentinelView { SentinelView() }
    func updateNSView(_ view: SentinelView, context: Context) { view.schedule() }

    final class SentinelView: NSView {
        func schedule() {
            DispatchQueue.main.async { [weak self] in self?.hide() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.hide() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            schedule()
        }

        func hide() {
            guard let window else { return }
            if let toolbar = window.toolbar {
                for item in toolbar.items {
                    let id = item.itemIdentifier.rawValue.lowercased()
                    if id.contains("sidebartoggle") || id.contains("togglesidebar") {
                        item.view?.isHidden = true
                        if #available(macOS 15.0, *) { item.isHidden = true }
                    }
                }
            }
            hideButtons(in: window.contentView)
            hideButtons(in: window.contentView?.superview)
        }

        private func hideButtons(in root: NSView?) {
            guard let root else { return }
            var stack: [NSView] = [root]
            while let view = stack.popLast() {
                stack.append(contentsOf: view.subviews)
                guard let button = view as? NSButton else { continue }
                if isOurToggle(button) { continue }
                if looksLikeSystemSidebarToggle(button) {
                    button.isHidden = true
                }
            }
        }

        private func isOurToggle(_ view: NSView) -> Bool {
            var current: NSView? = view
            while let c = current {
                if c.accessibilityIdentifier() == SidebarToggleLayout.accessibilityID { return true }
                current = c.superview
            }
            return false
        }

        private func looksLikeSystemSidebarToggle(_ button: NSButton) -> Bool {
            // Only match the system control's own labels — not our button's help text
            // ("显示/隐藏侧边栏（⌃⌘S）") and not every image named "sidebar.left".
            let label = (button.accessibilityLabel() ?? "").lowercased()
            let system = ["toggle sidebar", "show sidebar", "hide sidebar"]
            return system.contains(where: { label == $0 || label.hasPrefix($0) })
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
            // Left-column header, next to the traffic lights. `.navigation` (not
            // `.primaryAction`) keeps it on the leading edge of this column.
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .navigation) {
                    SidebarToggleButton(columnVisibility: $columnVisibility)
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .navigation) {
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
