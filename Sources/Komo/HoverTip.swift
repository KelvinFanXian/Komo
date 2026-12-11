import AppKit
import SwiftUI

extension View {
    func hoverTip(_ message: String) -> some View {
        modifier(HoverTipModifier(message: message))
    }
}

private struct HoverTipModifier: ViewModifier {
    let message: String
    @State private var isHovered = false
    @State private var isVisible = false

    func body(content: Content) -> some View {
        content
            .background(HoverTipAnchor(message: message, isVisible: isVisible))
            .onHover { inside in
                isHovered = inside
                if !inside { isVisible = false }
            }
            .task(id: isHovered) {
                guard isHovered else { return }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
                if !Task.isCancelled { isVisible = true }
            }
    }
}

private struct HoverTipAnchor: NSViewRepresentable {
    let message: String
    let isVisible: Bool

    func makeNSView(context: Context) -> AnchorView { AnchorView() }

    func updateNSView(_ view: AnchorView, context: Context) {
        if isVisible {
            view.show(message)
        } else {
            view.hide()
        }
    }

    static func dismantleNSView(_ view: AnchorView, coordinator: ()) {
        view.hide()
    }

    final class AnchorView: NSView {
        private var panel: NSPanel?
        private var message: String?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow { hide() }
            super.viewWillMove(toWindow: newWindow)
        }

        func show(_ text: String) {
            guard message != text, let window, window.isKeyWindow, let screen = window.screen else { return }
            guard bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) else { return }
            hide()

            let content = NSHostingView(rootView:
                Text(text)
                    .font(.callout)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .frame(maxWidth: 320, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
                    .fixedSize()
                    .accessibilityHidden(true)
            )
            let size = content.fittingSize
            let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.appearance = window.effectiveAppearance
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.ignoresMouseEvents = true
            panel.hasShadow = true
            panel.hidesOnDeactivate = true
            panel.isReleasedWhenClosed = false
            panel.contentView = content

            let anchor = window.convertToScreen(convert(bounds, to: nil))
            let visible = screen.visibleFrame.insetBy(dx: 4, dy: 4)
            let x = min(max(anchor.midX - size.width / 2, visible.minX), visible.maxX - size.width)
            let below = anchor.minY - size.height - 6
            let y = below >= visible.minY ? below : min(anchor.maxY + 6, visible.maxY - size.height)
            panel.setFrameOrigin(NSPoint(x: x, y: y))
            window.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
            self.panel = panel
            message = text
        }

        func hide() {
            if let panel {
                panel.parent?.removeChildWindow(panel)
                panel.orderOut(nil)
            }
            panel = nil
            message = nil
        }
    }
}
