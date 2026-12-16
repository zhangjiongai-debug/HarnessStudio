import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic
    @AppStorage("inspector.width") private var inspectorWidth: Double = 380
    @State private var detailWidth: CGFloat = 1180

    @State private var showDetails = false

    private var effectiveInspectorWidth: CGFloat {
        let maxAllowed = max(300, detailWidth - 280)
        return min(max(CGFloat(inspectorWidth), 300), min(620, maxAllowed))
    }

    private var toolbarControls: some View {
        HStack(spacing: 4) {
            if let session = model.selectedSession {
                sessionChangesButton(session)
                let title = showDetails ? "返回对话" : "查看轨迹"
                Button { showDetails.toggle() } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(showDetails ? Color.accentColor : Color.primary)
                        .frame(width: 32, height: 30)
                        .contentShape(Rectangle())
                        .hoverFill(Circle())
                }
                .buttonStyle(.plain)
                .help(title)
                .accessibilityLabel(title)
                .accessibilityAddTraits(showDetails ? .isSelected : [])
                .accessibilityIdentifier("harnessstudio.timeline-toggle")
            }
            InspectorControls()
        }
    }

    @ViewBuilder
    private func sessionChangesButton(_ session: SessionController) -> some View {
        let _ = model.stateVersion
        let sessionDiffs = session.sessionHarness.checkpoints.sessionChanges(for: session.id)
        if !sessionDiffs.isEmpty {
            let added = sessionDiffs.reduce(0) { $0 + $1.addedLines }
            let removed = sessionDiffs.reduce(0) { $0 + $1.removedLines }
            Button {
                UserDefaults.standard.set(ChangesSubtab.session.rawValue, forKey: "inspector.changes.subtab")
                withAnimation(.easeInOut(duration: 0.16)) {
                    model.openInspectorTab(.changes)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.caption.weight(.semibold))
                    Text("\(sessionDiffs.count) 个文件改动")
                        .font(.caption.weight(.medium))
                    DiffStatLabel(added: added, removed: removed)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(Color.accentColor.opacity(0.11)))
            }
            .buttonStyle(.plain)
            .help("打开「变更与检查点」面板审阅 Diff 或一键回滚")
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 0, ideal: 260, max: .infinity)
        } detail: {
            HStack(spacing: 0) {
                Group {
                    if let session = model.selectedSession {
                        ChatView(session: session, showDetails: showDetails)
                            .id(session.id)
                    } else {
                        Text("选择或新建一个会话")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 280, maxWidth: .infinity, maxHeight: .infinity)

                if model.showInspector {
                    InspectorResizeDivider(
                        width: $inspectorWidth,
                        maxAllowed: min(620, max(300, detailWidth - 280))
                    )
                    InspectorView()
                        .frame(width: effectiveInspectorWidth)
                        .frame(maxHeight: .infinity)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .onChange(of: model.selectedSession?.id) { _, _ in showDetails = false }
            .toolbar {
                if #available(macOS 26, *) {
                    ToolbarItem(placement: .primaryAction) { toolbarControls }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .primaryAction) { toolbarControls }
                }
            }
            .background(
                GeometryReader { geo in
                    SidebarToggleInstaller(detailWidth: geo.size.width) { toggleSidebar() }
                        .onAppear { detailWidth = geo.size.width }
                        .onChange(of: geo.size.width) { _, newValue in detailWidth = newValue }
                }
            )
        }
        // Keep this on the split view itself. 1.0.11 only applied it on SidebarView,
        // and the system toggle (left-column gray plate) came back.
        .modifier(HideDefaultSidebarToggle())
        .onReceive(NotificationCenter.default.publisher(for: .harnessToggleSidebar)) { _ in
            toggleSidebar()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshWorkspaces()
        }
        .sheet(isPresented: $model.showNewWorkspaceSheet) {
            NewWorkspaceSheet()
                .environmentObject(model)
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

/// One title-bar button follows the divider, stopping just after the traffic lights.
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
    let detailWidth: CGFloat
    let action: () -> Void

    func makeNSView(context: Context) -> InstallerView { InstallerView() }
    func updateNSView(_ view: InstallerView, context: Context) {
        view.detailWidth = detailWidth
        view.action = action
        view.install()
    }

    final class InstallerView: NSView {
        var action: () -> Void = {}
        var detailWidth: CGFloat = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            install()
        }

        func install() {
            // macOS 14 cannot remove the system toggle (toolbar(removing:) is macOS 15+), so there the
            // system button stays the one toggle and no accessory is added.
            guard #available(macOS 15.0, *), let window else { return }
            let container: NSView
            let host: NSHostingView<SidebarToggleButton>
            if let existing = window.titlebarAccessoryViewControllers.first(where: { $0.identifier?.rawValue == SidebarToggleLayout.accessoryID }) {
                container = existing.view
                guard let button = container.subviews.first as? NSHostingView<SidebarToggleButton> else { return }
                host = button
                host.rootView = SidebarToggleButton(action: action)
            } else {
                host = NSHostingView(rootView: SidebarToggleButton(action: action))
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                container = NSView(frame: host.frame)
                host.autoresizingMask = [.minXMargin, .minYMargin, .maxYMargin]
                container.addSubview(host)
                let controller = NSTitlebarAccessoryViewController()
                controller.identifier = NSUserInterfaceItemIdentifier(SidebarToggleLayout.accessoryID)
                controller.layoutAttribute = .leading
                controller.view = container
                window.addTitlebarAccessoryViewController(controller)
            }
            // AppKit determines the leading edge after laying out the traffic lights.
            DispatchQueue.main.async { [weak self, weak container, weak host] in
                guard let self, let container, let host, let content = container.window?.contentView else { return }
                let leading = container.convert(container.bounds, to: nil).minX
                let dividerX = content.convert(content.bounds, to: nil).maxX - self.detailWidth
                let width = max(host.frame.width, dividerX - leading - 8)
                if container.frame.width != width {
                    container.setFrameSize(NSSize(width: width, height: container.frame.height))
                }
                // The unified toolbar can overlap the leading accessory and take its clicks.
                guard let frame = host.window?.contentView?.superview else { return }
                let center = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: frame)
                guard let hit = frame.hitTest(center), hit !== host, !hit.isDescendant(of: host) else { return }
                var child: NSView = host
                while let parent = child.superview, parent !== frame {
                    if hit.isDescendant(of: parent) {
                        parent.addSubview(child, positioned: .above, relativeTo: nil)
                        break
                    }
                    child = parent
                }
            }
        }
    }
}

