import AppKit
import SwiftUI

/// Publishes screencast frames of the visible conversation's page without re-rendering the whole app.
@MainActor
final class BrowserFrameModel: ObservableObject {
    @Published var image: NSImage?
    @Published var size = CGSize(width: 1280, height: 860)
    @Published var frames = 0

    func update(from page: BrowserPage?) {
        guard let page, let data = page.frame else { image = nil; return }
        image = NSImage(data: data)
        size = CGSize(width: page.frameWidth, height: page.frameHeight)
        frames = page.frameCount
    }
}

/// Content of the floating browser window: live view of the conversation's AI browser page, address bar, and take-over.
struct BrowserPanel: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var frames: BrowserFrameModel
    @State private var address = ""
    @State private var editingAddress = false

    private var key: UUID { model.selectedSessionID ?? BrowserManager.sharedKey }
    private var page: BrowserPage? { model.browser.page(key) }

    var body: some View {
        let _ = model.stateVersion
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let reason = page?.handoffReason {
                handoffBanner(reason)
            }
            content
        }
        .onAppear { attach() }
        .onChange(of: model.selectedSessionID) { _, _ in attach() }
        .onChange(of: page?.url ?? "") { _, url in if !editingAddress { address = url } }
    }

    private func attach() {
        guard model.browserWindow.isVisible else { frames.update(from: page); address = page?.url ?? ""; return }
        model.browser.visibleKey = key
        frames.update(from: page)
        address = page?.url ?? ""
    }

    private var userControls: Bool { page?.controller == .user }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button { Task { _ = try? await model.browser.back(key) } } label: { Image(systemName: "chevron.left") }
                .disabled(page?.canGoBack != true).help("后退")
            Button { Task { try? await model.browser.forward(key) } } label: { Image(systemName: "chevron.right") }
                .disabled(page?.canGoForward != true).help("前进")
            Button { Task { try? await model.browser.reload(key) } } label: { Image(systemName: "arrow.clockwise") }
                .disabled(page == nil).help("重新加载")
            TextField("输入网址或搜索词", text: $address, onEditingChanged: { editingAddress = $0 })
                .textFieldStyle(.roundedBorder)
                .onSubmit { let a = address; Task { await model.browser.userNavigate(key, to: a) } }
            statusPill
            Button(userControls ? "交还 AI" : "接管") {
                model.browser.setController(key, userControls ? .ai : .user)
            }
            .disabled(page == nil)
            .help(userControls ? "把浏览器交还给 AI 继续操作" : "暂停 AI，由你直接在下方页面上点击和输入")
            Button { Task { await model.browser.closePage(key); frames.update(from: nil) } } label: { Image(systemName: "xmark") }
                .disabled(page == nil).help("关闭本会话的浏览器标签页")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var statusPill: some View {
        let user = userControls
        return Text(page == nil ? "未打开" : (user ? "你在控制" : "AI 控制中"))
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background((page == nil ? Color.secondary : (user ? Color.orange : Color.accentColor)).opacity(0.18), in: Capsule())
            .foregroundStyle(page == nil ? Color.secondary : (user ? Color.orange : Color.accentColor))
            .fixedSize()
    }

    private func handoffBanner(_ reason: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            Text(reason).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Button("完成，交还给 AI") { model.browser.setController(key, .ai) }
                .buttonStyle(.borderedProminent)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12))
    }

    @ViewBuilder private var content: some View {
        if page != nil {
            BrowserCanvas(image: frames.image, pageSize: frames.size, interactive: userControls, key: key, browser: model.browser, adaptive: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) {
                    if !userControls {
                        Text("AI 正在操作。点「接管」可直接在页面上点击、滚动和输入。")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.thinMaterial, in: Capsule())
                            .padding(8)
                    }
                }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "globe").font(.system(size: 34)).foregroundStyle(.secondary)
                Text("AI 浏览器").font(.headline)
                Text("模型调用浏览器工具时会在这里显示页面；你也可以在上方输入网址直接打开。浏览器独立运行，不会影响你的键盘和鼠标，登录状态会保留。")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                if model.browser.executable == nil {
                    Text("未找到 Chrome / Chromium / Edge。").font(.callout)
                    Button("下载 Chrome for Testing（约 150 MB）") { Task { await model.browser.downloadChrome() } }
                }
                if let status = model.browser.downloadStatus { Text(status).font(.caption).foregroundStyle(.secondary) }
                if let error = model.browser.lastError { Text(error).font(.caption).foregroundStyle(.red) }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Draws the latest frame and, while the user has control, forwards mouse / wheel / keyboard to the page.
