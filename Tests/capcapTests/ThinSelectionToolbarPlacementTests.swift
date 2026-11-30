import AppKit
import XCTest
@testable import capcap

final class ThinSelectionToolbarPlacementTests: XCTestCase {
    private let bounds = NSRect(x: 0, y: 0, width: 1_512, height: 982)
    private let toolbarSizes = [
        (primary: NSSize(width: 944, height: 52), side: NSSize(width: 52, height: 484)),
        (primary: NSSize(width: 1_128, height: 52), side: NSSize(width: 52, height: 346))
    ]

    func testBottomStripKeepsHorizontalToolbarImmediatelyAboveSelection() throws {
        let selection = NSRect(x: 100, y: 0, width: 1_300, height: 80)
        for sizes in toolbarSizes {
            let frames = try checkedLayout(for: selection, sizes: sizes)

            // 横栏应贴长条上边，不能因为竖栏较长而被挂到它的远端。
            XCTAssertEqual(frames.primary.minY, selection.maxY + 8, accuracy: 0.001)
            XCTAssertEqual(frames.side.minY, frames.primary.minY, accuracy: 0.001)
            checkSideAttachment(frames, selection: selection)
        }
    }

    func testTopStripKeepsHorizontalToolbarImmediatelyBelowSelection() throws {
        let selection = NSRect(x: 100, y: bounds.maxY - 80, width: 1_300, height: 80)
        for sizes in toolbarSizes {
            let frames = try checkedLayout(for: selection, sizes: sizes)

            XCTAssertEqual(frames.primary.maxY, selection.minY - 8, accuracy: 0.001)
            XCTAssertEqual(frames.side.maxY, frames.primary.maxY, accuracy: 0.001)
            checkSideAttachment(frames, selection: selection)
        }
    }

    func testFullWidthSelectionUsesAvailableOutsideSpaceWithoutPreviewFallback() throws {
        let sizes = (primary: NSSize(width: 1_128, height: 52), side: NSSize(width: 52, height: 346))
        for atBottom in [true, false] {
            let selection = NSRect(x: 0, y: atBottom ? 0 : bounds.maxY - 600,
                                   width: bounds.width, height: 600)
            let frames = try checkedLayout(for: selection, sizes: sizes)

            // 外侧只有 366 点高度，足够同端并排；不能因旧外接布局需要 406 点而缩图。
            if atBottom {
                XCTAssertEqual(frames.primary.minY, selection.maxY + 8, accuracy: 0.001)
                XCTAssertEqual(frames.side.minY, frames.primary.minY, accuracy: 0.001)
            } else {
                XCTAssertEqual(frames.primary.maxY, selection.minY - 8, accuracy: 0.001)
                XCTAssertEqual(frames.side.maxY, frames.primary.maxY, accuracy: 0.001)
            }
        }
    }

    func testNarrowScreenConstrainsToolbarViewportsAndKeepsBothVisible() throws {
        let display = NSRect(x: 0, y: 0, width: 1_180, height: 820)
        let original = (primary: NSSize(width: 1_128, height: 52), side: NSSize(width: 52, height: 346))
        let sizes = EditorToolbarPlacement.constrainedToolbarSizes(
            primarySize: original.primary, sideSize: original.side, in: display, topSafeInset: 0
        )

        // 只缩短可滚动视口，不能因默认工具栏总宽超屏就把两个入口一起隐藏。
        XCTAssertGreaterThan(sizes.primary.width, 0)
        XCTAssertLessThan(sizes.primary.width, original.primary.width)
        XCTAssertEqual(sizes.primary.height, original.primary.height)
        XCTAssertGreaterThan(sizes.side.height, 0)
        XCTAssertLessThanOrEqual(sizes.side.height, original.side.height)
        XCTAssertEqual(sizes.side.width, original.side.width)
        _ = try checkedLayout(for: NSRect(x: 100, y: 300, width: 53, height: 43),
                              in: display, sizes: sizes)
    }

