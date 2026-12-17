@testable import GlueCore
import XCTest
import AppKit
import ApplicationServices
@testable import glue
final class FinderEditorLiveTests: XCTestCase {
    @MainActor func testOwnedInlineEditorSelectionAndEscapeWithoutTakingForeground() async throws {
        guard let raw = ProcessInfo.processInfo.environment["GLUE_FINDER_FIXTURE_WINDOW"], let number = UInt32(raw),
              let path = ProcessInfo.processInfo.environment["GLUE_FINDER_FIXTURE_DIR"] else {
            throw XCTSkip("Requires an explicitly owned Finder fixture window and directory")
        }
        let directory = URL(fileURLWithPath: path)
        guard directory.lastPathComponent == "glue-finder-fixture" else { throw XCTSkip("Not the owned fixture") }
        let file = directory.appendingPathComponent("alpha.txt"), before = try Data(contentsOf: file)
        let app = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first)
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        var windows = TargetWindow.attribute(ax, kAXWindowsAttribute) as? [AXUIElement] ?? []
        for key in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let window = HandState.element(TargetWindow.attribute(ax, key)) { windows.append(window) }
        }
        let window = try XCTUnwrap(windows.first { BackgroundKeyRelay.exactNumber($0) == number })
        XCTAssertEqual(TargetWindow.attribute(window, kAXTitleAttribute) as? String, directory.lastPathComponent)
        let target = TargetWindow(element: window, app: app), registry = HandRegistry()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let relay = try BackgroundKeyRelay(target: target)
        try await relay.runBatch {
            let state = try HandState(target, full: true, registry: registry)
            let field = try XCTUnwrap(state.entries.first { $0.value == "alpha.txt" })
            let row = try XCTUnwrap(field.selectionSource)
            let outline = try XCTUnwrap(HandState.element(TargetWindow.attribute(row, kAXParentAttribute)))
            XCTAssertEqual(AXUIElementSetAttributeValue(outline, kAXFocusedAttribute as CFString, kCFBooleanTrue), .success)
            XCTAssertEqual(AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue), .success)
            for down in [true, false] { try relay.post(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: down)!) }
            try await Task.sleep(nanoseconds: 150_000_000)
            let editor = try XCTUnwrap(HandState.element(TargetWindow.attribute(ax, kAXFocusedUIElementAttribute)))
            XCTAssertEqual(TargetWindow.attribute(editor, kAXValueAttribute) as? String, "alpha.txt")
            XCTAssertTrue(BackgroundTextRelay.belongs(editor, to: window))
            for sibling in windows where !CFEqual(sibling, window) {
                XCTAssertFalse(BackgroundTextRelay.belongs(editor, to: sibling))
            }
            try BackgroundTextRelay(field: editor, window: window).selectAll()
            _ = try HandState(target, full: true, registry: registry)
            for down in [true, false] { try relay.post(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down)!) }
        }
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
    }
}
