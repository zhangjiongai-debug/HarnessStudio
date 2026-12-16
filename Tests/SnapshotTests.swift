import AppKit
import SwiftUI

// Offscreen UI snapshots driven by a scripted mock model (development check only).

@MainActor
func writePNG(_ rep: NSBitmapImageRep, to path: String) {
    guard let png = rep.representation(using: .png, properties: [:]) else { print("png failed"); return }
    try? png.write(to: URL(fileURLWithPath: path))
    print("wrote \(path) \(rep.pixelsWide)x\(rep.pixelsHigh)")
}

@MainActor
func snapshot<V: View>(_ view: V, size: CGSize, path: String) {
    let hosting = NSHostingView(rootView: view)
    hosting.frame = NSRect(x: 0, y: 0, width: size.width, height: size.height)
    let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.contentView = hosting
    window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
    window.orderFront(nil)
    for _ in 0..<4 {
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }
    // Prefer a compositor capture of our own window (no Screen Recording permission needed for own windows).
    typealias CaptureFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    if let h = dlopen(nil, RTLD_NOW), let sym = dlsym(h, "CGWindowListCreateImage") {
        let fn = unsafeBitCast(sym, to: CaptureFn.self)
        // .optionIncludingWindow = 1<<3, .boundsIgnoreFraming = 1<<0, .bestResolution = 1<<3
        if let img = fn(.null, 1 << 3, UInt32(window.windowNumber), (1 << 0) | (1 << 3))?.takeRetainedValue(), img.width > 10 {
            writePNG(NSBitmapImageRep(cgImage: img), to: path)
            window.orderOut(nil)
            return
        }
    }
    guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { print("no rep"); return }
    hosting.cacheDisplay(in: hosting.bounds, to: rep)
    writePNG(rep, to: path)
}

@main
struct SnapshotTests {
    @MainActor
    static func main() async {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.finishLaunching()

        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("harnessstudio-snap-\(UUID().uuidString.prefix(6))")
        let support = root.appendingPathComponent("support")
        let legacyWS = root.appendingPathComponent("workspace")
        let workspacesRoot = root.appendingPathComponent("workspaces")
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: legacyWS, withIntermediateDirectories: true)
        var cfg = AppConfig()
        cfg.profiles = [
            ProviderProfile.presets[0],
            ProviderProfile.presets.first { $0.kind == .anthropic } ?? ProviderProfile.presets.last!,
        ]
        cfg.selectedProfileID = cfg.profiles[0].id
        cfg.workspacePath = legacyWS.path
        cfg.settings.permissionMode = .autoApprove
        cfg.settings.autoExtractMemory = false
        try? JSONEncoder().encode(cfg).write(to: support.appendingPathComponent("config.json"))

        let model = AppModel(supportDir: support, workspacesRoot: workspacesRoot)
        let ws = model.harness.workspace
        try? FileManager.default.createDirectory(at: ws.appendingPathComponent("skills/pdf"), withIntermediateDirectories: true)
        try? "---\nname: pdf\ndescription: 处理 PDF：提取文字、合并\n---\n# PDF".write(to: ws.appendingPathComponent("skills/pdf/SKILL.md"), atomically: true, encoding: .utf8)
        model.harness.skills.scan()
        _ = try? model.harness.memory.write(name: "回复语言", type: "user", description: "用户希望用简体中文回复", body: "所有回复使用简体中文。")

