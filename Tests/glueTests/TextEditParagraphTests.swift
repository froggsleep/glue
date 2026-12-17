@testable import GlueCore
import XCTest
@testable import glue

final class TextEditParagraphTests: XCTestCase {
    func testAppendUsesExactEndAndNativeLFMeaning() {
        for (before, addition, expected) in [
            ("", "한🙂", "한🙂"), ("old", "new", "old\nnew"),
            ("old\n", "new", "old\nnew"), ("old\r\n", "new", "old\r\nnew"),
            ("old\r", "new", "old\r\nnew"), ("é🙂e\u{0301}", "é", "é🙂e\u{0301}\né"),
            ("old", "", "old\n"), ("old\n", "", "old\n"), ("", "", ""),
            ("old", "\nnew\n", "old\n\nnew\n")
        ] {
            let change = TextEditParagraph.append(to: before, text: addition)
            XCTAssertEqual(change.range, NSRange(location: before.utf16.count, length: 0))
            XCTAssertEqual(Array((before as NSString).replacingCharacters(in: change.range, with: change.text).utf8), Array(expected.utf8))
        }
    }

    func testAdjacentPairChangeKeepsOutsideBytesAndUTF16Boundaries() throws {
        for (before, after) in [
            ("FIRST🙂\nold#\nsecond\nLASTé", "FIRST🙂\n한글🙂\ne\u{0301}new\nLASTé"),
            ("F\n\nold\nL", "F\nnew\n\nL"),
            ("F\na\nb\nL\n", "F\n\n\nL\n"),
            ("F\né\nb\nL", "F\ne\u{0301}\nB\nL")
        ] {
            let change = try XCTUnwrap(TextEditParagraph.adjacentPairChange(from: before, to: after))
            XCTAssertEqual(Array((before as NSString).replacingCharacters(in: change.range, with: change.text).utf8), Array(after.utf8))
            XCTAssertEqual(change.range.location, (before.components(separatedBy: "\n")[0] + "\n").utf16.count)
        }
    }
    func testAdjacentPairChangeDeclinesGapsAndSeparatorChanges() {
        for (before, after) in [
            ("F\na\nb\nc\nL", "F\nA\nb\nC\nL"),
            ("F\na\nb\nc\nL", "F\nA\nB\nC\nL"),
            ("F\na\nb\nL", "F\nA\nb\nL"),
            ("F\na\nb\nL", "F\na\nb\nL"),
            ("F\na\nb\nL", "F\nA\nB\nextra\nL"),
            ("a\nb\nL", "A\nB\nL"),
            ("F\na\nb", "F\nA\nB"),
            ("F\r\na\r\nb\r\nL", "F\r\nA\r\nB\r\nL"),
            ("F\na\nb\nL", "F\nA\rB\nL"),
            ("F\na\nb\nL", "F\nA\u{2028}\nB\nL"),
            ("F\na\nb\nL", "F\nA\u{2029}\nB\nL")
        ] { XCTAssertNil(TextEditParagraph.adjacentPairChange(from: before, to: after)) }
    }

    func testSingleChangePreservesSurroundingBytesAndSeparators() throws {
        for (before, after, number, replacement) in [
            ("first\nold\nlast", "first\n한글🙂e\u{0301}\nlast", 2, "한글🙂e\u{0301}"),
            ("first\nold\n", "first\nnew\n", 2, "new"),
            ("\nlast", "new\nlast", 1, "new"),
            ("first\nold", "first\n", 2, ""),
            ("é\nlast", "e\u{0301}\nlast", 1, "e\u{0301}")
        ] {
            let change = try XCTUnwrap(TextEditParagraph.singleChange(from: before, to: after))
            XCTAssertEqual(change.number, number)
            XCTAssertEqual(Array(change.text.utf8), Array(replacement.utf8))
            let range = try TextEditParagraph.range(in: before, number: change.number)
            XCTAssertEqual(Array((before as NSString).replacingCharacters(in: range, with: change.text).utf8), Array(after.utf8))
        }
    }
    func testSingleChangeDeclinesOtherEdits() {
        for (before, after) in [
            ("first\nlast", "first\nlast"), ("first\nlast", "FIRST\nLAST"),
            ("first\nlast", "first\nnew\nlast"), ("first\n", "first\nnew"),
            ("old", "new"), ("", "new"), ("old\r\nlast", "new\r\nlast"),
            ("old\rlast", "new\rlast"), ("old\u{2028}last", "new\u{2028}last"),
            ("old\u{2029}last", "new\u{2029}last"), ("old\nlast", "new\rlast"),
            ("old\nlast", "new\u{2028}part\nlast")
        ] { XCTAssertNil(TextEditParagraph.singleChange(from: before, to: after), "\(before.debugDescription) -> \(after.debugDescription)") }
    }

    func testUTF16AndExistingTerminators() throws {
        for separator in ["\n", "\r\n", "\r", "\u{2029}"] {
            let body = "한🙂e\u{0301}" + separator + "tail"
            let range = try TextEditParagraph.range(in: body, number: 1)
            XCTAssertEqual((body as NSString).replacingCharacters(in: range, with: "new"), "new" + separator + "tail")
            XCTAssertEqual((body as NSString).substring(with: try TextEditParagraph.range(in: body, number: 2)), "tail")
        }
    }
    func testEmptyAndMissingParagraphs() throws {
        XCTAssertEqual(try TextEditParagraph.range(in: "\nsecond", number: 1), NSRange(location: 0, length: 0))
        for (text, number) in [("", 1), ("one\n", 2), ("one", 0), ("one", -1)] {
            XCTAssertThrowsError(try TextEditParagraph.range(in: text, number: number))
        }
    }
}
