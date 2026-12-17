@testable import GlueCore
import XCTest
@testable import glue

final class TrailingNewlineCaretTests: XCTestCase {
    func testExactCollapsedLagOnly() {
        let needs = BackgroundTextRelay.needsSingleNewlineCaretCorrection
        XCTAssertTrue(needs("abc\n", NSRange(location: 3, length: 0), NSRange(location: 4, length: 0)))
        XCTAssertTrue(needs("🙂\n", NSRange(location: 2, length: 0), NSRange(location: 3, length: 0)))
        XCTAssertFalse(needs("abc", NSRange(location: 2, length: 0), NSRange(location: 3, length: 0)))
        XCTAssertFalse(needs("abc\n", NSRange(location: 2, length: 0), NSRange(location: 4, length: 0)))
        XCTAssertFalse(needs("abc\n", NSRange(location: 3, length: 1), NSRange(location: 4, length: 0)))
        XCTAssertFalse(needs("abc\n", NSRange(location: 3, length: 0), NSRange(location: 4, length: 1)))
        XCTAssertFalse(needs("abc\n", NSRange(location: 4, length: 0), NSRange(location: 4, length: 0)))
        XCTAssertTrue(needs("abc\nA", NSRange(location: 4, length: 0), NSRange(location: 5, length: 0)))
        XCTAssertFalse(needs("a\nb\n", NSRange(location: 3, length: 0), NSRange(location: 4, length: 0)))
        XCTAssertFalse(needs("a\r\n", NSRange(location: 2, length: 0), NSRange(location: 3, length: 0)))
        XCTAssertFalse(needs("", NSRange(location: 0, length: 0), NSRange(location: 0, length: 0)))
    }
    func testIndexedRangeRoundTripForProvenOmittedLineBreak() {
        for range in [NSRange(location: 0, length: 17), NSRange(location: 17, length: 0), NSRange(location: 0, length: 14), NSRange(location: 17, length: 2)] {
            let indexed = BackgroundTextRelay.indexedTextRange(range, omittedBreak: 15)
            XCTAssertEqual(BackgroundTextRelay.logicalTextRange(indexed, omittedBreak: 15), range)
        }
        XCTAssertEqual(BackgroundTextRelay.indexedTextRange(NSRange(location: 0, length: 17), omittedBreak: 15), NSRange(location: 0, length: 16))
        XCTAssertEqual(BackgroundTextRelay.logicalTextRange(NSRange(location: 16, length: 0), omittedBreak: 15), NSRange(location: 17, length: 0))
        XCTAssertEqual(BackgroundTextRelay.logicalTextRange(NSRange(location: 15, length: 0), omittedBreak: 15), NSRange(location: 15, length: 0))
    }

    func testAmbiguousBoundaryIsRejected() {
        XCTAssertFalse(BackgroundTextRelay.unambiguousIndexedRange(NSRange(location: 15, length: 0), omittedBreak: 15))
        XCTAssertFalse(BackgroundTextRelay.unambiguousIndexedRange(NSRange(location: 0, length: 15), omittedBreak: 15))
        XCTAssertFalse(BackgroundTextRelay.unambiguousIndexedRange(NSRange(location: 15, length: 1), omittedBreak: 15))
        XCTAssertFalse(BackgroundTextRelay.unambiguousIndexedRange(NSRange(location: Int.max, length: 1), omittedBreak: 15))
        XCTAssertTrue(BackgroundTextRelay.unambiguousIndexedRange(NSRange(location: 0, length: 16), omittedBreak: 15))
        XCTAssertTrue(BackgroundTextRelay.unambiguousIndexedRange(NSRange(location: 16, length: 0), omittedBreak: 15))
    }

}
