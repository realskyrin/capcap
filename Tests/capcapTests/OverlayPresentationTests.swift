import AppKit
import XCTest
@testable import capcap

@MainActor
final class OverlayPresentationTests: XCTestCase {
    func testResumingSuspendedSelectionRestoresFrozenDesktopAcrossRepeatedSuspends() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        var draft: OverlayWindowController.SuspendedEditDraft?
        let controller = OverlayWindowController(
            snapshotProvider: provider,
            focusSensitiveDisplaysProvider: { _ in [] },
            onSuspend: { draft = $0 },
            onComplete: { _ in }
        )
        defer { controller.cancel() }
        controller.activate()
        let view = try XCTUnwrap(controller.activeSelectionViews.first)
        let screen = try XCTUnwrap(view.window?.screen)
        let displayID = try XCTUnwrap(
            view.window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        )
        let snapshot = makeImage()
        provider.emit(.image(displayID: displayID, image: snapshot))
        drainMainRunLoop()
        let rect = selectionRect(in: view)
        controller.selectionDidComplete(rect: rect, inView: view, isWindowSelection: false, windowID: nil)
        controller.selectionMaskDidDoubleClick(inView: view)

        for _ in 0..<2 {
            let saved = try XCTUnwrap(draft)
            XCTAssertTrue(saved.preSnapshot === snapshot)
            let resumed = OverlayWindowController(
                suspendedDraft: saved,
                onSuspend: { draft = $0 },
                onComplete: { _ in }
            )
            defer { resumed.cancel() }
            resumed.activate()
            let restoredView = try XCTUnwrap(resumed.activeSelectionViews.first {
                $0.window?.screen == screen
            })
            XCTAssertTrue(resumed.hasActiveEditor)
            let background = try XCTUnwrap(restoredView.backgroundSnapshot)
            XCTAssertTrue(background.cgImage(forProposedRect: nil, context: nil, hints: nil) === snapshot)
            resumed.selectionMaskDidDoubleClick(inView: restoredView)
        }
    }

    override func tearDown() {
        ToastWindow.dismiss()
        super.tearDown()
    }

    func testScrollCaptureExcludesItsFourWindowsThroughoutFinalization() {
        _ = NSApplication.shared
        let selectionWindow = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        let hintWindow = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 30),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        let controlWindow = NSPanel(contentRect: hintWindow.frame, styleMask: .borderless, backing: .buffered, defer: false)
        let previewWindow = NSPanel(contentRect: hintWindow.frame, styleMask: .borderless, backing: .buffered, defer: false)
        let selection = SelectionView(frame: selectionWindow.contentView!.bounds)
        selectionWindow.contentView = selection
        selection.scrollCaptureActive = true

        let excluded = EditWindowController.scrollCaptureExcludedWindowNumbers(
            selectionWindow: selection.window, hintWindow: hintWindow, controlWindow: controlWindow, previewWindow: previewWindow
        )
        let windowNumbers = [selectionWindow, hintWindow, controlWindow, previewWindow].map(\.windowNumber)
        XCTAssertTrue(windowNumbers.allSatisfy { $0 > 0 })
        XCTAssertEqual(Set(excluded.map(Int.init)), Set(windowNumbers))

        selection.scrollCaptureActive = false
        XCTAssertEqual(excluded, EditWindowController.scrollCaptureExcludedWindowNumbers(
            selectionWindow: selection.window, hintWindow: hintWindow, controlWindow: controlWindow, previewWindow: previewWindow
        ))
    }

    func testReenablingSelectionInteractionInvalidatesHandleDisplay() {
        let selectionView = DisplayInvalidationTrackingSelectionView(
            frame: NSRect(x: 0, y: 0, width: 500, height: 400)
        )
        selectionView.updateSelectionRect(NSRect(x: 100, y: 80, width: 240, height: 180))

        let initialInvalidationCount = selectionView.displayInvalidationCount
        selectionView.selectionInteractionEnabled = false
        XCTAssertGreaterThan(selectionView.displayInvalidationCount, initialInvalidationCount)

        let disabledInvalidationCount = selectionView.displayInvalidationCount
        selectionView.selectionInteractionEnabled = true
        XCTAssertGreaterThan(selectionView.displayInvalidationCount, disabledInvalidationCount)
    }

    func testWindowCaptureEditorActivatesHandlesOnInitialPresentation() throws {
        _ = NSApplication.shared
        let previousBeautifyEnabled = Defaults.lastBeautifyEnabled
        Defaults.lastBeautifyEnabled = false
        defer { Defaults.lastBeautifyEnabled = previousBeautifyEnabled }

        let selectionView = SelectionView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800))
        let selectionRect = NSRect(x: 160, y: 120, width: 480, height: 320)
        selectionView.updateSelectionRect(selectionRect)
        let controller = EditWindowController(
            captureRect: selectionRect,
            screen: try XCTUnwrap(NSScreen.main),
            selectionRect: selectionRect,
            selectionViewRect: selectionRect,
            hostSelectionView: selectionView,
            windowBaseImage: NSImage(size: selectionRect.size),
            isWindowCapture: true,
            onComplete: { _ in }
        )
        controller.show()
        defer { controller.tearDown() }

        let chrome = try XCTUnwrap(
            selectionView.subviews.compactMap { $0 as? SelectionChromeOverlay }.first
        )
        XCTAssertTrue(chrome.isActiveAndVisible)
        XCTAssertEqual(chrome.selectionRectInView, selectionRect)
        XCTAssertTrue(selectionView.selectionInteractionEnabled)
    }

    func testSelectionChromeIsHiddenThroughoutScrollCaptureLifecycle() {
        XCTAssertTrue(
            EditWindowController.shouldShowSelectionChrome(
                hasPreviewImage: false,
                isScrollCaptureBusy: false,
                isCropping: false
            )
        )
        XCTAssertFalse(
            EditWindowController.shouldShowSelectionChrome(
                hasPreviewImage: false,
                isScrollCaptureBusy: true,
                isCropping: false
            ),
            "The green dashed border and handles must not be captured in scroll frames"
        )
        XCTAssertFalse(
            EditWindowController.shouldShowSelectionChrome(
                hasPreviewImage: false,
                isScrollCaptureBusy: false,
                isCropping: true
            )
        )
        XCTAssertFalse(
            EditWindowController.shouldShowSelectionChrome(
                hasPreviewImage: true,
                isScrollCaptureBusy: false,
                isCropping: false
            )
        )
    }

    func testOverlayIsInteractiveBeforeTwoSecondPreparationFinishes() {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider(delay: 2)
        var controller: OverlayWindowController!
        var captureStartedBeforePresentation = false
        provider.onCapture = {
            captureStartedBeforePresentation = controller.activeSelectionViews.isEmpty
        }
        controller = OverlayWindowController(
            snapshotProvider: provider,
            windowSnapshotLoader: { _ in
                Thread.sleep(forTimeInterval: 2)
                return .success([])
            },
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )

        let started = ProcessInfo.processInfo.systemUptime
        controller.activate()
        let elapsed = ProcessInfo.processInfo.systemUptime - started

        XCTAssertTrue(controller.isOverlayPresented)
        XCTAssertTrue(controller.isSelectionInteractive)
        for panel in controller.activeSelectionViews.compactMap(\.window) {
            XCTAssertFalse(panel.ignoresMouseEvents)
            XCTAssertGreaterThan(panel.backgroundColor.alphaComponent, 0)
        }
        XCTAssertLessThan(elapsed, 0.1)
        XCTAssertEqual(provider.captureCount, 1)
        XCTAssertTrue(captureStartedBeforePresentation)
        let focusedSelectionViews = controller.activeSelectionViews.filter {
            $0.window?.isKeyWindow == true
        }
        XCTAssertEqual(focusedSelectionViews.count, 1)
        XCTAssertTrue(focusedSelectionViews.first?.window?.firstResponder === focusedSelectionViews.first)

        controller.activate()
        XCTAssertEqual(provider.captureCount, 1, "Repeated activation must not start a second session")
        controller.cancel()
        XCTAssertEqual(provider.cancellationCount, 1)
    }

    func testSensitiveMenuWaitsForEnumerationAfterPixelsAndSelectsWithoutMouseMovement() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        let mousePoint = NSEvent.mouseLocation
        let primaryHeight = try XCTUnwrap(NSScreen.screens.first?.frame.height)
        let menu = DetectedWindow(
            name: "AirBuddy", windowID: 68_410,
            layer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
            frame: CGRect(x: mousePoint.x - 10, y: primaryHeight - mousePoint.y - 10,
                          width: 20, height: 20)
        )
        let enumeration = ControlledWindowEnumeration(windows: [menu])
        let controller = OverlayWindowController(
            snapshotProvider: provider,
            windowSnapshotLoader: { enumeration.load($0) },
            readWindowInventory: { displays, pointer in
                .init(entries: [.init(pid: 42, id: menu.windowID, layer: menu.layer, frame: menu.frame,
                                      alpha: 1, name: menu.name)], displays: displays, pointer: pointer)
            },
            focusSensitiveDisplaysProvider: { Set($0.prefix(1).map(\.displayID)) },
            eventTrackingStateProvider: { false },
            modalWindowProvider: { nil },
            onComplete: { _ in }
        )
        defer {
            enumeration.release()
            controller.cancel()
        }

        controller.activate()
        wait(for: [enumeration.started], timeout: 1)
        XCTAssertFalse(controller.isOverlayPresented)
        let displayID = try XCTUnwrap(provider.targets.first?.displayID)
        let snapshot = makeImage()
        provider.emit(.image(displayID: displayID, image: snapshot))
        drainMainRunLoop()

        XCTAssertEqual(controller.appliedSnapshotCount, 1)
        XCTAssertFalse(controller.isOverlayPresented, "冻结像素完成后仍须等待菜单窗口几何")
        XCTAssertFalse(controller.isMagnifierLensPanelPresented)

        enumeration.release()
        wait(for: [enumeration.returned], timeout: 1)
        drainMainRunLoop()
        XCTAssertTrue(controller.isOverlayPresented)

        let view = try XCTUnwrap(controller.activeSelectionViews.first {
            $0.window?.screen?.frame.contains(mousePoint) == true
        })
        let window = try XCTUnwrap(view.window)
        let selection = MenuSelectionTrackingDelegate()
        view.delegate = selection
        let eventPoint = window.convertPoint(fromScreen: mousePoint)
        // 展示后直接点击，不能依赖额外 mouseMoved 才识别已有菜单。
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: eventPoint, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            ))
            if type == .leftMouseDown { view.mouseDown(with: event) }
            else { view.mouseUp(with: event) }
        }
        XCTAssertEqual(selection.windowID, menu.windowID)
    }

    func testFrozenDesktopAcceptsDragAboveHighCardWhileWindowBoundsArePending() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let popup = DetectedWindow(name: "Card", windowID: 42, layer: 2006,
                                   frame: CGRect(x: 60, y: 40, width: 90, height: 70), isTransientCard: true)
        let provider = ControlledScreenSnapshotProvider()
        let enumeration = ControlledWindowEnumeration(windows: [popup])
        let controller = OverlayWindowController(
            snapshotProvider: provider, windowSnapshotLoader: { enumeration.load($0) },
            readWindowInventory: { displays, pointer in
                .init(entries: [.init(pid: 42, id: 42, layer: popup.layer, frame: popup.frame, alpha: 1, name: popup.name)],
                      displays: displays, pointer: pointer)
            },
            focusSensitiveDisplaysProvider: { Set($0.prefix(1).map(\.displayID)) },
            eventTrackingStateProvider: { false }, modalWindowProvider: { nil }, onComplete: { _ in }
        )
        defer { enumeration.release(); controller.cancel() }
        controller.activate()
        wait(for: [enumeration.started], timeout: 1)
        provider.emit(.image(displayID: try XCTUnwrap(provider.targets.first?.displayID), image: makeImage()))
        drainMainRunLoop()
        let view = try XCTUnwrap(controller.activeSelectionViews.first { $0.window?.screen == screen })
        let window = try XCTUnwrap(view.window)
        XCTAssertTrue(controller.isSelectionInteractive)
        XCTAssertFalse(view.mayActivateAppForCursor)
        XCTAssertGreaterThan(window.level.rawValue, popup.layer)
        XCTAssertEqual((window as? NSPanel)?.becomesKeyOnlyIfNeeded, true)
        let start = window.convertPoint(fromScreen: CGPoint(x: popup.frame.midX, y: screen.frame.maxY - popup.frame.midY))
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil,
                                             eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, at: start))
        view.mouseUp(with: try event(.leftMouseUp, at: start))
        XCTAssertTrue(view.hasReleasedWindowClick)
        XCTAssertFalse(controller.hasActiveEditor)

        // 在枚举返回前，新手势应能立即转为手动拖选，旧的点选不得补发。
        view.mouseDown(with: try event(.leftMouseDown, at: start))
        let end = CGPoint(x: start.x + 30, y: start.y + 25)
        view.mouseDragged(with: try event(.leftMouseDragged, at: end))
        view.mouseUp(with: try event(.leftMouseUp, at: end))
        XCTAssertEqual(view.currentSelectionRect?.size, CGSize(width: 30, height: 25))
        XCTAssertFalse(view.hasReleasedWindowClick)
        XCTAssertTrue(controller.hasActiveEditor)
        XCTAssertEqual((window as? NSPanel)?.becomesKeyOnlyIfNeeded, false)
        enumeration.release()
        wait(for: [enumeration.returned], timeout: 1)
        drainMainRunLoop()
        XCTAssertTrue(controller.hasActiveEditor)
        XCTAssertEqual(view.currentSelectionRect?.size, CGSize(width: 30, height: 25))
        XCTAssertEqual(provider.captureCount, 1)
    }

    func testWindowChangesKeepOriginalPixelsAndResolveEarlyClickAtPressedPoint() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        // 把目标放到当前指针的另一半屏幕，确保补发的是原按下位置。
        let top = NSEvent.mouseLocation.y > screen.frame.midY ? screen.frame.height - 120 : 50
        let frame = CGRect(x: 80, y: top, width: 90, height: 70)
        func entry(_ id: CGWindowID, _ frame: CGRect) -> WindowDetector.Entry {
            .init(pid: 42, id: id, layer: 0, frame: frame, alpha: 1, name: "App")
        }
        let kept = entry(1, frame), moved = entry(2, frame.offsetBy(dx: 120, dy: 0)), closed = entry(3, frame.offsetBy(dx: 240, dy: 0))
        let provider = ControlledScreenSnapshotProvider()
        let enumeration = ControlledWindowEnumeration(windows: [kept.target, moved.target, closed.target])
        var reads = 0
        let controller = OverlayWindowController(snapshotProvider: provider, windowSnapshotLoader: { enumeration.load($0) },
            readWindowInventory: { displays, pointer in
                reads += 1
                let after = entry(2, moved.frame.offsetBy(dx: 50, dy: 10))
                return .init(entries: reads == 1 ? [kept, moved, closed] : [kept, after], displays: displays, pointer: pointer)
            }, eventTrackingStateProvider: { false }, modalWindowProvider: { nil }, onComplete: { _ in })
        defer { enumeration.release(); controller.cancel() }
        controller.activate()
        wait(for: [enumeration.started], timeout: 1)
        let desktop = makeImage()
        provider.emit(.image(displayID: try XCTUnwrap(provider.targets.first?.displayID), image: desktop))
        drainMainRunLoop()
        let view = try XCTUnwrap(controller.activeSelectionViews.first { $0.window?.screen == screen })
        let window = try XCTUnwrap(view.window)
        let tracking = MenuSelectionTrackingDelegate()
        view.delegate = tracking
        let point = window.convertPoint(fromScreen: CGPoint(x: frame.midX, y: screen.frame.maxY - frame.midY))
        try click(view, at: point)
        XCTAssertTrue(view.hasReleasedWindowClick)
        enumeration.release()
        wait(for: [enumeration.returned], timeout: 1)
        drainMainRunLoop()
        XCTAssertEqual(tracking.windowID, kept.id)
        XCTAssertEqual(tracking.completedRect?.size, kept.frame.size)
        XCTAssertNil(view.windowDetector?.windowAt(cgPoint: CGPoint(x: moved.frame.midX, y: moved.frame.midY)))
        XCTAssertNil(view.windowDetector?.windowAt(cgPoint: CGPoint(x: closed.frame.midX, y: closed.frame.midY)))
        XCTAssertEqual(provider.captureCount, 1)
        XCTAssertTrue(view.backgroundSnapshot?.cgImagePreservingBacking() === desktop)
    }

    func testNativeMenuCanBeClickedWhileAnotherApplicationIsStillEnumerating() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let frame = CGRect(x: 90, y: 70, width: 120, height: 80)
        let menu = WindowDetector.Entry(pid: 10, id: 101, layer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
                                        frame: frame, alpha: 1, name: "Menu")
        let other = WindowDetector.Entry(pid: 20, id: 102, layer: 0, frame: frame.insetBy(dx: -40, dy: -40),
                                         alpha: 1, name: "Document")
        let provider = ControlledScreenSnapshotProvider()
        let slow = ControlledWindowEnumeration(windows: [other.target])
        let controller = OverlayWindowController(snapshotProvider: provider, windowSnapshotLoader: { inventory in
                if inventory.entries.map(\.id) == [menu.id] { return .success([menu.target]) }
                return slow.load(inventory)
            }, readWindowInventory: { displays, pointer in
                .init(entries: [menu, other], displays: displays, pointer: pointer)
            }, focusSensitiveDisplaysProvider: { Set($0.prefix(1).map(\.displayID)) },
            eventTrackingStateProvider: { false }, modalWindowProvider: { nil }, onComplete: { _ in })
        defer { slow.release(); controller.cancel() }
        controller.activate()
        wait(for: [slow.started], timeout: 1)
        provider.emit(.image(displayID: try XCTUnwrap(provider.targets.first?.displayID), image: makeImage()))
        drainMainRunLoop()
        let view = try XCTUnwrap(controller.activeSelectionViews.first { $0.window?.screen == screen })
        let selection = MenuSelectionTrackingDelegate()
        view.delegate = selection
        let window = try XCTUnwrap(view.window)
        let point = window.convertPoint(fromScreen: CGPoint(x: frame.midX, y: screen.frame.maxY - frame.midY))
        try click(view, at: point)
        XCTAssertEqual(selection.windowID, menu.id)
        XCTAssertEqual(selection.completedRect?.size, frame.size)
    }

    func testWindowEnumerationAfterDeadlineCannotReplayReleasedClick() throws {
        _ = NSApplication.shared
        let popup = WindowDetector.Entry(pid: 10, id: 42, layer: 0, frame: CGRect(x: 30, y: 30, width: 80, height: 60),
                                         alpha: 1, name: "Popover")
        let slow = ControlledWindowEnumeration(windows: [popup.target])
        let provider = ControlledScreenSnapshotProvider()
        let controller = OverlayWindowController(snapshotProvider: provider, windowSnapshotLoader: { slow.load($0) },
            readWindowInventory: { displays, pointer in .init(entries: [popup], displays: displays, pointer: pointer) },
            snapshotTimeout: 0.25, eventTrackingStateProvider: { false }, modalWindowProvider: { nil }, onComplete: { _ in })
        defer { slow.release(); controller.cancel() }
        controller.activate()
        wait(for: [slow.started], timeout: 1)
        provider.emit(.image(displayID: try XCTUnwrap(provider.targets.first?.displayID), image: makeImage()))
        provider.emit(.finished)
        drainMainRunLoop()
        let view = try XCTUnwrap(controller.activeSelectionViews.first)
        let screen = try XCTUnwrap(view.window?.screen)
        try click(view, at: CGPoint(x: popup.frame.midX, y: screen.frame.height - popup.frame.midY))
        XCTAssertTrue(view.hasReleasedWindowClick)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.30))
        slow.release()
        wait(for: [slow.returned], timeout: 1)
        drainMainRunLoop()
        XCTAssertFalse(view.hasReleasedWindowClick)
        XCTAssertNil(view.windowDetector?.windowAt(cgPoint: CGPoint(x: popup.frame.midX, y: popup.frame.midY)))
        XCTAssertTrue(controller.isSelectionInteractive)
        XCTAssertFalse(controller.hasActiveEditor)
    }

    private func click(_ view: SelectionView, at point: NSPoint) throws {
        let window = try XCTUnwrap(view.window)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                        windowNumber: window.windowNumber, context: nil,
                                                        eventNumber: 1, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { view.mouseDown(with: event) }
            else { view.mouseUp(with: event) }
        }
    }

    func testLateCardRaisesAlreadyVisibleOverlayAndClickUsesThePressedPoint() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) })
        let primaryHeight = try XCTUnwrap(NSScreen.screens.first?.frame.height)
        let location = NSEvent.mouseLocation
        let cgPoint = CGPoint(x: location.x, y: primaryHeight - location.y)
        let card = DetectedWindow(name: "Card", windowID: 101, layer: 2006,
                                  frame: CGRect(x: cgPoint.x - 4, y: cgPoint.y - 4, width: 8, height: 8), isTransientCard: true)
        let host = DetectedWindow(name: "App", windowID: 102, layer: 0,
                                  frame: CGRect(x: screen.frame.minX, y: primaryHeight - screen.frame.maxY,
                                                width: screen.frame.width, height: screen.frame.height))
        let enumeration = ControlledWindowEnumeration(windows: [card, host])
        let controller = OverlayWindowController(snapshotProvider: ControlledScreenSnapshotProvider(),
                                                 windowSnapshotLoader: { enumeration.load($0) },
                                                 focusSensitiveDisplaysProvider: { _ in [] },
                                                 onComplete: { _ in })
        defer { enumeration.release(); controller.cancel() }
        controller.activate()
        let view = try XCTUnwrap(controller.activeSelectionViews.first { $0.window?.screen == screen })
        let window = try XCTUnwrap(view.window)
        XCTAssertEqual(window.level, .screenSaver)
        enumeration.release()
        wait(for: [enumeration.returned], timeout: 1)
        drainMainRunLoop()
        XCTAssertEqual(window.level.rawValue, 2007)
        let delegate = MenuSelectionTrackingDelegate()
        view.delegate = delegate
        let clicked = CGPoint(x: screen.frame.midX > location.x ? screen.frame.maxX - 10 : screen.frame.minX + 10,
                              y: screen.frame.midY)
        let point = window.convertPoint(fromScreen: clicked)
        // 不投递移动事件，按下位置仍须重新命中真实的下方窗口。
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                        windowNumber: window.windowNumber, context: nil,
                                                        eventNumber: 1, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
        XCTAssertEqual(delegate.windowID, host.windowID)
    }

    func testClickOnBackgroundHostResolvesToItsPopupAtTheOriginalPressedPoint() throws {
        _ = NSApplication.shared
        let controller = OverlayWindowController(
            snapshotProvider: ControlledScreenSnapshotProvider(), windowSnapshotLoader: { _ in .success([]) },
            focusSensitiveDisplaysProvider: { _ in [] }, onComplete: { _ in }
        )
        defer { controller.cancel() }
        controller.activate()
        let view = try XCTUnwrap(controller.activeSelectionViews.first)
        let window = try XCTUnwrap(view.window)
        let mouse = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let pressed = NSPoint(x: mouse.x < view.bounds.midX ? view.bounds.maxX - 80 : 80, y: view.bounds.midY)
        let screenPoint = window.convertPoint(toScreen: pressed)
        let primaryHeight = try XCTUnwrap(NSScreen.screens.first?.frame.height)
        let host = DetectedWindow(name: "App", windowID: 70, layer: 0, frame: CGRect(
            x: screenPoint.x - 60, y: primaryHeight - screenPoint.y - 60, width: 120, height: 120))
        let popup = DetectedWindow(name: "App", windowID: 70, layer: 0, frame: host.frame.insetBy(dx: 40, dy: 40),
                                   requiresCompositedScreenBackdrop: true, isTransientCard: true)
        let detector = WindowDetector()
        let other = DetectedWindow(name: "Other", windowID: 71, layer: 0,
                                   frame: host.frame.offsetBy(dx: host.frame.width, dy: 0))
        detector.apply([host, other], unrefinedWindowIDs: [host.windowID, other.windowID])
        view.windowDetector = detector
        let selection = MenuSelectionTrackingDelegate()
        view.delegate = selection
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: pressed, modifierFlags: [],
                                                        timestamp: 0, windowNumber: window.windowNumber,
                                                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
        XCTAssertNil(selection.windowID)
        // 另一应用仍在识别时，原按下位置的弹窗已经就绪，这次点选就应完成。
        detector.apply([popup, host, other], unrefinedWindowIDs: [other.windowID])
        view.refreshHoverAtCurrentMouseLocation()
        XCTAssertEqual(selection.windowID, popup.windowID)
        XCTAssertEqual(view.currentSelectionRect?.size, popup.frame.size)
    }

    func testSensitiveEventTrackingMenuWaitsForEnumerationBeforeDismissal() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        let enumeration = ControlledWindowEnumeration(windows: [])
        var eventTrackingIsActive = true
        var dismissalCount = 0
        let controller = OverlayWindowController(
            snapshotProvider: provider,
            windowSnapshotLoader: { enumeration.load($0) },
            focusSensitiveDisplaysProvider: { Set($0.map(\.displayID)) },
            eventTrackingStateProvider: { eventTrackingIsActive },
            eventTrackingDismissal: {
                dismissalCount += 1
                eventTrackingIsActive = false
            },
            modalWindowProvider: { nil },
            onComplete: { _ in }
        )
        defer {
            enumeration.release()
            controller.cancel()
        }

        controller.activate()
        wait(for: [enumeration.started], timeout: 1)
        XCTAssertFalse(provider.targets.isEmpty)
        for target in provider.targets {
            provider.emit(.image(displayID: target.displayID, image: makeImage()))
        }
        drainMainRunLoop()

        // 本应用自己的菜单同样要保留到枚举结束，不能只等像素就提前关闭。
        XCTAssertTrue(eventTrackingIsActive)
        XCTAssertEqual(dismissalCount, 0)
        XCTAssertFalse(controller.isOverlayPresented)

        enumeration.release()
        wait(for: [enumeration.returned], timeout: 1)
        drainMainRunLoop()

        XCTAssertFalse(eventTrackingIsActive)
        XCTAssertEqual(dismissalCount, 1)
        XCTAssertTrue(controller.isOverlayPresented)
    }

    func testSensitiveMenuWaitsForPixelsAfterEnumeration() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        let enumeration = ControlledWindowEnumeration(windows: [])
        let controller = OverlayWindowController(
            snapshotProvider: provider,
            windowSnapshotLoader: { enumeration.load($0) },
            focusSensitiveDisplaysProvider: { Set($0.prefix(1).map(\.displayID)) },
            eventTrackingStateProvider: { false },
            modalWindowProvider: { nil },
            onComplete: { _ in }
        )
        defer {
            enumeration.release()
            controller.cancel()
        }

        enumeration.release()
        controller.activate()
        wait(for: [enumeration.returned], timeout: 1)
        drainMainRunLoop()
        XCTAssertFalse(controller.isOverlayPresented, "窗口几何完成前后都不能用未冻结桌面遮住菜单")
        XCTAssertFalse(controller.isMagnifierLensPanelPresented)

        let displayID = try XCTUnwrap(provider.targets.first?.displayID)
        let snapshot = makeImage()
        provider.emit(.image(displayID: displayID, image: snapshot))
        drainMainRunLoop()
        XCTAssertTrue(controller.isOverlayPresented)
        let view = try XCTUnwrap(controller.activeSelectionViews.first {
            ($0.window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        })
        let background = try XCTUnwrap(view.backgroundSnapshot)
        XCTAssertTrue(background.cgImage(forProposedRect: nil, context: nil, hints: nil) === snapshot)
    }

    func testCancellingSensitiveMenuPreparationRejectsLatePixelsAndEnumeration() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        let enumeration = ControlledWindowEnumeration(windows: [])
        var completionCount = 0
        let controller = OverlayWindowController(
            snapshotProvider: provider,
            windowSnapshotLoader: { enumeration.load($0) },
            focusSensitiveDisplaysProvider: { Set($0.prefix(1).map(\.displayID)) },
            eventTrackingStateProvider: { false },
            modalWindowProvider: { nil },
            onComplete: { _ in completionCount += 1 }
        )
        defer {
            enumeration.release()
            controller.cancel()
        }

        controller.activate()
        wait(for: [enumeration.started], timeout: 1)
        let displayID = try XCTUnwrap(provider.targets.first?.displayID)
        controller.cancel()
        provider.emit(.image(displayID: displayID, image: makeImage()))
        enumeration.release()
        wait(for: [enumeration.returned], timeout: 1)
        drainMainRunLoop()

        XCTAssertTrue(controller.isCaptureSessionEnded)
        XCTAssertFalse(controller.isOverlayPresented)
        XCTAssertTrue(controller.activeSelectionViews.isEmpty)
        XCTAssertFalse(controller.isMagnifierLensPanelPresented)
        XCTAssertEqual(controller.appliedSnapshotCount, 0)
        XCTAssertEqual(completionCount, 1)
    }

    func testLegacyDisabledMagnifierPreferenceIsIgnored() {
        _ = NSApplication.shared
        let key = "magnifierLensPanelEnabled"
        let previousValue = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        defer {
            if let previousValue {
                UserDefaults.standard.set(previousValue, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let controller = OverlayWindowController(
            snapshotProvider: ControlledScreenSnapshotProvider(delay: 2),
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        controller.activate()
        defer { controller.cancel() }

        XCTAssertTrue(controller.isMagnifierLensPanelPresented)
    }

    func testLegacyDisabledDemoModePreferenceIsIgnoredForPooledOverlays() {
        _ = NSApplication.shared
        let key = "demoMode"
        let previousValue = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        defer {
            if let previousValue {
                UserDefaults.standard.set(previousValue, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let controller = OverlayWindowController(
            snapshotProvider: ControlledScreenSnapshotProvider(),
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        controller.activate()
        let panels = controller.activeSelectionViews.compactMap(\.window)
        XCTAssertFalse(panels.isEmpty)
        XCTAssertTrue(panels.allSatisfy { $0.sharingType == .readOnly })
        controller.cancel()

        XCTAssertTrue(
            panels.allSatisfy { $0.sharingType == .readOnly },
            "Recycled overlay surfaces must stay visible to running recorders"
        )

        let reusedController = OverlayWindowController(
            snapshotProvider: ControlledScreenSnapshotProvider(),
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        reusedController.activate()
        XCTAssertTrue(reusedController.activeSelectionViews.allSatisfy {
            $0.window?.sharingType == .readOnly
        })
        reusedController.cancel()
    }

    func testRShortcutIsHandledWhileSnapshotPreparationIsPending() throws {
        _ = NSApplication.shared
        let previousAspectRatio = Defaults.hasSelectionAspectRatio
            ? Defaults.selectionAspectRatio
            : nil
        Defaults.clearSelectionAspectRatio()

        let provider = ControlledScreenSnapshotProvider(delay: 2)
        let controller = OverlayWindowController(
            snapshotProvider: provider,
            windowSnapshotLoader: { _ in
                Thread.sleep(forTimeInterval: 2)
                return .success([])
            },
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        defer {
            controller.cancel()
            if let previousAspectRatio {
                Defaults.selectionAspectRatio = previousAspectRatio
            } else {
                Defaults.clearSelectionAspectRatio()
            }
        }

        controller.activate()
        let selectionView = try XCTUnwrap(
            controller.activeSelectionViews.first(where: { $0.window?.isKeyWindow == true })
        )
        XCTAssertTrue(selectionView.window?.firstResponder === selectionView)
        let windowNumber = try XCTUnwrap(selectionView.window?.windowNumber)
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber,
                context: nil,
                characters: "r",
                charactersIgnoringModifiers: "r",
                isARepeat: false,
                keyCode: 15
            )
        )

        NSApp.sendEvent(event)
        drainMainRunLoop()

        XCTAssertEqual(
            try XCTUnwrap(selectionView.aspectRatio),
            try XCTUnwrap(Defaults.selectionAspectRatioPresets.first),
            accuracy: 0.000_001
        )
    }

    func testFShortcutTogglesMagnifierColorFormat() throws {
        _ = NSApplication.shared
        let controller = OverlayWindowController(
            snapshotProvider: ControlledScreenSnapshotProvider(delay: 2),
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        controller.activate()
        defer { controller.cancel() }

        let selectionView = try XCTUnwrap(
            controller.activeSelectionViews.first(where: { $0.window?.isKeyWindow == true })
        )
        let windowNumber = try XCTUnwrap(selectionView.window?.windowNumber)

        func sendF(isARepeat: Bool = false) throws {
            let event = try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: windowNumber,
                    context: nil,
                    characters: "f",
                    charactersIgnoringModifiers: "f",
                    isARepeat: isARepeat,
                    keyCode: 3
                )
            )
            NSApp.sendEvent(event)
            drainMainRunLoop()
        }

        XCTAssertEqual(controller.currentMagnifierLensPanelFormat, .hex)
        try sendF()
        XCTAssertEqual(controller.currentMagnifierLensPanelFormat, .rgb)
        try sendF(isARepeat: true)
        XCTAssertEqual(controller.currentMagnifierLensPanelFormat, .rgb)
        try sendF()
        XCTAssertEqual(controller.currentMagnifierLensPanelFormat, .hex)
    }

    func testCaptureStartsWithCrosshairAndPointerEventsKeepIt() throws {
        _ = NSApplication.shared
        let originalCursor = NSCursor.current
        let controller = OverlayWindowController(
            snapshotProvider: ControlledScreenSnapshotProvider(delay: 2),
            windowSnapshotLoader: { _ in .success([]) },
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        defer {
            controller.cancel()
            originalCursor.set()
        }

        controller.activate()
        XCTAssertEqual(NSCursor.current, NSCursor.crosshair)
        let selectionView = try XCTUnwrap(
            controller.activeSelectionViews.first(where: { $0.window?.isKeyWindow == true })
        )
        let windowNumber = try XCTUnwrap(selectionView.window?.windowNumber)
        let mouseMoved = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .mouseMoved,
                location: NSPoint(x: 100, y: 100),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 0,
                pressure: 0
            )
        )
        let mouseDown = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 100, y: 100),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
        let mouseDragged = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: NSPoint(x: 160, y: 140),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 1
            )
        )

        NSCursor.crosshair.set()
        selectionView.mouseMoved(with: mouseMoved)
        XCTAssertEqual(NSCursor.current, NSCursor.crosshair)

        NSCursor.openHand.set()
        selectionView.mouseDown(with: mouseDown)
        XCTAssertEqual(NSCursor.current, NSCursor.crosshair)

        NSCursor.closedHand.set()
        selectionView.mouseDragged(with: mouseDragged)
        XCTAssertEqual(NSCursor.current, NSCursor.crosshair)
    }

    func testSelectedHandlesUseDirectionalResizeCursorsForHoverAndDrag() throws {
        _ = NSApplication.shared
        let originalCursor = NSCursor.current
        let selectionView = SelectionView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        defer { originalCursor.set() }

        let selectionRect = NSRect(x: 100, y: 80, width: 240, height: 180)
        selectionView.updateSelectionRect(selectionRect)
        selectionView.selectionLocked = true
        let positions = SelectionView.handlePositions(for: selectionRect)
        let handles = SelectionView.HandlePosition.allCases
        // These events are delivered directly to the view, so presenting a
        // real window only adds WindowServer cursor-rect work. Keeping the
        // test off-screen makes the AppKit unit test deterministic in CI.
        let windowNumber = 0

        for (index, handle) in handles.enumerated() {
            let event = try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: .mouseMoved,
                    location: positions[index],
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: windowNumber,
                    context: nil,
                    eventNumber: index,
                    clickCount: 0,
                    pressure: 0
                )
            )
            NSCursor.crosshair.set()
            selectionView.mouseMoved(with: event)
            XCTAssertEqual(
                NSCursor.current,
                SelectionView.cursorForHandle(handle),
                "Handle \(handle) should use its directional resize cursor"
            )
        }

        let draggedHandle = SelectionView.HandlePosition.topRight
        let mouseDown = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: positions[1],
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber,
                context: nil,
                eventNumber: 20,
                clickCount: 1,
                pressure: 1
            )
        )
        let draggedPoint = NSPoint(x: positions[1].x + 30, y: positions[1].y + 20)
        let mouseDragged = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: draggedPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber,
                context: nil,
                eventNumber: 21,
                clickCount: 1,
                pressure: 1
            )
        )

        selectionView.mouseDown(with: mouseDown)
        XCTAssertEqual(NSCursor.current, SelectionView.cursorForHandle(draggedHandle))
        NSCursor.crosshair.set()
        selectionView.mouseDragged(with: mouseDragged)
        XCTAssertEqual(
            NSCursor.current,
            SelectionView.cursorForHandle(draggedHandle),
            "Dragging an existing handle must not restore the initial crosshair"
        )
    }

    func testAnnotationCanvasPreservesOuterSelectionResizeCursors() throws {
        _ = NSApplication.shared
        let originalCursor = NSCursor.current
        let selectionView = SelectionView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        defer { originalCursor.set() }

        let selectionRect = NSRect(x: 100, y: 80, width: 240, height: 180)
        selectionView.updateSelectionRect(selectionRect)
        selectionView.selectionLocked = true

        let canvas = EditCanvasView(frame: selectionRect)
        canvas.hostSelectionView = selectionView
        selectionView.addSubview(canvas)
        canvas.activeTool = .rectangle

        func canvasEvent(
            type: NSEvent.EventType,
            point: NSPoint,
            eventNumber: Int
        ) throws -> NSEvent {
            let locationInWindow = canvas.convert(point, to: selectionView)
            return try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: locationInWindow,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                eventNumber: eventNumber,
                clickCount: type == .mouseMoved ? 0 : 1,
                pressure: type == .mouseMoved ? 0 : 1
            ))
        }

        // Commit a real mark first so this follows the exact event-routing
        // transition from the regression video.
        let markStart = NSPoint(x: 70, y: 55)
        let markEnd = NSPoint(x: 165, y: 125)
        canvas.mouseDown(with: try canvasEvent(type: .leftMouseDown, point: markStart, eventNumber: 1))
        canvas.mouseDragged(with: try canvasEvent(type: .leftMouseDragged, point: markEnd, eventNumber: 2))
        canvas.mouseUp(with: try canvasEvent(type: .leftMouseUp, point: markEnd, eventNumber: 3))
        XCTAssertTrue(canvas.canUndo, "The test must reach the post-annotation state")

        let inwardOffsets: [SelectionView.HandlePosition: NSPoint] = [
            .topLeft: NSPoint(x: 2, y: -2),
            .topRight: NSPoint(x: -2, y: -2),
            .bottomLeft: NSPoint(x: 2, y: 2),
            .bottomRight: NSPoint(x: -2, y: 2),
            .topCenter: NSPoint(x: 0, y: -2),
            .bottomCenter: NSPoint(x: 0, y: 2),
            .leftCenter: NSPoint(x: 2, y: 0),
            .rightCenter: NSPoint(x: -2, y: 0),
        ]
        let positions = SelectionView.handlePositions(for: selectionRect)

        for (index, handle) in SelectionView.HandlePosition.allCases.enumerated() {
            let offset = try XCTUnwrap(inwardOffsets[handle])
            let hostPoint = NSPoint(
                x: positions[index].x + offset.x,
                y: positions[index].y + offset.y
            )
            let canvasPoint = canvas.convert(hostPoint, from: selectionView)
            NSCursor.arrow.set()
            canvas.mouseMoved(with: try canvasEvent(
                type: .mouseMoved,
                point: canvasPoint,
                eventNumber: 10 + index
            ))
            XCTAssertEqual(
                NSCursor.current,
                SelectionView.cursorForHandle(handle),
                "Canvas tracking must preserve the outer cursor for \(handle)"
            )
        }

        // Crossing out of the canvas at a frame handle also emits
        // mouseExited; that event must not flash the arrow cursor.
        let topCenter = positions[4]
        let outsideCanvasPoint = canvas.convert(
            NSPoint(x: topCenter.x, y: topCenter.y + 2),
            from: selectionView
        )
        NSCursor.arrow.set()
        canvas.mouseExited(with: try canvasEvent(
            type: .mouseMoved,
            point: outsideCanvasPoint,
            eventNumber: 30
        ))
        XCTAssertEqual(
            NSCursor.current,
            SelectionView.cursorForHandle(.topCenter),
            "Leaving the canvas through a frame handle must preserve its resize cursor"
        )
    }

    func testExistingSelectionAdjustmentDoesNotRestoreMagnifier() throws {
        _ = NSApplication.shared
        let controller = OverlayWindowController(
            snapshotProvider: ControlledScreenSnapshotProvider(delay: 2),
            windowSnapshotLoader: { _ in .success([]) },
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        controller.activate()
        defer { controller.cancel() }

        XCTAssertTrue(controller.isMagnifierLensPanelPresented)
        let selectionView = try XCTUnwrap(
            controller.activeSelectionViews.first(where: { $0.window?.isKeyWindow == true })
        )
        controller.selectionDidComplete(
            rect: NSRect(x: 100, y: 100, width: 200, height: 150),
            inView: selectionView,
            isWindowSelection: false,
            windowID: nil
        )
        XCTAssertFalse(controller.isMagnifierLensPanelPresented)

        controller.selectionDidStart(reason: .existingSelectionAdjustment)
        XCTAssertFalse(
            controller.isMagnifierLensPanelPresented,
            "Adjusting a completed selection must not restore the startup magnifier"
        )
    }

    func testCaptureReassertsCrosshairAfterTriggerModifierReleaseWithoutMouseMovement() {
        _ = NSApplication.shared
        let originalCursor = NSCursor.current
        let controller = OverlayWindowController(
            snapshotProvider: ControlledScreenSnapshotProvider(delay: 2),
            windowSnapshotLoader: { _ in .success([]) },
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        defer {
            controller.cancel()
            originalCursor.set()
        }

        controller.activate()
        // The overlay activates capcap, then registers and invalidates a
        // full-view crosshair cursor rect, so the crosshair should be visible
        // without any mouse movement.
        XCTAssertEqual(NSCursor.current, NSCursor.crosshair)
    }

    func testCursorChipIsExcludedFromScreenSnapshots() {
        _ = NSApplication.shared
        let chip = CursorChipWindow()

        XCTAssertEqual(chip.sharingType, .none)
        chip.close()
    }

    func testEventTrackingCaptureWaitsForSnapshotBeforeDismissingPopup() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        var eventTrackingIsActive = true
        var dismissalCount = 0
        let controller = OverlayWindowController(
            snapshotProvider: provider,
            windowSnapshotLoader: { _ in .success([]) },
            focusSensitiveDisplaysProvider: { _ in [] },
            eventTrackingStateProvider: { eventTrackingIsActive },
            eventTrackingDismissal: {
                dismissalCount += 1
                eventTrackingIsActive = false
            },
            onComplete: { _ in }
        )

        controller.activate()

        XCTAssertFalse(controller.isOverlayPresented)
        XCTAssertEqual(dismissalCount, 0)

        for target in provider.targets { provider.emit(.image(displayID: target.displayID, image: makeImage())) }
        drainMainRunLoop()

        XCTAssertEqual(dismissalCount, 1)
        XCTAssertTrue(controller.isOverlayPresented)
        XCTAssertEqual(controller.appliedSnapshotCount, provider.targets.count)
        controller.cancel()
    }

    func testApplicationModalCaptureWaitsForSnapshotBeforeAbortingModal() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        let modalWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        modalWindow.isReleasedWhenClosed = false
        var activeModalWindow: NSWindow? = modalWindow
        var dismissedModalWindow: NSWindow?
        let controller = OverlayWindowController(
            snapshotProvider: provider,
            windowSnapshotLoader: { _ in .success([]) },
            focusSensitiveDisplaysProvider: { _ in [] },
            modalWindowProvider: { activeModalWindow },
            modalWindowDismissal: { window in
                dismissedModalWindow = window
                if activeModalWindow === window {
                    activeModalWindow = nil
                }
            },
            onComplete: { _ in }
        )
        defer {
            controller.cancel()
            modalWindow.close()
        }

        controller.activate()

        XCTAssertFalse(controller.isOverlayPresented)
        XCTAssertNil(dismissedModalWindow)

        for target in provider.targets { provider.emit(.image(displayID: target.displayID, image: makeImage())) }
        drainMainRunLoop()

        XCTAssertTrue(dismissedModalWindow === modalWindow)
        XCTAssertNil(activeModalWindow)
        XCTAssertTrue(controller.isOverlayPresented)
        XCTAssertEqual(controller.appliedSnapshotCount, provider.targets.count)
    }

    func testApplicationModalWithoutSnapshotAbortsBeforePresentingOverlay() {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        let modalWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        modalWindow.isReleasedWhenClosed = false
        var activeModalWindow: NSWindow? = modalWindow
        var dismissalCount = 0
        let controller = OverlayWindowController(
            postCaptureAction: .record,
            snapshotProvider: provider,
            windowSnapshotLoader: { _ in .success([]) },
            focusSensitiveDisplaysProvider: { _ in [] },
            modalWindowProvider: { activeModalWindow },
            modalWindowDismissal: { window in
                dismissalCount += 1
                if activeModalWindow === window {
                    activeModalWindow = nil
                }
            },
            onComplete: { _ in }
        )
        defer {
            controller.cancel()
            modalWindow.close()
        }

        controller.activate()
        drainMainRunLoop()

        XCTAssertEqual(provider.captureCount, 0)
        XCTAssertEqual(dismissalCount, 1)
        XCTAssertNil(activeModalWindow)
        XCTAssertTrue(controller.isOverlayPresented)
    }

    func testSelectionWaitsWithoutBlockingAndResumesWhenItsSnapshotArrives() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        let controller = OverlayWindowController(snapshotProvider: provider, focusSensitiveDisplaysProvider: { _ in [] }, onComplete: { _ in })
        controller.activate()
        controller.confirmFromKeyboard()

        let selectionView = try XCTUnwrap(controller.activeSelectionViews.first)
        let displayID = try XCTUnwrap(provider.targets.first?.displayID)
        controller.selectionDidComplete(
            rect: selectionRect(in: selectionView),
            inView: selectionView,
            isWindowSelection: false,
            windowID: nil
        )

        XCTAssertTrue(controller.isWaitingForSnapshot)
        XCTAssertFalse(controller.hasActiveEditor)
        XCTAssertEqual(selectionView.window?.backgroundColor, .clear)

        provider.emit(.image(displayID: displayID, image: makeImage()))
        drainMainRunLoop()

        XCTAssertFalse(controller.isWaitingForSnapshot)
        XCTAssertTrue(controller.hasActiveEditor)
        XCTAssertEqual(controller.appliedSnapshotCount, 1)
        controller.cancel()
    }

    func testConfirmAfterSelectionWaitsForPixelsAndDeliversOnce() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        var images = [NSImage]()
        let controller = OverlayWindowController(
            snapshotProvider: provider, windowSnapshotLoader: { _ in .success([]) },
            focusSensitiveDisplaysProvider: { _ in [] }, onComplete: { image in
                if let image { images.append(image) }
            }
        )
        controller.activate()
        defer { if !controller.isCaptureSessionEnded { controller.cancel() } }
        let view = try XCTUnwrap(controller.activeSelectionViews.first)
        let displayID = try XCTUnwrap(view.window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
        controller.selectionDidComplete(rect: selectionRect(in: view), inView: view, isWindowSelection: false, windowID: nil)
        controller.confirmFromKeyboard()
        controller.confirmFromKeyboard()
        XCTAssertTrue(images.isEmpty)
        provider.emit(.image(displayID: displayID, image: makeImage()))
        drainMainRunLoop()
        XCTAssertEqual(images.count, 1)
        XCTAssertTrue(controller.isCaptureSessionEnded)
    }

    func testMissingSnapshotCallbackTimesOutAndRejectsLateImage() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        let controller = OverlayWindowController(
            snapshotProvider: provider, snapshotTimeout: 0.02, focusSensitiveDisplaysProvider: { _ in [] }, onComplete: { _ in }
        )
        controller.activate()
        let view = try XCTUnwrap(controller.activeSelectionViews.first)
        let displayID = try XCTUnwrap(provider.targets.first?.displayID)
        controller.selectionDidComplete(
            rect: selectionRect(in: view), inView: view,
            isWindowSelection: false, windowID: nil
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(controller.isCaptureSessionEnded)
        XCTAssertFalse(controller.isWaitingForSnapshot)
        provider.emit(.image(displayID: displayID, image: makeImage()))
        drainMainRunLoop()
        XCTAssertFalse(controller.hasActiveEditor)
    }

    func testSlowWindowCaptureFallsBackToFrozenSnapshot() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        let controller = OverlayWindowController(
            snapshotProvider: provider,
            windowSnapshotLoader: { _ in .success([]) },
            windowImageLoader: { _, _ in
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                        continuation.resume(returning: nil)
                    }
                }
            },
            windowCaptureTimeout: 0.02,
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        controller.activate()
        defer { controller.cancel() }
        let view = try XCTUnwrap(controller.activeSelectionViews.first)
        let displayID = try XCTUnwrap(provider.targets.first?.displayID)
        provider.emit(.image(displayID: displayID, image: makeImage()))
        drainMainRunLoop()
        controller.selectionDidComplete(
            rect: selectionRect(in: view), inView: view,
            isWindowSelection: true, windowID: 42
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(controller.isWaitingForWindowCapture)
        XCTAssertTrue(controller.hasActiveEditor)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(controller.hasActiveEditor)
    }

    func testSelectedDisplayFailureEndsSessionWithoutSynchronousFallback() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        var completionCount = 0
        let controller = OverlayWindowController(snapshotProvider: provider, focusSensitiveDisplaysProvider: { _ in [] }) { _ in
            completionCount += 1
        }
        controller.activate()

        let selectionView = try XCTUnwrap(controller.activeSelectionViews.first)
        let displayID = try XCTUnwrap(provider.targets.first?.displayID)
        controller.selectionDidComplete(
            rect: selectionRect(in: selectionView),
            inView: selectionView,
            isWindowSelection: false,
            windowID: nil
        )
        provider.emit(.failure(displayID: displayID, error: TestCaptureError.failed))
        drainMainRunLoop()

        XCTAssertTrue(controller.isCaptureSessionEnded)
        XCTAssertFalse(controller.isOverlayPresented)
        XCTAssertEqual(completionCount, 1)
        XCTAssertEqual(provider.cancellationCount, 1)
    }

    func testFinishedWithoutAnySnapshotClosesOverlayBeforeFirstClick() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        var completionCount = 0
        let controller = OverlayWindowController(snapshotProvider: provider, focusSensitiveDisplaysProvider: { _ in [] }) { _ in
            completionCount += 1
        }
        controller.activate()
        let displayID = try XCTUnwrap(provider.targets.first?.displayID)
        provider.emit(.finished)
        drainMainRunLoop()

        XCTAssertTrue(controller.isCaptureSessionEnded)
        XCTAssertFalse(controller.isOverlayPresented)
        provider.emit(.image(displayID: displayID, image: makeImage()))
        drainMainRunLoop()
        XCTAssertEqual(controller.appliedSnapshotCount, 0)
        XCTAssertEqual(completionCount, 1)
    }

    func testOtherDisplayFailureKeepsSuccessfulDisplaySelectable() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        let controller = OverlayWindowController(
            snapshotProvider: provider, windowSnapshotLoader: { _ in .success([]) },
            focusSensitiveDisplaysProvider: { _ in [] }, onComplete: { _ in }
        )
        defer { controller.cancel() }
        controller.activate()
        guard provider.targets.count > 1 else { throw XCTSkip("需要两块显示器") }
        let view = try XCTUnwrap(controller.activeSelectionViews.first)
        let displayID = try XCTUnwrap(view.window?.screen?.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? CGDirectDisplayID)
        for target in provider.targets where target.displayID != displayID {
            provider.emit(.failure(displayID: target.displayID, error: TestCaptureError.failed))
        }
        provider.emit(.image(displayID: displayID, image: makeImage()))
        provider.emit(.finished)
        drainMainRunLoop()

        controller.selectionDidComplete(rect: selectionRect(in: view), inView: view, isWindowSelection: false, windowID: nil)
        XCTAssertTrue(controller.hasActiveEditor)
        XCTAssertFalse(controller.isCaptureSessionEnded)
    }

    func testCancelDiscardsLateSnapshotCallback() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        var completionCount = 0
        let controller = OverlayWindowController(snapshotProvider: provider, focusSensitiveDisplaysProvider: { _ in [] }) { _ in
            completionCount += 1
        }
        controller.activate()
        let displayID = try XCTUnwrap(provider.targets.first?.displayID)

        controller.cancel()
        provider.emit(.image(displayID: displayID, image: makeImage()))
        drainMainRunLoop()

        XCTAssertEqual(controller.appliedSnapshotCount, 0)
        XCTAssertEqual(provider.cancellationCount, 1)
        XCTAssertEqual(completionCount, 1)
        XCTAssertTrue(controller.isCaptureSessionEnded)
    }

    func testEscapeCancelsWhileSnapshotIsPending() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider(delay: 2)
        var completionCount = 0
        let controller = OverlayWindowController(snapshotProvider: provider, focusSensitiveDisplaysProvider: { _ in [] }) { _ in
            completionCount += 1
        }
        controller.activate()
        let windowNumber = try XCTUnwrap(controller.activeSelectionViews.first?.window?.windowNumber)
        let escape = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber,
                context: nil,
                characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}",
                isARepeat: false,
                keyCode: 53
            )
        )

        NSApp.sendEvent(escape)
        drainMainRunLoop()

        XCTAssertTrue(controller.isCaptureSessionEnded)
        XCTAssertEqual(provider.cancellationCount, 1)
        XCTAssertEqual(completionCount, 1)
    }

    func testEscapeDoesNotCancelCaptureWhileColorSamplerIsActive() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider(delay: 2)
        var completionCount = 0
        let controller = OverlayWindowController(
            snapshotProvider: provider,
            focusSensitiveDisplaysProvider: { _ in [] },
            colorSamplerActiveProvider: { true }
        ) { _ in
            completionCount += 1
        }
        defer { controller.cancel() }
        controller.activate()
        let windowNumber = try XCTUnwrap(controller.activeSelectionViews.first?.window?.windowNumber)
        let escape = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber,
                context: nil,
                characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}",
                isARepeat: false,
                keyCode: 53
            )
        )

        NSApp.sendEvent(escape)
        drainMainRunLoop()

        XCTAssertFalse(controller.isCaptureSessionEnded)
        XCTAssertEqual(provider.cancellationCount, 0)
        XCTAssertEqual(completionCount, 0)
    }

    func testOverlayPanelsAreReusedAcrossSessions() throws {
        _ = NSApplication.shared
        let firstController = OverlayWindowController(
            snapshotProvider: ControlledScreenSnapshotProvider(),
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        firstController.activate()
        let firstPanels = firstController.activeSelectionViews.compactMap(\.window)
        XCTAssertFalse(firstPanels.isEmpty)
        firstController.cancel()

        let secondController = OverlayWindowController(
            snapshotProvider: ControlledScreenSnapshotProvider(),
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        secondController.activate()
        let secondPanels = secondController.activeSelectionViews.compactMap(\.window)

        XCTAssertEqual(firstPanels.count, secondPanels.count)
        XCTAssertTrue(zip(firstPanels, secondPanels).allSatisfy { $0 === $1 })
        secondController.cancel()
    }

    func testOverlaySurfaceCannotBeMovedOrResizedByScreenEdgeDrag() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let panel = OverlayPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.prepareSurface(for: screen)

        XCTAssertFalse(panel.isMovable)
        XCTAssertFalse(panel.isMovableByWindowBackground)
        XCTAssertFalse(panel.styleMask.contains(.resizable))
        XCTAssertEqual(panel.minSize, screen.frame.size)
        XCTAssertEqual(panel.maxSize, screen.frame.size)
        XCTAssertEqual(panel.contentMinSize, screen.frame.size)
        XCTAssertEqual(panel.contentMaxSize, screen.frame.size)
        XCTAssertTrue(panel.delegate === panel)
        XCTAssertEqual(
            panel.windowWillResize(panel, to: NSSize(width: 320, height: 240)),
            screen.frame.size
        )
        // AppKit 复用面板时可能发送零尺寸，程序化请求不会触发上面的拖动约束。
        panel.setFrame(.zero, display: false)
        XCTAssertEqual(panel.frame, screen.frame)
        if let other = NSScreen.screens.dropFirst().first {
            panel.prepareSurface(for: other)
            panel.setFrame(screen.frame, display: false)
            XCTAssertEqual(panel.frame, other.frame)
        }
        panel.close()
    }

    func testScreenParameterChangeCancelsSelectionSession() {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider(delay: 2)
        var completionCount = 0
        let controller = OverlayWindowController(snapshotProvider: provider, focusSensitiveDisplaysProvider: { _ in [] }) { _ in
            completionCount += 1
        }
        controller.activate()

        controller.screenParametersDidChange()

        XCTAssertTrue(controller.isCaptureSessionEnded)
        XCTAssertEqual(provider.cancellationCount, 1)
        XCTAssertEqual(completionCount, 1)
    }

    func testCancelClearsPendingWindowCaptureContinuation() throws {
        _ = NSApplication.shared
        let provider = ControlledScreenSnapshotProvider()
        let controller = OverlayWindowController(
            snapshotProvider: provider,
            windowSnapshotLoader: { _ in .success([]) },
            windowImageLoader: { _, _ in
                try await Task.sleep(for: .seconds(2))
                return nil
            },
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        controller.activate()
        defer { controller.cancel() }
        let selectionView = try XCTUnwrap(controller.activeSelectionViews.first)
        let displayID = try XCTUnwrap(
            selectionView.window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        )
        provider.emit(.image(displayID: displayID, image: makeImage()))
        drainMainRunLoop()

        // Fully visible windows now open the editor from the frozen snapshot.
        // A partially off-screen window must wait for its complete capture.
        var rect = selectionRect(in: selectionView)
        rect.origin.x = -rect.width / 2
        controller.selectionDidComplete(
            rect: rect,
            inView: selectionView,
            isWindowSelection: true,
            windowID: 42
        )
        XCTAssertTrue(controller.isWaitingForWindowCapture)
        XCTAssertFalse(controller.hasActiveEditor)

        controller.cancel()
        drainMainRunLoop()

        XCTAssertFalse(controller.isWaitingForWindowCapture)
        XCTAssertTrue(controller.isCaptureSessionEnded)
        XCTAssertFalse(controller.hasActiveEditor)
    }

    func testSurfaceIsWarmOnlyAfterPresentedFrame() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let panel = OverlayPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let stalePresentationToken = panel.prepareSurface(for: screen)

        XCTAssertFalse(panel.hasPresentedSurface(for: screen))
        XCTAssertTrue(panel.markSurfacePresented(
            for: screen,
            presentationToken: stalePresentationToken
        ))
        XCTAssertTrue(panel.hasPresentedSurface(for: screen))
        panel.invalidatePresentedSurface()
        XCTAssertFalse(panel.hasPresentedSurface(for: screen))
        XCTAssertFalse(panel.markSurfacePresented(
            for: screen,
            presentationToken: stalePresentationToken
        ))
        XCTAssertFalse(panel.hasPresentedSurface(for: screen))
        panel.close()
    }

    private func selectionRect(in view: SelectionView) -> NSRect {
        NSRect(
            x: 10,
            y: 10,
            width: min(100, max(5, view.bounds.width - 20)),
            height: min(80, max(5, view.bounds.height - 20))
        )
    }

    private func makeImage() -> CGImage {
        let context = CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return context.makeImage()!
    }

    private func drainMainRunLoop() {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }

}

