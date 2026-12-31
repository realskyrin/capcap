import AppKit
import CoreGraphics
import XCTest
@testable import capcap

final class HighLevelCardSelectionTests: XCTestCase {
    func testUnknownHighLevelFullscreenWindowDoesNotBecomeSelectionTarget() {
        let detector = WindowDetector()
        detector.apply([
            DetectedWindow(
                name: "AirBuddyHelper", windowID: 7054, layer: 2006,
                frame: CGRect(x: 0, y: -1, width: 2560, height: 1440)
            ),
            DetectedWindow(
                name: "Editor", windowID: 42, layer: 0,
                frame: CGRect(x: 0, y: 0, width: 2560, height: 1440)
            )
        ])

        // 只有确认过内容边界的卡片才可选，不能让未知全屏覆盖层抢占桌面
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 1200, y: 220))?.windowID, 42)
        XCTAssertEqual(detector.overlayWindowLevel, .screenSaver)
    }

    func testTransientCardUsesPreciseBoundsAndPreservesParentWindowID() {
        let detector = WindowDetector()
        let cardFrame = CGRect(x: 1020, y: 100, width: 320, height: 240)
        detector.apply([
            DetectedWindow(
                name: "AirBuddyHelper", windowID: 7054, layer: 2006,
                frame: cardFrame, isTransientCard: true
            ),
            DetectedWindow(
                name: "Editor", windowID: 42, layer: 0,
                frame: CGRect(x: 0, y: 0, width: 2560, height: 1440)
            )
        ])

        let card = detector.windowAt(cgPoint: CGPoint(x: cardFrame.midX, y: cardFrame.midY))
        XCTAssertEqual(card?.windowID, 7054)
        XCTAssertEqual(card?.frame, cardFrame)
        XCTAssertEqual(card?.usesCompositedScreenBackdrop, true)
        // 卡片之外仍命中下方普通窗口，父级全屏窗口不应吞掉其余屏幕
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 100, y: 100))?.windowID, 42)
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 100, y: 100))?.usesCompositedScreenBackdrop, false)
    }

    func testOverlayLevelRisesAboveTransientParentAndResetsWithWindowSnapshot() {
        let detector = WindowDetector()
        let card = DetectedWindow(
            name: "AirBuddyHelper", windowID: 7054, layer: 2006,
            frame: CGRect(x: 1020, y: 100, width: 320, height: 240), isTransientCard: true
        )

        detector.apply([card])
        XCTAssertEqual(detector.overlayWindowLevel.rawValue, 2007)

        // 层级属于本轮快照，下一轮没有卡片时恢复默认，不能保留全局抬升状态
        detector.apply([])
        XCTAssertEqual(detector.overlayWindowLevel, .screenSaver)

        detector.apply([
            DetectedWindow(
                name: "Unknown overlay", windowID: 9000, layer: 3000,
                frame: CGRect(x: 0, y: 0, width: 2560, height: 1440)
            )
        ])
        XCTAssertEqual(detector.overlayWindowLevel, .screenSaver)
    }
}
