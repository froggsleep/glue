@testable import GlueCore
import XCTest
import CoreGraphics
@testable import glue
final class CaptureWindowTests: XCTestCase {
    func testSameGeometryOnOtherSpacesCannotSelectAnotherDocument() {
        let frame = CGRect(x: 20, y: 60, width: 900, height: 700)
        let windows: [(UInt32, CGRect)] = [(11, frame), (22, frame)]
        XCTAssertEqual(Capture.matchingWindow(number: 22, frame: frame, windows: windows), 1)
        XCTAssertNil(Capture.matchingWindow(number: 33, frame: frame, windows: windows), "a missing exact window must never fall back to its sibling")
        XCTAssertNil(Capture.matchingWindow(number: nil, frame: frame, windows: windows), "ambiguous geometry cannot authorize a capture")
        XCTAssertEqual(Capture.matchingWindow(number: nil, frame: frame, windows: [(11, frame)]), 0)
        XCTAssertNil(Capture.matchingWindow(number: 22, frame: frame, windows: [(22, frame.offsetBy(dx: 100, dy: 0))]))
    }
}
