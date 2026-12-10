import CoreGraphics
import XCTest
@testable import capcap

final class WindowDetectorTests: XCTestCase {
    private func entry(id: CGWindowID, layer: Int = 0, frame: CGRect) -> WindowDetector.Entry {
        .init(pid: 42, id: id, layer: layer, frame: frame, alpha: 1, name: "App")
    }

    func testMenuAndDialogFindTheirOwnWindowEvenWhenACenterIsCovered() {
        let menuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let menu = entry(id: 10, layer: menuLayer, frame: CGRect(x: -450, y: 50, width: 300, height: 315))
        let child = entry(id: 11, layer: menuLayer, frame: CGRect(x: -320, y: 150, width: 190, height: 130))
        let host = entry(id: 12, frame: CGRect(x: -700, y: 0, width: 650, height: 500))
        for role in ["AXMenu", "AXWindow"] {
            let surface = PopupAccessibility.Surface(frame: menu.frame.insetBy(dx: 75, dy: 75), role: role,
                                                      subrole: "AXDialog", hostFrame: nil, embedded: false)
            XCTAssertEqual(WindowDetector.owner(of: surface, among: [child, menu, host])?.id, 10)
        }
        let rounded = PopupAccessibility.Surface(frame: menu.frame.insetBy(dx: -0.5, dy: -0.5), role: "AXMenu",
                                                 subrole: "", hostFrame: nil, embedded: false)
        XCTAssertEqual(WindowDetector.owner(of: rounded, among: [menu])?.id, 10)
        let unrelated = PopupAccessibility.Surface(frame: menu.frame.offsetBy(dx: 50, dy: 0), role: "AXMenu",
                                                   subrole: "", hostFrame: nil, embedded: false)
        XCTAssertNil(WindowDetector.owner(of: unrelated, among: [menu]))
    }

    func testSystemContainerUsesItsOwnDisplayAndClipsOnlyOffDesktopPixels() throws {
        let main = ScreenSnapshotTarget(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440), scale: 2)
        let small = ScreenSnapshotTarget(displayID: 2, bounds: CGRect(x: -1000, y: 0, width: 1000, height: 800), scale: 1)
        let screens = [main, small]
        let shell = small.bounds.offsetBy(dx: 0, dy: -1)
        let display = try XCTUnwrap(WindowDetector.display(for: shell, in: screens))
        XCTAssertEqual(display.displayID, small.displayID)
        XCTAssertTrue(WindowDetector.isDisplayContainer(shell, display: display.bounds))
        let frame = CGRect(x: -1010, y: 10, width: 60, height: 40)
        XCTAssertEqual(WindowDetector.visibleFrame(frame, in: screens), CGRect(x: -1000, y: 10, width: 50, height: 40))
    }

    func testSystemPanelAndEmbeddedSheetUseTheirContentBoundsWithoutSwallowingTheHost() {
        let screen = ScreenSnapshotTarget(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 700, height: 600), scale: 2)
        let raw = CGRect(x: 40, y: 50, width: 480, height: 350)
        let inner = raw.insetBy(dx: 55, dy: 30)
        let panel = PopupAccessibility.Surface(frame: inner, role: "AXWindow", subrole: "AXDialog",
                                               hostFrame: nil, embedded: false)
        let panelTargets = WindowDetector.targets(for: entry(id: 11, layer: 23, frame: raw), surfaces: [panel],
                                                  displays: [screen], loadImage: { _ in nil })
        XCTAssertEqual(panelTargets.map(\.frame), [inner])
        let sheet = PopupAccessibility.Surface(frame: inner, role: "AXSheet", subrole: "", hostFrame: raw, embedded: true)
        let sheetTargets = WindowDetector.targets(for: entry(id: 11, frame: raw), surfaces: [sheet],
                                                  displays: [screen], loadImage: { _ in nil })
        XCTAssertEqual(sheetTargets.map(\.frame), [inner, raw])
    }

    func testWindowAndNestedSheetShareAnIDWithoutSharingASelection() {
        let host = entry(id: 99, frame: CGRect(x: 0, y: 0, width: 600, height: 500)).target
        let sheet = DetectedWindow(name: "Sheet", windowID: 99, layer: 0,
                                   frame: CGRect(x: 100, y: 100, width: 200, height: 70),
                                   requiresCompositedScreenBackdrop: true, isTransientCard: true)
        let detector = WindowDetector()
        detector.apply([sheet, host])
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 110, y: 120))?.frame, sheet.frame)
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 10, y: 10))?.frame, host.frame)
        XCTAssertEqual(detector.target(id: 99, frame: sheet.frame)?.usesCompositedScreenBackdrop, true)
        XCTAssertEqual(detector.target(id: 99, frame: host.frame)?.usesCompositedScreenBackdrop, false)
        let moved = DetectedWindow(name: sheet.name, windowID: 99, layer: 0, frame: sheet.frame.offsetBy(dx: 0, dy: 24),
                               requiresCompositedScreenBackdrop: true, isTransientCard: true)
        XCTAssertEqual(WindowDetector.changedPopupIDs(from: [sheet, host], to: [moved, host], checking: [99]), [99])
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
        XCTAssertEqual(detector.target(id: 2722, frame: dialogFrame)?.usesCompositedScreenBackdrop, true)
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 1850, y: 60))?.usesCompositedScreenBackdrop, false)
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
        XCTAssertEqual(detected?.usesCompositedScreenBackdrop, true)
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
        XCTAssertEqual(detected?.usesCompositedScreenBackdrop, true)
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

    func testFreezesRegularAppDialogsAndBackgroundHelperPanelsOnTheirDisplays() {
        let screens = [ScreenSnapshotTarget(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 300, height: 200), scale: 1),
                       ScreenSnapshotTarget(displayID: 2, bounds: CGRect(x: -300, y: 0, width: 300, height: 200), scale: 2)]
        let regular = entry(id: 3, frame: CGRect(x: 50, y: 20, width: 120, height: 80))
        let helper = entry(id: 4, layer: 23, frame: CGRect(x: -140, y: 20, width: 70, height: 70))
        let before = WindowDetector.Inventory(entries: [helper, regular], displays: screens, pointer: .zero)
        let after = WindowDetector.Inventory(entries: [regular], displays: screens, pointer: .zero)
        XCTAssertEqual(before.sensitiveDisplays, [1, 2])
        XCTAssertEqual(before.changedIDs(comparedTo: after), [4])
    }
}
