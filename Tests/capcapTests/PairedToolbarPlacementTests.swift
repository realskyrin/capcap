import AppKit
import XCTest
@testable import capcap

final class PairedToolbarPlacementTests: XCTestCase {
    private let bounds = NSRect(x: 0, y: 0, width: 1_512, height: 982)
    private let primarySize = NSSize(width: 720, height: 52)
    private let sideSize = NSSize(width: 52, height: 300)

    func testDefaultLayoutKeepsTheBottomRightSelectionCorner() throws {
        let selection = NSRect(x: 200, y: 350, width: 900, height: 500)
        let frames = try checkedLayout(for: selection)

        XCTAssertEqual(frames.primary.maxX, selection.maxX, accuracy: 0.001)
        XCTAssertEqual(frames.primary.maxY, selection.minY - 8, accuracy: 0.001)
        XCTAssertEqual(frames.side.minX, selection.maxX + 8, accuracy: 0.001)
        XCTAssertEqual(frames.side.minY, selection.minY, accuracy: 0.001)
    }

    func testNarrowSelectionNearLeftEdgeDoesNotTurnIntoAT() throws {
        let selection = NSRect(x: 100, y: 400, width: 40, height: 40)
        let frames = try checkedLayout(for: selection)

        // 竖栏留在选区右侧，过长的横栏接到竖栏右侧，不把竖栏推到另一角。
        XCTAssertEqual(frames.side.minX, selection.maxX + 8, accuracy: 0.001)
        XCTAssertEqual(frames.primary.minX, frames.side.maxX + 8, accuracy: 0.001)
        XCTAssertEqual(frames.primary.minY, frames.side.minY, accuracy: 0.001)
        XCTAssertEqual(frames.side.minY, selection.minY, accuracy: 0.001)
    }

    func testSmallSelectionsAtEveryScreenEdgeKeepACompleteVisibleL() throws {
        let selectionSize = NSSize(width: 40, height: 40)
        let xs = [bounds.minX, bounds.midX - 20, bounds.maxX - 40]
        let ys = [bounds.minY, bounds.midY - 20, bounds.maxY - 40]

        // 包含四角、四边及中心，横栏和侧栏都明显长于选区对应边。
        for x in xs {
            for y in ys {
                try checkedLayout(for: NSRect(origin: NSPoint(x: x, y: y), size: selectionSize))
            }
        }
    }

    func testFullScreenAndNarrowOuterBandsCannotContainAnOutsideL() {
        let selections = [
            NSRect(x: 8, y: 8, width: 1_496, height: 966),
            bounds.insetBy(dx: 40, dy: 40),
            bounds
        ]
        for selection in selections {
            XCTAssertNil(EditorToolbarPlacement.pairedToolbarRects(
                referenceRect: selection, in: bounds,
                primarySize: primarySize, sideSize: sideSize, topSafeInset: 0
            ), "外侧留白不足时不能把工具栏塞进选区")
        }
    }

    func testNegativeDisplayOriginUsesTheSelectedDisplayBounds() throws {
        let display = NSRect(x: -1_440, y: 200, width: 1_440, height: 900)
        let selections = [
            NSRect(x: -1_200, y: 350, width: 120, height: 80),
            NSRect(x: -1_440, y: 200, width: 40, height: 40),
            NSRect(x: -40, y: 1_060, width: 40, height: 40)
        ]
        for selection in selections {
            try checkedLayout(for: selection, in: display)
        }
    }

    func testTopSafeInsetAppliesToBothBars() throws {
        let selection = NSRect(x: 200, y: bounds.maxY - 60, width: 900, height: 60)
        let frames = try checkedLayout(for: selection, topSafeInset: 38)

        XCTAssertLessThanOrEqual(max(frames.primary.maxY, frames.side.maxY), bounds.maxY - 38 - 8)
    }

    func testPairMovesAsAWholeWithoutCoveringSelectionWhenNoCornerFitsDirectly() throws {
        let display = NSRect(x: 0, y: 0, width: 1_000, height: 600)
        let selection = NSRect(x: 480, y: 280, width: 40, height: 40)
        let frames = try checkedLayout(for: selection, in: display)

        // 两侧各自都放不下横栏，必须移动共同拐角，而非把侧栏留在选区旁。
        XCTAssertGreaterThan(abs(frames.primary.maxX - selection.maxX), 0.001)
        XCTAssertGreaterThan(abs(frames.primary.minX - selection.minX), 0.001)
    }

