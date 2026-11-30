import AppKit
import XCTest
@testable import capcap

final class SideAnchoredToolbarPlacementTests: XCTestCase {
    private let bounds = NSRect(x: 0, y: 0, width: 1_512, height: 982)
    private let primarySize = NSSize(width: 1_128, height: 52)
    private let sideSize = NSSize(width: 52, height: 346)

    func testLeftEdgeKeepsSideToolbarBesideSelectionAndPrimaryToItsRight() throws {
        try checkEdgeSelection(NSRect(x: 0, y: 400, width: 40, height: 40),
                               in: bounds, sideOnRight: true)
    }

    func testRightEdgeKeepsSideToolbarBesideSelectionAndPrimaryToItsLeft() throws {
        try checkEdgeSelection(NSRect(x: 1_472, y: 400, width: 40, height: 40),
                               in: bounds, sideOnRight: false)
    }

    func testFourCornersKeepSideToolbarAlongsideSelection() throws {
        for leftEdge in [true, false] {
            for bottomEdge in [true, false] {
                let selection = NSRect(
                    x: leftEdge ? bounds.minX : bounds.maxX - 40,
                    y: bottomEdge ? bounds.minY : bounds.maxY - 40,
                    width: 40,
                    height: 40
                )
                try checkEdgeSelection(selection, in: bounds, sideOnRight: leftEdge)
            }
        }
    }

    func testNegativeDisplayOriginPreservesEdgeAnchoringAtEveryCorner() throws {
        let display = NSRect(x: -1_512, y: 200, width: 1_512, height: 982)
        for leftEdge in [true, false] {
            for bottomEdge in [true, false] {
                let selection = NSRect(
                    x: leftEdge ? display.minX : display.maxX - 40,
                    y: bottomEdge ? display.minY : display.maxY - 40,
                    width: 40,
                    height: 40
                )
                try checkEdgeSelection(selection, in: display, sideOnRight: leftEdge)
            }
        }
    }

    func testOrdinaryLargeSelectionKeepsTheDefaultBottomRightLayout() throws {
        let selection = NSRect(x: 200, y: 350, width: 1_000, height: 500)
        let frames = try checkedLayout(for: selection, in: bounds)

        XCTAssertEqual(frames.side.minX, selection.maxX + 8, accuracy: 0.001)
        XCTAssertEqual(frames.side.minY, selection.minY, accuracy: 0.001)
        XCTAssertEqual(frames.primary.maxX, selection.maxX, accuracy: 0.001)
        XCTAssertEqual(frames.primary.maxY, selection.minY - 8, accuracy: 0.001)
    }

    private func checkEdgeSelection(
        _ selection: NSRect,
        in display: NSRect,
        sideOnRight: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let frames = try checkedLayout(for: selection, in: display, file: file, line: line)
        if sideOnRight {
            XCTAssertEqual(frames.side.minX, selection.maxX + 8, accuracy: 0.001,
                           file: file, line: line)
            XCTAssertEqual(frames.primary.minX, frames.side.maxX + 8, accuracy: 0.001,
                           file: file, line: line)
        } else {
            XCTAssertEqual(frames.side.maxX, selection.minX - 8, accuracy: 0.001,
                           file: file, line: line)
            XCTAssertEqual(frames.primary.maxX, frames.side.minX - 8, accuracy: 0.001,
                           file: file, line: line)
        }

        // 竖栏不能只在横坐标上对齐，纵向也须与选区相邻，避免整组被搬远。
        XCTAssertLessThan(max(frames.side.minY, selection.minY),
                          min(frames.side.maxY, selection.maxY), file: file, line: line)
    }

    private func checkedLayout(
        for selection: NSRect,
        in display: NSRect,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> (primary: NSRect, side: NSRect) {
        let frames = try XCTUnwrap(EditorToolbarPlacement.pairedToolbarRects(
            referenceRect: selection,
            in: display,
            primarySize: primarySize,
            sideSize: sideSize,
            topSafeInset: 0
        ), file: file, line: line)
        let safe = display.insetBy(dx: 8, dy: 8)
        let protectedSelection = selection.insetBy(dx: -8, dy: -8)

        XCTAssertEqual(frames.primary.size, primarySize, file: file, line: line)
        XCTAssertEqual(frames.side.size, sideSize, file: file, line: line)
        XCTAssertTrue(safe.contains(frames.primary), file: file, line: line)
        XCTAssertTrue(safe.contains(frames.side), file: file, line: line)
        XCTAssertFalse(frames.primary.intersects(protectedSelection), file: file, line: line)
        XCTAssertFalse(frames.side.intersects(protectedSelection), file: file, line: line)
        XCTAssertFalse(frames.primary.intersects(frames.side), file: file, line: line)

        // 横栏只能接竖栏的顶端或底端，不能从竖栏中部伸出形成 T 型。
        let bottomJoint = abs(frames.primary.maxY + 8 - frames.side.minY) < 0.001
            || abs(frames.primary.minY - frames.side.minY) < 0.001
        let topJoint = abs(frames.primary.minY - 8 - frames.side.maxY) < 0.001
            || abs(frames.primary.maxY - frames.side.maxY) < 0.001
        XCTAssertTrue(bottomJoint || topJoint, file: file, line: line)
        return frames
    }
}
