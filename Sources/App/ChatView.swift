import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Lets the paste monitor find the window the composer is in.
final class WindowBox { weak var view: NSView? }

struct WindowReader: NSViewRepresentable {
    let box: WindowBox
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        box.view = v
        return v
    }
    func updateNSView(_ view: NSView, context: Context) { box.view = view }
}

/// Tracks the composer's slash-command menu: which entries match the token
/// being typed, the highlighted row, and the text to insert on choice.
@MainActor
final class SlashCommandMenuModel: ObservableObject {
    @Published private(set) var matches: [SlashCommand] = []
    @Published var selected = 0

    var input: Binding<String>?
    var focusComposer: (() -> Void)?
    /// Called with the chosen command. ChatView uses this to run complete
    /// commands right away instead of only filling the composer.
    var onExecute: ((SlashCommand) -> Void)?
    private var dismissed = false

    /// Recompute matches for the current composer text.
    func sync(for text: String) {
        // Typing "/" again (or clearing the field) re-opens a dismissed menu.
        if text == "/" || SlashCommandCatalog.query(in: text) == nil {
            dismissed = false
        }
        guard !dismissed else {
            if !matches.isEmpty { matches = [] }
            return
        }
        let next = SlashCommandCatalog.matches(for: text)
        guard next != matches else {
            if selected >= next.count { selected = max(0, next.count - 1) }
            return
        }
        matches = next
        selected = 0
    }

    func move(_ delta: Int) {
        guard !matches.isEmpty else { return }
        selected = (selected + delta + matches.count) % matches.count
    }

    /// Choosing an entry fills the composer and lets ChatView decide: complete
    /// commands run immediately, while /goal waits for the condition.
    func choose(_ command: SlashCommand) {
        dismissed = true
        matches = []
        selected = 0
        guard let onExecute else {
            input?.wrappedValue = command.insertion
            focusComposer?()
            return
        }
        onExecute(command)
    }

    func chooseSelected() {
        guard matches.indices.contains(selected) else { return }
        choose(matches[selected])
    }

    /// Tab-completion: fill the template without running it.
    func fillSelected() {
        guard matches.indices.contains(selected) else { return }
        let command = matches[selected]
        input?.wrappedValue = command.insertion
        dismissed = true
        matches = []
        selected = 0
        focusComposer?()
    }

    func dismiss() {
        dismissed = true
        matches = []
    }
}

/// Inline menu shown above the composer while a "/" command token is being typed.
struct SlashCommandMenuView: View {
    @ObservedObject var menu: SlashCommandMenuModel

    private var enterHint: String {
        guard menu.matches.indices.contains(menu.selected) else { return "Enter 运行" }
        return menu.matches[menu.selected].needsArgument ? "Enter 填入条件" : "Enter 运行"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("命令")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                Text("↑↓ 选择　\(enterHint)　Esc 关闭")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 2)

            ForEach(Array(menu.matches.enumerated()), id: \.element.id) { index, command in
                Button { menu.choose(command) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: command.symbol)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(command.title)
                                .font(.callout.monospaced())
                                .foregroundStyle(.primary)
                            Text(command.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        if index == menu.selected {
                            Image(systemName: "return")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(index == menu.selected ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering { menu.selected = index }
                }
            }
        }
        .padding(6)
        .frame(maxWidth: 470, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1))
        )
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .accessibilityIdentifier("slash-command-menu")
    }
}

struct AttachmentThumb: View {
    let ref: ImageRef
    var side: CGFloat
    private static let cache = NSCache<NSString, NSImage>()

