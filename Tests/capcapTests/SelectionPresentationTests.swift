import AppKit
import XCTest
@testable import capcap

@MainActor
final class SelectionPresentationTests: XCTestCase {
    private let source = NSRect(x: 100, y: 100, width: 800, height: 600)
    private let presentation = NSRect(x: 20, y: 30, width: 400, height: 300)

    func testPresentationKeepsCaptureGeometryAndScrollCaptureUsesSource() {
        let view = makeView()
        XCTAssertEqual(view.currentSelectionRect, source)
        XCTAssertEqual(view.presentedSelectionRect, presentation)

        view.scrollCaptureActive = true
        XCTAssertEqual(view.presentedSelectionRect, source)
        view.scrollCaptureActive = false
        XCTAssertEqual(view.presentedSelectionRect, presentation)
        view.selectionPresentationRect = nil
        XCTAssertEqual(view.presentedSelectionRect, source)
    }

    func testPresentationPointsMapBackToSourceCoordinates() {
        XCTAssertEqual(SelectionView.selectionPoint(
            NSPoint(x: 220, y: 180), from: presentation, to: source
        ), NSPoint(x: 500, y: 400))
        XCTAssertEqual(SelectionView.selectionPoint(
            NSPoint(x: -20, y: 10), from: presentation, to: source
        ), NSPoint(x: 20, y: 60))
    }

    func testExternalResizeUsesTheSuppliedOriginalPresentation() {
        let view = makeView()
        let delegate = PresentationSelectionDelegate()
        view.delegate = delegate

        // 每次布局更新都可能改变显示位置，整次拖动仍使用按下时的坐标映射。
        view.selectionPresentationRect = NSRect(x: 50, y: 60, width: 450, height: 325)
        view.resizeByExternalDrag(
            handle: .topRight, originalRect: source,
            currentPoint: NSPoint(x: 470, y: 355), presentationRect: presentation
        )
        let expected = NSRect(x: 100, y: 100, width: 900, height: 650)
        XCTAssertEqual(view.currentSelectionRect, expected)
        XCTAssertEqual(delegate.changed, expected)
        view.finalizeExternalResize()
        XCTAssertEqual(delegate.completed, expected)
    }

    func testNativeResizeKeepsMouseDownMappingAcrossRelayout() throws {
        _ = NSApplication.shared
        let cursor = NSCursor.current
        defer { cursor.set() }
        let view = makeView()
        let delegate = PresentationSelectionDelegate()
        view.delegate = delegate

        view.mouseDown(with: try mouseEvent(.leftMouseDown, at: NSPoint(x: 420, y: 330)))
        view.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: NSPoint(x: 470, y: 355)))
        XCTAssertEqual(view.currentSelectionRect, NSRect(x: 100, y: 100, width: 900, height: 650))

        view.selectionPresentationRect = NSRect(x: 50, y: 60, width: 450, height: 325)
        view.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: NSPoint(x: 490, y: 365)))
        let expected = NSRect(x: 100, y: 100, width: 940, height: 670)
        XCTAssertEqual(view.currentSelectionRect, expected)
        XCTAssertEqual(delegate.changed, expected)
        view.mouseUp(with: try mouseEvent(.leftMouseUp, at: NSPoint(x: 490, y: 365)))
        XCTAssertEqual(delegate.completed, expected)
    }

    func testNativeMoveReturnsSourceDeltaInsteadOfDisplayDelta() throws {
        _ = NSApplication.shared
        let cursor = NSCursor.current
        defer { cursor.set() }
        let view = makeView()
        view.mouseDown(with: try mouseEvent(.leftMouseDown, at: NSPoint(x: 220, y: 180)))
        view.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: NSPoint(x: 250, y: 200)))
        XCTAssertEqual(view.currentSelectionRect, NSRect(x: 160, y: 140, width: 800, height: 600))

        view.selectionPresentationRect = NSRect(x: 40, y: 50, width: 400, height: 300)
        view.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: NSPoint(x: 270, y: 210)))
        XCTAssertEqual(view.currentSelectionRect, NSRect(x: 200, y: 160, width: 800, height: 600))
        view.mouseUp(with: try mouseEvent(.leftMouseUp, at: NSPoint(x: 270, y: 210)))
    }

    private func makeView() -> SelectionView {
        let view = SelectionView(frame: NSRect(x: 0, y: 0, width: 2000, height: 1600))
        view.updateSelectionRect(source)
        view.selectionPresentationRect = presentation
        view.selectionLocked = true
        return view
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }
}

private final class PresentationSelectionDelegate: SelectionViewDelegate {
    var changed: NSRect?
    var completed: NSRect?

    func selectionDidStart(reason: SelectionStartReason) {}

    func selectionDidChange(rect: NSRect, inView view: NSView) {
        changed = rect
    }

    func selectionDidComplete(rect: NSRect, inView view: NSView, isWindowSelection: Bool, windowID: CGWindowID?) {
        completed = rect
    }
}
