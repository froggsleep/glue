@testable import GlueCore
import XCTest
import ApplicationServices
@testable import glue

final class EditedObservationTests: XCTestCase {
    private func state(_ value: Any?) -> HandState {
        var point = CGPoint(x: 10, y: 10), size = CGSize(width: 16, height: 16)
        var values: [String: Any] = [kAXRoleAttribute: kAXButtonRole,
            kAXSubroleAttribute: kAXCloseButtonSubrole,
            kAXPositionAttribute: AXValueCreate(.cgPoint, &point)!,
            kAXSizeAttribute: AXValueCreate(.cgSize, &size)!]
        values["AXEdited"] = value
        return HandState(nodes: [.init(element: AXUIElementCreateApplication(41001),
            attributes: HandAttributes(values: values), depth: 0)],
            window: CGRect(x: 0, y: 0, width: 100, height: 100), full: true, registry: HandRegistry())
    }

    func testReadsEditedFromEveryToolkitWithoutChangingChildPolicy() {
        for toolkits: Set<AppTraits.Toolkit> in [[], [.java], [.qt]] {
            for tab in [false, true] {
                XCTAssertTrue(HandAttributes.namesForRead(tabContents: tab, toolkits: toolkits).contains("AXEdited"))
            }
        }
    }

    func testExplicitCloseControlStateStaysOnThatElement() throws {
        for modified in [false, true] {
            let entry = try XCTUnwrap(state(modified).entries.first)
            XCTAssertEqual(entry.properties["edited"]?.status, .observed)
            XCTAssertEqual(entry.properties["edited"]?.evidence.first?.value, String(modified))
            XCTAssertEqual(entry.properties["edited"]?.evidence.first?.source, "AXEdited")
            XCTAssertTrue(entry.line().contains("edited=\(modified)"))
            XCTAssertEqual(entry.properties["editing"]?.status, .unknown)
        }
    }

    func testMissingAndNonBooleanNeverMeanClean() throws {
        for value: Any? in [nil, "false", NSNumber(value: 0), NSNumber(value: 1), NSNull()] {
            let entry = try XCTUnwrap(state(value).entries.first)
            XCTAssertEqual(entry.properties["edited"]?.status, .unknown)
            XCTAssertFalse(entry.line().contains("edited="))
        }
    }

    func testDirtyTransitionIsVisibleAndInvalidationRetainsStaleEvidence() throws {
        let clean = state(false), dirty = state(true)
        XCTAssertFalse(clean.matches(dirty))
        var entry = WindowState.Element(id: 1, parent: nil, properties: try XCTUnwrap(dirty.entries.first).properties)
        entry.invalidate()
        XCTAssertEqual(entry.properties["edited"]?.status, .needsRefresh)
        XCTAssertEqual(entry.properties["edited"]?.evidence.first?.value, "true")
    }
}
