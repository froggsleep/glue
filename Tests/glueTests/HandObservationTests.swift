@testable import GlueCore
import XCTest
import ApplicationServices
@testable import glue

final class HandObservationTests: XCTestCase {
    private let target = AXUIElementCreateApplication(41001)
    private let other = AXUIElementCreateApplication(41002)

    private func observation(_ role: String = kAXSliderRole, before: String? = "3", requested: String? = "4") -> HandObservation {
        HandObservation(element: target, id: "12", role: role, before: before, requested: requested)
    }
    private func entry(_ element: AXUIElement, role: String = kAXSliderRole, value: String?) -> HandState.Entry {
        HandState.Entry(element: element, text: "control", role: role, parent: nil, value: value ?? "", observedValue: value)
    }

    func testPictureOnlyWhenRequestedValueCannotBeVerified() {
        XCTAssertTrue(observation().needsPicture(after: "3"))
        XCTAssertTrue(observation().needsPicture(after: nil))
        XCTAssertFalse(observation().needsPicture(after: "4.0"))
        XCTAssertFalse(observation(requested: "3").needsPicture(after: "3"))
        XCTAssertTrue(observation(kAXTextFieldRole).needsPicture(after: "4.0"))
        XCTAssertFalse(observation(kAXCheckBoxRole, requested: nil).needsPicture(after: "0"))
        XCTAssertFalse(observation(kAXCheckBoxRole, requested: nil).needsPicture(after: nil))
    }

    func testConfirmedMeansTheActionsOwnChangeWasReadBack() {
        XCTAssertTrue(observation().confirmed(after: "4"))
        XCTAssertFalse(observation().confirmed(after: "3"))
        XCTAssertTrue(observation(kAXCheckBoxRole, before: "0", requested: nil).confirmed(after: "1"))
        // A radio that was already on reads the same afterwards: nothing confirms the click.
        XCTAssertFalse(observation(kAXRadioButtonRole, before: "1", requested: nil).confirmed(after: "1"))
        XCTAssertFalse(observation(kAXCheckBoxRole, before: "0", requested: nil).confirmed(after: nil))
    }

    func testNumberFieldThatAddsAUnitShowsTheWrittenValue() {
        XCTAssertTrue(observation(kAXTextFieldRole, before: "24 pt", requested: "40").result(after: "40 pt").hasSuffix("requested value observed"))
        XCTAssertTrue(observation(kAXTextFieldRole, before: "1 in", requested: "4.5").observed(after: "4.5 in"))
        XCTAssertTrue(observation("AXComboBox", before: "100%", requested: "50").observed(after: "50%"))
        XCTAssertFalse(observation(kAXTextFieldRole, before: "24 pt", requested: "40").observed(after: "24 pt"))
        XCTAssertFalse(observation(kAXTextFieldRole, requested: "40").observed(after: "40 points of text"))
        XCTAssertFalse(observation(kAXTextFieldRole, requested: "40").observed(after: "40 12"))
        XCTAssertFalse(observation(kAXTextFieldRole, requested: "4").observed(after: "4.0"))
        XCTAssertFalse(observation(kAXTextFieldRole, requested: "ab").observed(after: "ab pt"))
        XCTAssertFalse(observation(kAXTextAreaRole, requested: "40").observed(after: "40 pt"))
    }

    func testCanonicalEquivalenceAloneDoesNotConfirmText() {
        for role in [kAXTextFieldRole, kAXTextAreaRole, "AXComboBox"] {
            let write = observation(role, before: "", requested: "한")
            XCTAssertTrue(write.confirmed(after: "한"))
            XCTAssertFalse(write.confirmed(after: "한".decomposedStringWithCanonicalMapping))
        }
    }

    func testSliderAcceptedAndIgnoredWrite() {
        XCTAssertTrue(observation().result(in: HandState(entries: [entry(target, value: "4")])).hasSuffix("requested value observed"))
        let ignored = observation().result(in: HandState(entries: [entry(target, value: "3"), entry(other, value: "99")]))
        XCTAssertEqual(ignored, "observed [12] · before=\"3\" requested=\"4\" after=\"3\" · application unverified (accessibility value differs from request and may be stale; inspect the screenshot and application result before retrying)")
    }

    func testSteppedControlBetweenStepsSaysNearestStep() {
        var stepped = observation(before: "3.3628", requested: "5")
        stepped.nearestStep = 0.33467
        XCTAssertEqual(stepped.result(after: "5.036778988672327"),
                       "observed [12] · before=\"3.3628\" requested=\"5\" after=\"5.036778988672327\" · nearest step observed (it moves in steps of 0.335; the request lies between two steps)")
        XCTAssertFalse(stepped.needsPicture(after: "5.036778988672327"))
        XCTAssertEqual(HandObservation.shownStep(0.009999990463256836), "0.01")
        // More than half a step away is not the nearest step: the app stopped short or moved on its own.
        XCTAssertTrue(stepped.result(after: "4.7").hasSuffix("before retrying)"))
        XCTAssertTrue(stepped.needsPicture(after: "4.7"))
        XCTAssertTrue(stepped.result(after: "5").hasSuffix("requested value observed"))
        // Without stepping, a near value stays unverified.
        XCTAssertTrue(observation(requested: "5").result(after: "5.036778988672327").hasSuffix("before retrying)"))
    }

