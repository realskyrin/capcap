import CoreGraphics
import XCTest
@testable import capcap

final class AccessibilityElementDetectorTests: XCTestCase {
    private let windowFrame = CGRect(x: 100, y: 100, width: 600, height: 400)

    func testStaticTextInsideButtonResolvesToButton() {
        let button = CGRect(x: 140, y: 160, width: 120, height: 36)
        let text = CGRect(x: 160, y: 170, width: 80, height: 16)
        let chain = [
            AccessibilityElementCandidate(role: "AXStaticText", frame: text),
            AccessibilityElementCandidate(role: "AXButton", frame: button),
            AccessibilityElementCandidate(role: "AXWindow", frame: windowFrame),
        ]

        XCTAssertEqual(
            AccessibilityElementDetector.resolve(chain: chain, windowFrame: windowFrame),
            DetectedUIElement(frame: button, role: "AXButton")
        )
    }

    func testStaticTextInsideCellResolvesToCell() {
        let cell = CGRect(x: 140, y: 220, width: 300, height: 44)
        let text = CGRect(x: 160, y: 232, width: 120, height: 16)
        let chain = [
            AccessibilityElementCandidate(role: "AXStaticText", frame: text),
            AccessibilityElementCandidate(role: "AXCell", frame: cell),
            AccessibilityElementCandidate(role: "AXRow", frame: CGRect(x: 140, y: 220, width: 300, height: 44)),
            AccessibilityElementCandidate(role: "AXWindow", frame: windowFrame),
        ]

        XCTAssertEqual(
            AccessibilityElementDetector.resolve(chain: chain, windowFrame: windowFrame),
            DetectedUIElement(frame: cell, role: "AXCell")
        )
    }

    func testGroupDoesNotExpandToAncestorWindow() {
        let group = CGRect(x: 140, y: 140, width: 320, height: 200)
        let chain = [
            AccessibilityElementCandidate(role: "AXGroup", frame: group),
            AccessibilityElementCandidate(role: "AXWindow", frame: windowFrame),
        ]

        XCTAssertEqual(
            AccessibilityElementDetector.resolve(chain: chain, windowFrame: windowFrame),
            DetectedUIElement(frame: group, role: "AXGroup")
        )
    }

    func testWindowRoleFallsBackToWindowSelection() {
        let chain = [
            AccessibilityElementCandidate(role: "AXWindow", frame: windowFrame),
        ]

        XCTAssertNil(
            AccessibilityElementDetector.resolve(chain: chain, windowFrame: windowFrame)
        )
    }

    func testElementMatchingWindowBoundsFallsBack() {
        let chain = [
            AccessibilityElementCandidate(role: "AXGroup", frame: windowFrame),
            AccessibilityElementCandidate(role: "AXWindow", frame: windowFrame),
        ]

        XCTAssertNil(
            AccessibilityElementDetector.resolve(chain: chain, windowFrame: windowFrame)
        )
    }

    func testElementOutsideWindowIsRejected() {
        let outside = CGRect(x: 760, y: 160, width: 120, height: 36)
        let chain = [
            AccessibilityElementCandidate(role: "AXButton", frame: outside),
            AccessibilityElementCandidate(role: "AXWindow", frame: windowFrame),
        ]

        XCTAssertNil(
            AccessibilityElementDetector.resolve(chain: chain, windowFrame: windowFrame)
        )
    }

    func testElementIsClippedToWindowBounds() {
        let spanning = CGRect(x: 50, y: 160, width: 350, height: 120)
        let expected = CGRect(x: 100, y: 160, width: 300, height: 120)
        let chain = [
            AccessibilityElementCandidate(role: "AXGroup", frame: spanning),
            AccessibilityElementCandidate(role: "AXWindow", frame: windowFrame),
        ]

        XCTAssertEqual(
            AccessibilityElementDetector.resolve(chain: chain, windowFrame: windowFrame),
            DetectedUIElement(frame: expected, role: "AXGroup")
        )
    }

    func testInvalidUpperFrameFallsBackToLowerElement() {
        let button = CGRect(x: 140, y: 160, width: 120, height: 36)
        let chain = [
            AccessibilityElementCandidate(role: "AXUnknown", frame: nil),
            AccessibilityElementCandidate(role: "AXButton", frame: button),
            AccessibilityElementCandidate(role: "AXWindow", frame: windowFrame),
        ]

        XCTAssertEqual(
            AccessibilityElementDetector.resolve(chain: chain, windowFrame: windowFrame),
            DetectedUIElement(frame: button, role: "AXButton")
        )
    }

    func testTinyElementClimbsToNearbyParent() {
        let separator = CGRect(x: 200, y: 300, width: 2, height: 2)
        let parent = CGRect(x: 197, y: 297, width: 8, height: 8)
        let chain = [
            AccessibilityElementCandidate(role: "AXUnknown", frame: separator),
            AccessibilityElementCandidate(role: "AXGroup", frame: parent),
            AccessibilityElementCandidate(role: "AXWindow", frame: windowFrame),
        ]

        XCTAssertEqual(
            AccessibilityElementDetector.resolve(chain: chain, windowFrame: windowFrame),
            DetectedUIElement(frame: parent, role: "AXGroup")
        )
    }

    func testNegativeDisplayCoordinatesArePreserved() {
        let window = CGRect(x: -1200, y: -400, width: 500, height: 300)
        let button = CGRect(x: -1100, y: -320, width: 100, height: 32)
        let chain = [
            AccessibilityElementCandidate(role: "AXButton", frame: button),
            AccessibilityElementCandidate(role: "AXWindow", frame: window),
        ]

        XCTAssertEqual(
            AccessibilityElementDetector.resolve(chain: chain, windowFrame: window),
            DetectedUIElement(frame: button, role: "AXButton")
        )
    }

    func testDetectionModeTogglesBetweenElementAndWindow() {
        XCTAssertEqual(SelectionDetectionMode.element.toggled, .window)
        XCTAssertEqual(SelectionDetectionMode.window.toggled, .element)
    }
}
