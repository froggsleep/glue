@testable import GlueCore
import XCTest
import ApplicationServices
@testable import glue

final class WindowStateTests: XCTestCase {
    private func snapshot() -> WindowState {
        WindowState(attachmentID: "a", revision: 1, publishedAt: Date(), pid: 1, app: "Fixture",
                    title: .observed("Doc", at: Date()),
                    elements: [.init(id: 1, parent: nil, properties: ["value": .observed("42", at: Date()), "editing": .unknown()])],
                    coverage: .init(offscreenRequested: false, cutShort: true, omitted: 4, above: 0, below: 10, partial: true),
                    picture: .init(path: "/fixture.png", observedAt: Date(), screenRect: [0, 0, 10, 10], pixelsPerPoint: 2, needsRefresh: false))
    }
    func testInvalidationKeepsEvidenceButNeverCallsItCurrent() throws {
        var state = snapshot()
        state.invalidate()
        XCTAssertEqual(state.revision, 2)
        XCTAssertEqual(state.elements[0].properties["value"]?.status, .needsRefresh)
        XCTAssertEqual(state.elements[0].properties["value"]?.evidence.first?.value, "42")
        XCTAssertEqual(state.elements[0].properties["editing"]?.status, .unknown)
        XCTAssertTrue(state.picture!.needsRefresh)
        let object = try JSONSerialization.jsonObject(with: Data(state.json().utf8)) as! [String: Any]
        XCTAssertEqual(object["stateToken"] as? String, "a:2")
        XCTAssertTrue(state.coverage.cutShort)
    }
    func testConflictingSourcesAndOutOfOrderObservations() {
        let now = Date()
        var value = WindowState.Property.observed("42", at: now)
        value.merge(.init(source: "vision", value: "24", observedAt: now))
        XCTAssertEqual(value.status, .conflict)
        value.merge(.init(source: "AX", value: "24", observedAt: now.addingTimeInterval(-1)))
        XCTAssertEqual(value.status, .conflict)
        value.merge(.init(source: "AX", value: "24", observedAt: now.addingTimeInterval(1)))
        XCTAssertEqual(value.status, .observed)
        XCTAssertEqual(value.evidence.count, 2)
    }
    func testCappedStateAndTextLimits() throws {
        var full = snapshot()
        full.elements = (0..<625).map { .init(id: $0, parent: nil, properties: [:]) }
        full.coverage = .init(offscreenRequested: false, cutShort: false, omitted: 0, above: 0, below: 0, partial: false)
        var capped = full
        capped.capListing()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(capped.json().utf8)) as? [String: Any])
        XCTAssertEqual((object["elements"] as? [Any])?.count, 400)
        XCTAssertEqual((object["coverage"] as? [String: Any])?["omitted"] as? Int, 225)
        XCTAssertEqual(Hands.limits(coverage: capped.coverage), ["elements_omitted"])
        XCTAssertEqual(full.elements.count, 625)
        XCTAssertTrue(Hands.limits(coverage: full.coverage).isEmpty)
        XCTAssertEqual(Hands.limits(coverage: snapshot().coverage), ["cut_short", "elements_omitted", "partial_coverage"])
        XCTAssertEqual(Hands.limits(cutShort: true, more: true), ["cut_short", "text_truncated"])
        for offset in [Int.max - 20001, Int.max - 20000, Int.max] {
            XCTAssertEqual(Capture.pageBudget(from: offset), Int.max)
            XCTAssertEqual(Capture.page("safe", from: offset).rendered, "no readable text after character \(offset)")
        }
    }

    func testWholePagePanelAndSearchSkipSecureAttributes() {
        for (role, subrole) in [("AXSecureTextField", ""), (kAXTextFieldRole, "AXSecureTextField"),
                                (kAXTextFieldRole, "AXSearchField")] {
            let attributes = HandAttributes(values: [kAXRoleAttribute: role, kAXSubroleAttribute: subrole,
                                                     kAXTitleAttribute: "private", kAXValueAttribute: "canary"])
            for search in [false, true] {
                var text: [String] = []
                let descend = Capture.collectText(attributes, search: search) { if let s = $0 as? String { text.append(s) } }
                XCTAssertEqual(text, subrole == "AXSearchField" ? ["canary"] : [])
                XCTAssertEqual(descend, subrole == "AXSearchField")
            }
        }
    }

    func testSecureValueNeverEntersCommonState() throws {
        let ax = AXUIElementCreateApplication(41001)
        var point = CGPoint.zero, size = CGSize(width: 100, height: 100)
        let attributes = HandAttributes(values: [kAXPositionAttribute: AXValueCreate(.cgPoint, &point)!, kAXSizeAttribute: AXValueCreate(.cgSize, &size)!, kAXRoleAttribute: kAXTextFieldRole, kAXSubroleAttribute: "AXSecureTextField", kAXValueAttribute: "SECRET-FIXTURE"])
        let state = HandState(nodes: [.init(element: ax, attributes: attributes, depth: 0)], window: CGRect(x: 0, y: 0, width: 100, height: 100), full: true, registry: HandRegistry())
        XCTAssertEqual(state.entries.count, 1)
        XCTAssertEqual(state.entries.first?.properties["value"]?.status, .unknown)
        let data = try JSONEncoder().encode(try XCTUnwrap(state.entries.first).properties)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("SECRET-FIXTURE"))
    }
    func testGuardRejectsReplacedIdenticalLookingElementAndMovedTarget() {
        var entry = HandState.Entry(element: AXUIElementCreateApplication(41001), text: "button Save", role: kAXButtonRole, parent: nil, number: 1, frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        let before = HandState(entries: [entry])
        XCTAssertTrue(before.sameTargets(as: before))
        entry.frame = CGRect(x: 30, y: 0, width: 20, height: 20)
        XCTAssertFalse(HandState(entries: [entry]).sameTargets(as: before))
        let replacement = HandState.Entry(element: AXUIElementCreateApplication(41002), text: "button Save", role: kAXButtonRole, parent: nil, number: 1, frame: before.entries[0].frame)
        XCTAssertTrue(HandState(entries: [replacement]).matches(before))
        XCTAssertFalse(HandState(entries: [replacement]).sameTargets(as: before))
    }
    func testCLIAndWireKeepStateToken() throws {
        let request = try HandRequest.parse(["click", "12", "--state-token", "a:2"])
        try request.validate()
        XCTAssertEqual(try JSONDecoder().decode(HandRequest.self, from: JSONEncoder().encode(request)).stateToken, "a:2")
        XCTAssertNoThrow(try HandRequest.parse(["state", "--json", "--screenshot"]).validate())
        XCTAssertThrowsError(try HandRequest.parse(["state", "--state-token", "a:2"]).validate())
        XCTAssertThrowsError(try HandRequest.parse(["do", "click 12", "--state-token", "a:2"]).validate())
        XCTAssertFalse(WindowState.ActionResult(command: "set", basedOnRevision: 1, outcome: "commandReturned", requestedChangeObserved: true).taskResultVerified)
    }
}