struct BrowserCanvas: NSViewRepresentable {
    var image: NSImage?
    var pageSize: CGSize
    var interactive: Bool
    var key: UUID
    var browser: BrowserManager
    /// Floating window: report the canvas size so the page re-lays out to fit.
    var adaptive = false

    func makeNSView(context: Context) -> BrowserCanvasView { BrowserCanvasView() }

    func updateNSView(_ view: BrowserCanvasView, context: Context) {
        view.image = image
        view.pageSize = pageSize
        view.key = key
        view.browser = browser
        if view.adaptive != adaptive { view.adaptive = adaptive; view.reportSize() }
        if view.interactive != interactive {
            view.interactive = interactive
            if interactive { view.window?.makeFirstResponder(view) }
        }
        view.needsDisplay = true
    }
}

final class BrowserCanvasView: NSView, NSTextInputClient {
    var image: NSImage?
    var pageSize = CGSize(width: 1280, height: 860)
    var interactive = false
    var adaptive = false
    var key = BrowserManager.sharedKey {
        didSet { if oldValue != key { reportSize() } }
    }
    weak var browser: BrowserManager?
    private var marked = NSMutableAttributedString()

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { interactive }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Aspect-fit rect of the page inside the view.
    var pageRect: CGRect { BrowserGeometry.fit(page: pageSize, in: bounds.size) }

    func reportSize() {
        guard let browser else { return }
        browser.scheduleViewport(key, canvas: adaptive ? bounds.size : nil)
    }

    override func layout() { super.layout(); if adaptive { reportSize() } }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if adaptive { reportSize() } }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        guard let image else {
            let text = NSAttributedString(string: "正在加载…", attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 12)])
            text.draw(at: NSPoint(x: bounds.midX - text.size().width / 2, y: 40))
            return
        }
        image.draw(in: pageRect, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        if interactive {
            NSColor.systemOrange.setStroke()
            let path = NSBezierPath(rect: pageRect.insetBy(dx: 1, dy: 1))
            path.lineWidth = 2
            path.stroke()
        }
    }

    /// View point → page CSS pixels.
    func pagePoint(_ event: NSEvent) -> CGPoint? {
        BrowserGeometry.pagePoint(convert(event.locationInWindow, from: nil), page: pageSize, in: bounds.size)
    }

    private func modifiers(_ event: NSEvent) -> Int {
        var m = 0
        if event.modifierFlags.contains(.option) { m |= 1 }
        if event.modifierFlags.contains(.control) { m |= 2 }
        if event.modifierFlags.contains(.command) { m |= 4 }
        if event.modifierFlags.contains(.shift) { m |= 8 }
        return m
    }

    private func sendMouse(_ type: String, _ event: NSEvent, button: String = "left") {
        guard interactive, let browser, let p = pagePoint(event) else { return }
        browser.userMouse(key, type: type, x: p.x, y: p.y, button: button, clickCount: max(event.clickCount, 1), modifiers: modifiers(event))
    }

    override func mouseDown(with event: NSEvent) {
        if interactive { window?.makeFirstResponder(self) }
        sendMouse("mousePressed", event)
    }
    override func mouseUp(with event: NSEvent) { sendMouse("mouseReleased", event) }
    override func mouseDragged(with event: NSEvent) { sendMouse("mouseMoved", event) }
    override func rightMouseDown(with event: NSEvent) { sendMouse("mousePressed", event, button: "right") }
    override func rightMouseUp(with event: NSEvent) { sendMouse("mouseReleased", event, button: "right") }

    override func scrollWheel(with event: NSEvent) {
        guard interactive, let browser, let p = pagePoint(event) else { return }
        let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 40
        browser.userWheel(key, x: p.x, y: p.y, deltaX: Double(-event.scrollingDeltaX * factor), deltaY: Double(-event.scrollingDeltaY * factor))
    }

    override func keyDown(with event: NSEvent) {
        guard interactive, let browser else { return super.keyDown(with: event) }
        if event.modifierFlags.contains(.command), let ch = event.charactersIgnoringModifiers?.lowercased() {
            switch ch {
            case "v":
                if let s = NSPasteboard.general.string(forType: .string) { browser.userInsertText(key, s) }
            case "a": browser.userCommand(key, command: "selectAll")
            case "x": copySelection(); browser.userCommand(key, command: "cut")
            case "c": copySelection()
            case "z": browser.userCommand(key, command: event.modifierFlags.contains(.shift) ? "redo" : "undo")
            default: super.keyDown(with: event)
            }
            return
        }
        interpretKeyEvents([event])
    }

    private func copySelection() {
        guard let browser else { return }
        let k = key
        Task { @MainActor in
            if let text = await browser.selectedText(k), !text.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }

    // MARK: NSTextInputClient (keeps pinyin and other input methods working)

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        marked = NSMutableAttributedString()
        browser?.userInsertText(key, text)
    }

    override func doCommand(by selector: Selector) {
        let map: [Selector: String] = [
            #selector(insertNewline(_:)): "Enter", #selector(insertTab(_:)): "Tab", #selector(cancelOperation(_:)): "Escape",
            #selector(deleteBackward(_:)): "Backspace", #selector(deleteForward(_:)): "Delete",
            #selector(moveUp(_:)): "ArrowUp", #selector(moveDown(_:)): "ArrowDown",
            #selector(moveLeft(_:)): "ArrowLeft", #selector(moveRight(_:)): "ArrowRight",
            #selector(scrollPageUp(_:)): "PageUp", #selector(scrollPageDown(_:)): "PageDown",
            #selector(pageUp(_:)): "PageUp", #selector(pageDown(_:)): "PageDown",
            #selector(moveToBeginningOfLine(_:)): "Home", #selector(moveToEndOfLine(_:)): "End",
            #selector(scrollToBeginningOfDocument(_:)): "Home", #selector(scrollToEndOfDocument(_:)): "End",
        ]
        if let name = map[selector] { browser?.userKey(key, name: name) }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let s = string as? NSAttributedString { marked = NSMutableAttributedString(attributedString: s) }
        else if let s = string as? String { marked = NSMutableAttributedString(string: s) }
    }
    func unmarkText() { marked = NSMutableAttributedString() }
    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange { marked.length > 0 ? NSRange(location: 0, length: marked.length) : NSRange(location: NSNotFound, length: 0) }
    func hasMarkedText() -> Bool { marked.length > 0 }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let r = convert(NSRect(x: pageRect.minX + 20, y: pageRect.minY + 20, width: 1, height: 18), to: nil)
        return window?.convertToScreen(r) ?? r
    }
    func characterIndex(for point: NSPoint) -> Int { 0 }
}


