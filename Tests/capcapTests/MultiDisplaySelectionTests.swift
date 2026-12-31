import AppKit
import os
import XCTest
@testable import capcap

final class MultiDisplaySelectionTests: XCTestCase {
    private let a = ScreenSnapshotTarget(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), scale: 2)
    private let b = ScreenSnapshotTarget(displayID: 2, bounds: CGRect(x: 800, y: 0, width: 800, height: 600), scale: 1)

    private func entry(_ id: CGWindowID, _ frame: CGRect, layer: Int = 0, pid: pid_t? = nil) -> WindowDetector.Entry {
        .init(pid: pid ?? pid_t(id), id: id, layer: layer, frame: frame, alpha: 1, name: "Test")
    }

    func testSecondaryDocumentResolvesWhilePointerAppIsBlocked() throws {
        let slow = entry(1, a.bounds)
        let document = entry(2, b.bounds)
        let inventory = WindowDetector.Inventory(entries: [slow, document], displays: [a, b], pointer: CGPoint(x: 40, y: 40))
        let split = inventory.splitForPresentation(frontmostPID: slow.pid, regularAppPIDs: [1, 2])
        XCTAssertEqual(split.first.sensitiveDisplays, [a.displayID])
        let batch = inventory.progressiveInventory(first: split.first, deferred: split.later)
        let detector = WindowDetector()
        detector.beginProgressiveSnapshot(in: inventory, pending: inventory.entries, confirmed: [])
        let release = DispatchSemaphore(value: 0)
        let loaded = OSAllocatedUnfairLock<[DetectedWindow]?>(initialState: nil)
        let ready = expectation(description: "首屏应用阻塞期间副屏文档已识别")
        let queue = WindowDetector.enumerateProcesses(batch.prioritizedProcesses(), using: { group in
            if group.entries.first?.pid == slow.pid { release.wait() }
            return .success(group.entries.map(\.target))
        }) { group, result in
            guard group.entries.first?.pid == document.pid, case .success(let targets) = result else { return }
            loaded.withLock { $0 = targets }
            ready.fulfill()
        }
        defer {
            release.signal()
            queue.waitUntilAllOperationsAreFinished()
        }
        wait(for: [ready], timeout: 2)
        detector.stage([document], with: try XCTUnwrap(loaded.withLock { $0 }), in: inventory)
        let seam = CGPoint(x: b.bounds.minX, y: 40)
        XCTAssertNil(detector.windowAt(cgPoint: seam))
        detector.resolve([document])
        XCTAssertEqual(detector.windowAt(cgPoint: seam)?.windowID, document.id)
        XCTAssertNil(detector.windowAt(cgPoint: inventory.pointer))
        detector.resolve([slow])
        XCTAssertEqual(detector.windowAt(cgPoint: inventory.pointer)?.windowID, slow.id)
        XCTAssertEqual(detector.windowAt(cgPoint: seam)?.windowID, document.id)
    }

    func testMenuIsReadOnceAndOrdinaryDocumentsOnBothDisplaysCanFinishIndependently() throws {
        let popup = entry(1, CGRect(x: 50, y: 50, width: 100, height: 80), layer: Int(CGWindowLevelForKey(.popUpMenuWindow)))
        let host = entry(2, CGRect(x: 0, y: 0, width: 400, height: 600), pid: popup.pid)
        let other = entry(3, b.bounds)
        let local = entry(4, CGRect(x: 400, y: 0, width: 400, height: 600))
        let session = WindowDetector.Inventory(entries: [popup, host, other, local], displays: [a, b], pointer: CGPoint(x: 60, y: 60))
        let split = session.splitForPresentation(frontmostPID: popup.pid, regularAppPIDs: [1, 3, 4])
        let menus = try XCTUnwrap(split.first.splitMenuOwners())
        let batch = session.progressiveInventory(first: menus.remaining, deferred: split.later)
        XCTAssertEqual(batch.entries.map(\.id), [3, 4])
        let detector = WindowDetector()
        detector.beginProgressiveSnapshot(in: session, pending: batch.entries, confirmed: menus.menus.entries.map(\.target))
        detector.resolve([local])
        XCTAssertEqual(detector.windowAt(cgPoint: session.pointer)?.windowID, popup.id)
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 480, y: 50))?.windowID, local.id)
        XCTAssertNil(detector.windowAt(cgPoint: CGPoint(x: 1000, y: 50)))
    }

    func testThreeScreensKeepPointerShellAndItsUnderlyingDocumentInFirstWave() {
        let c = ScreenSnapshotTarget(displayID: 3, bounds: b.bounds.offsetBy(dx: 800, dy: 0), scale: 2)
        let entries = [entry(1, a.bounds, layer: 2006), entry(2, b.bounds), entry(3, c.bounds), entry(4, a.bounds)]
        let session = WindowDetector.Inventory(entries: entries, displays: [a, b, c], pointer: CGPoint(x: 50, y: 50))
        let split = session.splitForPresentation(frontmostPID: 4, regularAppPIDs: [2, 3, 4])
        let batch = session.progressiveInventory(first: split.first, deferred: split.later)
        XCTAssertEqual(batch.prioritizedProcesses().map { $0.entries.map(\.id) }, [[1], [4], [2], [3]])
        XCTAssertEqual(split.first.sensitiveDisplays, [1])
    }

    func testPendingShellOnlyBlocksItsOwnDisplayAndPreservesAXRoundingTolerance() {
        let above = ScreenSnapshotTarget(displayID: 3, bounds: a.bounds.offsetBy(dx: 0, dy: -600), scale: 1)
        let shell = entry(1, above.bounds, layer: 2006)
        let local = entry(2, CGRect(x: 80, y: 100, width: 240, height: 180), layer: 2006)
        let host = entry(3, a.bounds)
        let inventory = WindowDetector.Inventory(entries: [shell, local, host], displays: [above, a], pointer: .zero)
        let detector = WindowDetector()
        detector.beginProgressiveSnapshot(in: inventory, pending: [shell, local], confirmed: [host.target])
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 120, y: 0))?.windowID, host.id)
        XCTAssertNil(detector.windowAt(cgPoint: CGPoint(x: 120, y: 99.5)))
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 120, y: 98))?.windowID, host.id)
        let card = DetectedWindow(name: local.name, windowID: local.id, layer: local.layer,
                                  frame: local.frame.insetBy(dx: 30, dy: 30), isTransientCard: true)
        detector.stage([local], with: [card], in: inventory)
        detector.resolve([local])
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 120, y: 140))?.windowID, card.windowID)
        XCTAssertEqual(detector.windowAt(cgPoint: CGPoint(x: 120, y: 99.5))?.windowID, host.id)
    }

    func testSingleDisplayStillDefersBackgroundDocument() {
        let session = WindowDetector.Inventory(entries: [entry(1, a.bounds), entry(2, a.bounds)], displays: [a], pointer: .zero)
        let split = session.splitForPresentation(frontmostPID: 1, regularAppPIDs: [1, 2])
        XCTAssertEqual(session.progressiveInventory(first: split.first, deferred: split.later).entries.map(\.id), [1])
        XCTAssertEqual(split.later?.entries.map(\.id), [2])
    }

    @MainActor
    func testSpaceMoveReleasesWithoutOverridingResizeHandles() {
        let view = SelectionView(frame: a.bounds)
        let rect = CGRect(x: 50, y: 50, width: 300, height: 200)
        let inside = CGPoint(x: 100, y: 100)
        view.updateSelectionRect(rect)
        view.allowsFrameMove = true
        XCTAssertNil(view.frameTarget(at: inside))
        view.spaceMoveActive = true
        guard case .move? = view.frameTarget(at: inside) else { return XCTFail("按住空格时应可移动选区") }
        guard case .resize? = view.frameTarget(at: rect.origin) else { return XCTFail("缩放点应优先") }
        view.spaceMoveActive = false
        XCTAssertNil(view.frameTarget(at: inside))
        view.spaceMoveActive = true
        view.allowsFrameMove = false
        XCTAssertFalse(view.spaceMoveActive)
        XCTAssertNil(view.frameTarget(at: inside))
    }
}