    private var image: NSImage? {
        if let cached = Self.cache.object(forKey: ref.path as NSString) { return cached }
        guard let loaded = NSImage(contentsOfFile: ref.path) else { return nil }
        Self.cache.setObject(loaded, forKey: ref.path as NSString)
        return loaded
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                Label("图片已丢失", systemImage: "photo").font(.caption).foregroundStyle(.secondary).padding(6)
            }
        }
        .frame(maxWidth: side, maxHeight: side)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct ChatView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var session: SessionController
    /// Snapshot/testing hooks for offscreen UI verification.
    var initialShowModelPicker: Bool = false
    var initialHoverReasoningID: UUID? = nil
    @Environment(\.openSettings) private var openSettings
    @State private var input = ""
    @State private var attachments: [ImageRef] = []
    @State private var pasteMonitor: Any?
    @State private var windowBox = WindowBox()
    @StateObject private var slashMenu = SlashCommandMenuModel()
    @FocusState private var composerFocused: Bool
    @State private var goalDraft = ""
    @State private var showGoalEditor = false
    @State private var showComposerMenu = false
    @State private var showPermissionPicker = false
    @State private var showModelPicker = false
    @State private var showWorkspacePicker = false
    @AppStorage("composer.editorHeight") private var editorHeight = 80.0
    @GestureState private var resizeDelta: CGFloat = 0
    @State private var resizeHovered = false
    @State private var composerHeight: CGFloat = 120
    @State private var chatGlobalFrame: CGRect = .zero
    @State private var modelButtonGlobalFrame: CGRect = .zero

    @State private var showDetails = false

    var body: some View {
        let _ = model.stateVersion
        let sessionDiffs = session.sessionHarness.checkpoints.sessionChanges(for: session.id)
        VStack(spacing: 0) {
            if !session.sessionHarness.chatOnly, let goal = session.record.goal { goalBar(goal) }
            HStack(spacing: 10) {
                HStack(spacing: 28) {
                    chatTab("对话", details: false)
                    chatTab("轨迹", details: true)
                }
                Spacer()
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
            .padding(.horizontal, 20)
            .background(alignment: .bottom) { Divider() }
            if showDetails {
                DetailTimeline(session: session) { emptyState }
            } else { progressView }
            if !model.pendingApprovals(for: session).isEmpty || !model.alwaysAllowedEntries(for: session).isEmpty { ApprovalStack(session: session) }
            if session.canApprovePlan { planApprovalBar }
            composer
        }
        .background(
            GeometryReader { geo in
                Color.clear.onChange(of: geo.frame(in: .global), initial: true) { _, frame in
                    chatGlobalFrame = frame
                }
            }
        )
        .overlay(alignment: .bottomTrailing) { modelPickerLayer }
        .overlay(alignment: .bottomLeading) { workspacePickerLayer }
        .overlayPreferenceValue(ComposerMenuAnchor.self) { anchor in
            if showComposerMenu, let anchor {
                GeometryReader { proxy in
                    let button = proxy[anchor]
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture { showComposerMenu = false }
                        .overlay(alignment: .topLeading) {
                            composerActions
                                .alignmentGuide(.top) { $0[.bottom] }
                                .offset(x: button.minX, y: button.minY - 6)
                        }
                }
                .onExitCommand { showComposerMenu = false }
            }
        }
        .animation(.easeOut(duration: 0.12), value: showModelPicker)
        .animation(.easeOut(duration: 0.12), value: showWorkspacePicker)
        .onAppear {
            if initialShowModelPicker { showModelPicker = true }
        }
        .onChange(of: session.id) { _, _ in showDetails = false }
        .navigationTitle(session.record.title)
        .navigationSubtitle(showDetails ? subtitle : "")
        .sheet(isPresented: $showGoalEditor) { goalEditor }
    }

    private func chatTab(_ title: String, details: Bool) -> some View {
        let selected = showDetails == details
        return Button { showDetails = details } label: {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(selected ? Color.blue : Color.secondary)
                .frame(height: 38)
                .overlay(alignment: .bottom) {
                    if selected { Capsule().fill(Color.blue).frame(height: 2) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var modelPickerBottomPadding: CGFloat {
        guard chatGlobalFrame.height > 0, modelButtonGlobalFrame.height > 0 else {
            return 54
        }
        let distanceFromBottom = chatGlobalFrame.maxY - modelButtonGlobalFrame.minY
        return max(36, distanceFromBottom + 6)
    }

    private var modelPickerTrailingPadding: CGFloat {
        guard chatGlobalFrame.width > 0, modelButtonGlobalFrame.width > 0 else {
            return 60
        }
        let distanceFromTrailing = chatGlobalFrame.maxX - modelButtonGlobalFrame.maxX
        return max(12, distanceFromTrailing)
    }

    /// Model picker: a custom dark card anchored directly above the composer's model button. It
    /// lives at the top of the chat view (not inside the composer) so a click anywhere else can
    /// close it.
    @ViewBuilder
    private var modelPickerLayer: some View {
        if showModelPicker {
            ZStack(alignment: .bottomTrailing) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { showModelPicker = false }
                ComposerModelPopover(
                    onClose: { showModelPicker = false },
                    onOpenSettings: {
                        showModelPicker = false
                        UserDefaults.standard.set("models", forKey: "settings.selectedTab")
                        openSettings()
                    },
                    initialHoverReasoningID: initialHoverReasoningID,
                )
                .environmentObject(model)
                .fixedSize()
                .padding(.trailing, modelPickerTrailingPadding)
                .padding(.bottom, modelPickerBottomPadding)
                .transition(.opacity)
            }
        }
    }

    /// 工作区选择器：从输入框上方的「选择工作区」向上弹出的深色卡片。
    @ViewBuilder
    private var workspacePickerLayer: some View {
        if showWorkspacePicker {
            ZStack(alignment: .bottomLeading) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { showWorkspacePicker = false }
                ComposerWorkspacePopover(
                    selectedWorkspace: model.isDefaultWorkspace(session.workspacePath) ? nil : session.workspacePath,
                    onSelect: { ws in
                        showWorkspacePicker = false
                        _ = model.assign(workspacePath: ws, to: session)
                    },
                    onCreateWorkspace: {
                        showWorkspacePicker = false
                        if model.isDefaultWorkspace(session.workspacePath) {
                            model.pendingWorkspaceSessionID = session.id
                        }
                        model.showNewWorkspaceSheet = true
                    },
                    onClose: { showWorkspacePicker = false }
                )
                .environmentObject(model)
                .padding(.leading, 20)
                .padding(.bottom, composerHeight)
                .transition(.opacity)
            }
        }
    }

    private func requestBubble(_ request: ChatMessage) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            if !request.taskRequest.isEmpty {
                Text(request.taskRequest).font(.headline).textSelection(.enabled)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
            }
            ForEach(request.taskImages, id: \.path) { AttachmentThumb(ref: $0, side: 120) }
        }
        .padding(.leading, 40)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var progressView: some View {
        let messages = session.record.messages
        let requests = messages.indices.filter { messages[$0].isTaskAnchor }
        let latestID = requests.last.map { messages[$0].id }
        return ScrollViewReader { proxy in
            ScrollView {
                progressContent(requests: requests)
            }
            .onChange(of: latestID, initial: true) { _, id in
                if let id { proxy.scrollTo(id, anchor: .top) }
            }
        }
    }

    private func progressContent(requests: [Int]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            let record = session.record
            if record.messages.isEmpty && record.notices.isEmpty && record.progress == nil && session.compactStartedAt == nil {
                emptyState
            } else {
                ForEach(requests.indices, id: \.self) { turn in
                    let request = record.messages[requests[turn]]
                    requestBubble(request).id(request.id)
                    // The active turn's progress and reply are rendered below.
                    if turn + 1 < requests.count {
                        let reply = record.messages[requests[turn + 1] - 1]
                        if reply.role == .assistant, !reply.hasToolUse, !reply.text.isEmpty {
                            MarkdownText(text: reply.text)
                        }
                    }
                }
                if let compactStart = session.compactStartedAt {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在压缩上下文…")
                        TimelineView(.periodic(from: compactStart, by: 1)) { tick in
                            Text(SessionController.durationText(since: compactStart, to: tick.date))
                        }
                    }
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
                if let run = record.progress {
                    HStack {
                        Text(run.limit > 0 ? "第 \(run.round) / \(run.limit) 轮" : "第 \(run.round) 轮")
                        if session.isRunning {
                            TimelineView(.periodic(from: run.startedAt, by: 1)) { tick in
                                elapsed(from: run.startedAt, to: tick.date)
                            }
                        } else if let end = run.endedAt {
                            elapsed(from: run.startedAt, to: end)
                        }
                    }.monospacedDigit().foregroundStyle(.secondary)
                }
                if !record.todos.isEmpty {
                    Text("已完成 \(record.todos.filter { $0.status == "completed" }.count) / \(record.todos.count) 步")
                    ForEach(Array(record.todos.enumerated()), id: \.element.id) { index, item in
                        let done = item.status == "completed"
                        let current = item.status == "in_progress"
                        HStack(alignment: .top) {
                            Image(systemName: done ? "checkmark.circle.fill" : current ? "arrow.right.circle.fill" : "circle")
                                .foregroundStyle(done ? Color.green : current ? Color.accentColor : Color.secondary)
                            Text("第 \(index + 1) 步　\(item.content)")
                            if current { Text(session.isRunning ? "进行中" : "停在此步").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                } else if session.isRunning {
                    Label("运行中，尚未列出步骤", systemImage: "clock")
                }
                if !session.isRunning, let reply = record.messages.last, reply.role == .assistant,
                   !reply.hasToolUse, !reply.text.isEmpty {
                    MarkdownText(text: reply.text)
                }
                if let notice = record.notices.last(where: { $0.visibleInProgress }),
                   notice.date >= (record.progress?.startedAt ?? .distantPast) {
                    let resumable = !session.isRunning && Self.isResumablePauseNotice(notice.text)
                    NoticeRow(text: notice.text, date: notice.date, onContinue: resumable ? { session.continueRun() } : nil)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }

    private func elapsed(from start: Date, to end: Date) -> some View {
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        return Text("耗时 " + String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60))
    }

    static func isResumablePauseNotice(_ text: String) -> Bool {
        AgentRunner.isResumablePauseNotice(text)
    }

    private var subtitle: String {
        let u = session.record.usage
        let aux = session.record.auxiliaryUsage
        let profile = model.selectedProfile.map { "\($0.name) · \($0.model)" } ?? "未配置模型"
        let cacheText = u.cacheRead > 0 ? "（缓存命中 \(u.cacheRead)）" : ""
        let auxText = aux.total > 0 ? "　辅助 \(aux.input)/\(aux.output)" : ""
        return "\(profile)　输入 \(u.input)\(cacheText) / 输出 \(u.output)\(auxText) tokens"
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("HarnessStudio").font(.largeTitle.bold())
            if !model.isDefaultWorkspace(session.workspacePath) {
                Text("工作区：\(session.workspacePath)").foregroundStyle(.secondary)
            }
            Text("直接输入任务即可。可用命令：").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("/goal <完成条件>　设定目标，由独立评估器判断是否完成")
                Text("/goal clear　清除目标　·　/rewind　回滚最近文件改动　·　/compact　压缩上下文　·　/clear　清空会话")
            }
            .font(.callout.monospaced())
            .foregroundStyle(.secondary)
            if let p = model.selectedProfile, p.kind == .chatGPT {
                if !ChatGPTAuthManager.shared.isSignedIn(p.id) {
                    Label("还没有登录 ChatGPT：打开 设置 → 模型，点「使用 ChatGPT 登录」", systemImage: "person.crop.circle.badge.exclamationmark")
                        .foregroundStyle(.orange)
                }
            } else if model.selectedProfile == nil || KeychainStore.load(account: model.selectedProfile!.id.uuidString) == nil {
                Label("还没有填写 API 密钥：打开 设置 → 模型 填写（本地 Ollama 可不填）", systemImage: "key")
                    .foregroundStyle(.orange)
            }
        }
        .padding(.top, 40)
    }

    private func goalBar(_ goal: String) -> some View {
        HStack {
            Image(systemName: "target").foregroundStyle(.orange)
            Text("目标：").bold()
            Text(goal).lineLimit(2)
            Spacer()
            Button("清除") { session.setGoal(nil) }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
    }

    private var goalEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("设定目标").font(.headline)
            Text("智能体每次想停下时，独立评估器会检查这个完成条件；没达成就让它继续。").font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $goalDraft).font(.body).frame(width: 460, height: 120).border(Color.secondary.opacity(0.3))
            HStack {
                Spacer()
                Button("取消") { showGoalEditor = false }
                Button("设定并开始") {
                    showGoalEditor = false
                    session.send("/goal \(goalDraft)")
                    goalDraft = ""
                }.keyboardShortcut(.defaultAction).disabled(goalDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }.padding(20)
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments, id: \.path) { ref in
                    AttachmentThumb(ref: ref, side: 64)
                        .overlay(alignment: .topTrailing) {
                            Button { attachments.removeAll { $0 == ref } } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain)
                                .help("移除")
                        }
                }
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 工作区选择条在输入框卡片外面，紧贴卡片上沿。
            workspaceBar
            composerCard
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .background(
            GeometryReader { geo in
                Color.clear.onChange(of: geo.size.height, initial: true) { _, h in composerHeight = h }
            }
        )
        .background(WindowReader(box: windowBox))
        .onDrop(of: [.fileURL, .image], isTargeted: nil) { providers in handleDrop(providers) }
        .onAppear {
            slashMenu.input = $input
            slashMenu.focusComposer = { composerFocused = true }
            slashMenu.onExecute = { runSlashCommand($0) }
            slashMenu.sync(for: input)
            installPasteMonitor()
        }
        .onChange(of: input) { _, newValue in slashMenu.sync(for: newValue) }
        .onDisappear { removePasteMonitor() }
    }

    /// 输入框卡片（工作区选择条在卡片外面、上方）。
    private func clampedHeight(_ height: CGFloat) -> CGFloat {
        min(max(44, height), max(80, chatGlobalFrame.height * 0.55))
    }

    private var resizeHandle: some View {
        Capsule()
            .fill(Color.secondary.opacity(resizeHovered ? 0.75 : 0.3))
            .frame(width: 36, height: 3)
            .frame(maxWidth: .infinity, minHeight: 12)
            .contentShape(Rectangle())
            .onHover { inside in
                resizeHovered = inside
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($resizeDelta) { value, delta, _ in delta = -value.translation.height }
                .onEnded { value in
                    editorHeight = clampedHeight(clampedHeight(editorHeight) - value.translation.height)
                })
            .help("上下拖动调整输入框高度")
    }

    private var composerCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            resizeHandle
            if !attachments.isEmpty {
                attachmentStrip
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
            }
            if !slashMenu.matches.isEmpty {
                SlashCommandMenuView(menu: slashMenu)
            }
            ZStack(alignment: .topLeading) {
                if input.isEmpty {
                    Text(session.isRunning
                         ? "运行中…可继续输入，结束后自动发送"
                         : (!session.sessionHarness.chatOnly && session.record.planMode
                            ? "计划模式（只读）：描述需求，模型将先输出方案供你确认…"
                            : "输入任务，输入 / 查看命令，Enter 换行，⌘Enter 或点发送按钮提交"))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $input)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .focusEffectDisabled()
                    .focused($composerFocused)
                    .frame(height: clampedHeight(clampedHeight(editorHeight) + resizeDelta))
            }
            .padding(.horizontal, 10)

            HStack(spacing: 8) {
                composerMenu
                permissionButton
                Spacer(minLength: 8)
                if let profile = model.selectedProfile, profile.kind == .chatGPT {
                    ChatGPTQuotaBadge(id: profile.id).id(profile.id)
                }
                modelButton
                VoiceInputButton(localContext: {
                    (draft: input,
                     recent: session.record.messages.last(where: { $0.role == .assistant && !$0.text.isEmpty })?.text ?? "")
                }) { text in
                    if let last = input.last, !last.isWhitespace { input += " " }
                    input += text
                    composerFocused = true
                }
                .id(session.id)
                sendButton
            }
            .padding(.horizontal, 8)
            .padding(.top, 2)
            .padding(.bottom, 8)
        }
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(!session.sessionHarness.chatOnly && session.record.planMode ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.12))
        )
        .overlay(alignment: .topTrailing) {
            if !session.queued.isEmpty {
                Text("排队 \(session.queued.count) 条")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.thinMaterial, in: Capsule())
                    .offset(y: -10)
                    .padding(.trailing, 8)
            }
        }
    }

    /// 输入框上方的工作区选择条：显示当前会话的工作区，点开后向上弹出工作区列表。
    private var workspaceBar: some View {
        let assigned = !model.isDefaultWorkspace(session.workspacePath)
        let name = assigned ? URL(fileURLWithPath: session.workspacePath).lastPathComponent : "选择工作区"
        return HStack(spacing: 8) {
            Button {
                showModelPicker = false
                showPermissionPicker = false
                showWorkspacePicker.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.system(size: 12, weight: .medium))
                    Text(name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.up")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                }
                .foregroundStyle(assigned ? Color.primary : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(Color.primary.opacity(0.06))
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .help(assigned ? "工作区：\(session.workspacePath)\n点击切换" : "选择工作区（可选）")
            .accessibilityIdentifier("composer-workspace-button")

            Spacer(minLength: 8)
            usageSummary
        }
        .padding(.bottom, 5)
    }

    private var usageSummary: some View {
        func tokenText(_ count: Int) -> String {
            String(format: "%.1fk", (Double(count) / 100).rounded() / 10)
        }
        let u = session.record.usage
        let aux = session.record.auxiliaryUsage
        let cachePart = u.cacheRead > 0 ? "（缓存 \(u.cacheRead)）" : ""
        let auxPart = aux.total > 0 ? " · 辅助 \(tokenText(aux.total))" : ""
        var helpLines = [
            "主对话：输入 \(u.input) / 输出 \(u.output)（缓存读 \(u.cacheRead)，缓存写 \(u.cacheWrite)）",
        ]
        if aux.total > 0 {
            let mem = session.record.usageHistory.filter { $0.category == .memory }.reduce(TokenUsage()) { $0 + $1.usage }
            let cmp = session.record.usageHistory.filter { $0.category == .compaction }.reduce(TokenUsage()) { $0 + $1.usage }
            let title = session.record.usageHistory.filter { $0.category == .title }.reduce(TokenUsage()) { $0 + $1.usage }
            let wf = session.record.usageHistory.filter { $0.category == .workflow }.reduce(TokenUsage()) { $0 + $1.usage }
            let sub = session.record.usageHistory.filter { $0.category == .subagent }.reduce(TokenUsage()) { $0 + $1.usage }
            let mate = session.record.usageHistory.filter { $0.category == .teammate }.reduce(TokenUsage()) { $0 + $1.usage }
            helpLines.append("辅助调用：记忆 \(mem.input)/\(mem.output) · 压缩 \(cmp.input)/\(cmp.output) · 标题 \(title.input)/\(title.output)"
                + (wf.total > 0 ? " · 工作流 \(wf.input)/\(wf.output)" : "")
                + (sub.total > 0 ? " · 子智能体 \(sub.input)/\(sub.output)" : "")
                + (mate.total > 0 ? " · 队友 \(mate.input)/\(mate.output)" : ""))
        }
        if let m = session.record.lastModel, !m.isEmpty {
            let p = session.record.lastProvider.map { "\($0) · " } ?? ""
            helpLines.append("最近模型：\(p)\(m)")
        }
        return Text("输入 \(tokenText(u.input))\(cachePart) · 输出 \(tokenText(u.output))\(auxPart) tokens · \(session.record.messages.count) 条消息")
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .truncationMode(.head)
            .help(helpLines.joined(separator: "\n"))
            .accessibilityIdentifier("composer-usage-summary")
    }

    private struct ComposerMenuAnchor: PreferenceKey {
        static var defaultValue: Anchor<CGRect>? { nil }
        static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
            value = nextValue() ?? value
        }
    }

    private var composerMenu: some View {
        Button {
            showModelPicker = false
            showPermissionPicker = false
            showWorkspacePicker = false
            showComposerMenu.toggle()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .medium))
                .frame(width: 30, height: 30)
                .contentShape(Circle())
                .hoverFill(Circle(), opacity: 0.08)
        }
        .buttonStyle(.plain)
        .anchorPreference(key: ComposerMenuAnchor.self, value: .bounds) { $0 }
        .accessibilityLabel("更多操作")
        .help(session.sessionHarness.chatOnly ? "添加图片" : "添加图片、计划或目标")
    }

    private var composerActions: some View {
        VStack(spacing: 2) {
            composerAction("添加图片…", symbol: "photo") { pickImages() }
            if !session.sessionHarness.chatOnly {
                Divider().padding(.vertical, 3)
                composerAction("计划", symbol: "map", selected: session.record.planMode) {
                    session.setPlanMode(!session.record.planMode)
                }
                .accessibilityIdentifier("composer-plan-mode-button")
                composerAction("目标…", symbol: "target") { showGoalEditor = true }
            }
        }
        .padding(6)
        .frame(width: 180)
        .fixedSize()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.12)) }
        .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
    }

    private func composerAction(_ title: String, symbol: String, selected: Bool = false,
                                action: @escaping () -> Void) -> some View {
        Button {
            showComposerMenu = false
            action()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 22, height: 22)
                Text(title).font(.body.weight(.medium))
                Spacer()
                if selected { Image(systemName: "checkmark") }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .hoverFill(RoundedRectangle(cornerRadius: 7), opacity: 0.08)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var planApprovalBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "map.fill")
                .foregroundStyle(Color.accentColor)
            Text("计划模式 · 方案待确认（直接回复可继续修改方案）")
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Button("退出计划模式") {
                session.setPlanMode(false)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button("批准并执行") {
                session.approvePlan()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color.accentColor.opacity(0.08))
        .overlay(alignment: .top) { Divider() }
        .accessibilityIdentifier("plan-approval-bar")
    }

    private var permissionMode: PermissionMode { model.config.settings.permissionMode }

    private var canSend: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var permissionButton: some View {
        Button {
            showModelPicker = false
            showPermissionPicker.toggle()
        } label: {
            Text(permissionMode.displayName)
                .font(.callout)
                .lineLimit(1)
                .foregroundStyle(permissionMode == .autoApprove ? Color.orange : Color.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .hoverFill(Capsule(), opacity: 0.08)
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .help("权限模式：\(permissionMode.displayName)。\(permissionMode.menuDetail)")
        .popover(isPresented: $showPermissionPicker, arrowEdge: .bottom) {
            ComposerPermissionPopover(onClose: { showPermissionPicker = false }, onLearnMore: {
                showPermissionPicker = false
                UserDefaults.standard.set("sandbox", forKey: "settings.selectedTab")
                openSettings()
            })
            .environmentObject(model)
        }
    }

    private var modelButton: some View {
        let profile = model.selectedProfile
        // Width follows the selected model only, so the capsule grows and shrinks with the pick.
        return Button {
            showPermissionPicker = false
            showModelPicker.toggle()
        } label: {
            HStack(spacing: 6) {
                capsuleLabel(composerModelLabel(profile))
                    .truncationMode(.middle)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .fixedSize(horizontal: true, vertical: false)
            .hoverFill(Capsule(), opacity: 0.08)
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .background(
            GeometryReader { geo in
                Color.clear.onChange(of: geo.frame(in: .global), initial: true) { _, frame in
                    modelButtonGlobalFrame = frame
                }
            }
        )
        .accessibilityIdentifier("composer-model-button")
        .help(profile.map { p in
            p.kind.usesResponsesAPI
                ? "当前模型：\(p.name) · \(modelPickerTitle(of: p)) · 思考级别 \(reasoningLevelLabel(p.reasoningEffort))"
                : "当前模型：\(p.name) · \(modelPickerTitle(of: p))"
        } ?? "选择模型")
    }

    private func composerModelLabel(_ profile: ProviderProfile?) -> (name: String, level: String?) {
        guard let profile else { return ("选择模型", nil) }
        return (modelPickerTitle(of: profile),
                profile.kind.usesResponsesAPI ? reasoningLevelLabel(profile.reasoningEffort) : nil)
    }

    /// Capsule label: model name in primary colour, thinking level in gray.
    private func capsuleLabel(_ label: (name: String, level: String?)) -> some View {
        HStack(spacing: 5) {
            Text(label.name)
                .lineLimit(1)
                .foregroundStyle(.primary)
            if let level = label.level {
                Text(level)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var sendButton: some View {
        if session.isRunning {
            Button { session.stop() } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color.red))
            }
            .buttonStyle(.plain)
            .help("停止（⌘.）")
        } else {
            Button { submit() } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(canSend ? Color.accentColor : Color.secondary.opacity(0.35)))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!canSend)
            .help("发送（⌘Enter）")
        }
    }

    private func submit() {
        _ = submit(input, images: attachments)
    }

    @discardableResult
    private func submit(_ text: String, images: [ImageRef]) -> Bool {
        guard session.send(text, images: images) else { return false }
        if input == text { input = "" }
        attachments = []
        return true
    }

    /// Menu selection runs complete commands immediately. The one exception is
    /// /goal, which fills the template so the goal condition can be typed first.
    private func runSlashCommand(_ command: SlashCommand) {
        guard !command.needsArgument else {
            input = command.insertion
            composerFocused = true
            return
        }
        // Commands run on their own: drop the partial token and never let a
        // pending attachment turn a command into an ordinary prompt.
        if session.send(command.insertion, images: []) {
            input = ""
        }
    }

    @MainActor
    private func addAttachments(_ items: [Data]) {
        for data in items {
            do {
                let ref = try ImageStore.ingest(data, into: model.attachmentsDir)
                if !attachments.contains(ref) { attachments.append(ref) }
            } catch {
                session.record.notices.append(ChatNotice(text: "无法添加图片：\(error.localizedDescription)"))
            }
        }
    }

    @MainActor
    private func pickImages() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        addAttachments(panel.urls.compactMap { try? Data(contentsOf: $0) })
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, ImageStore.isImageFile(url), let data = try? Data(contentsOf: url) else { return }
                    Task { @MainActor in addAttachments([data]) }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                accepted = true
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in addAttachments([data]) }
                }
            }
        }
        return accepted
    }

    /// Images on the pasteboard: image files copied in Finder, or raw image data (screenshots, "Copy Image").
    /// Empty when the pasteboard holds text, so ordinary pasting is untouched.
    @MainActor
    private static func pasteboardImages() -> [Data] {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls.filter { ImageStore.isImageFile($0) }.compactMap { try? Data(contentsOf: $0) }
        }
        if pb.availableType(from: [.string]) != nil { return [] }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pb.data(forType: type) { return [data] }
        }
        return []
    }

    /// The text editor ignores pasted images, so ⌘V is checked before it reaches the editor.
    /// The same monitor drives the slash-command menu's arrow/Enter/Tab/Esc keys.
    @MainActor
    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let window = windowBox.view?.window, event.window === window, window.attachedSheet == nil
            else { return event }
            let editor = window.firstResponder as? NSTextView
            // While the input method is composing (pinyin etc.) every key belongs to it,
            // including Enter, which confirms the candidate instead of the menu.
            if let editor, editor.hasMarkedText() { return event }

            if !slashMenu.matches.isEmpty, editor != nil,
               event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
                switch event.keyCode {
                case 126: // ↑
                    slashMenu.move(-1)
                    return nil
                case 125: // ↓
                    slashMenu.move(1)
                    return nil
                case 48: // Tab
                    slashMenu.fillSelected()
                    return nil
                case 36, 76: // Return / keypad Enter
                    if event.modifierFlags.contains(.shift) { break }
                    slashMenu.chooseSelected()
                    return nil
                case 53: // Esc
                    slashMenu.dismiss()
                    return nil
                default:
                    break
                }
            }

            guard event.charactersIgnoringModifiers?.lowercased() == "v",
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
            else { return event }
            let images = Self.pasteboardImages()
            guard !images.isEmpty else { return event }
            addAttachments(images)
            return nil
        }
    }

    @MainActor
    private func removePasteMonitor() {
        if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
        pasteMonitor = nil
    }
}

