import AppKit
import XCTest
@testable import capcap

final class TransientContentBoundsTests: XCTestCase {
    func testMapsOffCenterBodyToGlobalWindowCoordinatesWithoutFlippingY() throws {
        // 直接构造从顶部开始的像素行，避免用同一绘图坐标系掩盖上下颠倒。
        let body = CGRect(x: 52, y: 34, width: 120, height: 110)
        let image = try makeImage(width: 400, height: 300) { x, y in
            body.contains(CGPoint(x: x, y: y)) ? 255 : 0
        }
        let frame = CGRect(x: -800, y: 200, width: 800, height: 600)

        XCTAssertEqual(singleFrame(in: image, windowFrame: frame),
                       CGRect(x: -696, y: 268, width: 240, height: 220))
    }

    func testIgnoresSoftShadowAroundDenseRoundedCard() throws {
        let body = CGRect(x: 50, y: 40, width: 120, height: 110)
        let shadow = body.insetBy(dx: -20, dy: -20)
        let image = try makeImage(width: 400, height: 300) { x, y in
            let point = CGPoint(x: x, y: y)
            if body.contains(point) {
                // 四角少量透明像素模拟圆角，其余主体仍保持足够密度。
                if (x < 60 || x >= 160) && (y < 50 || y >= 140) { return 0 }
                return 200
            }
            return shadow.contains(point) ? 80 : 0
        }

        XCTAssertEqual(singleFrame(
            in: image, windowFrame: CGRect(x: 0, y: 0, width: 400, height: 300)
        ), body)
    }

    func testRejectsInvisibleFullScreenAndSparseContent() throws {
        let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        let invisible = try makeImage(width: 400, height: 300) { _, _ in 0 }
        let opaque = try makeImage(width: 400, height: 300) { _, _ in 255 }
        let sparse = try makeImage(width: 400, height: 300) { x, y in
            x >= 50 && x < 250 && y >= 50 && y < 180 && x % 10 == 0 ? 255 : 0
        }
        let tooSmall = try makeImage(width: 400, height: 300) { x, y in
            x >= 50 && x < 90 && y >= 50 && y < 90 ? 255 : 0
        }
        XCTAssertEqual(singleFrame(in: tooSmall, windowFrame: frame), CGRect(x: 50, y: 50, width: 40, height: 40))
        for image in [invisible, opaque, sparse] {
            XCTAssertNil(singleFrame(in: image, windowFrame: frame))
        }
    }

    func testRejectsContentWithoutAlphaAndInvalidWindowBounds() throws {
        let opaque = try makeImage(width: 400, height: 300, hasAlpha: false) { _, _ in 255 }
        XCTAssertNil(singleFrame(
            in: opaque, windowFrame: CGRect(x: 0, y: 0, width: 400, height: 300)
        ))
        let image = try makeImage(width: 400, height: 300) { x, y in
            x >= 50 && x < 250 && y >= 50 && y < 180 ? 255 : 0
        }
        for frame in [CGRect.zero, CGRect(x: CGFloat.nan, y: 0, width: 400, height: 300)] {
            XCTAssertNil(singleFrame(in: image, windowFrame: frame))
        }
    }

    private func singleFrame(in image: NSImage, windowFrame: CGRect) -> CGRect? {
        PopupSilhouette.components(in: image, windowFrame: windowFrame, allowFullFrame: false).first?.frame
    }

    func testMenuBarBackdropKeepsEvenOnePixelAtTheLowerEdge() throws {
        let screen = ScreenSnapshotTarget(displayID: 2, bounds: CGRect(x: -50, y: -10, width: 50, height: 40),
                                          scale: 2, menuBarHeight: 10.25)
        let backdrop = try makeImage(width: 100, height: 80) { x, y in x == 50 && y < 20 ? 255 : 0 }
        XCTAssertTrue(WindowDetector.containsOnlyMenuBarPixels(backdrop, on: screen))
        // 第 20 行跨越菜单栏底边，不能在换算 Retina 坐标时舍掉。
        let popup = try makeImage(width: 100, height: 80) { x, y in
            if x == 50 && y < 20 { return 255 }
            return x == 50 && y == 20 ? 1 : 0
        }
        XCTAssertFalse(WindowDetector.containsOnlyMenuBarPixels(popup, on: screen))
        let empty = try makeImage(width: 100, height: 80) { _, _ in 0 }
        XCTAssertFalse(WindowDetector.containsOnlyMenuBarPixels(empty, on: screen))
        let opaque = try makeImage(width: 100, height: 80, hasAlpha: false) { _, _ in 255 }
        XCTAssertFalse(WindowDetector.containsOnlyMenuBarPixels(opaque, on: screen))
    }

    func testTwoSmallTranslucentCardsOnADimBackdropHaveSeparateHitMasks() throws {
        let frame = CGRect(x: -20, y: 30, width: 100, height: 80)
        let image = try makeImage(width: 100, height: 80) { x, y in
            if x >= 8 && x < 34 && y >= 14 && y < 30 && (x >= 11 || y >= 17) { return 70 }
            if x >= 50 && x < 84 && y >= 34 && y < 56 { return 190 }
            return 16
        }
        let cards = PopupSilhouette.components(in: image, windowFrame: frame, allowFullFrame: false)
        XCTAssertEqual(cards.count, 2)
        let first = try XCTUnwrap(cards.first)
        XCTAssertEqual(first.frame, CGRect(x: -12, y: 44, width: 26, height: 16))
        XCTAssertFalse(first.contains(CGPoint(x: -12, y: 44)))
        XCTAssertTrue(first.contains(CGPoint(x: -2, y: 50)))
        XCTAssertFalse(cards.contains { $0.contains(CGPoint(x: 20, y: 60)) })
    }