private final class DisplayInvalidationTrackingSelectionView: SelectionView {
    private(set) var displayInvalidationCount = 0

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        displayInvalidationCount += 1
        super.setNeedsDisplay(invalidRect)
    }
}

private final class ControlledScreenSnapshotProvider: ScreenSnapshotProviding {
    private(set) var captureCount = 0
    private(set) var cancellationCount = 0
    private(set) var targets: [ScreenSnapshotTarget] = []
    private var eventHandler: ((ScreenSnapshotEvent) -> Void)?
    private var delayedWorkItem: DispatchWorkItem?
    private let delay: TimeInterval?
    var onCapture: (() -> Void)?

    init(delay: TimeInterval? = nil) {
        self.delay = delay
    }

    func prewarm() {}

    @discardableResult
    func capture(
        targets: [ScreenSnapshotTarget],
        eventHandler: @escaping (ScreenSnapshotEvent) -> Void
    ) -> ScreenSnapshotCancellation {
        captureCount += 1
        self.targets = targets
        self.eventHandler = eventHandler
        onCapture?()

        if let delay {
            let workItem = DispatchWorkItem { eventHandler(.finished) }
            delayedWorkItem = workItem
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + delay,
                execute: workItem
            )
        }

        return { [weak self] in
            self?.cancellationCount += 1
            self?.delayedWorkItem?.cancel()
        }
    }

    func emit(_ event: ScreenSnapshotEvent) {
        eventHandler?(event)
    }
}

private final class ControlledWindowEnumeration: @unchecked Sendable {
    let started = XCTestExpectation(description: "窗口枚举已开始")
    let returned = XCTestExpectation(description: "窗口枚举已返回")
    private let gate = DispatchSemaphore(value: 0)
    private let windows: [DetectedWindow]

    init(windows: [DetectedWindow]) {
        self.windows = windows
    }

    func load(_ inventory: WindowDetector.Inventory) -> Result<[DetectedWindow], WindowDetectionError> {
        started.fulfill()
        // 仅暂停后台枚举，主线程仍能接收屏幕快照并处理取消。
        gate.wait()
        returned.fulfill()
        return .success(windows)
    }

    func release() { gate.signal() }
}

private final class MenuSelectionTrackingDelegate: SelectionViewDelegate {
    var windowID: CGWindowID?
    var completedRect: NSRect?

    func selectionDidStart(reason: SelectionStartReason) {}

    func selectionDidComplete(rect: NSRect, inView view: NSView, isWindowSelection: Bool, windowID: CGWindowID?) {
        self.windowID = windowID
        completedRect = rect
    }
}

private enum TestCaptureError: Error {
    case failed
}