    func testConstrainedToolbarsRespectNegativeDisplayOriginAndTopSafeInset() throws {
        let display = NSRect(x: -1_180, y: 200, width: 1_180, height: 820)
        let sizes = EditorToolbarPlacement.constrainedToolbarSizes(
            primarySize: NSSize(width: 1_128, height: 52),
            sideSize: NSSize(width: 52, height: 346),
            in: display, topSafeInset: 38
        )

        XCTAssertLessThanOrEqual(sizes.side.height, display.height - 16 - 38)
        _ = try checkedLayout(for: NSRect(x: -1_080, y: 500, width: 53, height: 43),
                              in: display, sizes: sizes, topSafeInset: 38)
    }

    func testOnePointDragKeepsThePreviousEndInsteadOfJumpingTheSidebar() throws {
        let sizes = (primary: NSSize(width: 1_128, height: 52), side: NSSize(width: 52, height: 346))
        let initialSelection = NSRect(x: 0, y: 628, width: 53, height: 43)
        let initial = try checkedLayout(for: initialSelection, sizes: sizes)
        let moved = try checkedLayout(for: initialSelection.offsetBy(dx: 0, dy: 1),
                                      sizes: sizes, previousFrames: initial, preservesPreviousConnection: true)
        let returned = try checkedLayout(for: initialSelection, sizes: sizes, previousFrames: moved,
                                         preservesPreviousConnection: true)

        // 该临界点以前会让竖栏跳 302 点，来回移动一像素不能反复切换整根竖栏。
        for frames in [moved, returned] {
            XCTAssertLessThanOrEqual(abs(frames.side.minY - initial.side.minY), 8)
            XCTAssertLessThanOrEqual(abs(frames.primary.minY - initial.primary.minY), 8)
        }
    }

    func testContinuousDragKeepsItsEndUntilMouseUpAllowsNearestLayout() throws {
        let sizes = (primary: NSSize(width: 1_128, height: 52), side: NSSize(width: 52, height: 346))
        let initialSelection = NSRect(x: 0, y: 628, width: 53, height: 43)
        let initial = try checkedLayout(for: initialSelection, sizes: sizes)
        var previous = initial

        // 不能只是把突跳推迟若干像素；整个拖动过程中都应保持仍然合法的原有连接方向。
        for y in 629...705 {
            let selection = NSRect(x: 0, y: CGFloat(y), width: 53, height: 43)
            let frames = try checkedLayout(for: selection, sizes: sizes, previousFrames: previous,
                                           preservesPreviousConnection: true)
            XCTAssertEqual(frames.primary.minY, frames.side.minY, accuracy: 0.001)
            XCTAssertLessThanOrEqual(abs(frames.side.minY - previous.side.minY), 8)
            previous = frames
        }

        let finalSelection = NSRect(x: 0, y: 705, width: 53, height: 43)
        let finished = try checkedLayout(for: finalSelection, sizes: sizes, previousFrames: previous,
                                         preservesPreviousConnection: false)
        XCTAssertEqual(finished.primary.maxY, finalSelection.maxY, accuracy: 0.001)
        XCTAssertEqual(finished.side.maxY, finished.primary.maxY, accuracy: 0.001)
    }

    func testSingleHorizontalAndVerticalToolbarStayOutsideSmallSelection() throws {
        let selection = NSRect(x: 500, y: 400, width: 53, height: 43)
        for size in [NSSize(width: 1_128, height: 52), NSSize(width: 52, height: 346)] {
            let frame = try XCTUnwrap(EditorToolbarPlacement.singleToolbarRect(
                referenceRect: selection, in: bounds, size: size, topSafeInset: 38
            ))
            let safe = NSRect(x: 8, y: 8, width: bounds.width - 16, height: bounds.height - 16 - 38)
            XCTAssertEqual(frame.size, size)
            XCTAssertTrue(safe.contains(frame))
            XCTAssertFalse(frame.intersects(selection.insetBy(dx: -8, dy: -8)))
        }
    }

