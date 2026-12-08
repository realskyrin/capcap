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

        XCTAssertEqual(WindowEffects.transientContentRect(in: image, windowFrame: frame),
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

        XCTAssertEqual(WindowEffects.transientContentRect(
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
        for image in [invisible, opaque, sparse, tooSmall] {
            XCTAssertNil(WindowEffects.transientContentRect(in: image, windowFrame: frame))
        }
    }

    func testRejectsContentWithoutAlphaAndInvalidWindowBounds() throws {
        let opaque = try makeImage(width: 400, height: 300, hasAlpha: false) { _, _ in 255 }
        XCTAssertNil(WindowEffects.transientContentRect(
            in: opaque, windowFrame: CGRect(x: 0, y: 0, width: 400, height: 300)
        ))
        let image = try makeImage(width: 400, height: 300) { x, y in
            x >= 50 && x < 250 && y >= 50 && y < 180 ? 255 : 0
        }
        for frame in [CGRect.zero, CGRect(x: CGFloat.nan, y: 0, width: 400, height: 300)] {
            XCTAssertNil(WindowEffects.transientContentRect(in: image, windowFrame: frame))
        }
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
