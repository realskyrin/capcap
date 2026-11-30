import AppKit

/// Single-instance hover tooltip used by the editor toolbar
/// Self-drawn to match the adaptive toolbar / cursor chip aesthetic
final class ToolTipWindow: NSPanel {
    private static var current: ToolTipWindow?
    private static var pendingWorkItem: DispatchWorkItem?

    /// `anchor` is the screen-space rect of the hovered control. The tip
    /// pops above it, horizontally centered.
    static func show(text: String, anchor: NSRect, delay: TimeInterval = 0.35) {
        cancelPending()
        let work = DispatchWorkItem {
            present(text: text, anchor: anchor)
        }
        pendingWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    static func hide() {
        cancelPending()
        current?.orderOut(nil)
        current = nil
    }

    private static func cancelPending() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
    }

    private static func present(text: String, anchor: NSRect) {
        current?.orderOut(nil)

        let tip = ToolTipWindow(text: text)
        current = tip

        let selections = NSApp.windows.compactMap { window -> NSRect? in
            guard window.isVisible, let view = window.contentView as? SelectionView,
                  let rect = view.presentedSelectionRect else { return nil }
            return window.convertToScreen(view.convert(rect, to: nil))
        }
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }),
           !selections.isEmpty {
            guard let frame = placementRect(size: tip.frame.size, anchor: anchor,
                                             in: screen.frame, avoiding: selections) else { return }
            tip.setFrameOrigin(frame.origin)
        } else {
            tip.setFrameOrigin(NSPoint(x: anchor.midX - tip.frame.width / 2, y: anchor.maxY + 6))
        }

        tip.alphaValue = 0
        tip.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            tip.animator().alphaValue = 1.0
        }
    }

    static func placementRect(size: NSSize, anchor: NSRect, in bounds: NSRect,
                              avoiding selections: [NSRect]) -> NSRect? {
        let safe = bounds.insetBy(dx: 6, dy: 6)
        let origins = [
            NSPoint(x: anchor.midX - size.width / 2, y: anchor.maxY + 6),
            NSPoint(x: anchor.midX - size.width / 2, y: anchor.minY - size.height - 6),
            NSPoint(x: anchor.maxX + 6, y: anchor.midY - size.height / 2),
            NSPoint(x: anchor.minX - size.width - 6, y: anchor.midY - size.height / 2)
        ]
        // 悬停提示也不能覆盖预览，没有外侧位置时省略提示而不遮住图片
        return origins.map { origin in
            NSRect(x: max(safe.minX, min(origin.x, safe.maxX - size.width)),
                   y: max(safe.minY, min(origin.y, safe.maxY - size.height)),
                   width: size.width, height: size.height)
        }.first { frame in
            safe.contains(frame) && !selections.contains { frame.intersects($0.insetBy(dx: -4, dy: -4)) }
        }
    }

    private init(text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium)
        ]
        let textSize = text.size(withAttributes: attrs)
        let size = NSSize(
            width: ceil(textSize.width) + 16,
            height: 22
        )

        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .screenSaver + 4
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]

        contentView = ToolTipContentView(frame: NSRect(origin: .zero, size: size), text: text)
    }
}

private final class ToolTipContentView: NSView {
    private let text: String

    init(frame: NSRect, text: String) {
        self.text = text
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6)
        AdaptiveChrome.floatingBackground.setFill()
        path.fill()
        AdaptiveChrome.border.setStroke()
        path.lineWidth = 0.5
        path.stroke()

        let attrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.labelColor,
            .font: NSFont.systemFont(ofSize: 11, weight: .medium)
        ]
        let size = text.size(withAttributes: attrs)
        let textRect = NSRect(
            x: (bounds.width - size.width) / 2,
            y: (bounds.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
        text.draw(in: textRect, withAttributes: attrs)
    }
}
