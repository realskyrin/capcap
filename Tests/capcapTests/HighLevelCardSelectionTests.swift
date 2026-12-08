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
        XCTAssertTrue(detector.usesCompositedScreenBackdrop(forWindowID: 7054))
        // 卡片之外仍命中下方普通窗口，父级全屏窗口不应吞掉其余屏幕
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 100, y: 100))?.windowID, 42)
        XCTAssertFalse(detector.usesCompositedScreenBackdrop(forWindowID: 42))
    }

    func testExternalHighLevelWindowsFreezeBeforePresentationWithoutForegroundOwnership() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let externalPID: pid_t = ownPID == 42 ? 43 : 42
        let otherForegroundApp = WindowDetector.FocusOwner(pid: 91, isRegularApp: true)
        let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))

        // 连接卡片不一定取得前台焦点，没有前台应用时也不能提前遮住原始画面
        XCTAssertTrue(WindowDetector.isFocusSensitive(
            layer: screenSaverLayer + 6, ownerPID: externalPID, focusOwner: otherForegroundApp
        ))
        XCTAssertTrue(WindowDetector.isFocusSensitive(
            layer: screenSaverLayer + 6, ownerPID: externalPID, focusOwner: nil
        ))
        // 本应用的提示窗不能让下一轮截图等待自身，普通状态栏窗口也不受影响
        XCTAssertFalse(WindowDetector.isFocusSensitive(
            layer: screenSaverLayer + 4, ownerPID: ownPID, focusOwner: otherForegroundApp
        ))
        XCTAssertFalse(WindowDetector.isFocusSensitive(
            layer: Int(CGWindowLevelForKey(.statusWindow)),
            ownerPID: externalPID, focusOwner: otherForegroundApp
        ))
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
