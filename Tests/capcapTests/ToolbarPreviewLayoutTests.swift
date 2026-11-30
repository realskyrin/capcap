import AppKit
import XCTest
@testable import capcap

@MainActor
final class ToolbarPreviewLayoutTests: XCTestCase {
    private let bounds = NSRect(x: 0, y: 0, width: 1_512, height: 982)
    private let primarySize = NSSize(width: 720, height: 52)
    private let sideSize = NSSize(width: 52, height: 300)

    func testFullScreenPreviewShrinksToLeaveRoomForOutsideToolbars() throws {
        let preview = try checkedPreview(selectionSize: bounds.size)

        XCTAssertLessThan(preview.scale, 1)
    }

    func testPreviewWithAsymmetricPaddingKeepsTheWholeOuterFrameClear() throws {
        let padding = NSEdgeInsets(top: 31, left: 24, bottom: 37, right: 17)
        let preview = try checkedPreview(selectionSize: bounds.size, padding: padding)

        XCTAssertLessThan(preview.scale, 1)
    }

    func testPreviewAndBothToolbarsRespectTopSafeInset() throws {
        _ = try checkedPreview(selectionSize: bounds.size, topSafeInset: 38)
    }

    func testDifferentAspectRatiosRemainProportionalAndNeverUpscale() throws {
        let sizes = [
            NSSize(width: 320, height: 180),
            NSSize(width: 180, height: 320),
            NSSize(width: 4_000, height: 200),
            NSSize(width: 200, height: 4_000),
            NSSize(width: 1_000, height: 1_000)
        ]
        for size in sizes {
            let preview = try checkedPreview(selectionSize: size)
            if size.width <= 320 && size.height <= 320 {
                XCTAssertEqual(preview.scale, 1, accuracy: 0.001, "已有空间的图片不应放大或缩小")
            }
        }
    }

