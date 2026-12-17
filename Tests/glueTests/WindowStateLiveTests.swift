@testable import GlueCore
import XCTest
import AppKit
import ApplicationServices
@testable import glue

final class WindowStateLiveTests: XCTestCase {
    @MainActor func testRealAXNotificationsAndSharedReaders() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let pid = env["GLUE_STATE_FIXTURE_PID"].flatMap(Int32.init), let control = env["GLUE_STATE_FIXTURE_CONTROL"] else {
            throw XCTSkip("Launch Tests/Fixtures/WindowStateFixture.swift and set fixture PID/control path for live AX integration")
        }
        XCTAssertTrue(AXIsProcessTrusted())
        let app = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        let axApp = AXUIElementCreateApplication(pid)
        let windows = try XCTUnwrap(TargetWindow.attribute(axApp, kAXWindowsAttribute) as? [AXUIElement])
        let target = TargetWindow(element: try XCTUnwrap(windows.first), app: app)
        let hands = Hands()
        defer { hands.reset() }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let initial = try await hands.snapshot(target, reader: "unknown")
        XCTAssertTrue(initial.contains("42"))
        _ = try await hands.snapshot(target, reader: "other-agent")
        XCTAssertEqual(hands.collectionMetrics.fullReads, 1)
        XCTAssertGreaterThanOrEqual(hands.collectionMetrics.reusedReads, 1)
        let amountLine = try XCTUnwrap(initial.split(separator: "\n").first { $0.contains("Fixture amount") })
        let id = try XCTUnwrap(amountLine.split(separator: "[").last?.split(separator: "]").first).description
        try "value:24".write(toFile: control, atomically: true, encoding: .utf8)
        try await Task.sleep(nanoseconds: 300_000_000)
        let changed = try await hands.snapshot(target, reader: "unknown", full: false)
        XCTAssertTrue(changed.contains("24"))
        XCTAssertTrue(changed.contains("~ "))
        XCTAssertGreaterThanOrEqual(hands.collectionMetrics.partialReads, 1)
        let second = try await hands.snapshot(target, reader: "other-agent", full: false)
        XCTAssertTrue(second.contains("24"))
        XCTAssertTrue(second.contains("~ "))
        let unchanged = try await hands.snapshot(target, reader: "unknown", full: false)
        XCTAssertTrue(unchanged.contains("unchanged ·"))
        try "other:Unrelated".write(toFile: control, atomically: true, encoding: .utf8)
        try await Task.sleep(nanoseconds: 250_000_000)
        // An unrelated update must not block a value edit on the same observed amount field.
        try await hands.preflight(HandRequest(command: "set", args: [id, "30"]), target: target)
        try "value:99".write(toFile: control, atomically: true, encoding: .utf8)
        try await Task.sleep(nanoseconds: 250_000_000)
        do {
            try await hands.preflight(HandRequest(command: "set", args: [id, "30"]), target: target)
            XCTFail("changed target was authorized")
        } catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
        print("LIVE_STATE_METRICS full=\(hands.collectionMetrics.fullReads) partial=\(hands.collectionMetrics.partialReads) reused=\(hands.collectionMetrics.reusedReads) reusedElements=\(hands.collectionMetrics.reusedElements)")
    }
}