    func testSingleToolbarUsesOutsidePreviewWhenSelectionFillsScreen() throws {
        let pairs = [
            (primary: NSSize(width: 1_128, height: 52), side: NSSize.zero),
            (primary: NSSize.zero, side: NSSize(width: 52, height: 346))
        ]
        for sizes in pairs {
            let presentSize = sizes.primary == .zero ? sizes.side : sizes.primary
            XCTAssertNil(EditorToolbarPlacement.singleToolbarRect(
                referenceRect: bounds, in: bounds, size: presentSize, topSafeInset: 0
            ))
            let preview = try XCTUnwrap(EditorToolbarPlacement.fittedToolbarPreview(
                selectionSize: bounds.size,
                padding: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0),
                in: bounds, primarySize: sizes.primary, sideSize: sizes.side, topSafeInset: 0
            ))
            let frame = sizes.primary == .zero ? preview.side : preview.primary
            let absent = sizes.primary == .zero ? preview.primary : preview.side

            XCTAssertGreaterThan(preview.scale, 0)
            XCTAssertLessThan(preview.scale, 1)
            XCTAssertEqual(frame.size, presentSize)
            XCTAssertEqual(absent.size, .zero)
            XCTAssertTrue(bounds.insetBy(dx: 8, dy: 8).contains(frame))
            XCTAssertTrue(bounds.insetBy(dx: 8, dy: 8).contains(preview.selection))
            XCTAssertFalse(frame.intersects(preview.selection.insetBy(dx: -8, dy: -8)))
        }
    }

    func testAbsentToolbarDoesNotReserveItsBandInTheFittedPreview() throws {
        let pairs = (
            primary: NSSize(width: 1_128, height: 52),
            side: NSSize(width: 52, height: 346)
        )
        for onlyPrimary in [true, false] {
            let imageSize = onlyPrimary ? NSSize(width: 4_000, height: 200) : NSSize(width: 200, height: 4_000)
            let padding = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
            let both = try XCTUnwrap(EditorToolbarPlacement.fittedToolbarPreview(
                selectionSize: imageSize, padding: padding, in: bounds,
                primarySize: pairs.primary, sideSize: pairs.side, topSafeInset: 0
            ))
            let single = try XCTUnwrap(EditorToolbarPlacement.fittedToolbarPreview(
                selectionSize: imageSize, padding: padding, in: bounds,
                primarySize: onlyPrimary ? pairs.primary : .zero,
                sideSize: onlyPrimary ? .zero : pairs.side, topSafeInset: 0
            ))

            XCTAssertGreaterThan(single.scale, both.scale,
                                 "不存在的工具栏不能继续占用图片可显示的宽度或高度")
        }
    }

    func testOrdinaryLargeSelectionKeepsTheExistingBottomRightConnection() throws {
        let selection = NSRect(x: 200, y: 350, width: 1_000, height: 500)
        for sizes in toolbarSizes {
            let frames = try checkedLayout(for: selection, sizes: sizes)

            XCTAssertEqual(frames.side.minX, selection.maxX + 8, accuracy: 0.001)
            XCTAssertEqual(frames.side.minY, selection.minY, accuracy: 0.001)
            XCTAssertEqual(frames.primary.maxX, selection.maxX, accuracy: 0.001)
            XCTAssertEqual(frames.primary.maxY, selection.minY - 8, accuracy: 0.001)
        }
    }

    func testPreviouslyAcceptedSmallCornersKeepTheirSameEndAlignment() throws {
        for sizes in toolbarSizes {
            for leftEdge in [true, false] {
                for bottomEdge in [true, false] {
                    let selection = NSRect(
                        x: leftEdge ? 0 : bounds.maxX - 53,
                        y: bottomEdge ? 0 : bounds.maxY - 43,
                        width: 53,
                        height: 43
                    )
                    let frames = try checkedLayout(for: selection, sizes: sizes)
                    checkSideAttachment(frames, selection: selection)
                    if leftEdge {
                        XCTAssertEqual(frames.primary.minX, frames.side.maxX + 8, accuracy: 0.001)
                    } else {
                        XCTAssertEqual(frames.primary.maxX, frames.side.minX - 8, accuracy: 0.001)
                    }
                    if bottomEdge {
                        XCTAssertEqual(frames.primary.minY, frames.side.minY, accuracy: 0.001)
                        XCTAssertLessThanOrEqual(abs(frames.primary.minY - selection.minY), 8)
                    } else {
                        XCTAssertEqual(frames.primary.maxY, frames.side.maxY, accuracy: 0.001)
                        XCTAssertLessThanOrEqual(abs(frames.primary.maxY - selection.maxY), 8)
                    }
                }
            }
        }
    }

    func testPreviouslyAcceptedNearRightBottomSelectionKeepsLeftSameBottomLayout() throws {
        let selection = NSRect(x: bounds.maxX - 200, y: 0, width: 55, height: 88)
        for sizes in toolbarSizes {
            let frames = try checkedLayout(for: selection, sizes: sizes)

            XCTAssertEqual(frames.side.maxX, selection.minX - 8, accuracy: 0.001)
            XCTAssertEqual(frames.primary.maxX, frames.side.minX - 8, accuracy: 0.001)
            XCTAssertEqual(frames.primary.minY, frames.side.minY, accuracy: 0.001)
            XCTAssertLessThanOrEqual(abs(frames.primary.minY - selection.minY), 8)
        }
    }

    func testPreviouslyAcceptedNearRightTopSelectionKeepsLeftSameTopLayout() throws {
        let selection = NSRect(x: bounds.maxX - 200, y: bounds.maxY - 88, width: 55, height: 88)
        for sizes in toolbarSizes {
            let frames = try checkedLayout(for: selection, sizes: sizes)

            XCTAssertEqual(frames.side.maxX, selection.minX - 8, accuracy: 0.001)
            XCTAssertEqual(frames.primary.maxX, frames.side.minX - 8, accuracy: 0.001)
            XCTAssertEqual(frames.primary.maxY, frames.side.maxY, accuracy: 0.001)
            XCTAssertLessThanOrEqual(abs(frames.primary.maxY - selection.maxY), 8)
        }
    }

    private func checkedLayout(
        for selection: NSRect,
        in display: NSRect? = nil,
        sizes: (primary: NSSize, side: NSSize),
        topSafeInset: CGFloat = 0,
        previousFrames: (primary: NSRect, side: NSRect)? = nil,
        preservesPreviousConnection: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> (primary: NSRect, side: NSRect) {
        let display = display ?? bounds
        let frames = try XCTUnwrap(EditorToolbarPlacement.pairedToolbarRects(
            referenceRect: selection,
            in: display,
            primarySize: sizes.primary,
            sideSize: sizes.side,
            topSafeInset: topSafeInset,
            previousFrames: previousFrames,
            preservesPreviousConnection: preservesPreviousConnection
        ), file: file, line: line)
        let safe = NSRect(x: display.minX + 8, y: display.minY + 8,
                          width: display.width - 16, height: display.height - 16 - max(0, topSafeInset))
        let protectedSelection = selection.insetBy(dx: -8, dy: -8)

        XCTAssertEqual(frames.primary.size, sizes.primary, file: file, line: line)
        XCTAssertEqual(frames.side.size, sizes.side, file: file, line: line)
        XCTAssertTrue(safe.contains(frames.primary), file: file, line: line)
        XCTAssertTrue(safe.contains(frames.side), file: file, line: line)
        XCTAssertFalse(frames.primary.intersects(protectedSelection), file: file, line: line)
        XCTAssertFalse(frames.side.intersects(protectedSelection), file: file, line: line)
        XCTAssertFalse(frames.primary.intersects(frames.side), file: file, line: line)
        return frames
    }

    private func checkSideAttachment(
        _ frames: (primary: NSRect, side: NSRect),
        selection: NSRect,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let onRight = abs(frames.side.minX - selection.maxX - 8) < 0.001
        let onLeft = abs(frames.side.maxX - selection.minX + 8) < 0.001
        XCTAssertTrue(onRight || onLeft, "竖栏仍须贴着选区的某一侧", file: file, line: line)
        let joinsRight = abs(frames.primary.maxX + 8 - frames.side.minX) < 0.001
        let joinsLeft = abs(frames.primary.minX - 8 - frames.side.maxX) < 0.001
        XCTAssertTrue(joinsRight || joinsLeft, "横栏须接在竖栏的端部", file: file, line: line)
    }
}
