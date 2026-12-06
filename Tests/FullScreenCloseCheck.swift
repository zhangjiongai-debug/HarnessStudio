import AppKit
import CoreGraphics

// Real-window check for closing the main window while it is in fullscreen.
// Hiding a fullscreen window directly leaves its Space behind as a black screen;
// MainWindowChrome must exit fullscreen first and hide only after the transition.
//
//   swiftc Sources/Core/MainWindowPolicy.swift Sources/App/MainWindowChrome.swift \
//          Tests/FullScreenCloseCheck.swift -o FullScreenCloseCheck
//
// It briefly enters a real fullscreen Space and then closes the window, so it is a
// development-only check (never part of the shipped app).

@MainActor
final class CheckWindow: NSWindow {
    var onClose: (() -> Void)?
    override func close() { onClose?(); super.close() }
}

@MainActor
enum CheckRunner {
    static var failures = 0
    static var window: CheckWindow?

    static func check(_ ok: Bool, _ message: String) {
        print(ok ? "PASS: \(message)" : "FAIL: \(message)")
        if !ok { failures += 1 }
    }

    static func start() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        let w = CheckWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                            styleMask: [.titled, .closable, .resizable],
                            backing: .buffered, defer: false)
        w.title = "HarnessStudio fullscreen close check"
        w.center()
        w.makeKeyAndOrderFront(nil)
        w.onClose = {
            // windowShouldClose intercepts the close; keep the window alive for the check.
            w.isReleasedWhenClosed = false
        }
        MainWindowChrome.shared.attach(to: w)
        window = w

        after(0.8) {
            w.toggleFullScreen(nil)
            waitForFullScreen(w, deadline: Date().addingTimeInterval(6))
        }
    }

    static func waitForFullScreen(_ w: NSWindow, deadline: Date) {
        after(0.25) {
            guard Date() < deadline else {
                check(false, "window entered fullscreen")
                finish()
                return
            }
            if w.styleMask.contains(.fullScreen) {
                check(w.isVisible, "fullscreen window is visible before close")
                after(0.6) {
                    print("calling performClose in fullscreen")
                    w.performClose(nil)
                    waitForHidden(w, deadline: Date().addingTimeInterval(6))
                }
            } else {
                waitForFullScreen(w, deadline: deadline)
            }
        }
    }

    static func waitForHidden(_ w: NSWindow, deadline: Date) {
        after(0.2) {
            guard Date() < deadline else {
                check(false, "window hid after closing in fullscreen")
                finish()
                return
            }
            if !w.isVisible {
                check(true, "window hid after closing in fullscreen")
                let stillFullScreen = w.styleMask.contains(.fullScreen)
                check(!stillFullScreen, "window was no longer fullscreen when it hid")
                // Let the Space collapse before exiting the check.
                after(1.2) { checkScreen(w) }
            } else {
                waitForHidden(w, deadline: deadline)
            }
        }
    }

    static func checkScreen(_ w: NSWindow) {
        check(!w.isVisible, "window stays hidden")
        check(!w.styleMask.contains(.fullScreen), "window is still not fullscreen")

        // Without Screen Recording permission CGWindowListCreateImage returns a
        // black image, so the brightness check would be meaningless.
        guard CGPreflightScreenCaptureAccess() else {
            print("SKIP: screen brightness check (Screen Recording permission not granted)")
            finish()
            return
        }

        typealias CaptureFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let h = dlopen(nil, RTLD_NOW), let sym = dlsym(h, "CGWindowListCreateImage") else {
            check(false, "screen capture available")
            finish()
            return
        }
        let capture = unsafeBitCast(sym, to: CaptureFn.self)
        guard let image = capture(.infinite, 1 << 0, 0, 1 << 3)?.takeRetainedValue() else {
            check(false, "screen capture available")
            finish()
            return
        }
        let rep = NSBitmapImageRep(cgImage: image)
        var bright = 0
        var sampled = 0
        var x = 0
        while x < rep.pixelsWide {
            var y = 0
            while y < rep.pixelsHigh {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) {
                    sampled += 1
                    if CGFloat(c.redComponent + c.greenComponent + c.blueComponent) / 3 > 0.35 { bright += 1 }
                }
                y += 6
            }
            x += 6
        }
        print("screen sample: \(bright)/\(sampled) bright pixels")
        check(sampled > 0 && bright > sampled / 200, "screen is not left black after closing fullscreen")
        finish()
    }

    static func finish() {
        print(failures == 0 ? "FULLSCREEN CLOSE CHECK PASSED" : "FULLSCREEN CLOSE CHECK FAILED: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    static func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated { body() }
        }
    }
}

@main
struct FullScreenCloseCheckApp {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        CheckRunner.start()
        app.run()
    }
}