    func testAlreadyHeldOnlyWhenTheRequestMatchesTheOldValue() {
        XCTAssertTrue(observation(before: "3.362800488672328", requested: "3.3628").alreadyHeld(after: "3.362800488672328"))
        XCTAssertTrue(observation(before: "4", requested: "4").alreadyHeld(after: "4"))
        XCTAssertTrue(observation(kAXTextFieldRole, before: "12 pt", requested: "12").alreadyHeld(after: "12 pt"))
        XCTAssertFalse(observation(before: "3", requested: "4").alreadyHeld(after: "4"))
        XCTAssertFalse(observation(before: nil, requested: "4").alreadyHeld(after: "4"))
        XCTAssertFalse(observation(before: "4", requested: "4").alreadyHeld(after: "3"))
    }

    func testTextFieldThatKeptItsOldValueSuggestsTyping() {
        for role in [kAXTextFieldRole, kAXTextAreaRole, "AXComboBox"] {
            let kept = observation(role, before: "", requested: "note").result(after: "")
            XCTAssertTrue(kept.hasSuffix("click the field and use `glue type`"), kept)
        }
        XCTAssertTrue(observation(kAXTextAreaRole, before: "old", requested: "note").result(after: "other").hasSuffix("before retrying)"))
        XCTAssertTrue(observation(kAXTextAreaRole, before: nil, requested: "note").result(after: "").hasSuffix("before retrying)"))
    }

    func testCheckboxIgnoresUnrelatedChanges() {
        let click = observation(kAXCheckBoxRole, before: "0", requested: nil)
        XCTAssertTrue(click.result(in: HandState(entries: [entry(target, role: kAXCheckBoxRole, value: "1")])).hasSuffix(" · changed"))
        XCTAssertEqual(click.result(in: HandState(entries: [entry(target, role: kAXCheckBoxRole, value: "0"), entry(other, value: "42")])),
                       "observed [12] · before=unchecked after=unchecked · unchanged")
    }

    func testMissingReplacedAndUnreadableTargetsAreUnverified() {
        for state in [HandState(entries: []), HandState(entries: [entry(other, value: "4")]),
                      HandState(entries: [entry(target, role: kAXTextFieldRole, value: "4")]),
                      HandState(entries: [entry(target, value: nil)])] {
            XCTAssertTrue(observation().result(in: state).contains("after=unavailable · unverified"))
        }
    }

    func testEmptyValueIsDistinctFromUnavailable() {
        let clear = observation(kAXTextFieldRole, before: "hello", requested: "")
        XCTAssertTrue(clear.result(in: HandState(entries: [entry(target, role: kAXTextFieldRole, value: "")])).hasSuffix("requested value observed"))
        XCTAssertTrue(clear.result(in: HandState(entries: [entry(target, role: kAXTextFieldRole, value: nil)])).contains("unverified"))
    }

    func testNumericNormalizationDoesNotAlterTextSemantics() {
        XCTAssertTrue(observation().result(after: "4.0").hasSuffix("requested value observed"))
        XCTAssertTrue(observation(kAXTextFieldRole).result(after: "4.0").hasSuffix("application unverified (accessibility value differs from request and may be stale; inspect the screenshot and application result before retrying)"))
        XCTAssertTrue(observation(requested: "3").result(after: "3").hasSuffix("requested value observed"))
        XCTAssertTrue(observation(requested: "0.537").result(after: "0.5370000004768372").hasSuffix("requested value observed"))
        XCTAssertFalse(observation(requested: "0.537").result(after: "0.538").hasSuffix("requested value observed"))
        XCTAssertTrue(observation(requested: "0.9").result(after: "0.9000001049041748").hasSuffix("requested value observed"))
        XCTAssertTrue(observation(requested: "0").result(after: "1.4901161415892261e-09").hasSuffix("requested value observed"))
        XCTAssertFalse(observation(requested: "0").result(after: "0.001").hasSuffix("requested value observed"))
        XCTAssertFalse(observation(requested: "0.9").result(after: "0.9001").hasSuffix("requested value observed"))
        XCTAssertFalse(observation(requested: "95").result(after: "95.01").hasSuffix("requested value observed"))
    }

    func testRadioAndMixedCheckboxAndMissingBefore() {
        XCTAssertTrue(observation(kAXRadioButtonRole, before: "1", requested: nil).result(after: "1").hasSuffix("unchanged"))
        XCTAssertTrue(observation(kAXCheckBoxRole, before: "2", requested: nil).result(after: "1").contains("before=mixed after=checked · changed"))
        XCTAssertTrue(observation(kAXCheckBoxRole, before: nil, requested: nil).result(after: "1").hasSuffix("change unverified"))
    }
}
