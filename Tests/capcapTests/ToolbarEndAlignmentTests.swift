import AppKit
import XCTest
@testable import capcap

final class ToolbarEndAlignmentTests: XCTestCase {
    private let bounds = NSRect(x: 0, y: 0, width: 1_512, height: 982)
    private let toolbarSizes = [
        (primary: NSSize(width: 944, height: 52), side: NSSize(width: 52, height: 484)),
        (primary: NSSize(width: 1_128, height: 52), side: NSSize(width: 52, height: 346))
    ]

    func testSmallBottomCornerSelectionKeepsBothToolbarsAtItsBottom() throws {
        for sizes in toolbarSizes {
            for leftEdge in [true, false] {
                let selection = NSRect(x: leftEdge ? 0 : bounds.maxX - 53,
                                       y: 0, width: 53, height: 43)
                let frames = try checkedLayout(for: selection, in: bounds,
                                               primarySize: sizes.primary, sideSize: sizes.side)
                checkHorizontalAttachment(frames, selection: selection, sideOnRight: leftEdge)
                XCTAssertEqual(frames.primary.minY, frames.side.minY, accuracy: 0.001)
                XCTAssertLessThanOrEqual(abs(frames.primary.minY - selection.minY), 8)
            }
        }
    }

    func testSmallTopCornerSelectionKeepsBothToolbarsAtItsTop() throws {
        for sizes in toolbarSizes {
            for leftEdge in [true, false] {
                let selection = NSRect(x: leftEdge ? 0 : bounds.maxX - 53,
                                       y: bounds.maxY - 43, width: 53, height: 43)
                let frames = try checkedLayout(for: selection, in: bounds,
                                               primarySize: sizes.primary, sideSize: sizes.side)
                checkHorizontalAttachment(frames, selection: selection, sideOnRight: leftEdge)
                XCTAssertEqual(frames.primary.maxY, frames.side.maxY, accuracy: 0.001)
                XCTAssertLessThanOrEqual(abs(frames.primary.maxY - selection.maxY), 8)
            }
        }
    }

    func testNearRightBottomEdgeChoosesLeftSideEvenWhenRightSideFits() throws {
        for sizes in toolbarSizes {
            let selection = NSRect(x: bounds.maxX - 200, y: 0, width: 55, height: 88)
            XCTAssertLessThan(selection.maxX + 8 + sizes.side.width, bounds.maxX - 8)
            let frames = try checkedLayout(for: selection, in: bounds,
                                           primarySize: sizes.primary, sideSize: sizes.side)

            // 复现实拍：右侧仅够竖栏时，应改选左侧同底布局，不能让横栏跳到竖栏顶端。
            checkHorizontalAttachment(frames, selection: selection, sideOnRight: false)
            XCTAssertEqual(frames.primary.minY, frames.side.minY, accuracy: 0.001)
            XCTAssertLessThanOrEqual(abs(frames.primary.minY - selection.minY), 8)
        }
    }

    func testNearRightTopEdgeChoosesLeftSideWithBothBarsAtTheTop() throws {
        for sizes in toolbarSizes {
            let selection = NSRect(x: bounds.maxX - 200, y: bounds.maxY - 88, width: 55, height: 88)
            let frames = try checkedLayout(for: selection, in: bounds,
                                           primarySize: sizes.primary, sideSize: sizes.side)

            checkHorizontalAttachment(frames, selection: selection, sideOnRight: false)
            XCTAssertEqual(frames.primary.maxY, frames.side.maxY, accuracy: 0.001)
            XCTAssertLessThanOrEqual(abs(frames.primary.maxY - selection.maxY), 8)
        }
    }

    func testOutsideAlignmentFitsWhenScreenCannotFitStackedToolbarHeights() throws {
        let display = NSRect(x: 0, y: 0, width: 1_512, height: 400)
        let primary = NSSize(width: 1_128, height: 52)
        let side = NSSize(width: 52, height: 346)
        let selection = NSRect(x: 0, y: 0, width: 53, height: 43)
        let frames = try checkedLayout(for: selection, in: display,
                                       primarySize: primary, sideSize: side)

        // 外侧同底布局只需两栏较高者的高度，不能再按上下叠放所需高度判定无解。
        XCTAssertGreaterThan(primary.height + 8 + side.height, display.height - 16)
        checkHorizontalAttachment(frames, selection: selection, sideOnRight: true)
        XCTAssertEqual(frames.primary.minY, frames.side.minY, accuracy: 0.001)
    }

    func testToolbarTowardOrdinarySelectionKeepsItsOutsideBottomConnection() throws {
        let selection = NSRect(x: 200, y: 350, width: 1_000, height: 500)
        let frames = try checkedLayout(for: selection, in: bounds,
                                       primarySize: NSSize(width: 1_128, height: 52),
                                       sideSize: NSSize(width: 52, height: 346))

        XCTAssertEqual(frames.side.minX, selection.maxX + 8, accuracy: 0.001)
        XCTAssertEqual(frames.side.minY, selection.minY, accuracy: 0.001)
        XCTAssertEqual(frames.primary.maxX + 8, frames.side.minX, accuracy: 0.001)
        XCTAssertEqual(frames.primary.maxY + 8, frames.side.minY, accuracy: 0.001)
    }

    private func checkHorizontalAttachment(
        _ frames: (primary: NSRect, side: NSRect),
        selection: NSRect,
        sideOnRight: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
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
        XCTAssertLessThan(max(frames.side.minY, selection.minY),
                          min(frames.side.maxY, selection.maxY), file: file, line: line)
    }

    private func checkedLayout(
        for selection: NSRect,
        in display: NSRect,
        primarySize: NSSize,
        sideSize: NSSize,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> (primary: NSRect, side: NSRect) {
        let frames = try XCTUnwrap(EditorToolbarPlacement.pairedToolbarRects(
            referenceRect: selection, in: display, primarySize: primarySize,
            sideSize: sideSize, topSafeInset: 0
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
        return frames
    }
}