    func testOversizedToolbarsCannotProduceAFittedPreview() {
        let oversizedPairs = [
            (NSSize(width: 1_600, height: 52), sideSize),
            (primarySize, NSSize(width: 52, height: 1_200))
        ]
        for (primary, side) in oversizedPairs {
            XCTAssertNil(EditorToolbarPlacement.fittedToolbarPreview(
                selectionSize: bounds.size,
                padding: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0),
                in: bounds,
                primarySize: primary,
                sideSize: side,
                topSafeInset: 0
            ))
        }
    }

    func testPropertyToolbarReturnsNilWhenBelowIsOffscreenAndAboveCoversSelection() {
        let anchor = NSRect(x: 300, y: 8, width: 720, height: 52)
        let selection = NSRect(x: 0, y: 64, width: bounds.width, height: 400)

        XCTAssertNil(EditorToolbarPlacement.propertyToolbarRect(
            size: NSSize(width: 400, height: 36), anchor: anchor,
            in: bounds, offset: 0, avoiding: [selection]
        ))
    }

    func testSmallBottomSelectionKeepsDefaultToolbarsWithoutMovingTheImage() throws {
        let selection = NSRect(x: 736, y: 68, width: 40, height: 40)
        let frames = try XCTUnwrap(EditorToolbarPlacement.pairedToolbarRects(
            referenceRect: selection, in: bounds,
            primarySize: NSSize(width: 1128, height: 52),
            sideSize: NSSize(width: 52, height: 346), topSafeInset: 0
        ))
        let row = try XCTUnwrap(EditorToolbarPlacement.propertyToolbarRect(
            size: NSSize(width: 357, height: 36), anchor: frames.primary,
            in: bounds, offset: 0, avoiding: [selection, frames.side]
        ))

        // 原来居中会压住这块 40×40 选区，只需水平挪开属性栏，无须进入预览回退
        XCTAssertEqual(row.maxX, selection.minX - 4, accuracy: 0.001)
        XCTAssertEqual(row.minY, frames.primary.maxY + 4, accuracy: 0.001)
        XCTAssertTrue(bounds.insetBy(dx: 8, dy: 8).contains(row))
        for obstacle in [selection, frames.side] {
            XCTAssertFalse(row.intersects(obstacle.insetBy(dx: -4, dy: -4)))
        }
    }

    func testPropertyToolbarCanMoveToEitherSideOfASmallSelection() throws {
        let anchor = NSRect(x: 100, y: 8, width: 1128, height: 52)
        let rowSize = NSSize(width: 357, height: 36)
        for x: CGFloat in [600, 670] {
            let selection = NSRect(x: x, y: 68, width: 40, height: 40)
            let row = try XCTUnwrap(EditorToolbarPlacement.propertyToolbarRect(
                size: rowSize, anchor: anchor, in: bounds, offset: 0, avoiding: [selection]
            ))
            XCTAssertFalse(row.intersects(selection.insetBy(dx: -4, dy: -4)))
            XCTAssertTrue(bounds.insetBy(dx: 8, dy: 8).contains(row))
            if x == 600 {
                XCTAssertEqual(row.minX, selection.maxX + 4, accuracy: 0.001)
            } else {
                XCTAssertEqual(row.maxX, selection.minX - 4, accuracy: 0.001)
            }
        }
    }

    func testFittedPreviewLeavesBottomSpaceForPropertyToolbars() throws {
        let preview = try checkedPreview(selectionSize: bounds.size)
        var rows: [NSRect] = []
        for offset: CGFloat in [0, 40] {
            let row = try XCTUnwrap(EditorToolbarPlacement.propertyToolbarRect(
                size: NSSize(width: 400, height: 36), anchor: preview.primary,
                in: bounds, offset: offset, avoiding: [preview.selection, preview.side] + rows
            ))
            XCTAssertTrue(bounds.insetBy(dx: 8, dy: 8).contains(row))
            XCTAssertFalse(row.intersects(preview.selection.insetBy(dx: -4, dy: -4)))
            XCTAssertFalse(row.intersects(preview.side.insetBy(dx: -4, dy: -4)))
            XCTAssertLessThanOrEqual(row.maxY, preview.primary.minY - 4)
            rows.append(row)
        }
    }

    func testPropertyToolbarChoosesTheUnobstructedVerticalDirection() throws {
        let anchor = NSRect(x: 400, y: 300, width: 200, height: 52)
        let size = NSSize(width: 300, height: 36)
        let below = NSRect(x: 0, y: 260, width: bounds.width, height: 36)
        let above = NSRect(x: 0, y: 356, width: bounds.width, height: 36)
        for blocked in [below, above] {
            let row = try XCTUnwrap(EditorToolbarPlacement.propertyToolbarRect(
                size: size, anchor: anchor, in: bounds, offset: 0, avoiding: [blocked]
            ))
            XCTAssertFalse(row.intersects(blocked.insetBy(dx: -4, dy: -4)))
            XCTAssertTrue(bounds.insetBy(dx: 8, dy: 8).contains(row))
            if blocked == below {
                XCTAssertGreaterThanOrEqual(row.minY, anchor.maxY + 4)
            } else {
                XCTAssertLessThanOrEqual(row.maxY, anchor.minY - 4)
            }
        }
    }

    func testTooltipMovesBelowButtonWhenAboveWouldCoverPreview() throws {
        let preview = NSRect(x: 200, y: 176, width: 1_000, height: 600)
        let button = NSRect(x: 600, y: 116, width: 40, height: 52)
        let tooltip = try XCTUnwrap(ToolTipWindow.placementRect(
            size: NSSize(width: 120, height: 22), anchor: button,
            in: bounds, avoiding: [preview]
        ))

        XCTAssertTrue(bounds.insetBy(dx: 6, dy: 6).contains(tooltip))
        XCTAssertFalse(tooltip.intersects(preview.insetBy(dx: -4, dy: -4)))
        XCTAssertLessThanOrEqual(tooltip.maxY, button.minY - 6)
    }

    func testTooltipIsOmittedWhenPreviewLeavesNoOutsideSpace() {
        XCTAssertNil(ToolTipWindow.placementRect(
            size: NSSize(width: 120, height: 22),
            anchor: NSRect(x: 600, y: 116, width: 40, height: 52),
            in: bounds, avoiding: [bounds]
        ))
    }

    func testScaledAnnotatedPreviewExportsOriginalPixelDimensions() throws {
        _ = NSApplication.shared
        let originalCursor = NSCursor.current
        defer { originalCursor.set() }
        let logicalSize = NSSize(width: 320, height: 180)

        for backingScale in [1, 2] {
            let pixelWidth = Int(logicalSize.width) * backingScale
            let pixelHeight = Int(logicalSize.height) * backingScale
            let image = try makeImage(pixelWidth: pixelWidth, pixelHeight: pixelHeight, logicalSize: logicalSize)
            let canvas = EditCanvasView(frame: NSRect(origin: .zero, size: logicalSize))
            canvas.loadPreviewImage(image)
            XCTAssertTrue(canvas.insertEmoji("🎯"))
            let annotation = try XCTUnwrap(canvas.selectedAnnotation as? EmojiAnnotation)

            for scale: CGFloat in [0.25, 0.5, 1] {
                canvas.setPresentationScale(scale)
                let exported = try XCTUnwrap(canvas.compositeImage(fallbackBaseImage: image))
                let pixels = try XCTUnwrap(exported.cgImagePreservingBacking())

                // 预览缩放只影响显示矩形，标注坐标和导出像素都保留原图尺度。
                XCTAssertEqual(canvas.bounds.size, logicalSize)
                XCTAssertEqual(canvas.frame.width, logicalSize.width * scale, accuracy: 0.001)
                XCTAssertEqual(canvas.frame.height, logicalSize.height * scale, accuracy: 0.001)
                XCTAssertEqual((canvas.selectedAnnotation as? EmojiAnnotation)?.rect, annotation.rect)
                XCTAssertEqual(exported.size, logicalSize)
                XCTAssertEqual(pixels.width, pixelWidth)
                XCTAssertEqual(pixels.height, pixelHeight)
            }
        }
    }

    @discardableResult
    private func checkedPreview(
        selectionSize: NSSize,
        padding: NSEdgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0),
        topSafeInset: CGFloat = 0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> (selection: NSRect, scale: CGFloat, primary: NSRect, side: NSRect) {
        let preview = try XCTUnwrap(EditorToolbarPlacement.fittedToolbarPreview(
            selectionSize: selectionSize,
            padding: padding,
            in: bounds,
            primarySize: primarySize,
            sideSize: sideSize,
            topSafeInset: topSafeInset
        ), file: file, line: line)
        let outer = NSRect(
            x: preview.selection.minX - padding.left,
            y: preview.selection.minY - padding.bottom,
            width: preview.selection.width + padding.left + padding.right,
            height: preview.selection.height + padding.top + padding.bottom
        )
        let safe = NSRect(x: bounds.minX + 8, y: bounds.minY + 8,
                          width: bounds.width - 16, height: bounds.height - 16 - topSafeInset)

        XCTAssertGreaterThan(preview.scale, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(preview.scale, 1, file: file, line: line)
        XCTAssertEqual(preview.selection.width, selectionSize.width * preview.scale,
                       accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(preview.selection.height, selectionSize.height * preview.scale,
                       accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(preview.primary.size, primarySize, file: file, line: line)
        XCTAssertEqual(preview.side.size, sideSize, file: file, line: line)
        XCTAssertTrue(safe.contains(outer), file: file, line: line)
        XCTAssertTrue(safe.contains(preview.primary), file: file, line: line)
        XCTAssertTrue(safe.contains(preview.side), file: file, line: line)
        XCTAssertFalse(preview.primary.intersects(preview.side), file: file, line: line)
        for toolbar in [preview.primary, preview.side] {
            XCTAssertFalse(toolbar.intersects(preview.selection), file: file, line: line)
            XCTAssertFalse(toolbar.intersects(outer.insetBy(dx: -8, dy: -8)),
                           "工具栏不能遮住预览、美化边框或其边缘留白", file: file, line: line)
        }

        let joinsHorizontally = abs(preview.primary.maxX + 8 - preview.side.minX) < 0.001
            || abs(preview.primary.minX - 8 - preview.side.maxX) < 0.001
        let joinsVertically = abs(preview.primary.maxY + 8 - preview.side.minY) < 0.001
            || abs(preview.primary.minY - 8 - preview.side.maxY) < 0.001
        XCTAssertTrue(joinsHorizontally && joinsVertically, file: file, line: line)
        return preview
    }

    private func makeImage(pixelWidth: Int, pixelHeight: Int, logicalSize: NSSize) throws -> NSImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: pixelWidth, height: pixelHeight,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(pixelWidth), height: CGFloat(pixelHeight)))
        return NSImage(cgImage: try XCTUnwrap(context.makeImage()), size: logicalSize)
    }
}
