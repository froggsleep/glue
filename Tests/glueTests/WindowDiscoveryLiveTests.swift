@testable import GlueCore
import XCTest
import AppKit
import ApplicationServices
@testable import glue

final class WindowDiscoveryLiveTests: XCTestCase {
    @MainActor func testRetainsOmittedWindowWithoutAcceptingChildrenOrClosedWindows() throws {
        guard let pid = ProcessInfo.processInfo.environment["GLUE_DISCOVERY_FIXTURE_PID"].flatMap(Int32.init) else {
            throw XCTSkip("Requires an owned standalone discovery fixture")
        }
        let app = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        let windows = try XCTUnwrap(TargetWindow.attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement])
        let window = try XCTUnwrap(windows.first)
        guard TargetWindow.attribute(window, kAXTitleAttribute) as? String == "glue state reuse fixture" else {
            XCTFail("Not the owned fixture"); return
        }
        let number = Int(try XCTUnwrap(BackgroundKeyRelay.exactNumber(window)))
        XCTAssertTrue(TargetWindow.windowExists(pid: pid, number: number, element: window))
        XCTAssertFalse(TargetWindow.windowExists(pid: getpid(), number: number, element: window))
        XCTAssertFalse(TargetWindow.windowExists(pid: pid, number: 0, element: window))
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let retained = Attachments.retainingKnownWindows([window], discovered: [])
        XCTAssertEqual(retained.count, 1)
        XCTAssertTrue(retained.first.map { CFEqual($0.0, window) } ?? false)
        XCTAssertEqual(Attachments.retainingKnownWindows([window, window], discovered: [(window, app)]).count, 1)
        let children = TargetWindow.attribute(window, kAXChildrenAttribute) as? [AXUIElement] ?? []
        XCTAssertTrue(Attachments.retainingKnownWindows(children, discovered: []).isEmpty)
        let close = try XCTUnwrap(HandState.element(TargetWindow.attribute(window, kAXCloseButtonAttribute)))
        XCTAssertEqual(AXUIElementPerformAction(close, kAXPressAction as CFString), .success)
        XCTAssertTrue(Attachments.retainingKnownWindows([window], discovered: []).isEmpty)
        XCTAssertFalse(TargetWindow.windowExists(pid: pid, number: number, element: window))
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
    }
}
