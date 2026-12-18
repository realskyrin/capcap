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
        redrawSelectionSizeLabels()
    }

    private static func cancelPending() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
    }

    private static func present(text: String, anchor: NSRect) {
        current?.orderOut(nil)

        let tip = ToolTipWindow(text: text)
        current = tip

        // 截图浮层可能因高层系统卡片临时抬升，提示跟随宿主，设置页仍用默认层级。
        if let host = NSApp.windows.first(where: {
            $0.isVisible && $0.contentView is SelectionView
                && $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY))
        }) {
            tip.level = host.level + 4
        }

        let gap: CGFloat = 6
        let x = anchor.midX - tip.frame.width / 2
        let y = anchor.maxY + gap
        tip.setFrameOrigin(NSPoint(x: x, y: y))

        tip.alphaValue = 0
        tip.orderFrontRegardless()
        redrawSelectionSizeLabels()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            tip.animator().alphaValue = 1.0
        }
    }

    private static func redrawSelectionSizeLabels() {
        // 提示是独立浮窗，显隐不会自动触发下方选区重绘，需同步更新避让位置
        for window in NSApp.windows {
            guard let selectionView = window.contentView as? SelectionView else { continue }
            selectionView.needsDisplay = true
            for case let chrome as SelectionChromeOverlay in selectionView.subviews {
                chrome.needsDisplay = true
            }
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