private struct OpenFolderIcon: Shape {
    func path(in rect: CGRect) -> Path {
        // Draw only the visible rear edge and the forward-tilted flap.
        Path { p in
            p.move(to: CGPoint(x: 1, y: 11))
            p.addLine(to: CGPoint(x: 1, y: 2))
            p.addQuadCurve(to: CGPoint(x: 2.5, y: 0.8), control: CGPoint(x: 1, y: 0.8))
            p.addLine(to: CGPoint(x: 5.5, y: 0.8))
            p.addLine(to: CGPoint(x: 7.5, y: 2.5))
            p.addLine(to: CGPoint(x: 12.5, y: 2.5))
            p.addQuadCurve(to: CGPoint(x: 14, y: 4), control: CGPoint(x: 14, y: 2.5))
            p.addLine(to: CGPoint(x: 14, y: 5))
            p.move(to: CGPoint(x: 1, y: 11))
            p.addLine(to: CGPoint(x: 3.5, y: 6))
            p.addQuadCurve(to: CGPoint(x: 5, y: 5), control: CGPoint(x: 4, y: 5))
            p.addLine(to: CGPoint(x: 15, y: 5))
            p.addQuadCurve(to: CGPoint(x: 15.4, y: 6.2), control: CGPoint(x: 16, y: 5))
            p.addLine(to: CGPoint(x: 13, y: 11.2))
            p.addQuadCurve(to: CGPoint(x: 11.5, y: 12), control: CGPoint(x: 12.6, y: 12))
            p.addLine(to: CGPoint(x: 2, y: 12))
            p.addQuadCurve(to: CGPoint(x: 1, y: 11), control: CGPoint(x: 1, y: 12))
        }
        .applying(CGAffineTransform(scaleX: rect.width / 16, y: rect.height / 13))
    }
}

