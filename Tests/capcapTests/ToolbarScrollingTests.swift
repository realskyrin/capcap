import AppKit
import XCTest
@testable import capcap

@MainActor
final class ToolbarScrollingTests: XCTestCase {
    private let items: [ToolbarItemID] = [
        .rectangle, .ellipse, .line, .arrow, .pen, .marker, .mosaic, .text, .save, .confirm
    ]

    func testNarrowToolbarKeepsEveryFullSizeButtonReachable() throws {
        let (toolbar, scroll, document) = try makeToolbar(.horizontal, size: NSSize(width: 180, height: 52))
        XCTAssertEqual(document.subviews.count, items.count)
        for button in document.subviews {
            XCTAssertEqual(button.frame.size, NSSize(width: 40, height: 40))
        }

        let lastFrame = try XCTUnwrap(toolbar.frame(for: .confirm))
        XCTAssertTrue(toolbar.bounds.contains(lastFrame))
        XCTAssertGreaterThan(scroll.contentView.bounds.minX, 0)
        XCTAssertTrue(toolbar.bounds.contains(try XCTUnwrap(toolbar.frame(for: .rectangle))))
        XCTAssertLessThanOrEqual(scroll.contentView.bounds.minX, ToolbarView.endPadding)

        var action: ToolbarItemID?
        toolbar.onItemTriggered = { action = $0 }
        let lastButton = try XCTUnwrap(document.subviews.last as? ToolButton)
        lastButton.performClick(nil)
        XCTAssertEqual(action, .confirm)
    }

    func testOrdinaryVerticalMouseWheelScrollsHorizontalToolbar() throws {
        let (_, scroll, _) = try makeToolbar(.horizontal, size: NSSize(width: 180, height: 52))
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line,
            wheelCount: 1, wheel1: -4, wheel2: 0, wheel3: 0
        ))
        scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
        XCTAssertGreaterThan(scroll.contentView.bounds.minX, 0)
        XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 0.001)
    }

    func testHorizontalResizePreservesAndClampsScrollOffset() throws {
        let (toolbar, scroll, _) = try makeToolbar(.horizontal, size: NSSize(width: 180, height: 52))
        scroll.contentView.scroll(to: NSPoint(x: 100, y: 0))
        toolbar.setFrameSize(NSSize(width: 140, height: 52))
        XCTAssertEqual(scroll.contentView.bounds.minX, 100, accuracy: 0.001)
        toolbar.setFrameSize(toolbar.preferredSize)
        XCTAssertEqual(scroll.contentView.bounds.minX, 0, accuracy: 0.001)
    }

    func testVerticalToolbarStartsAtTopAndPreservesDistanceFromTopOnResize() throws {
        let (toolbar, scroll, document) = try makeToolbar(.vertical, size: NSSize(width: 52, height: 180))
        XCTAssertEqual(scroll.contentView.bounds.maxY, document.bounds.maxY, accuracy: 0.001)
        let original = scroll.contentView.bounds
        scroll.contentView.scroll(to: NSPoint(x: 0, y: original.minY - 80))
        toolbar.setFrameSize(NSSize(width: 52, height: 140))
        XCTAssertEqual(document.bounds.maxY - scroll.contentView.bounds.maxY, 80, accuracy: 0.001)

        let lastFrame = try XCTUnwrap(toolbar.frame(for: .confirm))
        XCTAssertTrue(toolbar.bounds.contains(lastFrame))
        toolbar.setFrameSize(toolbar.preferredSize)
        XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 0.001)
    }

    private func makeToolbar(
        _ orientation: ToolbarView.Orientation, size: NSSize
    ) throws -> (ToolbarView, NSScrollView, NSView) {
        _ = NSApplication.shared
        let toolbar = ToolbarView(items: items, orientation: orientation)
        toolbar.setFrameSize(size)
        let scroll = try XCTUnwrap(toolbar.subviews.compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(scroll.documentView)
        return (toolbar, scroll, document)
    }
}
