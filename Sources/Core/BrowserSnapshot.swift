import Foundation

// MARK: - Page snapshot

/// Compact, model-facing view of a page: numbered interactive elements plus a text excerpt.
/// Refs are stamped into the DOM as data-hs-ref by snapshotScript and stay valid until the next snapshot.
struct BrowserSnapshot: Codable, Equatable {
    struct Element: Codable, Equatable {
        var ref: Int
        var tag: String
        var role: String?
        var type: String?
        var text: String
        var href: String?
        var value: String?
        var placeholder: String?
        var checked: Bool?
        var disabled: Bool?
        var inView: Bool?
        var name: String?
        var autocomplete: String?
    }
    var url: String
    var title: String
    var scrollY: Double?
    var scrollHeight: Double?
    var viewportHeight: Double?
    var elements: [Element]
    var text: String

    static func parse(_ json: String) -> BrowserSnapshot? {
        try? JSONDecoder().decode(BrowserSnapshot.self, from: Data(json.utf8))
    }

    var refIndex: [Int: Element] { Dictionary(elements.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a }) }

    /// Kind shown to the model, e.g. "link", "button", "textbox", "checkbox".
    static func kind(_ e: Element) -> String {
        if let role = e.role, !role.isEmpty { return role }
        switch e.tag {
        case "a": return "link"
        case "button", "summary": return "button"
        case "select": return "combobox"
        case "textarea": return "textbox"
        case "input":
            switch (e.type ?? "text").lowercased() {
            case "checkbox": return "checkbox"
            case "radio": return "radio"
            case "submit", "button", "reset", "image": return "button"
            case "search": return "searchbox"
            case "password": return "password"
            default: return "textbox"
            }
        default: return e.tag
        }
    }

    /// Text for the model, capped at maxChars (elements first, then the visible-text excerpt).
    func format(maxChars: Int = 12_000) -> String {
        var lines = ["页面：\(title.isEmpty ? "（无标题）" : title)", "URL：\(url)"]
        if let y = scrollY, let h = scrollHeight, let vh = viewportHeight, h > 0 {
            lines.append("滚动位置：\(Int(y)) / \(Int(max(h - vh, 0)))（视口高 \(Int(vh))）")
        }
        lines.append(elements.isEmpty ? "未找到可交互元素。" : "可交互元素（ref 用于 browser_click / browser_type；↓ 表示在视口外）：")
        var body = lines.joined(separator: "\n")
        var omitted = 0
        for e in elements {
            var line = "[\(e.ref)] \(Self.kind(e))"
            if !e.text.isEmpty { line += " \"\(e.text)\"" }
            if let p = e.placeholder, !p.isEmpty, p != e.text { line += " placeholder=\"\(p)\"" }
            if let v = e.value, !v.isEmpty, v != e.text { line += " value=\"\(v.prefix(60))\"" }
            if let h = e.href, !h.isEmpty { line += " → \(h)" }
            if e.checked == true { line += " (已选中)" }
            if e.disabled == true { line += " (禁用)" }
            if e.inView == false { line += " ↓" }
            if body.count + line.count + 1 > maxChars - 300 { omitted += 1; continue }
            body += "\n" + line
        }
        if omitted > 0 { body += "\n…另有 \(omitted) 个元素未列出（可滚动后重新 snapshot）" }
        let excerpt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let room = maxChars - body.count - 20
        if !excerpt.isEmpty, room > 200 {
            body += "\n页面文字摘录：\n" + String(excerpt.prefix(room))
        }
        return body
    }

    /// Runs in the page; returns a JSON string matching BrowserSnapshot.
    static let script = #"""
    (() => {
      const MAX = 160;
      document.querySelectorAll('[data-hs-ref]').forEach(e => e.removeAttribute('data-hs-ref'));
      const sel = 'a[href],button,input:not([type=hidden]),textarea,select,summary,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=radio],[role=option],[role=combobox],[role=searchbox],[role=textbox],[role=switch],[contenteditable=""],[contenteditable=true],[onclick]';
      const vw = innerWidth, vh = innerHeight;
      const clean = s => (s || '').replace(/\s+/g, ' ').trim();
      const label = el => {
        let t = el.getAttribute('aria-label') || '';
        if (!t && el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA' && el.tagName !== 'SELECT') t = el.innerText || '';
        if (!t && el.tagName === 'INPUT' && /^(submit|button|reset)$/i.test(el.type)) t = el.value || '';
        if (!t) t = el.getAttribute('title') || el.getAttribute('alt') || '';
        if (!t) { const img = el.querySelector && el.querySelector('img[alt]'); if (img) t = img.alt; }
        if (!t && el.labels && el.labels.length) t = el.labels[0].innerText;
        return clean(t).slice(0, 80);
      };
      const inViewList = [], outList = [];
      for (const el of document.querySelectorAll(sel)) {
        const r = el.getBoundingClientRect();
        if (r.width < 2 || r.height < 2) continue;
        const s = getComputedStyle(el);
        if (s.visibility === 'hidden' || s.display === 'none' || Number(s.opacity) === 0) continue;
        const inView = r.bottom > 0 && r.top < vh && r.right > 0 && r.left < vw;
        (inView ? inViewList : outList).push([el, inView]);
      }
      const picked = inViewList.concat(outList).slice(0, MAX);
      const elements = [];
      let n = 0;
      for (const [el, inView] of picked) {
        n += 1;
        el.setAttribute('data-hs-ref', String(n));
        const tag = el.tagName.toLowerCase();
        const type = (el.getAttribute('type') || '').toLowerCase() || null;
        const item = { ref: n, tag, text: label(el), inView };
        const role = el.getAttribute('role'); if (role) item.role = role;
        if (type) item.type = type;
        if (tag === 'a') { const h = el.getAttribute('href') || ''; item.href = h.length > 90 ? h.slice(0, 90) + '…' : h; }
        if ((tag === 'input' || tag === 'textarea' || tag === 'select') && type !== 'password') { const v = clean(el.value); if (v) item.value = v.slice(0, 80); }
        const ph = el.getAttribute('placeholder'); if (ph) item.placeholder = clean(ph).slice(0, 60);
        if (el.checked) item.checked = true;
        if (el.disabled || el.getAttribute('aria-disabled') === 'true') item.disabled = true;
        const name = el.getAttribute('name'); if (name) item.name = name.slice(0, 40);
        const ac = el.getAttribute('autocomplete'); if (ac) item.autocomplete = ac.slice(0, 40);
        elements.push(item);
      }
      const text = clean((document.body && document.body.innerText || '').replace(/\n{2,}/g, '\n')).slice(0, 4000);
      return JSON.stringify({ url: location.href, title: document.title, scrollY: scrollY,
        scrollHeight: document.documentElement.scrollHeight, viewportHeight: vh, elements, text });
    })()
    """#

    /// Locates a ref: scrolls it into view and returns {x, y, text, tag, type, name, autocomplete} as JSON, or "null".
    static func locateScript(ref: Int) -> String {
        """
        (() => {
          const el = document.querySelector('[data-hs-ref="\(ref)"]');
          if (!el) return 'null';
          el.scrollIntoView({ block: 'center', inline: 'center' });
          const r = el.getBoundingClientRect();
          const t = (el.getAttribute('aria-label') || el.innerText || el.value || el.getAttribute('title') || '').replace(/\\s+/g, ' ').trim().slice(0, 80);
          const x = r.left + r.width / 2, y = r.top + r.height / 2;
          const hit = document.elementFromPoint(x, y);
          return JSON.stringify({ x, y, text: t, tag: el.tagName.toLowerCase(), type: (el.getAttribute('type') || '').toLowerCase(),
            name: el.getAttribute('name') || '', autocomplete: el.getAttribute('autocomplete') || '',
            reachable: !!hit && (hit === el || el.contains(hit) || hit.contains(el)) });
        })()
        """
    }

    /// Focuses a ref and selects its current content so insertText replaces it.
    static func focusScript(ref: Int) -> String {
        """
        (() => {
          const el = document.querySelector('[data-hs-ref="\(ref)"]');
          if (!el) return false;
          el.focus();
          if (typeof el.select === 'function') { try { el.select(); } catch (e) {} }
          else if (el.isContentEditable) { document.execCommand('selectAll', false, null); }
          return true;
        })()
        """
    }

    /// Injected into every document: keeps navigation in the same tab (no popups / target=_blank).
    static let sameTabScript = #"""
    (() => {
      document.addEventListener('click', e => {
        const a = e.target && e.target.closest ? e.target.closest('a[target]') : null;
        if (a && a.target && a.target !== '_self') a.target = '_self';
      }, true);
      const nativeOpen = window.open;
      window.open = function (url) { if (url) { location.href = url; return window; } return nativeOpen.apply(window, arguments); };
    })();
    """#
}

// MARK: - Geometry (shared by the docked panel and the floating window)

enum BrowserPiP {
    enum OverlayState: Equatable { case compact, intervention }

    /// Intervention is needed while the user controls the page, a hand-off waits, a login / verification page is showing,
    /// or a payment / order confirmation is pending.
    static func state(userControls: Bool, handoffPending: Bool, loginPage: Bool, paymentPrompt: Bool) -> OverlayState {
        (userControls || handoffPending || loginPage || paymentPrompt) ? .intervention : .compact
    }

    static let minConfigurable = CGSize(width: 160, height: 110)
    static let maxConfigurable = CGSize(width: 1600, height: 1200)

    static func clampSize(_ size: CGSize) -> CGSize {
        CGSize(width: min(max(size.width.rounded(), minConfigurable.width), maxConfigurable.width),
               height: min(max(size.height.rounded(), minConfigurable.height), maxConfigurable.height))
    }

    /// Resizes 'frame' to 'size' keeping the corner it is anchored to: the horizontal / vertical edge nearer to the
    /// visible screen's edge stays put (bottom-right by default). The result is kept inside 'visible'.
    static func anchoredFrame(current: CGRect, size: CGSize, visible: CGRect) -> CGRect {
        let keepRight = current.midX >= visible.midX
        let keepTop = current.midY >= visible.midY
        var x = keepRight ? current.maxX - size.width : current.minX
        var y = keepTop ? current.maxY - size.height : current.minY
        x = min(max(x, visible.minX), max(visible.maxX - size.width, visible.minX))
        y = min(max(y, visible.minY), max(visible.maxY - size.height, visible.minY))
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    static let defaultSize = NSSize(width: 420, height: 300)
    static let minSize = NSSize(width: 320, height: 220)
    static let margin: CGFloat = 20

    /// Bottom-right corner of the visible screen area, with a margin.
    static func defaultOrigin(size: CGSize, visible: CGRect) -> CGPoint {
        CGPoint(x: visible.maxX - size.width - margin, y: visible.minY + margin)
    }

    /// Whether the overlay should hide itself when an agent run ends.
    /// Not while another run is still going, while the user holds control, while a hand-off waits for the user,
    /// or when the user opened the overlay manually during this run.
    static func shouldHideOnRunEnd(otherRunActive: Bool, userControls: Bool, handoffPending: Bool, openedManually: Bool) -> Bool {
        !(otherRunActive || userControls || handoffPending || openedManually)
    }
}

enum BrowserGeometry {
    static let minViewport = CGSize(width: 480, height: 320)
    static let maxViewport = CGSize(width: 2560, height: 1600)

    /// Aspect-fit rect of a page of size 'page' inside a view of size 'bounds', centred horizontally and top-aligned.
    static func fit(page: CGSize, in bounds: CGSize) -> CGRect {
        guard page.width > 0, page.height > 0, bounds.width > 0, bounds.height > 0 else { return CGRect(origin: .zero, size: bounds) }
        let scale = min(bounds.width / page.width, bounds.height / page.height)
        let w = page.width * scale, h = page.height * scale
        return CGRect(x: (bounds.width - w) / 2, y: 0, width: w, height: h)
    }

    /// View point (top-left origin) → page CSS pixels; nil outside the drawn page.
    static func pagePoint(_ point: CGPoint, page: CGSize, in bounds: CGSize) -> CGPoint? {
        let r = fit(page: page, in: bounds)
        guard r.width > 0, r.height > 0, r.contains(point) else { return nil }
        return CGPoint(x: (point.x - r.minX) / r.width * page.width, y: (point.y - r.minY) / r.height * page.height)
    }

    /// The CSS viewport the page should lay out at for a canvas of this size (floating window): whole pixels, clamped to sane bounds.
    /// nil while the canvas has no real size yet.
    static func viewport(for canvas: CGSize) -> CGSize? {
        guard canvas.width >= 8, canvas.height >= 8 else { return nil }
        let w = min(max(canvas.width.rounded(), minViewport.width), maxViewport.width)
        let h = min(max(canvas.height.rounded(), minViewport.height), maxViewport.height)
        return CGSize(width: w, height: h)
    }
}

// MARK: - Fingerprint

/// Makes the headless Chrome look like the ordinary Chrome it is: the UA override alone left navigator.userAgentData empty and
/// dropped the Sec-CH-UA headers, a classic headless tell that login / risk-control walls act on.
enum BrowserFingerprint {
    /// Chrome appends the q values itself.
    static let acceptLanguage = "zh-CN,zh,en"

    static func major(of product: String) -> Int? {
        guard let version = product.split(separator: "/").last, let major = version.split(separator: ".").first else { return nil }
        return Int(major)
    }

    static func fullVersion(of product: String) -> String? {
        product.split(separator: "/").last.map(String.init)
    }

    /// Emulation.setUserAgentOverride.userAgentMetadata; nil when the product string isn't parseable.
    static func metadata(product: String, arch: String? = nil) -> [String: Any]? {
        guard let major = major(of: product), let full = fullVersion(of: product) else { return nil }
        #if arch(arm64)
        let architecture = arch ?? "arm"
        #else
        let architecture = arch ?? "x86"
        #endif
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let brands: [[String: String]] = [["brand": "Not.A/Brand", "version": "8"], ["brand": "Chromium", "version": String(major)],
                                          ["brand": "Google Chrome", "version": String(major)]]
        let full_: [[String: String]] = [["brand": "Not.A/Brand", "version": "8.0.0.0"], ["brand": "Chromium", "version": full],
                                         ["brand": "Google Chrome", "version": full]]
        return ["brands": brands, "fullVersionList": full_, "fullVersion": full, "platform": "macOS",
                "platformVersion": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", "architecture": architecture,
                "model": "", "mobile": false, "bitness": "64", "wow64": false]
    }

    /// Runs before any page script. The remaining headless leaks; navigator.webdriver is already false via the launch flag.
    static let stealthScript = #"""
    (() => {
      try { if (navigator.webdriver) Object.defineProperty(Navigator.prototype, 'webdriver', { get: () => false }); } catch (e) {}
      try {
        const q = navigator.permissions && navigator.permissions.query.bind(navigator.permissions);
        if (q) navigator.permissions.query = p => (p && p.name === 'notifications') ? Promise.resolve({ state: Notification.permission === 'denied' ? 'prompt' : Notification.permission, onchange: null }) : q(p);
      } catch (e) {}
      try { if (!window.chrome) window.chrome = { runtime: {} }; } catch (e) {}
      try {   // headless reports an 800x600 screen
        if (screen.width <= 800) {
          const dims = { width: 1440, height: 900, availWidth: 1440, availHeight: 875, availLeft: 0, availTop: 25 };
          for (const k in dims) Object.defineProperty(Screen.prototype, k, { get: () => dims[k], configurable: true });
        }
      } catch (e) {}
    })();
    """#
}

// MARK: - Safety

enum BrowserSafety {
    /// Login / captcha walls (JD and Taobao send anonymous visitors here). The model must hand off instead of filling them.
    static func looksLikeLoginPage(url: String, title: String) -> Bool {
        let parsed = URL(string: url)
        let host = parsed?.host?.lowercased() ?? ""
        if host.hasPrefix("passport.") || host.hasPrefix("login.") || host.hasPrefix("signin.") || host.hasPrefix("accounts.") { return true }
        // Whole path segments only: /blog/how-to-login-guide or /verify-email-tips must not count.
        let segments = (parsed?.path.lowercased() ?? "").split(separator: "/").map(String.init)
        if segments.contains(where: { ["login", "login.html", "login.aspx", "signin", "sign-in", "passport", "captcha"].contains($0) }) { return true }
        // Titles that START with the wall's name ("京东-欢迎登录" is JD's), not any page that mentions logging in.
        let t = title.trimmingCharacters(in: .whitespaces)
        let tail = t.split(whereSeparator: { "-–—_|·".contains($0) }).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? t
        return [t, tail].contains { candidate in
            ["欢迎登录", "登录", "账号登录", "安全验证", "请登录", "验证码", "Sign in", "Log in", "Login"].contains {
                candidate.caseInsensitiveCompare($0) == .orderedSame || candidate.lowercased().hasPrefix($0.lowercased() + " ")
            }
        }
    }

    /// Final purchase / payment steps: always need the user's confirmation.
    static let paymentPhrases = ["提交订单", "立即支付", "确认支付", "去支付", "确认付款", "立即付款", "确认下单", "提交并支付", "确认购买",
                                 "支付订单", "马上支付", "确认并支付", "place order", "pay now", "complete purchase", "confirm payment",
                                 "submit order", "confirm order", "complete order", "confirm and pay", "proceed to pay"]
    /// Short button-like labels that mean the same.
    static let shortPaymentWords = ["支付", "付款", "下单", "pay", "buy", "购买"]

    static func isPaymentAction(_ label: String) -> Bool {
        let t = label.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !t.isEmpty else { return false }
        if paymentPhrases.contains(where: { t.contains($0) }) { return true }
        let compact = t.replacingOccurrences(of: " ", with: "")
        return compact.count <= 6 && shortPaymentWords.contains(where: { compact.contains($0) })
    }

    /// Password, payment-card and security-code fields are never filled by the model.
    static func isSensitiveField(type: String?, name: String?, autocomplete: String?, label: String?) -> Bool {
        if (type ?? "").lowercased() == "password" { return true }
        let haystack = [name, autocomplete, label].compactMap { $0?.lowercased() }.joined(separator: " ")
        let words = ["password", "passwd", "cc-number", "cc-csc", "cc-exp", "cardnumber", "card-number", "cvv", "cvc", "security code",
                     "密码", "卡号", "安全码", "验证码"]
        return words.contains { haystack.contains($0) }
    }
}

// MARK: - Keys and URLs

enum BrowserKeys {
    struct Key: Equatable { var key: String; var code: String; var keyCode: Int; var text: String? }
    static let table: [String: Key] = [
        "enter": Key(key: "Enter", code: "Enter", keyCode: 13, text: "\r"),
        "tab": Key(key: "Tab", code: "Tab", keyCode: 9, text: nil),
        "escape": Key(key: "Escape", code: "Escape", keyCode: 27, text: nil),
        "backspace": Key(key: "Backspace", code: "Backspace", keyCode: 8, text: nil),
        "delete": Key(key: "Delete", code: "Delete", keyCode: 46, text: nil),
        "arrowup": Key(key: "ArrowUp", code: "ArrowUp", keyCode: 38, text: nil),
        "arrowdown": Key(key: "ArrowDown", code: "ArrowDown", keyCode: 40, text: nil),
        "arrowleft": Key(key: "ArrowLeft", code: "ArrowLeft", keyCode: 37, text: nil),
        "arrowright": Key(key: "ArrowRight", code: "ArrowRight", keyCode: 39, text: nil),
        "pageup": Key(key: "PageUp", code: "PageUp", keyCode: 33, text: nil),
        "pagedown": Key(key: "PageDown", code: "PageDown", keyCode: 34, text: nil),
        "home": Key(key: "Home", code: "Home", keyCode: 36, text: nil),
        "end": Key(key: "End", code: "End", keyCode: 35, text: nil),
        "space": Key(key: " ", code: "Space", keyCode: 32, text: " "),
    ]
    static func named(_ name: String) -> Key? {
        let n = name.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "_", with: "")
        let aliases = ["return": "enter", "esc": "escape", "up": "arrowup", "down": "arrowdown", "left": "arrowleft", "right": "arrowright"]
        return table[aliases[n] ?? n]
    }

    /// keyDown (with text when the key types a character) + keyUp parameters for Input.dispatchKeyEvent.
    static func events(for key: Key, modifiers: Int = 0) -> [[String: Any]] {
        var down: [String: Any] = ["type": key.text == nil ? "rawKeyDown" : "keyDown", "key": key.key, "code": key.code,
                                   "windowsVirtualKeyCode": key.keyCode, "modifiers": modifiers]
        if let text = key.text, modifiers == 0 { down["text"] = text; down["unmodifiedText"] = text }
        let up: [String: Any] = ["type": "keyUp", "key": key.key, "code": key.code, "windowsVirtualKeyCode": key.keyCode, "modifiers": modifiers]
        return [down, up]
    }
}

enum BrowserURL {
    /// "jd.com" → https://jd.com, "http://x" kept, plain words → a Bing search.
    static func normalize(_ raw: String) -> URL? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let url = URL(string: s), let scheme = url.scheme?.lowercased(), ["http", "https", "about", "file", "data"].contains(scheme) { return url }
        if !s.contains(" "), s.contains("."), let url = URL(string: "https://" + s), url.host != nil { return url }
        var c = URLComponents(string: "https://www.bing.com/search")!
        c.queryItems = [URLQueryItem(name: "q", value: s)]
        return c.url
    }
}
