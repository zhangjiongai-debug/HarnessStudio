import Foundation

extension Harness {
    /// Built-in AI browser (isolated headless Chrome over CDP). Shown only when settings.browserEnabled.
    func registerBrowserTools(_ browser: BrowserManager) {
        let r = registry
        func key(_ ctx: ToolContext) -> UUID { ctx.rootSessionID ?? ctx.sessionID ?? BrowserManager.sharedKey }
        let safety = "安全规则：不得替用户完成付款/下单，不得输入密码、银行卡号、验证码；遇到登录、验证码、支付或最终确认下单时，调用 browser_handoff 请用户接管。"

        r.register("browser_navigate",
                   "在内置 AI 浏览器（独立的无头 Chrome，不影响用户的键盘鼠标，用户可随时在右栏面板接管）中打开网址；首次调用会启动浏览器。可传完整网址、域名或搜索词（搜索词用 Bing）。打开后用 browser_snapshot 读取页面。" + safety,
                   schema: Schema.object(["url": Schema.string("网址，如 https://www.jd.com；也可以是搜索词")], required: ["url"]),
                   category: .browser) { input, ctx in
            guard let url = input["url"]?.stringValue, !url.isEmpty else { return "Error: url is required" }
            return try await browser.navigate(key(ctx), to: url)
        }

        r.register("browser_snapshot",
                   "读取内置浏览器当前页面：标题、URL、带编号 [ref] 的可交互元素列表（链接、按钮、输入框等，视口内优先）和页面文字摘录。ref 只在下一次 snapshot 前有效；页面变化或滚动后请重新 snapshot。",
                   schema: Schema.object([:]), category: .browser) { _, ctx in
            try await browser.snapshot(key(ctx))
        }

        r.register("browser_click",
                   "点击上一次 browser_snapshot 中编号为 ref 的元素（以真实鼠标事件发送到页面）。疑似支付/下单的按钮会被拦截并请求用户确认。" + safety,
                   schema: Schema.object(["ref": Schema.integer("browser_snapshot 给出的元素编号")], required: ["ref"]),
                   category: .browser, mutating: true) { [weak self] input, ctx in
            guard let ref = input["ref"]?.intValue else { return "Error: ref is required" }
            return try await browser.click(key(ctx), ref: ref) { label in
                guard let self, let handler = self.approvalHandler else { return false }
                let request = ApprovalRequest(agentName: ctx.agentName, toolName: "browser_click", input: input,
                                              reason: "浏览器：模型要点击「\(label)」，这可能会提交订单或付款。建议拒绝后点面板上的「接管」自己完成。",
                                              sessionID: ctx.rootSessionID ?? ctx.sessionID, workspacePath: self.workspace.path)
                await MainActor.run { browser.paymentPromptPending = true; browser.onChange?() }
                defer { Task { @MainActor in browser.paymentPromptPending = false; browser.onChange?() } }
                switch await handler(request) {
                case .deny: return false
                default: return true
                }
            }
        }

        r.register("browser_type",
                   "在编号为 ref 的输入框中输入文字（会先清空原内容）；submit=true 时随后按回车。密码、银行卡、验证码类输入框会被拒绝。" + safety,
                   schema: Schema.object([
                       "ref": Schema.integer("browser_snapshot 给出的输入框编号"),
                       "text": Schema.string("要输入的文字"),
                       "submit": Schema.boolean("输入后按回车（如提交搜索），默认 false"),
                   ], required: ["ref", "text"]),
                   category: .browser, mutating: true) { input, ctx in
            guard let ref = input["ref"]?.intValue, let text = input["text"]?.stringValue else { return "Error: ref and text are required" }
            return try await browser.type(key(ctx), ref: ref, text: text, submit: input["submit"]?.boolValue ?? false)
        }

        r.register("browser_scroll",
                   "滚动内置浏览器页面。direction=down/up，amount 为像素（默认约一屏）。滚动后元素编号失效，需重新 browser_snapshot。",
                   schema: Schema.object([
                       "direction": Schema.enumString(["down", "up"], "滚动方向，默认 down"),
                       "amount": Schema.integer("滚动像素，默认约一屏"),
                   ]), category: .browser) { input, ctx in
            try await browser.scroll(key(ctx), down: input["direction"]?.stringValue != "up", amount: input["amount"]?.intValue)
        }

        r.register("browser_press_key",
                   "在内置浏览器中按一个键：Enter, Tab, Escape, Backspace, Delete, ArrowUp, ArrowDown, ArrowLeft, ArrowRight, PageUp, PageDown, Home, End, Space。",
                   schema: Schema.object(["key": Schema.string("按键名")], required: ["key"]),
                   category: .browser, mutating: true) { input, ctx in
            guard let name = input["key"]?.stringValue else { return "Error: key is required" }
            return try await browser.pressKey(key(ctx), name: name)
        }

        r.registerRich("browser_screenshot",
                       "截取内置浏览器当前视口的图片并附给模型（需要当前模型支持图片输入）。优先用 browser_snapshot，只有需要看图片、布局或验证码时才截图。",
                       schema: Schema.object([:]), category: .browser) { [weak self] _, ctx in
            guard let self else { return .error("harness gone") }
            if let hp = self.provider as? HTTPModelProvider, !hp.profile.acceptsImages {
                return .error("当前模型 '\(hp.profile.model)' 不支持图片输入，请改用 browser_snapshot")
            }
            let data = try await browser.screenshot(key(ctx))
            let ref = try ImageStore.ingest(data, into: self.workspace.appendingPathComponent(".task_outputs/images"))
            let page = browser.page(key(ctx))
            return ToolOutput(text: "浏览器截图（\(ref.width)×\(ref.height)）：\(page?.title ?? "") \(page?.url ?? "")", images: [ref], isError: false)
        }

        r.register("browser_wait",
                   "等待页面变化：给 text 时最多等待 seconds 秒直到页面出现该文字，否则单纯等待 seconds 秒（最多 30）。",
                   schema: Schema.object([
                       "seconds": Schema.integer("最长等待秒数，默认 3，最多 30"),
                       "text": Schema.string("等待出现的文字（可选）"),
                   ]), category: .browser) { input, ctx in
            try await browser.wait(key(ctx), seconds: Double(input["seconds"]?.intValue ?? 3), text: input["text"]?.stringValue)
        }

        r.register("browser_back", "内置浏览器后退到上一页。",
                   schema: Schema.object([:]), category: .browser) { _, ctx in
            try await browser.back(key(ctx))
        }

        r.register("browser_handoff",
                   "把内置浏览器交给用户操作（登录、扫码、验证码、填写密码/支付信息、最终确认下单或付款等），面板会显示 reason 并等待用户完成后点「交还给 AI」；本工具会一直等到用户交还。",
                   schema: Schema.object(["reason": Schema.string("请用户做什么，例如：请登录京东账号，完成后点「交还给 AI」")], required: ["reason"]),
                   category: .browser) { input, ctx in
            try await browser.handoff(key(ctx), reason: input["reason"]?.stringValue ?? "请接管浏览器")
        }

        r.register("browser_close", "关闭本会话的内置浏览器标签页（登录状态保留在浏览器配置中）。",
                   schema: Schema.object([:]), category: .browser) { _, ctx in
            await browser.closePage(key(ctx))
            await MainActor.run { browser.onPageClosed?(key(ctx)) }
            return "已关闭浏览器标签页。"
        }
    }
}
