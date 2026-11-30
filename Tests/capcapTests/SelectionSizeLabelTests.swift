import AppKit
import XCTest
@testable import capcap

@MainActor
final class SelectionSizeLabelTests: XCTestCase {
    func testCornerSelectionsKeepLabelOnScreenAndOutsideSelection() throws {
        let bounds = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let size = NSSize(width: 96, height: 20)
        let selections = [
            NSRect(x: 0, y: 0, width: 220, height: 100),
            NSRect(x: 780, y: 0, width: 220, height: 100),
            NSRect(x: 0, y: 700, width: 220, height: 100),
            NSRect(x: 780, y: 700, width: 220, height: 100)
        ]

        for selection in selections {
            let label = try XCTUnwrap(SelectionView.sizeLabelRect(
                for: selection, size: size, in: bounds
            ))
            XCTAssertEqual(label.size, size)
            XCTAssertTrue(bounds.contains(label), "屏幕边角的尺寸提示不能被裁掉")
            XCTAssertFalse(label.intersects(selection), "有外部空间时不能遮住选区")
        }
    }

    func testScreenOriginDoesNotHaveToBeZero() throws {
        let bounds = NSRect(x: -1440, y: 180, width: 1440, height: 900)
        let selections = [
            NSRect(x: -1440, y: 180, width: 260, height: 160),
            NSRect(x: -260, y: 920, width: 260, height: 160)
        ]

        for selection in selections {
            let label = try XCTUnwrap(SelectionView.sizeLabelRect(
                for: selection, size: NSSize(width: 120, height: 20), in: bounds
            ))
            XCTAssertTrue(bounds.contains(label))
            XCTAssertFalse(label.intersects(selection))
        }
    }

    func testBottomSelectionAvoidsToolbarAndItsTooltip() throws {
        let bounds = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let selection = NSRect(x: 80, y: 0, width: 500, height: 200)
        let toolbar = NSRect(x: 60, y: 204, width: 560, height: 40)
        let tooltip = NSRect(x: 60, y: 250, width: 560, height: 22)
        let obstacles = [toolbar, tooltip]
        let label = try XCTUnwrap(SelectionView.sizeLabelRect(
            for: selection,
            size: NSSize(width: 120, height: 20),
            in: bounds,
            avoiding: obstacles
        ))

        XCTAssertTrue(bounds.contains(label))
        XCTAssertFalse(label.intersects(selection))
        for obstacle in obstacles {
            XCTAssertFalse(label.intersects(obstacle), "尺寸提示不能落在工具栏或操作提示下面")
        }
    }

    func testFullScreenSelectionKeepsFallbackVisibleAndClearOfObstacles() throws {
        let bounds = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let toolbar = NSRect(x: 8, y: 700, width: 400, height: 92)
        let label = try XCTUnwrap(SelectionView.sizeLabelRect(
            for: bounds,
            size: NSSize(width: 120, height: 20),
            in: bounds,
            avoiding: [toolbar]
        ))

        // 满屏没有选区外空间，回退位置仍须可见并避开操作控件。
        XCTAssertTrue(bounds.contains(label))
        XCTAssertFalse(label.intersects(toolbar))
    }

    func testReturnsNilWhenLabelCannotFit() {
        let bounds = NSRect(x: 0, y: 0, width: 60, height: 18)
        XCTAssertNil(SelectionView.sizeLabelRect(
            for: bounds, size: NSSize(width: 96, height: 20), in: bounds
        ))
    }

    func testDraggingDrawsUpdatedDimensionsBeforeMouseUp() throws {
        _ = NSApplication.shared
        let originalCursor = NSCursor.current
        let view = SizeLabelTrackingSelectionView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 600)
        )
        defer {
            view.cancelFirstFramePresentationTracking()
            originalCursor.set()
        }

        view.mouseDown(with: try mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 100)))
        view.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 260)))
        try drawOffscreen(view)
        XCTAssertEqual(view.drawnLabels.last?.rect, NSRect(x: 100, y: 100, width: 200, height: 160))
        let firstDrawCount = view.drawnLabels.count

        view.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: NSPoint(x: 390, y: 290)))
        try drawOffscreen(view)
        XCTAssertGreaterThan(view.drawnLabels.count, firstDrawCount)
        XCTAssertEqual(view.drawnLabels.last?.rect, NSRect(x: 100, y: 100, width: 290, height: 190))
    }

    func testFixedImageSizeOverrideStillReachesLabelDrawing() throws {
        _ = NSApplication.shared
        let view = SizeLabelTrackingSelectionView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 600)
        )
        defer { view.cancelFirstFramePresentationTracking() }
        view.updateSelectionRect(NSRect(x: 100, y: 100, width: 200, height: 160))
        view.selectionInteractionEnabled = false
        view.selectionSizeLabelOverride = "1200 x 960"

        try drawOffscreen(view)

        XCTAssertEqual(view.drawnLabels.last?.text, "1200 x 960")
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }

    private func drawOffscreen(_ view: NSView) throws {
        // 直接驱动绘制，避免真实窗口和系统鼠标输入使回归用例不稳定。
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(view.bounds.width),
            pixelsHigh: Int(view.bounds.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        view.draw(view.bounds)
    }
}

private final class SizeLabelTrackingSelectionView: SelectionView {
    var drawnLabels: [(rect: NSRect, text: String?)] = []

    override func drawSizeLabel(context: CGContext, rect: NSRect, text: String? = nil) {
        drawnLabels.append((rect, text))
    }
}
