@testable import GlueCore
import XCTest
@testable import glue

final class BackgroundTextRelayTests: XCTestCase {
    func testFirstInputReplacementRequiresExactBytesAndUTF16Caret() {
        for value in ["N", "한", "🙂", "e\u{301}"] {
            let caret = NSRange(location: (value as NSString).length, length: 0)
            XCTAssertTrue(BackgroundTextRelay.confirmsFirstInput(actual: value, selection: caret, expected: value, caret: caret))
            XCTAssertFalse(BackgroundTextRelay.confirmsFirstInput(actual: value + value, selection: caret, expected: value, caret: caret))
            XCTAssertFalse(BackgroundTextRelay.confirmsFirstInput(actual: value, selection: NSRange(location: 0, length: 0), expected: value, caret: caret))
        }
        XCTAssertFalse(BackgroundTextRelay.confirmsFirstInput(actual: "é", selection: NSRange(location: 2, length: 0), expected: "e\u{301}", caret: NSRange(location: 2, length: 0)))
        XCTAssertFalse(BackgroundTextRelay.confirmsFirstInput(actual: "", selection: NSRange(location: 0, length: 0), expected: "", caret: NSRange(location: 0, length: 0)))
        XCTAssertFalse(BackgroundTextRelay.confirmsFirstInput(actual: "N", selection: NSRange(location: 0, length: 1), expected: "N", caret: NSRange(location: 0, length: 1)))
    }

    func testDoubleClickUsesNativeWordBoundariesAndUTF16Offsets() throws {
        for (text, index, wanted) in [("alpha beta gamma", 7, "beta"), ("😀 hello world", 5, "hello"), ("한글 단어", 1, "한글"), ("one,two", 5, "two")] {
            let range = try BackgroundTextRelay.doubleClickRange(in: text, at: index)
            XCTAssertEqual((text as NSString).substring(with: range), wanted)
        }
        for index in [-1, 3, Int.max] {
            XCTAssertThrowsError(try BackgroundTextRelay.doubleClickRange(in: "abc", at: index))
        }
        XCTAssertThrowsError(try BackgroundTextRelay.doubleClickRange(in: "", at: 0))
    }

    func testBackspaceRemovesWholeComposedCharacters() throws {
        for suffix in ["🐸", "👨‍👩‍👧‍👦", "🇰🇷", "e\u{301}", "한"] {
            let text = "before" + suffix
            let range = try BackgroundTextRelay.deletionRange(in: text, selection: NSRange(location: (text as NSString).length, length: 0))
            XCTAssertEqual((text as NSString).replacingCharacters(in: range, with: ""), "before")
        }
    }
    func testBackspaceKeepsSelectedSpanAndBeginningIsNoOp() throws {
        let selected = NSRange(location: 2, length: 3)
        XCTAssertEqual(try BackgroundTextRelay.deletionRange(in: "abcdef", selection: selected), selected)
        XCTAssertEqual(try BackgroundTextRelay.deletionRange(in: "abc", selection: NSRange(location: 0, length: 0)), NSRange(location: 0, length: 0))
    }
    func testInvalidSelectionIsRejectedBeforeStringIndexing() {
        for range in [NSRange(location: -1, length: 0), NSRange(location: 1, length: -1), NSRange(location: 4, length: 0), NSRange(location: 2, length: 2), NSRange(location: 1, length: Int.max)] {
            XCTAssertThrowsError(try BackgroundTextRelay.deletionRange(in: "abc", selection: range))
        }
    }
    func testExplicitTypingKeepsTextPrivateAndBatchTargetIntact() throws {
        let request = try HandRequest.parse(["type", "12", "secret"])
        try request.validate()
        XCTAssertEqual(HandAudit.input(request), "secret")
        let audit = HandAudit(request)
        XCTAssertNotEqual(audit.clean("secret"), "secret")
        let step = try HandStep.parse(["type 12 'hello world'"])[0].request()
        XCTAssertEqual(step.args, ["12", "hello world"])
        for arguments in [["type", "oops", "text"], ["type", "0", "text"], ["type", "-1", "text"]] {
            XCTAssertThrowsError(try HandRequest.parse(arguments).validate())
        }
        try HandRequest.parse(["type", "123"]).validate()
    }

    func testMatchRangeNamesOnePlace() throws {
        XCTAssertEqual(try BackgroundTextRelay.matchRange(of: "beta", in: "alpha beta gamma"), NSRange(location: 6, length: 4))
        XCTAssertEqual(try BackgroundTextRelay.matchRange(of: "BETA", in: "alpha beta"), NSRange(location: 6, length: 4))
        XCTAssertEqual(try BackgroundTextRelay.matchRange(of: "가나", in: "😀 가나다"), NSRange(location: 3, length: 2))
        XCTAssertThrowsError(try BackgroundTextRelay.matchRange(of: "a", in: "banana")) { error in
            XCTAssertEqual(error as? BackgroundTextRelay.TextMatchFailure, .ambiguous("a", 3))
        }
        XCTAssertThrowsError(try BackgroundTextRelay.matchRange(of: "zeta", in: "alpha"))
        XCTAssertThrowsError(try BackgroundTextRelay.matchRange(of: "", in: "alpha"))
        // An exact-case match wins over case-insensitive ones elsewhere.
        XCTAssertEqual(try BackgroundTextRelay.matchRange(of: "Beta", in: "beta Beta"), NSRange(location: 5, length: 4))
    }

    func testMatchRangesSelectsSeveralSeparatePassagesInOrder() throws {
        XCTAssertEqual(try BackgroundTextRelay.matchRanges(of: ["delta", "beta"], in: "alpha beta gamma\nthird delta row"),
                       [NSRange(location: 6, length: 4), NSRange(location: 23, length: 5)])
        XCTAssertThrowsError(try BackgroundTextRelay.matchRanges(of: ["beta g", "gamma"], in: "alpha beta gamma")) { error in
            XCTAssertEqual(error as? BackgroundTextRelay.TextMatchFailure, .overlapping)
        }
        XCTAssertThrowsError(try BackgroundTextRelay.matchRanges(of: ["beta", "zeta"], in: "alpha beta"))
        XCTAssertNoThrow(try HandRequest.parse(["select", "7", "beta", "delta"]).validate())
    }
}

final class BackgroundKeyRelayResolveTests: XCTestCase {
    func testResolveRetriesThenSucceeds() {
        var calls = 0
        let result = BackgroundKeyRelay.resolveWithRetry(pause: 0) { calls += 1; return calls < 3 ? -600 : 0 }
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.tries, 3)
    }

    func testResolveReportsLastStatusAfterGivingUp() {
        var calls = 0
        let result = BackgroundKeyRelay.resolveWithRetry(pause: 0) { calls += 1; return -600 }
        XCTAssertEqual(result.status, -600)
        XCTAssertEqual(result.tries, 3)
        XCTAssertEqual(calls, 3)
    }
}
