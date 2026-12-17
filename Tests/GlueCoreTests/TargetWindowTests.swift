import ApplicationServices
import XCTest
@testable import GlueCore

final class TargetWindowTests: XCTestCase {
    func testHitCandidatesSkipOverlayAboveDocument() {
        let bounds = CGRect(x: 10, y: 10, width: 400, height: 300)
        func window(layer: Int, pid: pid_t) -> [String: Any] {
            [kCGWindowLayer as String: layer, kCGWindowOwnerPID as String: pid,
             kCGWindowBounds as String: bounds.dictionaryRepresentation]
        }
        let windows = [window(layer: 3, pid: 10), window(layer: 0, pid: 20)]
        let hits = windows.compactMap { TargetWindow.hitCandidate($0, at: CGPoint(x: 50, y: 50), excluding: 1) }
        XCTAssertEqual(hits.map { $0.0 }, [20])
    }

    func testHitTestSubroles() {
        XCTAssertFalse(TargetWindow.isHitTestSubrole(kAXFloatingWindowSubrole))
        XCTAssertFalse(TargetWindow.isHitTestSubrole(kAXSystemFloatingWindowSubrole))
        XCTAssertTrue(TargetWindow.isHitTestSubrole(kAXStandardWindowSubrole))
        XCTAssertTrue(TargetWindow.isHitTestSubrole(kAXDialogSubrole))
    }
}
