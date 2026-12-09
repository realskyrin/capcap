import CoreGraphics
import XCTest
@testable import capcap

final class WindowDetectorTests: XCTestCase {
    func testMenuCaptureFrameUsesAccessibilityBoundsWithoutTransparentPadding() {
        let windowFrame = CGRect(x: 849, y: 585, width: 299, height: 315)
        let menuFrame = CGRect(x: 924, y: 660, width: 149, height: 165)

        // 系统菜单的窗口四周各有 75pt 透明留白，实际截图应使用 AXMenu 的边界
        XCTAssertEqual(WindowDetector.captureFrame(
            layer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
            windowFrame: windowFrame,
            menuFrame: menuFrame
        ), menuFrame)
    }

    func testCaptureFrameKeepsOrdinaryWindowBounds() {
        let windowFrame = CGRect(x: 849, y: 585, width: 299, height: 315)
        let menuFrame = CGRect(x: 924, y: 660, width: 149, height: 165)

        // 菜单的边界修正不能裁掉普通应用窗口的内容
        XCTAssertEqual(WindowDetector.captureFrame(
            layer: Int(CGWindowLevelForKey(.normalWindow)),
            windowFrame: windowFrame,
            menuFrame: menuFrame
        ), windowFrame)
    }

    func testMenuCaptureFrameAllowsSubpointAccessibilityRounding() {
        let windowFrame = CGRect(x: 849, y: 585, width: 299, height: 315)
        let menuFrame = CGRect(x: 848.5, y: 584.5, width: 300, height: 316)

        // AX 与 CG 的边界可有不足 1pt 的舍入误差，不应因此放弃真实菜单边界
        XCTAssertEqual(WindowDetector.captureFrame(
            layer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
            windowFrame: windowFrame,
            menuFrame: menuFrame
        ), menuFrame)
    }

    func testMenuCaptureFrameFallsBackForMissingOrInvalidAccessibilityBounds() {
        let windowFrame = CGRect(x: 849, y: 585, width: 299, height: 315)
        let invalidMenuFrames: [CGRect?] = [
            nil,
            .zero,
            CGRect(x: 924, y: 660, width: 0, height: 165),
            CGRect(x: 924, y: 660, width: 149, height: 0),
            CGRect(x: CGFloat.nan, y: 660, width: 149, height: 165),
            CGRect(x: 924, y: 660, width: CGFloat.nan, height: 165),
            CGRect(x: 847, y: 660, width: 149, height: 165),
            CGRect(x: 924, y: 660, width: 226, height: 165),
            CGRect(x: 924, y: 660, width: 149, height: 242)
        ]

        // 无权限、无有效尺寸或命中其他菜单时，保留原窗口边界避免误裁
        for menuFrame in invalidMenuFrames {
            XCTAssertEqual(WindowDetector.captureFrame(
                layer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
                windowFrame: windowFrame,
                menuFrame: menuFrame
            ), windowFrame, "无效菜单边界应回退：\(String(describing: menuFrame))")
        }
    }

    func testMenuCaptureFramePreservesNegativeDisplayCoordinates() {
        let windowFrame = CGRect(x: -1220, y: -475, width: 299, height: 315)
        let menuFrame = CGRect(x: -1145, y: -400, width: 149, height: 165)

        // 副屏可位于主屏左侧或上方，不能把全局坐标误夹到主屏原点
        XCTAssertEqual(WindowDetector.captureFrame(
            layer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
            windowFrame: windowFrame,
            menuFrame: menuFrame
        ), menuFrame)
    }

    func testDialogCaptureFrameUsesAccessibilityBoundsWithoutTransparentPadding() {
        let windowFrame = CGRect(x: 1844, y: 54, width: 410, height: 519)
        let dialogFrame = CGRect(x: 1919, y: 129, width: 260, height: 369)

        // 独立对话框也可能在普通窗口层级承载，角色和子角色共同确认其真实边界
        for layer in [CGWindowLevelKey.normalWindow, .floatingWindow, .modalPanelWindow, .utilityWindow].map({ Int(CGWindowLevelForKey($0)) }) {
            for subrole in ["AXDialog", "AXSystemDialog"] {
                XCTAssertEqual(WindowDetector.captureFrame(
                    layer: layer,
                    windowFrame: windowFrame,
                    contentFrame: dialogFrame,
                    role: "AXWindow",
                    subrole: subrole
                ), dialogFrame)
            }
        }
    }

