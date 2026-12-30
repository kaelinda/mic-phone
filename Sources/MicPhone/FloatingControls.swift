import AppKit
import SwiftUI

/// Accept the first click without activating Mic Phone over a meeting or System Settings.
private final class TipHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class FloatingControls: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func tip() -> FloatingControls {
        let panel = FloatingControls(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                                     backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        panel.worksWhenModal = true
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }

    func present<Content: View>(_ content: Content, top: CGFloat) {
        guard let frame = NSScreen.main?.visibleFrame else { return }
        let shape = RoundedRectangle(cornerRadius: 16)
        let host = TipHostingView(rootView: content.fixedSize(horizontal: false, vertical: true)
            .background(.regularMaterial, in: shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.1))))
        contentView = host
        setContentSize(host.fittingSize)
        setFrameTopLeftPoint(NSPoint(x: frame.maxX - self.frame.width - 16, y: frame.maxY - top))
        orderFrontRegardless()
    }

    func hideTip() {
        orderOut(nil)
        contentView = nil
    }
}