// A mouse-transparent child panel keeps the hint above native split-view columns.
private struct SidebarActionHint: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> AnchorView { AnchorView() }
    func updateNSView(_ view: AnchorView, context: Context) { view.title = title }
    static func dismantleNSView(_ view: AnchorView, coordinator: ()) { view.hideHint() }

    final class AnchorView: NSView {
        var title = ""
        private var hint: NSPanel?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            let iconRect = bounds.intersection(visibleRect)
            guard !iconRect.isEmpty else { hideHint(); return }
            addTrackingArea(NSTrackingArea(rect: iconRect, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self, userInfo: nil))
            // The row can insert this button directly underneath a stationary pointer.
            if let window, window.isKeyWindow {
                updateHint(at: window.mouseLocationOutsideOfEventStream)
            } else {
                hideHint()
            }
        }

        private func updateHint(at location: NSPoint) {
            if bounds.intersection(visibleRect).contains(convert(location, from: nil)) {
                showHint()
            } else {
                hideHint()
            }
        }

        override func mouseEntered(with event: NSEvent) { updateHint(at: event.locationInWindow) }
        override func mouseExited(with event: NSEvent) { hideHint() }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            hideHint()
            super.viewWillMove(toWindow: newWindow)
        }

        private func showHint() {
            guard hint == nil, !title.isEmpty, let window else { return }
            let bubble = DockHintBubble(title: title)
            let size = bubble.bounds.size
            let icon = convert(bounds, to: nil)
            let frame = NSRect(x: icon.midX - size.width / 2, y: icon.maxY + 2, width: size.width, height: size.height)
            let panel = NSPanel(contentRect: window.convertToScreen(frame), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.appearance = effectiveAppearance
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.contentView = bubble
            hint = panel
            // 淡入，接近系统 Dock 名称提示的出现方式。
            panel.alphaValue = 0
            window.addChildWindow(panel, ordered: .above)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                panel.animator().alphaValue = 1
            }
        }

        func hideHint() {
            guard let panel = hint else { return }
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            hint = nil
        }
    }
}

/// 仿 macOS 原生（Dock 名称）样式的提示气泡：深色圆角底 + 指向图标的小箭头 + 白色文字。
private final class DockHintBubble: NSView {
    private let label = NSTextField(labelWithString: "")
    private let arrowHeight: CGFloat = 6
    private let horizontalPadding: CGFloat = 13
    private let verticalPadding: CGFloat = 4.5

    init(title: String) {
        super.init(frame: .zero)
        label.stringValue = title
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.sizeToFit()
        addSubview(label)
        let size = NSSize(
            width: ceil(label.frame.width) + horizontalPadding * 2,
            height: ceil(label.frame.height) + verticalPadding * 2 + arrowHeight
        )
        setFrameSize(size)
        label.frame.origin = NSPoint(
            x: (size.width - label.frame.width) / 2,
            y: arrowHeight + verticalPadding
        )
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isOpaque: Bool { false }
    override var intrinsicContentSize: NSSize { bounds.size }

    override func draw(_ dirtyRect: NSRect) {
        let bodyRect = NSRect(x: 0, y: arrowHeight, width: bounds.width, height: bounds.height - arrowHeight)
        let path = NSBezierPath(roundedRect: bodyRect, xRadius: 6, yRadius: 6)
        // 底部居中的小箭头指向下方图标；向上多画 1pt 避免与圆角底边产生接缝。
        let tipX = bounds.midX
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: tipX - 7, y: arrowHeight + 1))
        arrow.line(to: NSPoint(x: tipX, y: 0))
        arrow.line(to: NSPoint(x: tipX + 7, y: arrowHeight + 1))
        arrow.close()
        path.append(arrow)
        NSColor(white: 0.16, alpha: 0.96).setFill()
        path.fill()
    }
}

