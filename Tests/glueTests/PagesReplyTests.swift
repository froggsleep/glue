@testable import GlueCore
@testable import glue
import XCTest

final class PagesReplyTests: XCTestCase {
    func testWrittenBodyCannotImpersonateNoopReceipt() throws {
        for body in ["glue-pages-unchanged-v1\nunchanged", "glue-pages-written-v1\ntext", "한글🧩", "한글", ""] {
            let reply = try DocumentEdit.pagesReply("glue-pages-written-v1\n" + body + "\n")
            XCTAssertEqual(Array(reply.text.utf8), Array(body.utf8))
            XCTAssertFalse(reply.pagesTextUnchanged)
            XCTAssertTrue(reply.pagesEditMayMoveSelection)
            XCTAssertFalse(reply.description.contains("glue did not write or add an Undo step"))
        }
    }

    func testNoopReceiptAndUncertainResults() throws {
        let reply = try DocumentEdit.pagesReply("glue-pages-unchanged-v1\n한글🧩\n")
        XCTAssertEqual(Array(reply.text.utf8), Array("한글🧩".utf8))
        XCTAssertTrue(reply.pagesTextUnchanged)
        XCTAssertFalse(reply.pagesEditMayMoveSelection)
        XCTAssertTrue(reply.description.contains("glue did not write or add an Undo step"))
        for output in ["", "unframed body", "glue-pages-unchanged-v1", "glue-pages-unknown-v1\ntext"] {
            XCTAssertThrowsError(try DocumentEdit.pagesReply(output))
        }
    }
}