/// Approval-mode menu anchored above the composer, styled like the reference picker.
struct ComposerPermissionPopover: View {
    @EnvironmentObject var model: AppModel
    var onClose: () -> Void
    var onLearnMore: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text("应如何批准操作？")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                Button("了解更多", action: onLearnMore)
                    .buttonStyle(.plain)
                    .font(.subheadline)
                    .underline()
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, 8)

            ForEach(PermissionMode.menuOrder) { mode in
                let selected = model.config.settings.permissionMode == mode
                let warning = mode == .autoApprove
                Button {
                    var settings = model.config.settings
                    settings.permissionMode = mode
                    model.updateSettings(settings)
                    onClose()
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: mode.menuSymbol)
                            .font(.body)
                            .frame(width: 22, height: 22)
                            .foregroundStyle(warning ? Color.orange : Color.primary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mode.displayName)
                                .font(.body.weight(.medium))
                                .foregroundStyle(warning ? Color.orange : Color.primary)
                            Text(mode.menuDetail)
                                .font(.caption)
                                .foregroundStyle(warning ? Color.orange.opacity(0.9) : Color.secondary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .padding(.top, 2)
                        }
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Divider().padding(.vertical, 6)

            HStack(spacing: 10) {
                Image(systemName: model.config.settings.sandboxEnabled ? "lock.shield.fill" : "lock.open")
                    .foregroundStyle(model.config.settings.sandboxEnabled ? Color.green : Color.orange)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text("终端沙箱（Seatbelt）")
                        .font(.callout.weight(.medium))
                    Text(model.config.settings.sandboxEnabled ? "隔离 bash 文件写入范围与联网请求" : "已关闭，bash 直接在宿主机运行")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { model.config.settings.sandboxEnabled },
                    set: { var s = model.config.settings; s.sandboxEnabled = $0; model.updateSettings(s) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            .padding(.horizontal, 4)
        }
        .padding(14)
        .frame(width: 372)
    }
}

