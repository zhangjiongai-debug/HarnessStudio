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

/// Picture-in-picture style overlay showing the AI browser page: page only, with a hover control strip.
struct BrowserPanel: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var frames: BrowserFrameModel
    @State private var hovering = false
    @State private var width: CGFloat = 420

    private var key: UUID { model.selectedSessionID ?? BrowserManager.sharedKey }
    private var page: BrowserPage? { model.browser.page(key) }
    private var userControls: Bool { page?.controller == .user }

    var body: some View {
        let _ = model.stateVersion
        ZStack(alignment: .top) {
            content
            hoverStrip
                .opacity(hovering || userControls ? 1 : 0)
                .allowsHitTesting(hovering || userControls)
                .animation(.easeInOut(duration: 0.15), value: hovering || userControls)
            if let reason = page?.handoffReason {
                VStack { Spacer(); handoffBanner(reason) }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        .overlay(alignment: userControls ? .top : .center) {
            // subtle status dot when the strip is hidden
            Circle().fill(page == nil ? Color.secondary : (userControls ? Color.orange : Color.accentColor))
                .frame(width: 7, height: 7)
                .padding(userControls ? 6 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .opacity(hovering || userControls ? 0 : 0.9)
                .allowsHitTesting(false)
        }
        .onHover { hovering = $0 }
        .background(GeometryReader { g in Color.clear.onAppear { width = g.size.width }.onChange(of: g.size.width) { _, w in width = w } })
        .onAppear { attach() }
        .onChange(of: model.selectedSessionID) { _, _ in attach() }
    }

    private func attach() {
        guard model.browserWindow.isVisible else { frames.update(from: page); return }
        model.browser.visibleKey = key
        frames.update(from: page)
    }

    private var label: String {
        guard let page else { return "AI 浏览器" }
        if let host = URL(string: page.url)?.host, !host.isEmpty { return host }
        return page.title.isEmpty ? "AI 浏览器" : page.title
    }

    private var hoverStrip: some View {
        HStack(spacing: 6) {
            Circle().fill(page == nil ? Color.secondary : (userControls ? Color.orange : Color.accentColor)).frame(width: 7, height: 7)
            if width >= 300 {
                Text(label).font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(.primary)
            }
            if width >= 380 {
                Text(page == nil ? "" : (userControls ? "你在控制" : "AI 控制中")).font(.caption2).foregroundStyle(.secondary).fixedSize()
            }
            Spacer(minLength: 4)
            Button(userControls ? "交还 AI" : "接管") {
                model.browser.setController(key, userControls ? .ai : .user)
                model.browserWindow.takeOverChanged(userControls: !userControls)
            }
            .font(.caption)
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
            .tint(userControls ? .orange : .accentColor)
            .disabled(page == nil)
            .help(userControls ? "把浏览器交还给 AI 继续操作" : "暂停 AI，由你直接在页面上点击和输入")
            Button { model.browserWindow.closeOverlay() } label: { Image(systemName: "xmark").font(.caption.weight(.semibold)) }
                .buttonStyle(.borderless)
                .help("隐藏悬浮窗（页面继续运行，⌥⌘B 可再打开）")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func handoffBanner(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text(reason).font(.caption).lineLimit(3)
            }
            Button("完成，交还给 AI") {
                model.browser.setController(key, .ai)
                model.browserWindow.takeOverChanged(userControls: false)
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }

    @ViewBuilder private var content: some View {
        if page != nil {
            BrowserCanvas(image: frames.image, pageSize: frames.size, interactive: userControls, key: key, browser: model.browser, adaptive: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 6) {
                Image(systemName: "globe").font(.system(size: 26)).foregroundStyle(.secondary)
                Text("AI 浏览器").font(.callout.weight(.medium))
                Text("模型调用浏览器工具时会在这里显示页面。")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if model.browser.executable == nil {
                    Button("下载 Chrome for Testing") { Task { await model.browser.downloadChrome() } }.controlSize(.small)
                }
                if let status = model.browser.downloadStatus { Text(status).font(.caption2).foregroundStyle(.secondary) }
                if let error = model.browser.lastError { Text(error).font(.caption2).foregroundStyle(.red) }
            }
            .padding(16)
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
    /// Not taken over: dragging anywhere on the page moves the overlay.
    override var mouseDownCanMoveWindow: Bool { !interactive }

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


/// Borderless, non-activating picture-in-picture panel. It only becomes key while the user has taken over (so typing works).
final class BrowserFloatingPanel: NSPanel {
    var acceptsKey = false
    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }
    override var isExcludedFromWindowsMenu: Bool { get { true } set {} }
}

@MainActor
final class BrowserWindowController: NSObject, NSWindowDelegate {
    /// New autosave key, so sizes remembered by 1.0.101's large titled window don't carry over.
    static let frameName = "HarnessStudioBrowserPiP"
    static let defaultSize = BrowserPiP.defaultSize
    static let minSize = NSSize(width: 160, height: 110)
        private(set) var panel: BrowserFloatingPanel?
    private weak var model: AppModel?
    private(set) var appliedState: BrowserPiP.OverlayState?
    private var applyingProgrammaticResize = false
    /// The user resized the overlay by hand: keep their size until the next state change.
    private(set) var userResized = false

    func configuredSize(_ state: BrowserPiP.OverlayState) -> NSSize {
        let st = model?.config.settings
        let size: CGSize
        switch state {
        case .compact: size = CGSize(width: st?.browserCompactWidth ?? 240, height: st?.browserCompactHeight ?? 170)
        case .intervention: size = CGSize(width: st?.browserInterventionWidth ?? 420, height: st?.browserInterventionHeight ?? 300)
        }
        return BrowserPiP.clampSize(size)
    }

    /// Called whenever browser state changes: grows for intervention, shrinks when the AI is alone again.
    func updateSize(for state: BrowserPiP.OverlayState, animated: Bool = true) {
        guard let panel, panel.isVisible else { appliedState = appliedState ?? state; pendingState = state; return }
        pendingState = nil
        guard state != appliedState else { return }
        appliedState = state
        userResized = false
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? panel.frame
        let target = BrowserPiP.anchoredFrame(current: panel.frame, size: configuredSize(state), visible: visible)
        applyingProgrammaticResize = true
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(target, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor in self?.applyingProgrammaticResize = false }
            })
        } else {
            panel.setFrame(target, display: true)
            applyingProgrammaticResize = false
        }
    }
    private var pendingState: BrowserPiP.OverlayState?

    func windowDidEndLiveResize(_ notification: Notification) {
        if !applyingProgrammaticResize { userResized = true }
    }

    var isVisible: Bool { panel?.isVisible ?? false }

    func show(model: AppModel, activate: Bool = false) {
        self.model = model
        let p = panel ?? makePanel(model)
        // Never activates the app or takes key focus; it floats above the main window.
        p.orderFrontRegardless()
        if let key = model.browser.visibleKey ?? model.selectedSessionID { model.browser.visibleKey = key }
        if appliedState == nil { appliedState = .compact }
        if let pendingState { appliedState = nil; updateSize(for: pendingState, animated: false) }
        model.refreshBrowserOverlaySize(animated: false)
    }

    func closeOverlay() {
        panel?.orderOut(nil)
        model?.browser.visibleKey = nil
    }

    /// Take-over needs keyboard input: let the panel become key and focus the page canvas. Handing back releases it.
    func takeOverChanged(userControls: Bool) {
        guard let panel else { return }
        panel.acceptsKey = userControls
        panel.isMovableByWindowBackground = !userControls
        if userControls {
            panel.makeKey()
            if let canvas = Self.findCanvas(in: panel.contentView) { panel.makeFirstResponder(canvas) }
        } else if panel.isKeyWindow {
            panel.resignKey()
        }
    }

    private static func findCanvas(in view: NSView?) -> NSView? {
        guard let view else { return nil }
        if view is BrowserCanvasView { return view }
        for sub in view.subviews { if let found = findCanvas(in: sub) { return found } }
        return nil
    }

    private func makePanel(_ model: AppModel) -> BrowserFloatingPanel {
        let p = BrowserFloatingPanel(contentRect: NSRect(origin: .zero, size: configuredSize(.compact)),
                                     styleMask: [.borderless, .nonactivatingPanel, .resizable],
                                     backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = false
        p.acceptsKey = false
        p.isReleasedWhenClosed = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.minSize = Self.minSize
        p.delegate = self
        let hosting = NSHostingView(rootView: BrowserPanel(frames: model.browserFrames).environmentObject(model))
        hosting.sizingOptions = []   // the window, not the SwiftUI content, decides the size
        p.contentView = hosting
        p.minSize = Self.minSize
        if !p.setFrameUsingName(Self.frameName) {
            let main = NSApp?.windows.first { $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) }
            let visible = (main?.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let initial = configuredSize(.compact)
            p.setFrame(NSRect(origin: BrowserPiP.defaultOrigin(size: initial, visible: visible), size: initial), display: false)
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