/// Always-on-top, freely movable and resizable window that hosts the browser panel; its frame is remembered.
final class BrowserFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class BrowserWindowController: NSObject, NSWindowDelegate {
    static let frameName = "HarnessStudioBrowserPanel"
    static let minSize = NSSize(width: 520, height: 420)
    private(set) var panel: BrowserFloatingPanel?
    private weak var model: AppModel?

    var isVisible: Bool { panel?.isVisible ?? false }

    func show(model: AppModel, activate: Bool = true) {
        self.model = model
        let p = panel ?? makePanel(model)
        if activate { p.makeKeyAndOrderFront(nil) } else { p.orderFrontRegardless() }
    }


    private func makePanel(_ model: AppModel) -> BrowserFloatingPanel {
        let p = BrowserFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 920, height: 660),
                                     styleMask: [.titled, .closable, .resizable, .miniaturizable, .utilityWindow],
                                     backing: .buffered, defer: false)
        p.title = "AI 浏览器"
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.minSize = Self.minSize
        p.delegate = self
        let hosting = NSHostingView(rootView: BrowserPanel(frames: model.browserFrames).environmentObject(model))
        hosting.sizingOptions = []   // the window, not the SwiftUI content, decides the size
        p.contentView = hosting
        p.minSize = Self.minSize
        if !p.setFrameUsingName(Self.frameName) {
            if let screen = NSScreen.main?.visibleFrame {
                p.setFrameOrigin(NSPoint(x: screen.maxX - p.frame.width - 24, y: screen.maxY - p.frame.height - 24))
            } else { p.center() }
        }
        p.setFrameAutosaveName(Self.frameName)
        var frame = p.frame
        frame.size.width = max(frame.width, Self.minSize.width)
        frame.size.height = max(frame.height, Self.minSize.height)
        if frame != p.frame { p.setFrame(frame, display: false) }
        panel = p
        return p
    }

    /// SwiftUI resets NSWindow.minSize from its content, so the minimum is enforced here.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        Self.clamped(frameSize)
    }

    static func clamped(_ size: NSSize) -> NSSize {
        NSSize(width: max(size.width, minSize.width), height: max(size.height, minSize.height))
    }

    /// Closing the window only hides it (the page keeps running); it stops streaming frames until reopened.
    func windowWillClose(_ notification: Notification) {
        model?.browser.visibleKey = nil
    }
}