/// Collects each model row's vertical position inside the picker popover.
private struct RowOffsetKey: PreferenceKey {
    static var defaultValue: [UUID: CGFloat] = [:]
    static func reduce(value: inout [UUID: CGFloat], nextValue: () -> [UUID: CGFloat]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Dark card chrome shared by both picker levels.
private struct PickerCardStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(red: 0x1C / 255, green: 0x1C / 255, blue: 0x1E / 255))
                    .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
            )
    }
}

private extension Color {
    static let pickerText = Color.white
    static let pickerSecondary = Color(white: 0.56)
    /// Balance text next to a model name: lighter (dimmer) than the secondary gray.
    static let pickerBalance = Color(white: 0.42)
    static let pickerHover = Color.white.opacity(0.08)
    static let pickerSelected = Color.white.opacity(0.11)
}

/// 工作区选择器：从输入框上方按钮向上弹出的深色卡片（搜索 + 新建工作区 + 工作区列表）。
struct ComposerWorkspacePopover: View {
    @EnvironmentObject var model: AppModel
    var selectedWorkspace: String?
    var onSelect: (String) -> Void
    var onCreateWorkspace: () -> Void
    var onClose: () -> Void

    @State private var searchText = ""
    @FocusState private var searchFocused: Bool

    private static let rowHeight: CGFloat = 36
    private static let maxVisibleRows = 8