private struct SidebarHoverAction<Content: View>: View {
    let symbol: String
    let title: String
    let action: () -> Void
    @ViewBuilder let content: (Bool) -> Content
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 0) {
            content(hovered)
            if hovered {
                Button(action: action) {
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(width: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .background {
                    SidebarActionHint(title: title).frame(width: 14, height: 14)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .background(HoverTracker(hovering: $hovered))
    }
}

struct SidebarView: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("sidebar.workspacesExpanded") private var workspacesExpanded = true
    @State private var expandedWorkspaces: Set<String> = []
    private struct SessionLocation: Hashable {
        let id: UUID
        let nested: Bool
    }
    @State private var selectedLocation: SessionLocation?
    // 记录已展开全部会话的工作区；未记录的工作区默认只显示最新 5 个。
    @AppStorage("sidebar.expandedSessionLists") private var expandedSessionListsStore = ""
    @State private var renaming: UUID?
    @State private var renameText = ""
    @State private var trashingWorkspace: String?
    @State private var settingsHovered = false

    private var expandedSessionLists: Set<String> {
        Set(expandedSessionListsStore.split(separator: "\n").map(String.init))
    }

    private let collapsedSessionLimit = 5

    private func isExpanded(_ ws: String) -> Bool { expandedWorkspaces.contains(ws) }

    private func isSessionListExpanded(_ ws: String) -> Bool { expandedSessionLists.contains(ws) }

    private func setExpanded(_ expanded: Bool, for ws: String) {
        if expanded { expandedWorkspaces.insert(ws) } else { expandedWorkspaces.remove(ws) }
    }

    private func setSessionListExpanded(_ expanded: Bool, for ws: String) {
        var set = expandedSessionLists
        if expanded { set.insert(ws) } else { set.remove(ws) }
        expandedSessionListsStore = set.sorted().joined(separator: "\n")
    }

    private func reveal(_ ws: String) {
        if !isExpanded(ws) { setExpanded(true, for: ws) }
    }

    var body: some View {
        let _ = model.stateVersion
        // 设置入口固定在左栏底部（列表下方），不再放右上角工具栏。
        VStack(spacing: 0) {
            sidebarList
            settingsFooter
        }
    }

    private var settingsFooter: some View {
        SettingsLink {
            // Label 的图标会被 accentColor 染蓝；与其他侧栏行一样用显式 HStack。
            HStack(spacing: 8) {
                Image(systemName: "gearshape")
                    .font(.system(size: 14))
                    .frame(width: 17)
                    .accessibilityHidden(true)
                Text("Settings")
                Spacer(minLength: 0)
            }
            .foregroundStyle(SidebarRowText.color(emphasized: settingsHovered))
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(Rectangle())
            .background(HoverTracker(hovering: $settingsHovered))
        }
        .buttonStyle(.plain)
        .help("Settings（⌘,）")
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var sidebarList: some View {
        let recent = model.recentSessions
        let selection = Binding<SessionLocation?>(get: {
            guard let session = model.selectedSession else { return nil }
            let nested = workspacesExpanded && isExpanded(session.workspacePath)
                && (selectedLocation == SessionLocation(id: session.id, nested: true) || session.runner.messages.isEmpty)
            return SessionLocation(id: session.id, nested: nested)
        }, set: { location in
            guard let location else { return }
            selectedLocation = location
            model.selectedSessionID = location.id
        })
        return List(selection: selection) {
            // 新建会话放在左栏最上方，工作区列表整体下移。
            Section {
                Button { model.newSession() } label: {
                    HStack(spacing: 6) {
                        ZStack {
                            Path { path in
                                path.addArc(center: CGPoint(x: 7, y: 7), radius: 5.6,
                                            startAngle: .degrees(155), endAngle: .degrees(465), clockwise: false)
                                path.addLine(to: CGPoint(x: 2, y: 12.5))
                            }
                            .stroke(style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                            Image(systemName: "plus")
                                .font(.system(size: 7, weight: .bold))
                        }
                        .frame(width: 14, height: 14)
                        .accessibilityHidden(true)
                        Text("新会话")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .background(.primary.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(.primary.opacity(0.2), lineWidth: 0.5)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .help("新建会话（⌘N）")
            }

            Section {
                if workspacesExpanded {
                    ForEach(model.visibleWorkspaces, id: \.self) { ws in
                        workspaceRow(ws)
                        if isExpanded(ws) {
                            sessionList(in: ws)
                        }
                    }
                }
            } header: {
                SidebarSectionHeader(title: "工作区", expanded: $workspacesExpanded) {
                    model.showNewWorkspaceSheet = true
                }
            }

            if !recent.isEmpty {
                Section {
                    if recentSectionExpanded {
                        let visible = showAllRecent ? recent : Array(recent.prefix(recentLimit))
                        ForEach(visible) { sessionRow($0, nested: false) }
                        if recent.count > recentLimit {
                            sessionListToggleRow(total: recent.count, expanded: showAllRecent, insets: recentRowInsets) {
                                showAllRecent.toggle()
                            }
                        }
                    }
                } header: {
                    SidebarSectionHeader(title: "最近会话", expanded: $recentSectionExpanded, titleInset: 0)
                        .listRowInsets(recentRowInsets)
                }
            }

            Section("任务图") {
                let tasks = model.harness.tasks.list()
                ForEach(tasks) { t in
                    HStack(spacing: 6) {
                        TaskStatusIcon(status: t.status)
                        Text(t.subject).lineLimit(1)
                        Spacer()
                        if let o = t.owner { Text(o).font(.caption2).foregroundStyle(.secondary) }
                    }
                    .font(.callout)
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.16)) { model.openInspectorTab(.tasks) }
                    }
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
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.16)) { model.openInspectorTab(.team) }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        // 若通过其他入口选中了被「更多…」隐藏的会话，自动展开该工作区的全部会话。
        .onChange(of: model.selectedSessionID) { _, id in
            guard let id,
                  let session = model.sessions.first(where: { $0.id == id }),
                  !isSessionListExpanded(session.workspacePath) else { return }
            let list = model.sessions(in: session.workspacePath)
            guard let index = list.firstIndex(where: { $0.id == id }), index >= collapsedSessionLimit else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                setSessionListExpanded(true, for: session.workspacePath)
            }
        }
        // Needed on the sidebar column AND on the split view: each owns a system toggle.
        .modifier(HideDefaultSidebarToggle())
        .sheet(item: Binding(get: { renaming.map { IdentifiedUUID(id: $0) } }, set: { renaming = $0?.id })) { item in
            VStack(alignment: .leading, spacing: 12) {
                Text("重命名会话").font(.headline)
                TextField("名称", text: $renameText).frame(width: 300)
                HStack {
                    Spacer()
                    Button("取消") { renaming = nil }
                    Button("保存") {
                        if let s = model.sessions.first(where: { $0.id == item.id }) { s.rename(renameText) }
                        renaming = nil
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(20)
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

    @State private var recentSectionExpanded = true
    @State private var showAllRecent = false
    private let recentLimit = 10

    @ViewBuilder
    private func workspaceRow(_ ws: String) -> some View {
        let active = ws == model.config.workspacePath
        let busy = model.isWorkspaceRunning(ws)
        let crons = model.workspaceCronCount(ws)
        let isDefault = model.isDefaultWorkspace(ws)
        let expanded = isExpanded(ws)
        SidebarHoverAction(symbol: "square.and.pencil", title: "新建会话", action: {
            reveal(ws)
            model.newSession(in: ws, select: true)
        }) { hovered in
            Button {
                if !active { model.selectWorkspace(ws) }
                withAnimation(.easeInOut(duration: 0.15)) {
                    setExpanded(!expanded, for: ws)
                }
            } label: {
                HStack(spacing: 8) {
                    Group {
                        if expanded {
                            OpenFolderIcon()
                                .stroke(style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round))
                                .frame(width: 16, height: 13)
                        } else {
                            Image(systemName: "folder").font(.system(size: 14))
                        }
                    }
                    .frame(width: 17)
                    .accessibilityHidden(true)
                    Text(URL(fileURLWithPath: ws).lastPathComponent)
                        .fontWeight(active ? .semibold : .regular)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if busy { ProgressView().controlSize(.small) }
                    if crons > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "clock")
                            Text("\(crons)")
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(SidebarRowText.color(emphasized: active || hovered))
                .padding(.trailing, 8)
                .frame(minHeight: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "已展开" : "已折叠")
        }
        .padding(.trailing, 4)
        .background {
            if active {
                RoundedRectangle(cornerRadius: 9).fill(.primary.opacity(0.08))
            }
        }
        .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
        .contextMenu {
            Button("在此工作区新建会话") { reveal(ws); model.newSession(in: ws, select: true) }
            Button(expanded ? "折叠会话" : "展开会话") {
                withAnimation(.easeInOut(duration: 0.15)) { setExpanded(!expanded, for: ws) }
            }
            Button("在 Finder 中显示") { model.revealWorkspace(ws) }
            if !isDefault {
                Divider()
                let managed = model.isManagedWorkspace(ws)
                Button(managed ? "移到废纸篓…" : "从列表移除…", role: .destructive) { trashingWorkspace = ws }
                    .disabled(busy)
            }
        }
    }

    @ViewBuilder
    private func sessionList(in ws: String) -> some View {
        let sessions = model.sessions(in: ws)
        if sessions.isEmpty {
            Text("暂无聊天").foregroundStyle(.tertiary).frame(minHeight: 27).listRowInsets(chatInsets)
        } else {
            let showAll = isSessionListExpanded(ws) || sessions.count <= collapsedSessionLimit
            let visible = showAll ? sessions : Array(sessions.prefix(collapsedSessionLimit))
            ForEach(visible) { s in sessionRow(s, nested: true) }
            if sessions.count > collapsedSessionLimit {
                sessionListToggleRow(total: sessions.count, expanded: showAll, insets: chatInsets) {
                    setSessionListExpanded(!showAll, for: ws)
                }
            }
        }
    }

    // Align chat titles with the workspace name after its inset, folder and spacing.
    private var chatInsets: EdgeInsets {
        EdgeInsets(top: 1, leading: 25, bottom: 1, trailing: 8)
    }

    private var recentRowInsets: EdgeInsets {
        EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 8)
    }

    /// 工作区内的会话行由行内 padding 缩进，保留整行悬停热区。
    private var sessionRowInsets: EdgeInsets {
        EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 8)
    }

    /// 会话行缩进显示在所属工作区下面；点击其他工作区的会话会自动切过去。
    @ViewBuilder
    private func sessionRow(_ s: SessionController, nested: Bool) -> some View {
        SessionRow(session: s, selected: model.selectedSessionID == s.id, nested: nested)
            .tag(SessionLocation(id: s.id, nested: nested))
            .listRowInsets(nested ? sessionRowInsets : recentRowInsets)
            .contextMenu {
                Button("重命名") { renaming = s.id; renameText = s.record.title }
                Button("复制") { model.duplicateSession(s.id) }
                Divider()
                Button("删除", role: .destructive) { model.deleteSession(s.id) }
            }
    }

    /// 「…」/「收起」行：折叠时只显示深灰底的省略号，展开后显示「收起」。
    @ViewBuilder
    private func sessionListToggleRow(total: Int, expanded: Bool, insets: EdgeInsets, toggle: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                toggle()
            }
        } label: {
            HStack(spacing: 5) {
                if expanded {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 12)
                    Text("收起")
                        .font(.callout)
                    Spacer(minLength: 0)
                } else {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 16)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(Color.gray.opacity(0.3))
                        )
                    Spacer(minLength: 0)
                }
            }
            .foregroundStyle(.secondary)
            .padding(.trailing, 8)
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(insets)
        .help(expanded ? "收起会话列表" : "显示全部 \(total) 个会话")
    }
}

struct NewWorkspaceSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var submitError: String?
    @FocusState private var nameFocused: Bool

    private var trimmed: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var liveValidationError: String? {
        guard !trimmed.isEmpty else { return nil }
        do {
            _ = try WorkspaceRegistry.validateNewName(trimmed, in: model.workspacesRoot)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var previewPath: String {
        let folder = trimmed.isEmpty ? "<名称>" : trimmed
        let raw = model.workspacesRoot.appendingPathComponent(folder, isDirectory: true).path
        return (raw as NSString).abbreviatingWithTildeInPath
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新建工作区").font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                TextField("输入工作区名称，例如 fin-radar", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .onChange(of: name) { _, _ in submitError = nil }
                    .onSubmit { create() }
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(previewPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let err = submitError ?? liveValidationError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            HStack {
                Button("打开本地目录…") {
                    if model.chooseExternalWorkspace() != nil {
                        dismiss()
                    }
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("创建") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty || liveValidationError != nil)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { nameFocused = true }
        .onDisappear { model.pendingWorkspaceSessionID = nil }
    }

    private func create() {
        do {
            // 从「选择工作区」弹层新建时，工作区直接绑给等待中的会话，不再另建一个空会话。
            let pendingAssignment = model.pendingWorkspaceSessionID != nil
            let url = try model.createWorkspace(named: name, select: !pendingAssignment)
            model.assignPendingWorkspace(url.path)
            dismiss()
        } catch {
            submitError = error.localizedDescription
        }
    }
}

struct IdentifiedUUID: Identifiable { let id: UUID }

/// 左栏工作区名/会话名的文字色：平时略灰，选中或鼠标划过时为纯白，便于区分。
enum SidebarRowText {
    static func color(emphasized: Bool) -> Color {
        emphasized ? .white : Color.white.opacity(0.62)
    }
}

struct SessionRow: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var session: SessionController
    var selected: Bool = false
    let nested: Bool
    @State private var hovered = false

    var body: some View {
        HStack {
            Text(session.record.title)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .help("\(session.record.title) · \(session.record.updatedAt.formatted())")
            let waiting = model.pendingApprovalCount(sessionID: session.id)
            if waiting > 0 {
                Label(String(waiting), systemImage: "hand.raised.fill").font(.caption2.bold()).foregroundStyle(.orange)
                    .labelStyle(.titleAndIcon).help("有 \(waiting) 个操作等待审批")
            }
            if session.isRunning { ProgressView().controlSize(.small) }
            if session.record.goal != nil { Image(systemName: "target").foregroundStyle(.orange).help("有活动目标") }
        }
        .foregroundStyle(SidebarRowText.color(emphasized: selected || hovered))
        .padding(.leading, nested ? 25 : 0)
        // 铺满整行并让悬停热区覆盖整行（缩进由 padding 完成）。
        .frame(maxWidth: .infinity, minHeight: 27, alignment: .leading)
        .contentShape(Rectangle())
        .background(HoverTracker(hovering: $hovered))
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

private struct SidebarSectionHeader: View {
    let title: String
    @Binding var expanded: Bool
    var titleInset: CGFloat = 6
    var addWorkspace: (() -> Void)? = nil
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .padding(.leading, titleInset)
                    .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityValue(expanded ? "已展开" : "已折叠")
            if let addWorkspace, hovered {
                Button(action: addWorkspace) {
                    Image(systemName: "plus")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .help("新建工作区")
                .accessibilityLabel("新建工作区")
            }
        }
        .buttonStyle(.plain)
        .background(Color.primary.opacity(hovered ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}
