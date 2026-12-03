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
    @State private var input = ""
    @State private var attachments: [ImageRef] = []
    @State private var pasteMonitor: Any?
    @State private var windowBox = WindowBox()
    @State private var goalDraft = ""
    @State private var showGoalEditor = false

    private enum Item: Identifiable {
        case message(ChatMessage)
        case notice(ChatNotice)
        var id: UUID { switch self { case .message(let m): return m.id; case .notice(let n): return n.id } }
        var date: Date { switch self { case .message(let m): return m.date; case .notice(let n): return n.date } }
    }

    private var timeline: [Item] {
        (session.record.messages.map { Item.message($0) } + session.record.notices.map { Item.notice($0) })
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
        VStack(spacing: 0) {
            if let goal = session.record.goal { goalBar(goal) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if session.record.messages.isEmpty && session.record.notices.isEmpty { emptyState }
                        let res = results
                        ForEach(timeline) { item in
                            switch item {
                            case .message(let m): MessageView(message: m, results: res, session: session)
                            case .notice(let n): NoticeRow(text: n.text, date: n.date)
                            }
                        }
                        if session.isRunning { StreamingView(session: session, knownResults: res) }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                }
                .onChange(of: session.record.messages.count) { proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: session.streamingText) { proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: session.record.notices.count) { proxy.scrollTo("bottom", anchor: .bottom) }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            if !model.pendingApprovals.isEmpty { ApprovalStack() }
            Divider()
            composer
        }
        .navigationTitle(session.record.title)
        .navigationSubtitle(subtitle)
        .sheet(isPresented: $showGoalEditor) { goalEditor }
    }

    private var subtitle: String {
        let u = session.record.usage
        let profile = model.selectedProfile.map { "\($0.name) · \($0.model)" } ?? "未配置模型"
        return "\(profile)　输入 \(u.input) / 输出 \(u.output) tokens"
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("HarnessStudio").font(.largeTitle.bold())
            Text("工作区：\(model.config.workspacePath)").foregroundStyle(.secondary)
            Text("直接输入任务即可。可用命令：").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("/goal <完成条件>　设定目标，由独立评估器判断是否完成")
                Text("/goal clear　清除目标　·　/compact　压缩上下文　·　/clear　清空会话")
            }
            .font(.callout.monospaced())
            .foregroundStyle(.secondary)
            if model.selectedProfile == nil || KeychainStore.load(account: model.selectedProfile!.id.uuidString) == nil {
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
        VStack(alignment: .leading, spacing: 8) {
        if !attachments.isEmpty { attachmentStrip }
        HStack(alignment: .bottom, spacing: 10) {
            ZStack(alignment: .topLeading) {
                if input.isEmpty {
                    Text(session.isRunning ? "运行中…可继续输入，结束后自动发送" : "输入任务，Enter 发送，Shift+Enter 换行")
                        .foregroundStyle(.tertiary).padding(.horizontal, 5).padding(.vertical, 8)
                }
                TextEditor(text: $input)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 40, maxHeight: 160)
                    .fixedSize(horizontal: false, vertical: true)
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) || press.modifiers.contains(.option) { return .ignored }
                        submit()
                        return .handled
                    }
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))

            VStack(spacing: 6) {
                Button { pickImages() } label: { Image(systemName: "paperclip") }
                    .help("添加图片（也可以粘贴或拖进来）")
                Button { showGoalEditor = true } label: { Image(systemName: "target") }
                    .help("设定目标（/goal）")
                if session.isRunning {
                    Button(role: .destructive) { session.stop() } label: { Image(systemName: "stop.fill") }
                        .help("停止（⌘.）")
                } else {
                    Button { submit() } label: { Image(systemName: "paperplane.fill") }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty)
                        .help("发送")
                }
            }
            .controlSize(.large)
        }
        }
        .padding(12)
        .background(WindowReader(box: windowBox))
        .onDrop(of: [.fileURL, .image], isTargeted: nil) { providers in handleDrop(providers) }
        .onAppear { installPasteMonitor() }
        .onDisappear { removePasteMonitor() }
        .overlay(alignment: .topTrailing) {
            if !session.queued.isEmpty {
                Text("排队 \(session.queued.count) 条").font(.caption).padding(4).background(.thinMaterial, in: Capsule()).padding(.trailing, 60).offset(y: -10)
            }
        }
    }

    private func submit() {
        if session.send(input, images: attachments) {
            input = ""
            attachments = []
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
    @MainActor
    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.charactersIgnoringModifiers?.lowercased() == "v",
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  let window = windowBox.view?.window, event.window === window, window.attachedSheet == nil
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

struct NoticeRow: View {
    var text: String
    var date: Date
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text(text).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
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
                let notes = message.blocks.compactMap { $0.textValue }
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
                        DisclosureGroup("思考过程") {
                            Text(t).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        }.font(.callout)
                    case .text(let t):
                        if !t.isEmpty { MarkdownText(text: t) }
                    case .toolUse(let id, let name, let input):
                        let r = results[id]
                        ToolCallCard(name: name, input: input.jsonString(pretty: true), output: r?.0, isError: r?.1 ?? false,
                                     running: r == nil && session.isRunning)
                    case .toolResult, .image:
                        EmptyView()
                    }
                }
            }
        }
    }

    private var injectedTitle: String {
        let t = message.text
        if t.hasPrefix("<background-results>") { return "后台任务结果" }
        if t.hasPrefix("<team-events>") { return "团队消息" }
        if t.hasPrefix("[Goal evaluator]") { return "目标评估" }
        if t.hasPrefix("[Context compacted]") || t.hasPrefix("[Reactive compact]") || t.hasPrefix("[Compacted on request]") || t.hasPrefix("[Manual compact]") { return "上下文摘要" }
        if t.range(of: #"^\[\d+ messages archived"#, options: .regularExpression) != nil { return "已归档" }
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
    @State private var expanded = false

    private var summary: String {
        guard let v = JSONValue.parse(input) else { return "" }
        if let todos = v["todos"]?.arrayValue {
            let done = todos.filter { $0["status"]?.stringValue == "completed" }.count
            return "\(todos.count) 项待办，已完成 \(done) 项"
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
        case "write_file", "edit_file": return "square.and.pencil"
        case "glob": return "magnifyingglass"
        case "todo_write": return "checklist"
        case "task": return "person.crop.circle.badge.plus"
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
    @ObservedObject var session: SessionController
    var knownResults: [String: (String, Bool)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !session.streamingThinking.isEmpty {
                Text(session.streamingThinking.suffix(1500)).font(.callout).foregroundStyle(.secondary)
            }
            if !session.streamingText.isEmpty { MarkdownText(text: session.streamingText) }
            let known = Set(session.record.messages.flatMap { $0.toolUses.map { $0.id } })
            ForEach(session.liveTools.keys.sorted().filter { !known.contains($0) }, id: \.self) { id in
                if let t = session.liveTools[id] {
                    ToolCallCard(name: t.name, input: t.input, output: t.output, isError: t.isError, running: t.output == nil)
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
    var body: some View {
        VStack(spacing: 8) {
            ForEach(model.pendingApprovals) { p in ApprovalCard(pending: p) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.yellow.opacity(0.08))
    }
}

struct ApprovalCard: View {
    @EnvironmentObject var model: AppModel
    let pending: PendingApproval
    var body: some View {
        let r = pending.request
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text("需要审批：\(r.reason)").bold()
                Spacer()
                Text("来自 \(r.agentName)").font(.caption).foregroundStyle(.secondary)
            }
            Text("\(r.toolName)  \(r.input["command"]?.stringValue ?? r.input["path"]?.stringValue ?? r.input.jsonString())")
                .font(.callout.monospaced()).lineLimit(4).textSelection(.enabled)
            HStack {
                Spacer()
                Button("拒绝", role: .destructive) { model.resolveApproval(r.id, .deny) }
                if r.toolName != "bash" {
                    Button("本次会话始终允许") { model.resolveApproval(r.id, .allowAlways) }
                }
                Button("允许一次") { model.resolveApproval(r.id, .allowOnce) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }
}
