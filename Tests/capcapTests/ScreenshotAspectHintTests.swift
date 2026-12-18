import AppKit
import XCTest
@testable import capcap

@MainActor
final class ScreenshotAspectHintTests: XCTestCase {
    func testScreenshotMagnifierShowsPersistedLockAndCyclesBackToFree() throws {
        _ = NSApplication.shared
        let previousRatio = Defaults.selectionAspectRatio
        defer { Defaults.selectionAspectRatio = previousRatio }
        Defaults.selectionAspectRatio = 3.0 / 2.0

        let controller = OverlayWindowController(
            postCaptureAction: .edit,
            snapshotProvider: ControlledScreenSnapshotProvider(),
            windowSnapshotLoader: { _ in .success([]) },
            focusSensitiveDisplaysProvider: { _ in [] },
            onComplete: { _ in }
        )
        controller.activate()
        defer { controller.cancel() }

        let selection = try XCTUnwrap(controller.activeSelectionViews.first)
        let windowNumber = try XCTUnwrap(selection.window?.windowNumber)
        let lens = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? MagnifierLensPanelWindow }.first(where: \.isVisible)
        )
        let view = try XCTUnwrap(lens.contentView as? MagnifierLensPanelView)
        let lockedHeight = lens.frame.height

        func pressR() throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
                context: nil, characters: "r", charactersIgnoringModifiers: "r",
                isARepeat: false, keyCode: 15
            ))
            NSApp.sendEvent(event)
        }

        func assertLocked(_ ratio: String) {
            XCTAssertTrue(lens.isVisible)
            XCTAssertEqual(visibleHints(in: view), [
                L10n.magnifierLensPanelAspectLocked, ratio, L10n.magnifierLensPanelAspectRecovery
            ])
        }

        assertLocked("3:2")
        for ratio in ["4:3", "9:16", "16:9"] {
            try pressR()
            assertLocked(ratio)
        }

        try pressR()
        XCTAssertFalse(Defaults.hasSelectionAspectRatio)
        XCTAssertNil(selection.aspectRatio)
        XCTAssertTrue(lens.isVisible)
        XCTAssertEqual(visibleHints(in: view), [L10n.magnifierLensPanelAspectHint, L10n.magnifierLensPanelAspectFree])
        XCTAssertLessThan(lens.frame.height, lockedHeight)

        try pressR()
        assertLocked("1:1")
        XCTAssertEqual(lens.frame.height, lockedHeight)
    }

    func testLocalizedLockAndRecoveryFitMagnifierAndIncludeRecordingShortcut() throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let previousLanguage = defaults.object(forKey: "appLanguage")
        defer { defaults.set(previousLanguage, forKey: "appLanguage") }

        for language in AppLanguage.allCases {
            defaults.set(language.rawValue, forKey: "appLanguage")
            let locale = language.lprojName
            let lens = MagnifierLensPanelWindow(aspectRatio: "2.35:1", allowsAspectRatioSelection: true)
            let view = try XCTUnwrap(lens.contentView)
            let hints = visibleHints(in: view)
            let free = L10n.magnifierLensPanelAspectFree
            let recovery = L10n.magnifierLensPanelAspectRecovery
            XCTAssertTrue(hints.contains("2.35:1"), locale)
            XCTAssertTrue(hints.contains(recovery), locale)
            XCTAssertTrue(recovery.contains("R"), locale)
            XCTAssertTrue(recovery.contains(free), locale)
            if language == .en {
                XCTAssertTrue(hints.contains("Ratio locked"))
                XCTAssertEqual(recovery, "Press R until Free")
            }

            let recording = L10n.dragToRecordAspect("2.35:1").components(separatedBy: " · ")
            XCTAssertEqual(recording.first, L10n.dragToRecord, locale)
            XCTAssertTrue(recording.contains { $0.contains("2.35:1") }, locale)
            let instruction = try XCTUnwrap(recording.last, locale)
            XCTAssertTrue(instruction.contains("R"), locale)
            XCTAssertTrue(instruction.contains(free), locale)
        }
    }

    private func visibleHints(in view: NSView) -> Set<String> {
        view.layoutSubtreeIfNeeded()
        let fields = view.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }
        for (index, field) in fields.enumerated() {
            XCTAssertFalse(field.frame.isEmpty, field.stringValue)
            XCTAssertTrue(view.bounds.contains(field.frame), field.stringValue)
            for other in fields.dropFirst(index + 1) {
                XCTAssertFalse(field.frame.intersects(other.frame), field.stringValue)
            }
        }
        return Set(fields.map(\.stringValue))
    }
}