    private var filteredWorkspaces: [String] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return model.visibleWorkspaces }
        return model.visibleWorkspaces.filter {
            URL(fileURLWithPath: $0).lastPathComponent.localizedCaseInsensitiveContains(keyword)
                || $0.localizedCaseInsensitiveContains(keyword)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchField
            hairline.padding(.vertical, 6)
            newWorkspaceRow
            hairline.padding(.vertical, 6)
            workspaceList
        }
        .padding(14)
        .frame(width: 320)
        .modifier(PickerCardStyle())
        .environment(\.colorScheme, .dark)
    }

    private var hairline: some View {
        Rectangle().fill(Color.white.opacity(0.09)).frame(height: 1)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13))
                .foregroundStyle(Color.pickerSecondary)
            TextField("搜索工作区", text: $searchText)
                .textFieldStyle(.plain)
                .font(.callout)
                .foregroundStyle(Color.pickerText)
                .focused($searchFocused)
                .onExitCommand { onClose() }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(0.06))
        )
        .padding(.bottom, 4)
        .onAppear { searchFocused = true }
    }

    private var newWorkspaceRow: some View {
        Button(action: onCreateWorkspace) {
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.pickerSecondary)
                    .frame(width: 20)
                Text("新建工作区")
                    .font(.callout)
                    .foregroundStyle(Color.pickerText)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 10)
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
            .hoverFill(RoundedRectangle(cornerRadius: 7, style: .continuous), opacity: 0.08)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var workspaceList: some View {
        let workspaces = filteredWorkspaces
        if workspaces.isEmpty {
            Text(searchText.trimmingCharacters(in: .whitespaces).isEmpty ? "还没有工作区" : "没有匹配的工作区")
                .font(.callout)
                .foregroundStyle(Color.pickerSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
        } else if workspaces.count > Self.maxVisibleRows {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(workspaces, id: \.self) { workspaceRow($0) }
                }
            }
            .frame(height: Self.rowHeight * CGFloat(Self.maxVisibleRows))
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(workspaces, id: \.self) { workspaceRow($0) }
            }
        }
    }

    private func workspaceRow(_ ws: String) -> some View {
        let selected = selectedWorkspace.map { WorkspaceRegistry.normalize($0) } == WorkspaceRegistry.normalize(ws)
        return Button {
            onSelect(ws)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selected ? "folder.fill" : "folder")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? Color.white : Color.pickerSecondary)
                    .frame(width: 20)
                Text(URL(fileURLWithPath: ws).lastPathComponent)
                    .font(.callout)
                    .foregroundStyle(Color.pickerText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: Self.rowHeight)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? Color.pickerSelected : .clear)
            )
            .hoverFill(RoundedRectangle(cornerRadius: 7, style: .continuous), opacity: 0.08)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(ws)
    }
}

/// Model picker, drawn as a dark custom card above the composer (not a system popover, which
/// cannot be restyled). Level 1 lists models; hovering a Responses model opens level 2 (thinking
/// effort) attached to its side. Selection and effort behaviour is unchanged.
struct ComposerModelPopover: View {
    @EnvironmentObject var model: AppModel
    var onClose: () -> Void
    var onOpenSettings: () -> Void
    /// Snapshot/testing hook: show the thinking-depth flyout for this profile immediately.
    var initialHoverReasoningID: UUID? = nil
    /// Which side of the list the effort card opens on (room is reserved so the list never jumps).
    /// Responses profile the pointer is on; its thinking-depth flyout sits beside the list.
    @State private var hoveredReasoningID: UUID?
    /// Row that currently draws the hover plate.
    @State private var hoveredRowID: UUID?
    /// Vertical offset of each model row, so the flyout lines up with its row.
    @State private var rowOffsets: [UUID: CGFloat] = [:]
    /// Invalidates a pending hover-out close when the pointer moves into the flyout.
    @State private var hoverToken = 0
    @State private var listHeight: CGFloat = 0
    @State private var measuredFlyoutHeight: CGFloat = ComposerModelPopover.flyoutHeight

    /// The list hugs its widest row; this floor keeps short names from looking cramped.
    static let minListWidth: CGFloat = 200
    static let flyoutWidth: CGFloat = 172
    static let gap: CGFloat = 6
    private static let rowHeight: CGFloat = 38
    /// Effort card: header 34 + 5 rows x 36 + bottom 6.
    static let flyoutHeight: CGFloat = 34 + 5 * 36 + 6
    private static let popoverSpace = "composerModelPopover"

    var body: some View {
        popoverBody
            .onAppear { model.balances.refresh(profiles: model.config.profiles) }
    }

    private var popoverBody: some View {
        // The effort card always opens on the LEFT of the model list, aligned so its bottom edge
        // never drops below the list's bottom edge (which hugs the model button). The flyout lives
        // in a zero-width column before the list so it never shifts the list or gets clipped.
        HStack(alignment: .bottom, spacing: 0) {
            flyoutColumn
            listCard
        }
        .coordinateSpace(name: Self.popoverSpace)
        .onPreferenceChange(RowOffsetKey.self) { rowOffsets = $0 }
        .environment(\.colorScheme, .dark)
        .onAppear {
            if let initialHoverReasoningID,
               model.config.profiles.contains(where: { $0.id == initialHoverReasoningID }) {
                hoveredReasoningID = initialHoverReasoningID
                hoveredRowID = initialHoverReasoningID
            }
        }
    }