    func testDialogCaptureFrameValidatesGeometryAndPreservesDisplayCoordinates() {
        let windowFrame = CGRect(x: 1844, y: 54, width: 410, height: 519)
        let negativeWindowFrame = CGRect(x: -1220, y: -475, width: 410, height: 519)
        let negativeDialogFrame = CGRect(x: -1145, y: -400, width: 260, height: 369)
        let roundedFrame = CGRect(x: 1843, y: 53, width: 412, height: 521)
        let cases: [(window: CGRect, content: CGRect?, expected: CGRect)] = [
            (windowFrame, nil, windowFrame),
            (windowFrame, .zero, windowFrame),
            (windowFrame, CGRect(x: 1919, y: 129, width: 0, height: 369), windowFrame),
            (windowFrame, CGRect(x: CGFloat.nan, y: 129, width: 260, height: 369), windowFrame),
            (windowFrame, CGRect(x: 1919, y: 129, width: 260, height: CGFloat.nan), windowFrame),
            (windowFrame, CGRect(x: 1842, y: 129, width: 260, height: 369), windowFrame),
            (windowFrame, CGRect(x: 1919, y: 129, width: 337, height: 369), windowFrame),
            (windowFrame, CGRect(x: 1919, y: 129, width: 260, height: 446), windowFrame),
            (windowFrame, roundedFrame, roundedFrame),
            (negativeWindowFrame, negativeDialogFrame, negativeDialogFrame)
        ]

        // 无效边界回退原窗口，1pt 舍入误差可保留，副屏负坐标不能被夹到主屏原点
        for testCase in cases {
            XCTAssertEqual(WindowDetector.captureFrame(
                layer: 0,
                windowFrame: testCase.window,
                contentFrame: testCase.content,
                role: "AXWindow",
                subrole: "AXDialog"
            ), testCase.expected, "对话框几何校验：\(String(describing: testCase.content))")
        }
    }

    func testCaptureFrameRejectsOrdinaryContentAndUnsupportedDialogLayers() {
        let windowFrame = CGRect(x: 1844, y: 54, width: 410, height: 519)
        let contentFrame = CGRect(x: 1919, y: 129, width: 260, height: 369)
        let unsupportedRoles: [(role: String, subrole: String?)] = [
            ("AXWindow", "AXStandardWindow"),
            ("AXWindow", nil),
            ("AXGroup", "AXDialog"),
            ("AXSheet", nil),
            ("AXButton", nil)
        ]

        // 同进程的普通内容或嵌入式 sheet 不能冒充独立对话框，把主窗口裁小
        for candidate in unsupportedRoles {
            XCTAssertEqual(WindowDetector.captureFrame(
                layer: 0,
                windowFrame: windowFrame,
                contentFrame: contentFrame,
                role: candidate.role,
                subrole: candidate.subrole
            ), windowFrame)
        }
        XCTAssertEqual(WindowDetector.captureFrame(
            layer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
            windowFrame: windowFrame,
            contentFrame: contentFrame,
            role: "AXWindow",
            subrole: "AXDialog"
        ), windowFrame)
        XCTAssertEqual(WindowDetector.captureFrame(
            layer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
            windowFrame: windowFrame,
            contentFrame: contentFrame,
            role: "AXMenu"
        ), windowFrame)
    }

    func testMatchingWindowIDKeepsOverlappingDialogSeparateFromItsMainWindow() {
        let dialogFrame = CGRect(x: 1844, y: 54, width: 410, height: 519)
        let mainFrame = CGRect(x: 1800, y: 0, width: 700, height: 900)
        let dialogCenter = CGPoint(x: 2049, y: 313.5)
        let windows = [
            rawWindow(id: 2722, ownerPID: 42, frame: dialogFrame),
            rawWindow(id: 2713, ownerPID: 42, frame: mainFrame)
        ]

        // 两个同进程窗口都包含对话框中心，但只允许最前面的原始窗口采用这个 AX 边界
        XCTAssertEqual(WindowDetector.matchingWindowID(
            at: dialogCenter, ownerPID: 42, in: windows
        ), 2722)
        XCTAssertEqual(WindowDetector.matchingWindowID(
            at: CGPoint(x: 2400, y: 800), ownerPID: 42, in: windows
        ), 2713)
        XCTAssertNil(WindowDetector.matchingWindowID(
            at: CGPoint(x: 3000, y: 1000), ownerPID: 42, in: windows
        ))
    }

