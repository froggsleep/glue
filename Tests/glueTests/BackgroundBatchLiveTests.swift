@testable import GlueCore
import XCTest
import AppKit
import ApplicationServices
@testable import glue
final class BackgroundBatchLiveTests: XCTestCase {
    func testExplicitHandoverKeepsRequestInterruptedWithoutRestorationWarning() {
        let actions: [Result<Int, Error>] = [.success(1), .failure(CancellationError()), .failure(HandError("action stopped"))]
        for action in actions {
            XCTAssertThrowsError(try BackgroundKeyRelay.completed(action: action, restoration: .failure(BackgroundKeyRelay.Handover()))) { error in
                XCTAssertTrue(error is BackgroundKeyRelay.Handover)
                XCTAssertTrue(error.localizedDescription.contains("person took over"))
                XCTAssertFalse(error.localizedDescription.contains("Restoring background input also failed"))
            }
        }
    }

    func testOnlyPlainReturnConfirmsStandardFilePanels() {
        XCTAssertTrue(BackgroundKeyRelay.confirmsFileDialog("return", identifier: "save-panel"))
        XCTAssertTrue(BackgroundKeyRelay.confirmsFileDialog("ENTER", identifier: "open-panel"))
        XCTAssertFalse(BackgroundKeyRelay.confirmsFileDialog("shift+return", identifier: "save-panel"))
        XCTAssertFalse(BackgroundKeyRelay.confirmsFileDialog("return", identifier: "message-editor"))
        XCTAssertFalse(BackgroundKeyRelay.confirmsFileDialog("return", identifier: nil))
        XCTAssertFalse(BackgroundKeyRelay.confirmsFileDialog("escape", identifier: "save-panel"))
    }

    func testRestorationFailureRetainsTheActionOutcome() throws {
        XCTAssertEqual(try BackgroundKeyRelay.completed(action: Result<Int, Error>.success(7), restoration: .success(())), 7)
        let action = HandError("step 2 refused after step 1 typed once")
        let restoration = HandError("previous key window unavailable")
        XCTAssertThrowsError(try BackgroundKeyRelay.completed(action: Result<Int, Error>.failure(action), restoration: .success(()))) {
            XCTAssertEqual($0.localizedDescription, action.localizedDescription)
        }
        XCTAssertThrowsError(try BackgroundKeyRelay.completed(action: Result<Int, Error>.failure(action), restoration: .failure(restoration))) {
            XCTAssertTrue($0.localizedDescription.contains(action.localizedDescription))
            XCTAssertTrue($0.localizedDescription.contains(restoration.localizedDescription))
        }
        XCTAssertThrowsError(try BackgroundKeyRelay.completed(action: Result<Int, Error>.success(7), restoration: .failure(restoration))) {
            XCTAssertTrue($0.localizedDescription.contains("the action returned"))
            XCTAssertTrue($0.localizedDescription.contains(restoration.localizedDescription))
        }
        XCTAssertThrowsError(try BackgroundKeyRelay.completed(action: Result<Int, Error>.failure(CancellationError()), restoration: .success(()))) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testCancelledTaskStillWaitsForPostedKeysToSettle() async {
        let task = Task { () -> TimeInterval in
            // Wait for the test's cancellation before measuring the cleanup path.
            while !Task.isCancelled { await Task.yield() }
            let start = Date()
            await BackgroundKeyRelay.settlePostedKeys()
            return Date().timeIntervalSince(start)
        }
        task.cancel()
        let elapsed = await task.value
        XCTAssertGreaterThanOrEqual(elapsed, 0.08)
    }

    @MainActor func testNestedAccessErrorsAndCancellationReleaseOwnedWindow() async throws {
        guard let pid = ProcessInfo.processInfo.environment["GLUE_BATCH_FIXTURE_PID"].flatMap(Int32.init) else {
            throw XCTSkip("Requires the owned two-window batch fixture")
        }
        let app = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        let windows = TargetWindow.attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
        let a = try XCTUnwrap(windows.first { TargetWindow.attribute($0, kAXTitleAttribute) as? String == "glue batch fixture A" })
        let b = try XCTUnwrap(windows.first { TargetWindow.attribute($0, kAXTitleAttribute) as? String == "glue batch fixture B" })
        let first = TargetWindow(element: a, app: app), second = TargetWindow(element: b, app: app)
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let pointer = NSEvent.mouseLocation
        let relay = try BackgroundKeyRelay(target: first)
        let value = try await relay.runBatch {
            XCTAssertNoThrow(try BackgroundKeyRelay.validateAccess(to: first))
            XCTAssertThrowsError(try BackgroundKeyRelay.validateAccess(to: second))
            let nested = try BackgroundKeyRelay(target: first)
            XCTAssertEqual(try nested.run { "same window" }, "same window")
            let other = try BackgroundKeyRelay(target: second)
            XCTAssertThrowsError(try other.run { XCTFail("another window received input"); return "" })
            try await Task.sleep(nanoseconds: 50_000_000)
            return "finished"
        }
        XCTAssertEqual(value, "finished")
        enum Stop: Error { case expected }
        do {
            _ = try await BackgroundKeyRelay(target: first).runBatch { () async throws -> String in throw Stop.expected }
            XCTFail("scope swallowed the error")
        } catch Stop.expected { }
        let afterError = try await BackgroundKeyRelay(target: second).runBatch { "released after error" }
        XCTAssertEqual(afterError, "released after error")
        let task = Task { @MainActor in
            try await BackgroundKeyRelay(target: first).runBatch {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                XCTFail("cancelled batch reached later work")
                return "unexpected"
            }
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("cancelled batch succeeded") } catch is CancellationError { }
        let afterCancellation = try await BackgroundKeyRelay(target: second).runBatch { "released after cancellation" }
        XCTAssertEqual(afterCancellation, "released after cancellation")
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
        XCTAssertEqual(NSEvent.mouseLocation, pointer)
    }
}