    // MARK: Level 1

    private var listCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("模型")
                .font(.subheadline)
                .foregroundStyle(Color.pickerSecondary)
                .padding(.horizontal, 16)
                .padding(.top, 11)
                .padding(.bottom, 5)

            if model.config.profiles.isEmpty {
                Text("还没有模型，请先在设置里添加")
                    .font(.callout)
                    .foregroundStyle(Color.pickerSecondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            } else if model.config.profiles.count > 8 {
                ScrollView { modelRows }
                    .frame(minWidth: Self.minListWidth)
                    .frame(height: Self.rowHeight * 8)
            } else {
                modelRows
            }

            hairline.padding(.vertical, 5)
            Button(action: onOpenSettings) {
                HStack(spacing: 10) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.pickerSecondary)
                        .frame(width: 20)
                    Text("模型设置…")
                        .font(.callout)
                        .foregroundStyle(Color.pickerText)
                    Spacer(minLength: 16)
                }
                .padding(.horizontal, 10)
                .frame(height: 36)
                .hoverFill(RoundedRectangle(cornerRadius: 8, style: .continuous), opacity: 0.08)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
        }
        .frame(minWidth: Self.minListWidth, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        .background(GeometryReader { geo in
            Color.clear.onChange(of: geo.size.height, initial: true) { _, h in listHeight = h }
        })
        .modifier(PickerCardStyle())
    }

    private var hairline: some View {
        Rectangle().fill(Color.white.opacity(0.09)).frame(height: 1)
    }

    private var modelRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.config.profiles) { profile in
                modelRow(profile)
            }
        }
    }

    private func modelRow(_ profile: ProviderProfile) -> some View {
        let selected = profile.id == model.config.selectedProfileID
        let hasMenu = profile.kind.usesResponsesAPI
        let detail = profile.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? profile.kind.displayName
            : "\(profile.name) · \(profile.kind.displayName)"
        return Button {
            model.selectProfile(profile.id)
            onClose()
        } label: {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Text(modelPickerTitle(of: profile))
                        .foregroundStyle(Color.pickerText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if hasMenu {
                        Text(reasoningLevelLabel(profile.reasoningEffort))
                            .foregroundStyle(Color.pickerSecondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                    PickerBalanceLabel(profile: profile, store: model.balances)
                }
                .font(.callout)
                Spacer(minLength: 8)
                if hasMenu {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.pickerSecondary)
                }
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.pickerText)
                    .frame(width: 14)
                    .opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 10)
            .frame(height: Self.rowHeight)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill((hoveredRowID == profile.id || hoveredReasoningID == profile.id) ? Color.pickerHover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .accessibilityIdentifier("model-row-\(modelPickerTitle(of: profile))")
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: RowOffsetKey.self,
                    value: [profile.id: geo.frame(in: .named(Self.popoverSpace)).minY]
                )
            }
        )
        .help(detail)
        .onHover { hovering in
            if hovering {
                hoveredRowID = profile.id
            } else if hoveredRowID == profile.id {
                hoveredRowID = nil
            }
            guard hasMenu else {
                if hovering {
                    hoverToken += 1
                    hoveredReasoningID = nil
                }
                return
            }
            if hovering { showReasoningFlyout(for: profile.id) } else { scheduleFlyoutHide() }
        }
    }

    // MARK: Level 2

    /// Zero-width column anchored to the list's bottom-leading edge; the flyout hangs to its left.
    /// Anchoring to the bottom ensures the flyout never extends below the model list into the composer,
    /// while still tracking the hovered row's top edge when the list is tall enough.
    private var flyoutColumn: some View {
        Color.clear
            .frame(width: 0)
            .overlay(alignment: .bottomTrailing) {
                if let profile = hoveredProfile {
                    VStack(spacing: 0) {
                        reasoningFlyout(for: profile)
                        Spacer(minLength: 0).frame(height: flyoutBottomOffset(for: profile))
                    }
                    .fixedSize()
                }
            }
    }

    /// Distance from the bottom of the list card to the bottom of the flyout card.
    /// Tracks the hovered row's top edge when space allows; clamps cleanly to 0 so the flyout's
    /// bottom edge aligns flush with the list's bottom edge when hovering lower rows or short lists.
    private func flyoutBottomOffset(for profile: ProviderProfile) -> CGFloat {
        let effectiveFlyoutHeight = measuredFlyoutHeight > 0 ? measuredFlyoutHeight : Self.flyoutHeight
        let maxLift = max(0, listHeight - effectiveFlyoutHeight)
        guard maxLift > 0, let rowMinY = rowOffsets[profile.id] else { return 0 }
        let wantedTop = max(0, rowMinY - 6)
        let wantedBottom = listHeight - (wantedTop + effectiveFlyoutHeight)
        return max(0, min(wantedBottom, maxLift))
    }

    private var hoveredProfile: ProviderProfile? {
        guard let hoveredReasoningID else { return nil }
        return model.config.profiles.first { $0.id == hoveredReasoningID }
    }

    /// Second-level card: thinking depth (`reasoning.effort`) for a Responses profile.
    private func reasoningFlyout(for profile: ProviderProfile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("思考级别")
                    .font(.subheadline)
                    .foregroundStyle(Color.pickerSecondary)
                Spacer(minLength: 8)
                Image(systemName: "info.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.pickerSecondary)
                    .help("对应 Responses 接口的 reasoning.effort；选“默认”则不发送该参数")
            }
            .padding(.horizontal, 16)
            .padding(.top, 11)
            .padding(.bottom, 5)
            reasoningEffortRow(profile: profile, effort: nil, title: "默认", detail: "跟随模型自身默认级别（不发送参数）")
            ForEach(ReasoningEffort.allCases) { effort in
                reasoningEffortRow(profile: profile, effort: effort, title: effort.displayName, detail: effort.menuDetail)
            }
            Spacer().frame(height: 6)
        }
        .frame(minWidth: Self.flyoutWidth, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        .background(GeometryReader { geo in
            Color.clear.onChange(of: geo.size.height, initial: true) { _, h in measuredFlyoutHeight = h }
        })
        .modifier(PickerCardStyle())
        // Include the gap inside the hover hit-target so moving horizontally between the list and
        // flyout never triggers a hover-out flicker.
        .padding(.trailing, Self.gap)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hoverToken += 1 } else { scheduleFlyoutHide() }
        }
    }

    private func showReasoningFlyout(for id: UUID) {
        hoverToken += 1
        if hoveredReasoningID != id {
            withAnimation(.easeOut(duration: 0.1)) { hoveredReasoningID = id }
        }
    }

    /// Small delay so the pointer can travel from a model row into the flyout.
    private func scheduleFlyoutHide() {
        hoverToken += 1
        let token = hoverToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard token == hoverToken else { return }
            withAnimation(.easeOut(duration: 0.1)) { hoveredReasoningID = nil }
        }
    }

    private func reasoningEffortRow(profile: ProviderProfile, effort: ReasoningEffort?, title: String, detail: String) -> some View {
        let selected = profile.reasoningEffort == effort
        return EffortRow(title: title, detail: detail, selected: selected) {
            model.setReasoningEffort(effort, for: profile.id)
            model.selectProfile(profile.id)
            onClose()
        }
    }
}

private struct EffortRow: View {
    let title: String
    let detail: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.callout)
                    .foregroundStyle(Color.pickerText)
                Spacer(minLength: 12)
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.pickerText)
                    .opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? Color.pickerSelected : (hovering ? Color.pickerHover : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .onHover { hovering = $0 }
        .help(detail)
    }
}

/// Dimmed balance next to a model name. Nothing for vendors without balance support.
fileprivate struct PickerBalanceLabel: View {
    let profile: ProviderProfile
    @ObservedObject var store: BalanceStore

    var body: some View {
        // DeepSeek / MiniMax / GLM without an API key yet: nothing to say (the model can't be used either).
        if let state = store.state(for: profile), let text = balanceText(state),
           !(state == .notConfigured && BalanceProvider.detect(profile: profile)?.usesModelKey == true) {
            Text(text)
                .help(balanceHelp(state))
                .font(.system(size: 12))
                .foregroundStyle(Color.pickerBalance)
                .lineLimit(1)
                .layoutPriority(1)
                .accessibilityIdentifier("model-balance-\(modelPickerTitle(of: profile))")
        }
    }
}

