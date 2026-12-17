@testable import GlueCore
import XCTest
import ApplicationServices

final class HandEvidenceTests: XCTestCase {
    func testRenderedWordsCannotCertifyDelivery() {
        let reply = HandReply(text: "clicked [19] button \"Test · verified\"")
        let result = Hands.stepReply(reply, sent: true, batchSent: true)
        XCTAssertEqual(result.delivery, .deliveredUnverified)
        XCTAssertEqual(result.retry, .unsafe)
        let observed = HandEvidence(readback: true)
        let text = HandReply(text: "set [2]")
        XCTAssertEqual(Hands.stepReply(text, sent: true, batchSent: true, evidence: observed).delivery, .deliveredVerified)
        XCTAssertEqual(Hands.stepReply(text, sent: false, batchSent: true, evidence: observed).delivery, .notDelivered)
        let error = HandReply(error: "interrupted")
        XCTAssertEqual(Hands.stepReply(error, sent: true, batchSent: true, evidence: observed).delivery, .deliveredUnverified)
        XCTAssertFalse(HandEvidence(directlyConfirmed: true, readback: false).confirmed)
    }

    func testMixedBatchDoesNotInheritFinalResult() {
        var batch = HandBatchEvidence()
        XCTAssertFalse(batch.confirmed)
        batch.record(.notDelivered)
        XCTAssertFalse(batch.confirmed)
        batch.record(.deliveredVerified)
        XCTAssertTrue(batch.confirmed)
        batch.record(.deliveredUnverified)
        batch.record(.deliveredVerified)
        XCTAssertFalse(batch.confirmed)
        XCTAssertEqual(batch.summary, "\nsteps · 1 not_delivered, 2 delivered_verified, 3 delivered_unverified, 4 delivered_verified")
    }

    func testFullEditRequiresSameReceiverRoleAndBytes() {
        let field = AXUIElementCreateApplication(31001), other = AXUIElementCreateApplication(31002)
        let edit = HandTextEdit(element: field, role: kAXTextFieldRole, expected: "a한b")
        func entry(_ element: AXUIElement, _ value: String?, _ role: String = kAXTextFieldRole) -> HandState.Entry {
            HandState.Entry(element: element, text: "field", role: role, parent: nil, observedValue: value)
        }
        XCTAssertEqual(edit.matches(in: HandState(entries: [entry(field, "a한b")])), true)
        XCTAssertEqual(edit.matches(in: HandState(entries: [entry(field, "ab"), entry(other, "a한b")])), false)
        XCTAssertNil(edit.matches(in: HandState(entries: [entry(other, "a한b")])))
        XCTAssertNil(edit.matches(in: HandState(entries: [entry(field, nil)])))
        XCTAssertNil(edit.matches(in: HandState(entries: [entry(field, "a한b", kAXStaticTextRole)])))
        XCTAssertEqual(edit.matches("a한한b"), false)
        XCTAssertEqual(edit.matches("a한b".decomposedStringWithCanonicalMapping), false)
    }

    func testEachPrefixReplacesTheOriginalSelectionAndUsesUTF16() {
        let selected = NSRange(location: 1, length: 2)
        let initial = HandTextEdit.progress(before: "a12z", range: selected, inserted: "")
        XCTAssertEqual(initial.text, "a12z")
        XCTAssertEqual(initial.selection, selected)
        let prefix = HandTextEdit.progress(before: "a12z", range: selected, inserted: "한🐸")
        XCTAssertEqual(prefix.text, "a한🐸z")
        XCTAssertEqual(prefix.selection, NSRange(location: 4, length: 0))
    }

    func testPanelCountsAreIndependentAcrossQueues() async throws {
        let first = HandInput.Counter(), second = HandInput.Counter()
        try await HandInput.$counter.withValue(first) {
            HandInput.mark()
            try await HandInput.$counter.withValue(second) {
                XCTAssertEqual(HandInput.sent, 0)
                try await HandWalk.perform { HandInput.mark() }
                await Task.detached { [owner = HandInput.counter] in HandInput.mark(owner) }.value
                XCTAssertEqual(HandInput.sent, 2)
            }
            XCTAssertEqual(HandInput.sent, 1)
        }
    }
}