    func testRealContourSurvivesExportAndAnUnknownStandaloneLayerCanBeSelected() throws {
        let source = try makeImage(width: 40, height: 30) { x, y in
            (4..<34).contains(x) && (3..<26).contains(y) && (x >= 8 || y >= 8) ? 255 : 0
        }
        let screen = ScreenSnapshotTarget(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 400, height: 300), scale: 1)
        let entry = WindowDetector.Entry(pid: 7, id: 10, layer: 2006,
                                         frame: CGRect(x: 110, y: 20, width: 40, height: 30), alpha: 1, name: "Card")
        let target = try XCTUnwrap(WindowDetector.targets(for: entry, surfaces: [], displays: [screen], loadImage: { _ in source }).first)
        let silhouette = try XCTUnwrap(target.silhouette)
        let desktop = try makeImage(width: 30, height: 23) { _, _ in 255 }
        let output = try XCTUnwrap(silhouette.applying(to: desktop, captureRect: target.frame)?.cgImagePreservingBacking())
        let alpha = try XCTUnwrap(WindowEffects.alphaBytes(from: output, width: output.width, height: output.height))
        XCTAssertEqual(alpha[0], 0)
        XCTAssertEqual(alpha[output.width - 1], 255)
        XCTAssertEqual(alpha[(output.height - 1) * output.width], 255)
    }

    func testFrozenCardWaitsOnlyForOverlappingFrontShellBeforePixelValidation() throws {
        let source = try makeImage(width: 40, height: 30) { x, y in
            (4..<34).contains(x) && (3..<26).contains(y) ? 255 : 0
        }
        let screen = ScreenSnapshotTarget(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 400, height: 300), scale: 1)
        let shell = WindowDetector.Entry(pid: 1, id: 1, layer: 2007, frame: screen.bounds, alpha: 1, name: "Shell")
        let card = WindowDetector.Entry(pid: 2, id: 2, layer: 2006, frame: CGRect(x: 110, y: 20, width: 40, height: 30),
                                        alpha: 1, name: "Card")
        let other = WindowDetector.Entry(pid: 3, id: 3, layer: 0, frame: screen.bounds, alpha: 1, name: "Editor")
        let away = WindowDetector.Entry(pid: 4, id: 4, layer: 2007, frame: card.frame.offsetBy(dx: 100, dy: 0),
                                        alpha: 1, name: "Panel")
        let inventory = WindowDetector.Inventory(entries: [shell, away, card, other], displays: [screen],
                                                 pointer: CGPoint(x: 120, y: 30))
        let target = try XCTUnwrap(WindowDetector.targets(for: card, surfaces: [], displays: [screen], loadImage: { _ in source }).first)
        XCTAssertNotNil(target.silhouette)
        let detector = WindowDetector()
        detector.beginProgressiveSnapshot(in: inventory, pending: inventory.entries, confirmed: [])
        detector.stage([card], with: [target], in: inventory)
        XCTAssertNil(detector.popupValidationOrder(for: [card.id], loading: [shell.id, away.id, other.id]))
        detector.stage([shell], with: [], in: inventory)
        detector.resolve([shell])
        let order = try XCTUnwrap(detector.popupValidationOrder(for: [card.id], loading: [away.id, other.id]))
        XCTAssertEqual(order.map(\.windowID), [away.id, card.id, other.id])
        XCTAssertNil(detector.windowAt(cgPoint: inventory.pointer))
        detector.resolve([card])
        XCTAssertEqual(detector.windowAt(cgPoint: inventory.pointer)?.frame, target.frame)
    }

    func testFrozenCropJoinsBothDisplaysAtHighestScaleAndKeepsPixelsOnTheirSide() throws {
        let left = ScreenSnapshotTarget(displayID: 1, bounds: CGRect(x: -20, y: 0, width: 20, height: 12), scale: 1)
        let right = ScreenSnapshotTarget(displayID: 2, bounds: CGRect(x: 0, y: 0, width: 20, height: 12), scale: 2)
        let a = try XCTUnwrap(makeImage(width: 20, height: 12) { _, _ in 64 }.cgImagePreservingBacking())
        let b = try XCTUnwrap(makeImage(width: 40, height: 24) { _, _ in 255 }.cgImagePreservingBacking())
        let frame = CGRect(x: -5, y: 4, width: 12, height: 5)
        let joined = try XCTUnwrap(ScreenCapturer.frozenImage(for: frame, displays: [left, right], snapshots: [1: a, 2: b]))
        XCTAssertEqual(joined.size, frame.size)
        let raw = try XCTUnwrap(joined.cgImagePreservingBacking())
        XCTAssertEqual(raw.width, 24)
        XCTAssertEqual(raw.height, 10)
        let alpha = try XCTUnwrap(WindowEffects.alphaBytes(from: raw, width: raw.width, height: raw.height))
        XCTAssertEqual(alpha[9], 64)
        XCTAssertEqual(alpha[10], 255)
        XCTAssertNil(ScreenCapturer.frozenImage(for: frame, displays: [left, right], snapshots: [2: b]))
    }

    private func makeImage(
        width: Int, height: Int, hasAlpha: Bool = true, alpha: (Int, Int) -> UInt8
    ) throws -> NSImage {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value = alpha(x, y)
                let offset = (y * width + x) * 4
                pixels[offset] = value
                pixels[offset + 1] = value
                pixels[offset + 2] = value
                pixels[offset + 3] = value
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue
            | (hasAlpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        return NSImage(cgImage: image, size: NSSize(width: width, height: height))
    }
}