fileprivate func balanceText(_ state: BalanceState) -> String? {
    switch state {
    case .notConfigured: return "未配置余额"
    case .loading: return "…"
    case .ok(let r): return r.display
    case .failed: return "—"
    }
}

/// Tooltip with the details (breakdown, error, or what to configure).
fileprivate func balanceHelp(_ state: BalanceState) -> String {
    switch state {
    case .notConfigured: return "在 设置 › 模型 中填写余额查询凭证后即可显示余额"
    case .loading: return "正在查询余额…"
    case .ok(let r): return "余额 " + r.display + (r.note.map { "\n\($0)" } ?? "")
    case .failed(let msg): return "余额查询失败：\(msg)"
    }
}

fileprivate func modelPickerTitle(of profile: ProviderProfile) -> String {
    let id = profile.model.trimmingCharacters(in: .whitespacesAndNewlines)
    let displayName = profile.cachedModels?.first { $0.id == id }?.displayName
    for value in [displayName ?? "", id, profile.name] {
        let title = value.prefix { $0 != "(" && $0 != "（" }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
    }
    return "未命名模型"
}

/// Thinking level shown next to the model name, e.g. "中" (no "思考" prefix).
fileprivate func reasoningLevelLabel(_ effort: ReasoningEffort?) -> String {
    effort?.displayName ?? "默认"
}

fileprivate func modelPickerTitles(in profiles: [ProviderProfile]) -> [String] {
    var seen = Set<String>()
    var titles: [String] = []
    for profile in profiles {
        let title = modelPickerTitle(of: profile)
        if seen.insert(title).inserted { titles.append(title) }
    }
    return titles.isEmpty ? ["选择模型"] : titles
}

struct DetailTimeline<Placeholder: View>: View {
    @ObservedObject var session: SessionController
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var visibleCount = 24

    private enum Item: Identifiable {
        case message(ChatMessage)
        case notice(ChatNotice)
        var id: UUID { switch self { case .message(let m): return m.id; case .notice(let n): return n.id } }
        var date: Date { switch self { case .message(let m): return m.date; case .notice(let n): return n.date } }
    }

    private var timeline: [Item] {
        let rows = session.record.messages.compactMap { message -> Item? in
            if message.isToolResultMessage && !message.blocks.contains(where: { block in
                guard let text = block.textValue else { return false }
                return !text.isEmpty && !text.hasPrefix("[image omitted: ")
            }) { return nil }
            return .message(message)
        }
        return (rows + session.record.notices.map { Item.notice($0) })
            .sorted { $0.date < $1.date }
    }

    private var results: [String: (String, Bool)] {
        var map: [String: (String, Bool)] = [:]
        for m in session.record.messages where m.role == .user {
            for b in m.blocks { if case .toolResult(let id, let c, let e) = b { map[id] = (c, e) } }
        }
        return map
    }

    var body: some View {
        let items = timeline
        let res = results
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if items.isEmpty && !session.isRunning && session.compactStartedAt == nil { placeholder() }
                if items.count > visibleCount {
                    Button("显示更早的记录") { visibleCount += 24 }
                }
                ForEach(items.suffix(visibleCount)) { item in
                    switch item {
                    case .message(let message): MessageView(message: message, results: res, session: session)
                    case .notice(let notice):
                        let isLatest = notice.id == session.record.notices.last?.id
                        let resumable = isLatest && !session.isRunning && ChatView.isResumablePauseNotice(notice.text)
                        NoticeRow(text: notice.text, date: notice.date, onContinue: resumable ? { session.continueRun() } : nil)
                    }
                }
                if let compactStart = session.compactStartedAt {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在压缩上下文…")
                        TimelineView(.periodic(from: compactStart, by: 1)) { tick in
                            Text(SessionController.durationText(since: compactStart, to: tick.date))
                        }
                    }
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
                if session.isRunning {
                    StreamingView(stream: session.stream, known: Set(session.record.messages.flatMap { $0.toolUses.map(\.id) }), harness: session.sessionHarness)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .defaultScrollAnchor(.bottom)
    }
}

struct NoticeRow: View {
    var text: String
    var date: Date
    var onContinue: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text(text).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            if let onContinue {
                Button("继续运行", action: onContinue)
                    .controlSize(.small)
            }
            Spacer()
            Text(date, format: .dateTime.hour().minute().second()).font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }
}

struct MessageView: View {
    let message: ChatMessage
    let results: [String: (String, Bool)]
    @ObservedObject var session: SessionController

    var body: some View {
        switch message.role {
        case .user:
            if message.isToolResultMessage {
                let notes = message.blocks.compactMap { $0.textValue }.filter { !$0.hasPrefix("[image omitted: ") }
                if !notes.isEmpty { InjectedView(title: "系统提示", text: notes.joined(separator: "\n")) }
            } else if message.synthetic {
                InjectedView(title: injectedTitle, text: message.text)
            } else {
                HStack {
                    Spacer(minLength: 80)
                    VStack(alignment: .trailing, spacing: 4) {
                        ForEach(Array(message.blocks.enumerated()), id: \.offset) { i, b in
                            if case .text(let t) = b {
                                if i == 0 {
                                    if !t.isEmpty {
                                        Text(t).textSelection(.enabled)
                                            .padding(10)
                                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.15)))
                                    }
                                } else {
                                    Text(t).font(.caption).foregroundStyle(.secondary)
                                }
                            } else if case .image(let ref) = b {
                                AttachmentThumb(ref: ref, side: 220)
                                    .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: ref.path)) }
                                    .help("点击用默认应用打开")
                            }
                        }
                    }
                }
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(message.blocks.enumerated()), id: \.offset) { _, b in
                    switch b {
                    case .thinking(let t):
                        if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            DisclosureGroup("思考过程") {
                                Text(t).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                            }.font(.callout)
                        }
                    case .text(let t):
                        if !t.isEmpty { MarkdownText(text: t) }
                    case .toolUse(let id, let name, let input):
                        let r = results[id]
                        ToolCallCard(name: name, input: input.jsonString(pretty: true), output: r?.0, isError: r?.1 ?? false,
                                     running: r == nil && session.isRunning, toolUseID: id, harness: session.sessionHarness)
                    case .toolResult, .image, .reasoning:
                        EmptyView()
                    }
                }
            }
        }
    }

    private var injectedTitle: String {
        let t = message.text
        if t.hasPrefix("<background-results>") { return "后台任务结果" }
        if t.hasPrefix("<relevant-memories>") { return "相关记忆" }
        if t.hasPrefix("<team-events>") { return "团队消息" }
        if t.hasPrefix("[Goal evaluator]") { return "目标评估" }
        if t.hasPrefix("[Max tokens reached]") { return "输出截断续跑" }
        if t.hasPrefix("[Context compacted]") || t.hasPrefix("[Reactive compact]") || t.hasPrefix("[Compacted on request]") || t.hasPrefix("[Manual compact]") { return "上下文摘要" }
        if t.range(of: #"^\[\d+ messages archived"#, options: .regularExpression) != nil { return "已归档" }
        if t.hasPrefix("[Continue]") { return "继续执行" }
        if t.hasPrefix("[Loop guard]") { return "循环保护" }
        if t.hasPrefix("[Turn limit reached]") { return "轮数上限" }
        if t.hasPrefix("[Scheduled") { return "定时任务" }
        return "系统注入"
    }
}

struct InjectedView: View {
    var title: String
    var text: String
    @State private var expanded = false
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Text(text).font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(title, systemImage: "arrow.turn.down.right").font(.callout).foregroundStyle(.secondary)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
    }
}

struct ToolCallCard: View {
    var name: String
    var input: String
    var output: String?
    var isError: Bool
    var running: Bool
    var toolUseID: String? = nil
    var harness: Harness? = nil
    @State private var expanded = false