    func testHorizontalSelectionAllowsTheWholeLAboveOrBelowIt() throws {
        let display = NSRect(x: 0, y: 0, width: 1_000, height: 900)
        let selection = NSRect(x: 8, y: 420, width: 984, height: 40)
        let frames = try checkedLayout(for: selection, in: display)
        let group = frames.primary.union(frames.side)

        // 选区贯穿可用宽度，两栏必须一同利用上方或下方的完整空白。
        XCTAssertTrue(group.maxY <= selection.minY - 8 || group.minY >= selection.maxY + 8)
    }

    func testVerticalSelectionAllowsTheWholeLAlongsideIt() throws {
        let display = NSRect(x: 0, y: 0, width: 1_000, height: 900)
        let selection = NSRect(x: 100, y: 8, width: 40, height: 884)
        let frames = try checkedLayout(for: selection, in: display)
        let group = frames.primary.union(frames.side)

        // 选区贯穿可用高度，两栏必须一同移入左右空白，不能错误返回无解。
        XCTAssertTrue(group.maxX <= selection.minX - 8 || group.minX >= selection.maxX + 8)
    }

    func testOversizedCustomToolbarsReturnNil() {
        XCTAssertNil(EditorToolbarPlacement.pairedToolbarRects(
            referenceRect: NSRect(x: 100, y: 100, width: 40, height: 40),
            in: NSRect(x: 0, y: 0, width: 600, height: 400),
            primarySize: NSSize(width: 900, height: 52),
            sideSize: NSSize(width: 52, height: 500),
            topSafeInset: 0
        ))
    }

    @discardableResult
    private func checkedLayout(
        for selection: NSRect,
        in display: NSRect? = nil,
        topSafeInset: CGFloat = 0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> (primary: NSRect, side: NSRect) {
        let display = display ?? bounds
        let frames = try XCTUnwrap(EditorToolbarPlacement.pairedToolbarRects(
            referenceRect: selection,
            in: display,
            primarySize: primarySize,
            sideSize: sideSize,
            topSafeInset: topSafeInset
        ), "存在选区外空间时应能放置完整 L 型工具栏", file: file, line: line)

        XCTAssertEqual(frames.primary.size, primarySize, file: file, line: line)
        XCTAssertEqual(frames.side.size, sideSize, file: file, line: line)
        XCTAssertFalse(frames.primary.intersects(frames.side), file: file, line: line)

        // 选区及周围 8 点留白是硬边界，任何保持 L 型但侵入此区域的布局都不合格。
        let protectedSelection = selection.insetBy(dx: -8, dy: -8)
        XCTAssertFalse(frames.primary.intersects(protectedSelection),
                       "横向工具栏不能覆盖截图选区或其边缘留白", file: file, line: line)
        XCTAssertFalse(frames.side.intersects(protectedSelection),
                       "纵向工具栏不能覆盖截图选区或其边缘留白", file: file, line: line)

        // 只检查不相交会漏掉 T 型；两栏必须同时在水平和垂直方向以端点相接。
        let joinsHorizontally = abs(frames.primary.maxX + 8 - frames.side.minX) < 0.001
            || abs(frames.primary.minX - 8 - frames.side.maxX) < 0.001
        let joinsVertically = abs(frames.primary.maxY + 8 - frames.side.minY) < 0.001
            || abs(frames.primary.minY - 8 - frames.side.maxY) < 0.001
            || abs(frames.primary.minY - frames.side.minY) < 0.001
            || abs(frames.primary.maxY - frames.side.maxY) < 0.001
        XCTAssertTrue(joinsHorizontally && joinsVertically, "两栏必须保持完整 L 型",
                      file: file, line: line)

        let safe = NSRect(
            x: display.minX + 8,
            y: display.minY + 8,
            width: display.width - 16,
            height: display.height - 16 - max(0, topSafeInset)
        )
        XCTAssertTrue(safe.contains(frames.primary), file: file, line: line)
        XCTAssertTrue(safe.contains(frames.side), file: file, line: line)
        return frames
    }
}