        let mock = MockProvider(responses: [
            MockProvider.text("[0]"),  // memory selection call
            MockProvider.tool("todo_write", ["todos": [["content": "查看项目结构", "status": "completed"], ["content": "拆分任务", "status": "in_progress"], ["content": "实现并测试", "status": "pending"]]], id: "t1", text: "先列个计划。"),
            MockProvider.tool("write_file", ["path": "Sources/Router.swift", "content": "struct Router {\n    func register() {}\n}\n"], id: "wf1"),
            MockProvider.tool("edit_file", ["path": "Sources/Router.swift", "old_text": "func register() {}", "new_text": "func register() {\n        print(\"ready\")\n    }"], id: "ef1"),
            MockProvider.tool("bash", ["command": "ls -la"], id: "b1"),
            MockProvider.tool("create_task", ["subject": "设计数据模型"], id: "c1"),
            MockProvider.tool("create_task", ["subject": "实现 API"], id: "c2"),
            MockProvider.text("计划已建立：\n\n1. **设计数据模型**\n2. 实现 `API`\n\n```swift\nlet x = 1\n```\n完成后我会运行测试。"),
        ])
        model.providerOverride = mock
        model.applyProvider()
        let session = model.selectedSession!
        session.send("帮我规划一个小项目")
        for _ in 0..<100 { if !session.isRunning { break }; try? await Task.sleep(nanoseconds: 50_000_000) }
        let tasks = model.harness.tasks.list()
        if tasks.count == 2 { _ = try? model.harness.tasks.addDependencies(tasks[1].id, [tasks[0].id]) }

