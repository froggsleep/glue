@testable import GlueCore
@testable import glue
import XCTest

final class DocumentEditRefusalTests: XCTestCase {
    private let guardError = "execution error: glue: person in document (1004)"
    private let neutral = "TextEdit could not confirm that this document is in the background, so glue did not write. Check the active document before trying again."
    private func message(_ error: String, _ family: DocumentEdit.Family?) -> String {
        do {
            _ = try DocumentEdit.interpret(output: "", error: error, status: 1, family: family)
            XCTFail("The guard must still refuse")
            return ""
        } catch let failure as DocumentEdit.Failure { return failure.message }
        catch { XCTFail("Unexpected error: \(error)"); return "" }
    }

    func testAppendStyleChangeRequiresBothOwnedMessageAndNumber() {
        XCTAssertEqual(message("7186:7214: execution error: glue: append style changed (1015)", .textEdit),
                       "the end formatting changed while glue prepared the append; glue did not write. Read it again before retrying")
        for error in [
            "execution error: native error (1015)",
            "execution error: append style changed (1015)",
            "execution error: glue: append style changed (1014)",
            "execution error: glue: append source changed (1015)",
            "execution error: glue: append style changed (-1728)"
        ] {
            XCTAssertTrue(message(error, .textEdit).hasPrefix("the edit result is uncertain"), error)
        }
    }

    func testAppendStyleWordsDoNotOverrideSuccessOrPermissionRefusal() throws {
        XCTAssertEqual(try DocumentEdit.interpret(output: "본문\n",
                       error: "execution error: glue: append style changed (1015)", status: 0, family: .textEdit), "본문")
        XCTAssertTrue(message("execution error: glue: append style changed (-1743)", .textEdit)
            .hasPrefix("glue is not allowed"))
    }

    func testTextEditNativeGuardAvoidsClaimAboutPerson() {
        XCTAssertEqual(message(guardError, .textEdit), neutral)
    }
    func testOtherFamiliesRetainTheirGuardMessage() {
        for family: DocumentEdit.Family in [.pages, .word, .numbers, .keynote] {
            XCTAssertTrue(message(guardError, family).hasPrefix("the person is working in this document"))
        }
    }
    func testLegacyCallerRetainsGuardMessage() {
        XCTAssertTrue(message(guardError, nil).hasPrefix("the person is working in this document"))
    }
    func testMatchingNumberWithoutOwnedGuardRemainsUncertain() {
        XCTAssertTrue(message("execution error: native error (1004)", .textEdit).hasPrefix("the edit result is uncertain"))
    }
    func testGuardWordsWithWrongNumberRemainUncertain() {
        XCTAssertTrue(message("execution error: glue: person in document (-1728)", .textEdit).hasPrefix("the edit result is uncertain"))
    }
    func testPermissionRefusalRemainsPermissionRefusal() {
        XCTAssertTrue(message("execution error: Not authorized (-1743)", .textEdit).hasPrefix("glue is not allowed"))
    }
    func testSuccessfulReplyUnaffected() throws {
        XCTAssertEqual(try DocumentEdit.interpret(output: "본문\n", error: guardError, status: 0, family: .textEdit), "본문")
    }
}
