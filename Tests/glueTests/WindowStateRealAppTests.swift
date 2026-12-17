@testable import GlueCore
import XCTest
import AppKit
import ApplicationServices
@testable import glue

@_silgen_name("_AXUIElementCreateWithRemoteToken")
private func remoteElement(_ token: CFData) -> Unmanaged<AXUIElement>?

/// Opt-in: reads only explicitly named test documents. Remote tokens are a test adapter,
/// not a claim that installed window discovery supports other Spaces.
final class WindowStateRealAppTests: XCTestCase {
    @MainActor func testRealDocumentReadersAndExpiry() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let name = env["GLUE_STATE_APP"], let title = env["GLUE_STATE_TITLE"],
              var id = env["GLUE_STATE_REMOTE_ID"].flatMap(UInt64.init) else {
            throw XCTSkip("Set an explicit test app, document title and remote element ID")
        }
        let app = try XCTUnwrap(NSWorkspace.shared.runningApplications.first { $0.localizedName == name })
        var pid = app.processIdentifier, magic: Int32 = 0x636f636f
        var bytes = [UInt8](repeating: 0, count: 20)
        withUnsafeBytes(of: &pid) { bytes.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: &magic) { bytes.replaceSubrange(8..<12, with: $0) }
        withUnsafeBytes(of: &id) { bytes.replaceSubrange(12..<20, with: $0) }
        let window = try XCTUnwrap(remoteElement(Data(bytes) as CFData)?.takeRetainedValue())
        XCTAssertEqual(TargetWindow.attribute(window, kAXTitleAttribute) as? String, title)
        guard TargetWindow.attribute(window, kAXTitleAttribute) as? String == title else { return }
        let target = TargetWindow(element: window, app: app), hands = Hands()
        defer { hands.reset() }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let first = try await hands.snapshot(target, reader: "unknown")
        XCTAssertTrue(first.contains(title))
        XCTAssertTrue(first.contains("["), "no app elements collected")
        let second = try await hands.snapshot(target, reader: "other", full: false)
        XCTAssertTrue(second.contains("full ·"))
        let stable = try await hands.snapshot(target, reader: "unknown", full: false)
        XCTAssertTrue(stable.contains("unchanged ·"))
        XCTAssertGreaterThan(hands.collectionMetrics.reusedReads, 0)
        let fullBefore = hands.collectionMetrics.fullReads
        try await Task.sleep(nanoseconds: 2_200_000_000)
        _ = try await hands.snapshot(target, reader: "unknown")
        XCTAssertGreaterThan(hands.collectionMetrics.fullReads, fullBefore)
        if name == "Numbers" {
            func find(_ element: AXUIElement, depth: Int = 0) -> AXUIElement? {
                if depth > 15 { return nil }
                if TargetWindow.attribute(element, kAXRoleAttribute) as? String == kAXCheckBoxRole,
                   TargetWindow.attribute(element, kAXTitleAttribute) as? String == "Thousands Separator" { return element }
                for child in TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    if let found = find(child, depth: depth + 1) { return found }
                }
                return nil
            }
            let checkbox = try XCTUnwrap(find(window))
            let original = try XCTUnwrap(TargetWindow.attribute(checkbox, kAXValueAttribute) as? NSNumber)
            let before = try await hands.snapshot(target, reader: "unknown")
            let line = try XCTUnwrap(before.split(separator: "\n").first { $0.contains("Thousands Separator") })
            let number = try XCTUnwrap(line.split(separator: "[").last?.split(separator: "]").first).description
            _ = try await hands.snapshot(target, reader: "other")
            XCTAssertEqual(AXUIElementPerformAction(checkbox, kAXPressAction as CFString), .success)
            defer {
                if (TargetWindow.attribute(checkbox, kAXValueAttribute) as? NSNumber) != original {
                    _ = AXUIElementPerformAction(checkbox, kAXPressAction as CFString)
                }
            }
            try await Task.sleep(nanoseconds: 250_000_000)
            XCTAssertNotEqual(TargetWindow.attribute(checkbox, kAXValueAttribute) as? NSNumber, original)
            do {
                try await hands.preflight(HandRequest(command: "press", args: [number, "AXPress"]), target: target)
                XCTFail("changed checkbox accepted an old observation")
            } catch { XCTAssertTrue(error.localizedDescription.contains("changed"), error.localizedDescription) }
            let changed = try await hands.snapshot(target, reader: "unknown", full: false)
            let other = try await hands.snapshot(target, reader: "other", full: false)
            XCTAssertTrue(changed.contains("~ ")); XCTAssertTrue(other.contains("~ "))
            XCTAssertEqual(AXUIElementPerformAction(checkbox, kAXPressAction as CFString), .success)
            try await Task.sleep(nanoseconds: 250_000_000)
            XCTAssertEqual(TargetWindow.attribute(checkbox, kAXValueAttribute) as? NSNumber, original)
            _ = try await hands.snapshot(target, reader: "unknown")
        }
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
        print("REAL_APP_STATE \(name) full=\(hands.collectionMetrics.fullReads) partial=\(hands.collectionMetrics.partialReads) reused=\(hands.collectionMetrics.reusedReads)")
    }
}