        let size = CGSize(width: 1440, height: 900)
        model.showInspector = false
        snapshot(ContentView().environmentObject(model), size: size, path: "/tmp/harnessstudio-inspector-collapsed.png")
        model.openInspectorTab(.changes)
        snapshot(ContentView().environmentObject(model), size: size, path: "/tmp/harnessstudio-main.png")
        model.showInspector = false
        model.showInspector = true
        precondition(model.inspectorTab == .changes)
        model.openInspectorTab(.tasks)
        model.openInspectorTab(.tasks)
        precondition(model.showInspector && model.inspectorTab == .tasks)
        UserDefaults.standard.set(ChangesSubtab.session.rawValue, forKey: "inspector.changes.subtab")
        model.openInspectorTab(.changes)
        snapshot(ContentView().environmentObject(model), size: size, path: "/tmp/harnessstudio-changes-diff.png")
        UserDefaults.standard.set(ChangesSubtab.checkpoints.rawValue, forKey: "inspector.changes.subtab")
        snapshot(ContentView().environmentObject(model), size: size, path: "/tmp/harnessstudio-checkpoints.png")
        UserDefaults.standard.removeObject(forKey: "inspector.changes.subtab")
        snapshot(SandboxSettingsView().environmentObject(model).frame(width: 760, height: 620), size: CGSize(width: 760, height: 620), path: "/tmp/harnessstudio-sandbox-settings.png")
        do {
            let h = SubagentHandle(id: "agent_1a2b3c4d", name: "sub-2", kind: .builtin, title: "调查登录流程", mode: "readonly", model: "light", profile: "reviewer", parentSessionID: nil)
            h.turn = 3; h.maxTurns = 30; h.usage = TokenUsage(input: 12000, output: 800)
            h.addStep(SubagentStep(id: "1", title: "grep", detail: "func login", status: "done"))
            h.addStep(SubagentStep(id: "2", title: "read_file", detail: "Sources/Auth.swift", status: "done"))
            h.addStep(SubagentStep(id: "3", title: "bash", detail: "git log -5 --oneline", status: "running"))
            h.liveText = "正在比对两个分支的登录逻辑…"
            snapshot(SubagentLiveView(handle: h).frame(width: 720).padding(), size: CGSize(width: 760, height: 260), path: "/tmp/harnessstudio-subagent-card.png")
            var st = model.config.settings
            st.acpAgents = [ACPAgentConfig(name: "gemini", command: "gemini", args: ["--experimental-acp"])]
            model.updateSettings(st)
            snapshot(ACPSettingsView().environmentObject(model).frame(width: 760, height: 620), size: CGSize(width: 760, height: 620), path: "/tmp/harnessstudio-acp-settings.png")
            st.acpAgents = []
            model.updateSettings(st)
        }
        model.openInspectorTab(.tasks)
        snapshot(ContentView().environmentObject(model), size: size, path: "/tmp/harnessstudio-tasks.png")
        model.openInspectorTab(.memory)
        snapshot(ContentView().environmentObject(model).environment(\.colorScheme, .dark), size: size, path: "/tmp/harnessstudio-memory-dark.png")
        // AI browser: docked in the right pane while the AI works, centred floating panel while the user must step in.
        if model.browser.executable != nil, let bkey = model.selectedSessionID {
            setvbuf(stdout, nil, _IONBF, 0)
            model.showInspector = false
            model.inspectorTab = .tasks
            let host = NSWindow(contentRect: NSRect(x: 200, y: 150, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            host.isReleasedWhenClosed = false
            host.orderFront(nil)
            let panel0 = model.browserWindow.panel
            precondition(panel0 == nil || !panel0!.isVisible, "no floating panel before the AI browser is used")
            _ = try? await model.browser.navigate(bkey, to: "https://example.com")
            for _ in 0..<60 { if model.browserFrames.image != nil { break }; try? await Task.sleep(nanoseconds: 100_000_000) }
            // 1. AI in control: docked in the right pane, no floating panel
            precondition(model.showInspector && model.inspectorTab == .browser && !model.browserFloating, "AI browser docks in the right pane")
            precondition(!(model.browserWindow.panel?.isVisible ?? false), "no floating panel while docked")
            precondition(model.browser.visibleKey == bkey && model.browserFrames.image != nil, "docked view receives frames")
            snapshot(ContentView().environmentObject(model), size: CGSize(width: 1440, height: 900), path: "/tmp/harnessstudio-browser-docked.png")
            // 2. Take over: floating panel 800x520 centred on the main window
            model.browser.setController(bkey, .user)
            try? await Task.sleep(nanoseconds: 700_000_000)
            let panel = model.browserWindow.panel!
            let hostFrame = BrowserWindowController.mainWindowFrame()
            print("float: frame=\(panel.frame) host=\(String(describing: hostFrame))")
            precondition(model.browserFloating && panel.isVisible && panel.frame.size == NSSize(width: 800, height: 520), "floats at 800x520: \(panel.frame)")
            if let hostFrame {
                precondition(abs(panel.frame.midX - hostFrame.midX) < 1 && abs(panel.frame.midY - hostFrame.midY) < 1, "centred on the main window")
            } else {
                let vis = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
                precondition(abs(panel.frame.midX - vis.midX) < 1 && abs(panel.frame.midY - vis.midY) < 1, "centred on the screen")
            }
            precondition(panel.level == .floating && panel.isFloatingPanel && !panel.hidesOnDeactivate && panel.styleMask.contains(.resizable)
                         && panel.styleMask.contains(.borderless) && panel.styleMask.contains(.nonactivatingPanel) && !panel.styleMask.contains(.titled)
                         && panel.collectionBehavior.contains(.transient) && panel.isExcludedFromWindowsMenu && !panel.isOpaque,
                         "floating panel flags")
            precondition(panel.canBecomeKey && !panel.isMovableByWindowBackground, "take-over accepts key input")
            precondition(model.browser.visibleKey == bkey, "single screencast consumer")
            snapshot(ContentView().environmentObject(model), size: CGSize(width: 1440, height: 900), path: "/tmp/harnessstudio-browser-docked-notice.png")
            if let rep = panel.contentView?.bitmapImageRepForCachingDisplay(in: panel.contentView!.bounds) {
                panel.contentView!.cacheDisplay(in: panel.contentView!.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/harnessstudio-browser-floating.png"))
            }
            let clamped = panel.delegate?.windowWillResize?(panel, to: NSSize(width: 100, height: 100))
            precondition(clamped == BrowserWindowController.minSize, "panel min size")
            // 3. Hand back: panel closes, docked again
            model.browser.setController(bkey, .ai)
            try? await Task.sleep(nanoseconds: 500_000_000)
            precondition(!model.browserFloating && !panel.isVisible && !panel.canBecomeKey && model.showInspector && model.inspectorTab == .browser, "back in the right pane")
            precondition(model.browser.visibleKey == bkey, "docked view streams again")
            // 4. Hand-off pending + configured size
            model.config.settings.browserFloatWidth = 900; model.config.settings.browserFloatHeight = 600
            model.browser.page(bkey)!.handoffReason = "请登录"
            model.browser.setController(bkey, .user)
            try? await Task.sleep(nanoseconds: 600_000_000)
            precondition(panel.isVisible && panel.frame.size == NSSize(width: 900, height: 600), "configured float size \(panel.frame.size)")
            model.browser.setController(bkey, .ai)
            try? await Task.sleep(nanoseconds: 500_000_000)
            precondition(!panel.isVisible && !model.browserFloating, "hand-off done docks again")
            model.config.settings.browserFloatWidth = 800; model.config.settings.browserFloatHeight = 520
            // 5. Payment prompt
            model.browser.paymentPromptPending = true; model.browser.onChange?()
            try? await Task.sleep(nanoseconds: 500_000_000)
            precondition(panel.isVisible && model.browserFloating, "payment prompt floats")
            model.browser.paymentPromptPending = false; model.browser.onChange?()
            try? await Task.sleep(nanoseconds: 500_000_000)
            precondition(!panel.isVisible && !model.browserFloating, "payment prompt done docks again")
            // 6. × on the floating window sends it back to the right pane while the intervention continues
            model.browser.setController(bkey, .user)
            try? await Task.sleep(nanoseconds: 500_000_000)
            model.dismissBrowserFloat()
            precondition(!panel.isVisible && !model.browserFloating && model.inspectorTab == .browser, "× docks the view")
            model.browser.setController(bkey, .ai)
            // 7. Run end: browser session ends, right pane back as the user had it (hidden, tasks tab)
            model.browserRunKeys.insert(bkey)
            model.browserRunEnded(sessionID: bkey)
            precondition(!model.showInspector && model.inspectorTab == .tasks && model.browser.visibleKey == nil && model.browser.page(bkey) != nil,
                         "run end restores the right pane; the page stays alive")
            print("browser transitions OK; frames=\(model.browserFrames.frames)")
            host.close()
            model.browser.shutdown()
        }
        // Responses model picker with the hover flyout for thinking depth open.
        var responsesProfile = ProviderProfile.presets.first { $0.kind == .openAIResponses }!
        responsesProfile.model = "gpt-5"
        responsesProfile.reasoningEffort = .medium
        model.config.profiles.append(responsesProfile)
        model.selectProfile(responsesProfile.id)
        for preset in ["Claude", "Kimi"] {
            model.config.profiles.append(ProviderProfile.presets.first { $0.name == preset }!)
        }
        let extraPresets = model.config.profiles.suffix(2).map(\.id)
        snapshot(ComposerModelPopover(onClose: {}, onOpenSettings: {}, initialHoverReasoningID: responsesProfile.id)
            .environmentObject(model).padding(.leading, ComposerModelPopover.flyoutWidth + ComposerModelPopover.gap + 28).padding(28).background(Color(white: 0.09)), size: CGSize(width: 1000, height: 520), path: "/tmp/harnessstudio-model-reasoning.png")
        snapshot(ChatView(session: session, initialShowModelPicker: true, initialHoverReasoningID: responsesProfile.id)
            .environmentObject(model).frame(width: 1000, height: 720), size: CGSize(width: 1000, height: 720), path: "/tmp/harnessstudio-chat-model-popover.png")
        // Balances next to model names (dimmed): DeepSeek ok, MiniMax loading, Qwen not configured, xAI ok, GLM failed.
        do {
            let saved = model.config.profiles
            var ds = ProviderProfile.presets[0]; ds.model = "deepseek-v4-pro"
            let mm = ProviderProfile(name: "MiniMax", kind: .anthropic, baseURL: "https://api.minimax.cn/anthropic", model: "MiniMax-M2.7")
            let qw = ProviderProfile(name: "千问", kind: .openAICompatible, baseURL: "https://ws-1.cn-beijing.maas.aliyuncs.com/compatible-mode/v1", model: "qwen3-max")
            let xa = ProviderProfile(name: "xAI", kind: .openAICompatible, baseURL: "https://api.x.ai/v1", model: "grok-4")
            let gl = ProviderProfile(name: "GLM", kind: .openAICompatible, baseURL: "https://open.bigmodel.cn/api/paas/v4", model: "glm-5")
            let ge = ProviderProfile(name: "Neon", kind: .openAICompatible, baseURL: "https://generativelanguage.googleapis.com/v1beta/openai", model: "gemini-3-pro")
            model.config.profiles = [ds, mm, qw, xa, gl, ge, responsesProfile]
            model.balances.setStatesForPreview([
                ds.id: .ok(BalanceResult(amounts: [BalanceAmount(currency: "CNY", value: "110.00")], note: nil)),
                mm.id: .loading, qw.id: .notConfigured,
                xa.id: .ok(BalanceResult(amounts: [BalanceAmount(currency: "USD", value: "4.18")], note: nil)),
                gl.id: .failed("密钥无效或已失效（401）"),
            ])
            snapshot(ComposerModelPopover(onClose: {}, onOpenSettings: {})
                .environmentObject(model).padding(28).background(Color(white: 0.09)), size: CGSize(width: 700, height: 460), path: "/tmp/harnessstudio-model-balance.png")
            model.config.profiles = saved
        }
        model.config.profiles.removeAll { extraPresets.contains($0.id) }
        snapshot(ChatView(session: session, initialShowModelPicker: true, initialHoverReasoningID: responsesProfile.id)
            .environmentObject(model).frame(width: 1000, height: 720), size: CGSize(width: 1000, height: 720), path: "/tmp/harnessstudio-chat-model-popover-short.png")
        // Composer capsule must show the thinking badge and keep enough room for it.
        snapshot(ContentView().environmentObject(model), size: size, path: "/tmp/harnessstudio-composer-reasoning.png")
        model.selectProfile(cfg.profiles[0].id)
        model.config.profiles.removeAll { $0.id == responsesProfile.id }
        snapshot(SettingsView().environmentObject(model).frame(width: 760, height: 560), size: CGSize(width: 760, height: 560), path: "/tmp/harnessstudio-settings.png")
        // Teammate plan approval + hooks settings.
        mock.handler = { req in
            guard req.system.contains("teammate 'alice'") else { return MockProvider.text("ok") }
            if req.messages.last?.isToolResultMessage == true { return MockProvider.text("计划已提交，等待审批。") }
            return MockProvider.tool("submit_plan", ["plan": "1. 新建 api/ 目录并搭好路由\n2. 实现 /tasks 的增删改查\n3. 写 3 个单元测试并运行\n风险：会改动 package.json"], id: "sp1")
        }
        model.harness.team.pollInterval = 0.1
        _ = model.harness.team.spawn(name: "alice", role: "后端开发", prompt: "实现 API", requirePlan: true)
        for _ in 0..<100 { if model.harness.team.gate("alice") == "pending" { break }; try? await Task.sleep(nanoseconds: 50_000_000) }
        model.openInspectorTab(.team)
        snapshot(ContentView().environmentObject(model), size: size, path: "/tmp/harnessstudio-team.png")
        _ = model.harness.shellHooks.save(text: ShellHookConfig.example)
        snapshot(HooksSettingsView().environmentObject(model).frame(width: 760, height: 620), size: CGSize(width: 760, height: 620), path: "/tmp/harnessstudio-hooks.png")
        let skillURL = SkillDocument.fileURL(workspace: ws, name: "pdf")
        let skillText = (try? String(contentsOf: skillURL, encoding: .utf8)) ?? SkillDocument.template(name: "pdf", description: "处理 PDF：提取文字、合并")
        let skillSession = SkillEditorSession(isNew: false, directoryName: "pdf", fileURL: skillURL, initialText: skillText)
        snapshot(SkillEditorView(session: skillSession, onSaved: {}).frame(width: 680, height: 520), size: CGSize(width: 680, height: 520), path: "/tmp/harnessstudio-skill-editor.png")

        // Multi-workspace (named creation under workspaces/) + isolated cron schedule panel check.
        let radarURL = (try? model.createWorkspace(named: "fin-radar", select: true)) ?? workspacesRoot.appendingPathComponent("fin-radar")
        _ = try? model.createWorkspace(named: "quant-lab", select: false)
        let radar = WorkspaceRegistry.normalize(radarURL.path)
        _ = model.newSession(title: "生成分层规格示意图", in: radar, select: false)
        _ = model.newSession(title: "生成规格示意图", in: radar, select: false)
        // Fill beyond the sidebar's default 5-session preview to exercise「更多…」and newest-first order.
        for i in 3...7 {
            _ = model.newSession(title: "会话 \(i)", in: radar, select: false)
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        model.selectedSessionID = model.sessions(in: radar).first?.id
        print("radar session order: \(model.sessions(in: radar).map(\.record.title))")
        UserDefaults.standard.removeObject(forKey: "sidebar.expandedSessionLists")
        snapshot(ContentView().environmentObject(model), size: size, path: "/tmp/harnessstudio-sidebar-more.png")
        UserDefaults.standard.set(radar, forKey: "sidebar.expandedSessionLists")
        snapshot(ContentView().environmentObject(model), size: size, path: "/tmp/harnessstudio-sidebar-more-expanded.png")
        UserDefaults.standard.removeObject(forKey: "sidebar.expandedSessionLists")
        let quant = WorkspaceRegistry.normalize(workspacesRoot.appendingPathComponent("quant-lab").path)
        _ = model.newSession(title: "生成 30×30×150 mm 模型", in: quant, select: false)
        // 新会话使用隐式默认工作区，不自动打开选择器。
        let pendingSession = model.newSession()
        snapshot(ChatView(session: pendingSession).environmentObject(model), size: CGSize(width: 1100, height: 760), path: "/tmp/harnessstudio-workspace-picker.png")
        _ = model.assign(workspacePath: radar, to: pendingSession)
        snapshot(ChatView(session: pendingSession).environmentObject(model), size: CGSize(width: 1100, height: 760), path: "/tmp/harnessstudio-workspace-assigned.png")
        model.deleteSession(pendingSession.id)
        snapshot(NewWorkspaceSheet().environmentObject(model), size: CGSize(width: 420, height: 200), path: "/tmp/harnessstudio-new-workspace.png")
        _ = try? model.harness.cron.schedule(cron: "*/5 * * * *", prompt: "抓取彭博与路透公开快讯，筛选重要异动发飞书", mode: .isolated)
        mock.handler = { _ in MockProvider.text("本轮新增 3 条快讯，1 条 P1 已推送飞书。") }
        if let job = model.harness.cron.jobs.first {
            _ = await model.harness.runIsolatedCron(job)
        }
        model.openInspectorTab(.schedule)
        snapshot(ContentView().environmentObject(model), size: size, path: "/tmp/harnessstudio-schedule-multiws.png")
        snapshot(SettingsView().environmentObject(model).frame(width: 760, height: 560), size: CGSize(width: 760, height: 560), path: "/tmp/harnessstudio-settings.png")
        UserDefaults.standard.set(false, forKey: "sidebar.workspacesExpanded")
        snapshot(ContentView().environmentObject(model), size: size, path: "/tmp/harnessstudio-sidebar-collapsed.png")
        UserDefaults.standard.removeObject(forKey: "sidebar.workspacesExpanded")
        // Switch back to the first workspace; radarWS harness stays alive.
        model.selectWorkspace(ws.path)

        _ = model.harness.team.requestShutdown("alice")
        for _ in 0..<60 { if model.harness.team.teammates["alice"]?.info.status == "stopped" { break }; try? await Task.sleep(nanoseconds: 50_000_000) }
        print("messages: \(session.record.messages.count), todos: \(session.record.todos.count), tasks: \(model.harness.tasks.list().count), workspaces: \(model.config.workspaces.count)")
        // Regression: newest-first order must survive activity bumps and bulk persistence.
        // 放在所有快照之后，避免改写会话状态污染截图。
        let orderBefore = model.sessions(in: radar).map(\.record.title)
        print("CHECK newest-first: \(orderBefore.first == "会话 7" ? "PASS" : "FAIL") \(orderBefore)")
        // 1) 发消息（一次新运行开始）应把该会话顶到最上面。
        let oldest = model.sessions(in: radar).last!
        mock.handler = { _ in MockProvider.text("ok") }
        oldest.send("回归检查")
        for _ in 0..<100 { if !oldest.isRunning { break }; try? await Task.sleep(nanoseconds: 50_000_000) }
        let afterSend = model.sessions(in: radar).map(\.record.title)
        print("CHECK send bumps to top: \(afterSend.first == oldest.record.title ? "PASS" : "FAIL") \(afterSend)")
        // 2) 批量持久化（退出/移除工作区时的行为）不得改写顺序。
        for s in model.sessions { s.persist() }
        let afterPersist = model.sessions(in: radar).map(\.record.title)
        print("CHECK persist keeps order: \(afterPersist == afterSend ? "PASS" : "FAIL") \(afterPersist)")
        // 3) 重命名不应把旧会话顶到最上面。
        let renamed = model.sessions(in: radar)[1]
        renamed.record.title = "改名会话"
        renamed.persist()
        let afterRename = model.sessions(in: radar).map(\.record.title)
        print("CHECK rename keeps order: \(afterRename.first == oldest.record.title ? "PASS" : "FAIL") \(afterRename)")
        // 新会话 → 选择工作区弹层 → 新建工作区：新工作区应直接绑定到该会话，且不多建空会话。
        let pending = model.newSession()
        precondition(pending.workspacePath == model.defaultWorkspacePath)
        precondition(!model.visibleWorkspaces.contains(model.defaultWorkspacePath))
        precondition(model.newSession() === pending)
        precondition(model.sessions(in: model.defaultWorkspacePath).filter { $0.isUnusedNewSession }.count == 1)
        model.pendingWorkspaceSessionID = pending.id
        let createdURL = (try? model.createWorkspace(named: "assign-check", select: false)) ?? model.workspacesRoot.appendingPathComponent("assign-check")
        model.assignPendingWorkspace(createdURL.path)
        let assignedPath = pending.record.workspacePath.map(WorkspaceRegistry.normalize)
        print("CHECK pending workspace assign: \(assignedPath == WorkspaceRegistry.normalize(createdURL.path) && model.selectedSessionID == pending.id ? "PASS" : "FAIL")")
        model.deleteSession(pending.id)
        let blank = model.newSession()
        _ = model.newSession(title: "重启前的会话", in: radar)
        precondition(model.config.workspacePath == radar)
        model.shutdownAll()
        let restarted = AppModel(supportDir: support, workspacesRoot: workspacesRoot)
        precondition(restarted.selectedSessionID == blank.id)
        precondition(restarted.config.workspacePath == restarted.defaultWorkspacePath)
        precondition(restarted.newSession().id == blank.id)
        print("CHECK implicit workspace and blank reuse after restart: PASS")
        restarted.shutdownAll()
        try? FileManager.default.removeItem(at: root)
        exit(0)
    }
}
