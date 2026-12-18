import CoreGraphics
import XCTest
@testable import capcap

final class ScreenSeamTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 800, height: 600)

    func testHorizontalSeamUsesFirstColumnOfRightScreenRegardlessOfOrder() throws {
        let left = CGRect(x: -640, y: -140, width: 640, height: 480)
        let seam = CGPoint(x: 0, y: 180)
        for frames in [[left, main], [main, left]] {
            let index = try XCTUnwrap(CaptureScreenGeometry.screenIndex(at: seam, frames: frames))
            XCTAssertEqual(frames[index], main)
            let previous = try XCTUnwrap(CaptureScreenGeometry.screenIndex(at: CGPoint(x: -0.5, y: 180), frames: frames))
            XCTAssertEqual(frames[previous], left)
            let pixel = MagnifierLensPanelSampler.pixelCoordinate(
                globalPoint: seam, screenFrame: frames[index], snapshotSize: CGSize(width: 1600, height: 1200)
            )
            XCTAssertEqual(pixel, CGPoint(x: 0, y: 840))
        }
    }

    func testVerticalSeamHitsPopupOnTopRowOfLowerScreen() throws {
        let above = CGRect(x: -100, y: 600, width: 640, height: 480)
        let seam = CGPoint(x: 210, y: 600)
        let detector = WindowDetector()
        detector.apply([
            DetectedWindow(name: "Upper", windowID: 1, layer: 0,
                           frame: CGRect(x: -100, y: -480, width: 640, height: 480)),
            DetectedWindow(name: "Popup", windowID: 2, layer: 2006,
                           frame: CGRect(x: 200, y: 0, width: 80, height: 60), isTransientCard: true)
        ])
        for frames in [[main, above], [above, main]] {
            let index = try XCTUnwrap(CaptureScreenGeometry.screenIndex(at: seam, frames: frames))
            XCTAssertEqual(frames[index], main)
            let cg = CaptureScreenGeometry.cgPoint(for: seam, in: frames[index], primaryHeight: main.height)
            XCTAssertEqual(detector.windowAt(cgPoint: cg)?.windowID, 2)
            let previous = CGPoint(x: 210, y: 600.5)
            let upper = try XCTUnwrap(CaptureScreenGeometry.screenIndex(at: previous, frames: frames))
            XCTAssertEqual(frames[upper], above)
            let previousCG = CaptureScreenGeometry.cgPoint(for: previous, in: frames[upper], primaryHeight: main.height)
            XCTAssertEqual(detector.windowAt(cgPoint: previousCG)?.windowID, 1)
        }
    }

    func testSeamAtOuterEdgeKeepsTheSameOwnerRegardlessOfOrder() throws {
        let left = main.offsetBy(dx: -main.width, dy: 0)
        let above = main.offsetBy(dx: 0, dy: main.height)
        for frames in [[left, main, above], [above, main, left]] {
            for point in [CGPoint.zero, CGPoint(x: main.maxX, y: main.maxY)] {
                let index = try XCTUnwrap(CaptureScreenGeometry.screenIndex(at: point, frames: frames))
                XCTAssertEqual(frames[index], main)
            }
        }
    }

    func testOuterEdgesRemainSelectableAndGapsHaveNoOwner() throws {
        let right = CGRect(x: 800, y: -300, width: 640, height: 480)
        let frames = [main, right]
        for point in [CGPoint(x: 800, y: 480), CGPoint(x: 1440, y: -300), CGPoint(x: 0, y: 0)] {
            let index = try XCTUnwrap(CaptureScreenGeometry.screenIndex(at: point, frames: frames))
            let cg = CaptureScreenGeometry.cgPoint(for: point, in: frames[index], primaryHeight: main.height)
            let bounds = index == 0 ? main : CGRect(x: 800, y: 420, width: 640, height: 480)
            XCTAssertTrue(bounds.contains(cg))
        }
        XCTAssertNil(CaptureScreenGeometry.screenIndex(at: CGPoint(x: 820, y: 480), frames: frames))
        XCTAssertNil(CaptureScreenGeometry.screenIndex(at: CGPoint(x: -1, y: 0), frames: frames))
        XCTAssertNil(CaptureScreenGeometry.screenIndex(at: .zero, frames: []))
    }
}
