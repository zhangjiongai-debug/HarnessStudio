import AppKit
import SwiftUI

/// Gray plate that appears only while the pointer is over the control.
/// macOS 26 draws a permanent glass plate behind toolbar items; callers hide that
/// and use this fill so the gray shows up on hover alone.
struct HoverFill<S: Shape>: ViewModifier {
    var shape: S
    var opacity: Double
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(shape.fill(Color.primary.opacity(hovering ? opacity : 0)))
            .background(HoverTracker(hovering: $hovering))
            .contentShape(shape)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// Tracking area so toolbar buttons still report hover when SwiftUI's `onHover` does not.
private struct HoverTracker: NSViewRepresentable {
    @Binding var hovering: Bool

    func makeNSView(context: Context) -> TrackerView {
        let view = TrackerView()
        view.onChange = { hovering = $0 }
        return view
    }

    func updateNSView(_ view: TrackerView, context: Context) {
        view.onChange = { hovering = $0 }
    }

    final class TrackerView: NSView {
        var onChange: (Bool) -> Void = { _ in }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            ))
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.sync() }
        }

        override func mouseEntered(with event: NSEvent) { onChange(true) }
        override func mouseExited(with event: NSEvent) { onChange(false) }

        private func sync() {
            guard let window else { return }
            let inside = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
            onChange(inside)
        }
    }
}

extension View {
    func hoverFill<S: Shape>(_ shape: S, opacity: Double = 0.10) -> some View {
        modifier(HoverFill(shape: shape, opacity: opacity))
    }
}

extension Notification.Name {
    static let harnessToggleSidebar = Notification.Name("harnessstudio.toggleSidebar")
}

struct ToolbarHoverIcon: View {
    var title: String
    var systemImage: String

    var body: some View {
        Label(title, systemImage: systemImage)
            .labelStyle(.iconOnly)
            .padding(7)
            .hoverFill(Circle(), opacity: 0.12)
            .accessibilityLabel(title)
    }
}