    func testMatchingWindowIDSkipsOtherOwnersInvisibleWindowsAndSystemChrome() {
        let frame = CGRect(x: 1844, y: 54, width: 410, height: 519)
        let point = CGPoint(x: 2049, y: 313.5)
        let windows = [
            rawWindow(id: 100, ownerPID: 7, frame: frame),
            rawWindow(id: 101, ownerPID: 42, frame: frame, alpha: 0),
            rawWindow(id: 102, ownerPID: 42,
                      layer: Int(CGWindowLevelForKey(.statusWindow)), frame: frame),
            rawWindow(id: 2722, ownerPID: 42, frame: frame)
        ]

        XCTAssertEqual(WindowDetector.matchingWindowID(
            at: point, ownerPID: 42, in: windows
        ), 2722)
        XCTAssertNil(WindowDetector.matchingWindowID(
            at: point, ownerPID: 99, in: windows
        ))
    }

    func testCorrectedDialogUsesFrozenBackdropAndPreservesPreciseSelectionBounds() {
        let detector = WindowDetector()
        let dialogFrame = CGRect(x: 1919, y: 129, width: 260, height: 369)
        detector.apply([
            DetectedWindow(
                name: "网易云音乐", windowID: 2722, layer: 0,
                frame: dialogFrame, requiresCompositedScreenBackdrop: true
            ),
            DetectedWindow(
                name: "网易云音乐", windowID: 2713, layer: 0,
                frame: CGRect(x: 1800, y: 0, width: 700, height: 900)
            )
        ])

        // 已修正的内容边界必须沿用冻结桌面，不能重新拉伸原始大窗的独立图像
        XCTAssertTrue(detector.usesCompositedScreenBackdrop(forWindowID: 2722))
        XCTAssertFalse(detector.usesCompositedScreenBackdrop(forWindowID: 2713))
        let selected = detector.windowAt(cgPoint: CGPoint(x: dialogFrame.midX, y: dialogFrame.midY))
        XCTAssertEqual(selected?.windowID, 2722)
        XCTAssertEqual(selected?.frame, dialogFrame)
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 1850, y: 60))?.windowID, 2713)
    }

    func testWindowAtSelectsSystemApplicationsPanelAboveAppWindow() {
        let detector = WindowDetector()
        detector.apply([
            DetectedWindow(
                name: "Siri",
                windowID: 100,
                layer: Int(CGWindowLevelForKey(.mainMenuWindow)) - 1,
                frame: CGRect(x: 1265, y: 338, width: 844, height: 577)
            ),
            DetectedWindow(
                name: "Editor",
                windowID: 200,
                layer: Int(CGWindowLevelForKey(.normalWindow)),
                frame: CGRect(x: 0, y: 0, width: 2560, height: 1440)
            )
        ])

        let detected = detector.windowAt(cgPoint: CGPoint(x: 1500, y: 500))

        XCTAssertEqual(detected?.windowID, 100)
        XCTAssertEqual(detected?.frame, CGRect(x: 1265, y: 338, width: 844, height: 577))
        XCTAssertTrue(detector.usesCompositedScreenBackdrop(forWindowID: 100))
    }

    func testSystemApplicationsPanelIsFocusSensitiveWithoutForegroundOwnership() {
        let panelLayer = Int(CGWindowLevelForKey(.mainMenuWindow)) - 1
        let foregroundApp = WindowDetector.FocusOwner(pid: 42, isRegularApp: true)

        // 系统应用面板可由 Siri 承载，而前台应用仍是其他进程
        XCTAssertTrue(WindowDetector.isFocusSensitive(
            layer: panelLayer, ownerPID: 7, focusOwner: foregroundApp
        ))
        XCTAssertTrue(WindowDetector.isFocusSensitive(
            layer: panelLayer, ownerPID: 7, focusOwner: nil
        ))
    }

    func testWindowAtStillIgnoresSystemChromeAboveAppWindow() {
        let detector = WindowDetector()
        for key in [CGWindowLevelKey.dockWindow, .mainMenuWindow, .statusWindow, .cursorWindow] {
            detector.apply([
                DetectedWindow(
                    name: "System chrome",
                    windowID: 100,
                    layer: Int(CGWindowLevelForKey(key)),
                    frame: CGRect(x: 0, y: 0, width: 2560, height: 1440)
                ),
                DetectedWindow(
                    name: "Editor",
                    windowID: 200,
                    layer: Int(CGWindowLevelForKey(.normalWindow)),
                    frame: CGRect(x: 100, y: 100, width: 600, height: 400)
                )
            ])

            XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 200, y: 200))?.windowID, 200)
        }
    }

    func testWindowAtSelectsPopupMenuAboveAppWindow() {
        let detector = WindowDetector()
        detector.apply([
            DetectedWindow(
                name: "Menu",
                windowID: 100,
                layer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
                frame: CGRect(x: 80, y: 90, width: 240, height: 320)
            ),
            DetectedWindow(
                name: "Editor",
                windowID: 200,
                layer: 0,
                frame: CGRect(x: 0, y: 0, width: 600, height: 400)
            )
        ])

        let detected = detector.windowAt(cgPoint: CGPoint(x: 90, y: 100))

        XCTAssertEqual(detected?.windowID, 100)
        XCTAssertTrue(detector.usesCompositedScreenBackdrop(forWindowID: 100))
    }

    func testWindowAtIgnoresCursorAboveAppWindow() {
        let detector = WindowDetector()
        detector.apply([
            DetectedWindow(
                name: "Cursor",
                windowID: 100,
                layer: Int(CGWindowLevelForKey(.cursorWindow)),
                frame: CGRect(x: 80, y: 90, width: 36, height: 51)
            ),
            DetectedWindow(
                name: "Editor",
                windowID: 200,
                layer: Int(CGWindowLevelForKey(.normalWindow)),
                frame: CGRect(x: 0, y: 0, width: 600, height: 400)
            )
        ])

        let detected = detector.windowAt(cgPoint: CGPoint(x: 90, y: 100))

        XCTAssertEqual(detected?.windowID, 200)
    }

    func testWindowAtDoesNotReturnOnlyTransientSurface() {
        let detector = WindowDetector()
        detector.apply([
            DetectedWindow(
                name: "Insertion Point",
                windowID: 300,
                layer: Int(CGWindowLevelForKey(.statusWindow)),
                frame: CGRect(x: 80, y: 90, width: 36, height: 51)
            )
        ])

        XCTAssertNil(detector.windowAt(cgPoint: CGPoint(x: 90, y: 100)))
    }

    func testFocusSensitiveWindowsCoverMenusAndFocusedLauncherPanels() {
        let launcher = WindowDetector.FocusOwner(pid: 42, isRegularApp: false)
        let regularApp = WindowDetector.FocusOwner(pid: 42, isRegularApp: true)
        let menuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let modalPanelLayer = Int(CGWindowLevelForKey(.modalPanelWindow))
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))

        // Popup menus close for any owner, focused or not
        XCTAssertTrue(WindowDetector.isFocusSensitive(layer: menuLayer, ownerPID: 7, focusOwner: nil))
        // Raycast-style launcher panel owned by the focused accessory app
        XCTAssertTrue(WindowDetector.isFocusSensitive(layer: modalPanelLayer, ownerPID: 42, focusOwner: launcher))
        XCTAssertTrue(WindowDetector.isFocusSensitive(layer: 0, ownerPID: 42, focusOwner: launcher))
        // A focused regular app's floating panel may hide on deactivation
        XCTAssertTrue(WindowDetector.isFocusSensitive(layer: modalPanelLayer, ownerPID: 42, focusOwner: regularApp))
        // Ordinary document windows and status items stay on screen
        XCTAssertFalse(WindowDetector.isFocusSensitive(layer: 0, ownerPID: 42, focusOwner: regularApp))
        XCTAssertFalse(WindowDetector.isFocusSensitive(layer: statusLayer, ownerPID: 42, focusOwner: launcher))
        // Panels of apps that do not own focus are left alone
        XCTAssertFalse(WindowDetector.isFocusSensitive(layer: modalPanelLayer, ownerPID: 7, focusOwner: launcher))
    }

    private func rawWindow(
        id: CGWindowID, ownerPID: pid_t, layer: Int = 0,
        frame: CGRect, alpha: Double = 1
    ) -> [String: Any] {
        [
            kCGWindowNumber as String: id,
            kCGWindowOwnerPID as String: ownerPID,
            kCGWindowLayer as String: layer,
            kCGWindowBounds as String: frame.dictionaryRepresentation,
            kCGWindowAlpha as String: alpha
        ]
    }
}