    private var isAgentCall: Bool { name == "task" || name == "delegate_agent" }

    private var summary: String {
        guard let v = JSONValue.parse(input) else { return "" }
        if let todos = v["todos"]?.arrayValue {
            let done = todos.filter { $0["status"]?.stringValue == "completed" }.count
            return "\(todos.count) 项待办，已完成 \(done) 项"
        }
        if name == "grep", let pat = v["pattern"]?.stringValue {
            var label = pat.replacingOccurrences(of: "\n", with: " ")
            if let path = v["path"]?.stringValue, !path.isEmpty { label += " · \(path)" }
            else if let inc = v["include"]?.stringValue, !inc.isEmpty { label += " · \(inc)" }
            return label
        }
        if name == "edit_file", let path = v["path"]?.stringValue, let edits = v["edits"]?.arrayValue, edits.count > 1 {
            return "\(path)（\(edits.count) 处修改）"
        }
        if name == "bash", let cmd = v["command"]?.stringValue {
            let prefix = (v["bypass_sandbox"]?.boolValue == true) ? "[沙箱外] " : ""
            return prefix + cmd.replacingOccurrences(of: "\n", with: " ")
        }
        if isAgentCall, let d = v["description"]?.stringValue, !d.isEmpty {
            let agent = v["agent"]?.stringValue.map { "[\($0)] " } ?? ""
            return agent + d
        }
        for key in ["command", "path", "pattern", "prompt", "subject", "name", "task_id", "cron", "to"] {
            if let s = v[key]?.stringValue { return s.replacingOccurrences(of: "\n", with: " ") }
        }
        return input.replacingOccurrences(of: "\n", with: " ")
    }

    private var icon: String {
        switch name {
        case "bash": return "terminal"
        case "read_file": return "doc.text"
        case "read_image": return "photo"
        case "write_file", "edit_file": return "square.and.pencil"
        case "glob": return "magnifyingglass"
        case "grep": return "doc.text.magnifyingglass"
        case "todo_write": return "checklist"
        case "task": return "person.crop.circle.badge.plus"
        case "delegate_agent": return "arrow.triangle.branch"
        case "load_skill": return "book"
        case "compact": return "rectangle.compress.vertical"
        default:
            if name.hasPrefix("mcp__") { return "puzzlepiece.extension" }
            if name.contains("task") { return "point.3.connected.trianglepath.dotted" }
            if name.contains("cron") { return "clock" }
            if name.contains("teammate") || name.contains("message") || name.contains("worktree") { return "person.3" }
            return "wrench.and.screwdriver"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: icon).frame(width: 16)
                    Text(name).font(.callout.monospaced().bold())
                    Text(summary).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if running { ProgressView().controlSize(.small) }
                    else if isError { Image(systemName: "xmark.octagon.fill").foregroundStyle(.red) }
                    else if output != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isAgentCall, let harness, let toolUseID {
                SubagentCardSection(harness: harness, toolUseID: toolUseID, running: running)
            }
            if expanded {
                Text("输入").font(.caption).foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    Text(input).font(.caption.monospaced()).textSelection(.enabled)
                }
                if let output {
                    Text("输出").font(.caption).foregroundStyle(.secondary)
                    ScrollView {
                        Text(output.count > 20_000 ? String(output.prefix(20_000)) + "\n…" : output)
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 280)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(isError ? Color.red.opacity(0.06) : Color.secondary.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.15)))
    }
}

struct StreamingView: View {
    @ObservedObject var stream: SessionStream
    let known: Set<String>
    var harness: Harness? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !stream.thinking.isEmpty {
                Text(stream.thinking.suffix(1500)).font(.callout).foregroundStyle(.secondary)
            }
            if !stream.text.isEmpty { MarkdownText(text: stream.text) }
            ForEach(stream.tools.keys.sorted().filter { !known.contains($0) }, id: \.self) { id in
                if let t = stream.tools[id] {
                    ToolCallCard(name: t.name, input: t.input, output: t.output, isError: t.isError, running: t.output == nil, toolUseID: id, harness: harness)
                }
            }
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("智能体工作中…").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Renders fenced code blocks as monospaced boxes and the rest as inline Markdown.
struct MarkdownText: View {
    var text: String

    private var segments: [(isCode: Bool, text: String)] {
        var out: [(Bool, String)] = []
        var current: [String] = []
        var inCode = false
        for line in text.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                out.append((inCode, current.joined(separator: "\n")))
                current = []
                inCode.toggle()
                continue
            }
            current.append(line)
        }
        out.append((inCode, current.joined(separator: "\n")))
        return out.filter { !$0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map { (isCode: $0.0, text: $0.1) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                if seg.isCode {
                    ScrollView(.horizontal) {
                        Text(seg.text).font(.callout.monospaced()).textSelection(.enabled).padding(8)
                    }
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.1)))
                } else {
                    Text(Self.attributed(seg.text)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    static func attributed(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}

struct ApprovalStack: View {
    @EnvironmentObject var model: AppModel
    let session: SessionController
    var body: some View {
        VStack(spacing: 8) {
            ForEach(model.pendingApprovals(for: session)) { p in ApprovalCard(pending: p) }
            SessionAlwaysAllowedList(session: session)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.yellow.opacity(0.08))
    }
}

/// Session-level "始终允许" grants (this session's, plus teammates' own), each with 撤销.
struct SessionAlwaysAllowedList: View {
    @EnvironmentObject var model: AppModel
    let session: SessionController
    var body: some View {
        let entries = model.alwaysAllowedEntries(for: session)
        if !entries.isEmpty {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(entries) { e in
                        HStack {
                            Text(e.tool).font(.caption.monospaced())
                            if let agent = e.agent { Text("（队友 \(agent)）").font(.caption2).foregroundStyle(.secondary) }
                            Spacer()
                            Button("撤销") { model.revokeAlwaysAllowed(e, in: session) }.controlSize(.small)
                        }
                    }
                    Text("只对当前会话生效（队友的授权只对该队友生效），重启应用后清空。").font(.caption2).foregroundStyle(.secondary)
                }.padding(.top, 4)
            } label: {
                Text("本会话始终允许的工具（\(entries.count)）").font(.caption.weight(.semibold))
            }
        }
    }
}

struct ApprovalCard: View {
    @EnvironmentObject var model: AppModel
    let pending: PendingApproval
    var body: some View {
        let r = pending.request
        let isBash = (r.toolName == "bash" || r.toolName == "background_run")
        let command = r.input["command"]?.stringValue ?? ""
        let bypassSandbox = r.input["bypass_sandbox"]?.boolValue == true
        let suggestedPrefix = isBash ? CommandPrefixMatcher.suggestedPrefix(for: command) : nil
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text("需要审批：\(r.reason)").bold()
                if bypassSandbox {
                    Text("脱离沙箱")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange.opacity(0.16)))
                }
                Spacer()
                let source = (!r.workspacePath.isEmpty && !model.isDefaultWorkspace(r.workspacePath) && model.config.workspaces.count > 1)
                    ? "\(URL(fileURLWithPath: r.workspacePath).lastPathComponent) · \(r.agentName)"
                    : r.agentName
                Text("来自 \(source)").font(.caption).foregroundStyle(.secondary)
            }
            Text("\(r.toolName)  \(r.input["command"]?.stringValue ?? r.input["path"]?.stringValue ?? r.input.jsonString())")
                .font(.callout.monospaced()).lineLimit(4).textSelection(.enabled)
            HStack {
                Spacer()
                Button("拒绝", role: .destructive) { model.resolveApproval(r.id, .deny) }
                if let suggestedPrefix {
                    Button("始终允许「\(suggestedPrefix)」") {
                        model.resolveApproval(r.id, .allowCommandPrefix(suggestedPrefix))
                    }
                    .help("对所有工作区后续结构干净的「\(suggestedPrefix) …」命令自动放行（全局，可在 设置 → 权限与沙箱（全局） 中撤销）")
                } else if !isBash {
                    Button("本次会话始终允许") { model.resolveApproval(r.id, .allowAlways) }
                }
                Button("允许一次") { model.resolveApproval(r.id, .allowOnce) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }
}
