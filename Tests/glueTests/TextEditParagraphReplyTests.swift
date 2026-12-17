@testable import GlueCore
@testable import glue
import XCTest
import Foundation

final class TextEditParagraphReplyTests: XCTestCase {
    func testExactParagraphReceiptPreservesBytesAndReportsNoWrite() throws {
        let body = "glue-paragraph-unchanged-v1\n한글🙂e\u{0301}\r\n\n"
        let reply = try DocumentEdit.textEditReply("glue-paragraph-unchanged-v1\nglue-full-v1\n" + body + "\n", operation: .paragraph)
        XCTAssertEqual(Array(reply.text.utf8), Array(body.utf8))
        XCTAssertEqual(Array(reply.text.utf16), Array(body.utf16))
        XCTAssertTrue(reply.description.contains("The requested paragraph already matches exactly. glue did not write or add an Undo step."))
        XCTAssertFalse(reply.textEditParagraphHasNoUndo)
        XCTAssertFalse(reply.textEditWholeTextReplacesFormatting)
        XCTAssertFalse(reply.textEditTextUnchanged)
        XCTAssertTrue(reply.textEditRTFSaveMayComposeAccents)
    }

    func testParagraphNoopExcerptRetainsItsLimit() throws {
        let reply = try DocumentEdit.textEditReply("glue-paragraph-unchanged-v1\nglue-excerpt-v1\nbody\n", operation: .paragraph)
        XCTAssertTrue(reply.excerpt)
        XCTAssertEqual(reply.text, "body")
        XCTAssertTrue(reply.description.contains("remaining text omitted"))
        XCTAssertFalse(reply.description.contains("completed the edit"))
    }

    func testBodyCannotImpersonateParagraphNoopReceipt() throws {
        let body = "glue-paragraph-unchanged-v1\nglue-full-v1\nbody"
        let reply = try DocumentEdit.textEditReply("glue-full-v1\n" + body + "\n", operation: .paragraph)
        XCTAssertEqual(reply.text, body)
        XCTAssertTrue(reply.textEditParagraphHasNoUndo)
        XCTAssertFalse(reply.description.contains("glue did not write or add an Undo step"))
    }

    func testNoopMarkersAreOperationSpecific() {
        for operation: DocumentEdit.Operation in [.text, .append] {
            XCTAssertThrowsError(try DocumentEdit.textEditReply("glue-paragraph-unchanged-v1\nglue-full-v1\nbody\n", operation: operation))
        }
        XCTAssertThrowsError(try DocumentEdit.textEditReply("glue-unchanged-v1\nglue-full-v1\nbody\n", operation: .paragraph))
    }

    func testExistingWholeTextNoopReceiptIsUnchanged() throws {
        let reply = try DocumentEdit.textEditReply("glue-unchanged-v1\nglue-full-v1\nbody\n", operation: .text)
        XCTAssertTrue(reply.textEditTextUnchanged)
        XCTAssertFalse(reply.textEditParagraphHasNoUndo)
        XCTAssertTrue(reply.description.contains("The requested text already matches the document exactly."))
    }
}
