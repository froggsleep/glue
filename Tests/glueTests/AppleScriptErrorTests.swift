@testable import GlueCore
@testable import glue
import XCTest

final class AppleScriptErrorTests: XCTestCase {
    func testOnlyTerminalNumberIdentifiesError() {
        XCTAssertEqual(AppleScriptError.number("1004:1007: execution error: /tmp/1012.txt (-1728)\n"), -1728)
        for value in ["1004", "error (1004) trailing", "error (1004)\nmore", "error (10040)"] {
            XCTAssertNotEqual(AppleScriptError.number(value), 1004)
        }
        XCTAssertNil(AppleScriptError.number("execution error without a number"))
        XCTAssertEqual(AppleScriptError.number("offset: execution error: message\nline (1012)\n"), 1012)
    }

    func testGuardRequiresExactMessageAndNumber() {
        XCTAssertTrue(AppleScriptError.isGuard("100:145: execution error: TextEdit got an error: glue: person in document (1004)\n", code: 1004, message: "person in document"))
        for value in ["glue: person in document (-1004)", "glue: person in document (10040)", "native failure (1004)", "glue: person in document (1004) (-1728)", "file-glue: person in document (1004)"] {
            XCTAssertFalse(AppleScriptError.isGuard(value, code: 1004, message: "person in document"))
        }
    }

    func testEditDoesNotClaimNoWriteFromPayloadPathOrOffset() {
        for code in [1001, 1004, 1005, 1007, 1008, 1009, 1010, 1011, 1012, 1013, -1743] {
            for error in ["\(code):20000: execution error: native failure (-1728)", "1:2: execution error: /tmp/\(code).txt (-1728)", "payload \(code) (-1728)", "native failure (\(code))"] where code != -1743 || !error.hasSuffix("(-1743)") {
                XCTAssertThrowsError(try DocumentEdit.interpret(output: "", error: error, status: 1)) {
                    XCTAssertTrue(($0 as? DocumentEdit.Failure)?.message.contains("result is uncertain") == true, error)
                }
            }
        }
        XCTAssertThrowsError(try DocumentEdit.interpret(output: "", error: "failure without number", status: 1)) {
            XCTAssertTrue(($0 as? DocumentEdit.Failure)?.message.contains("result is uncertain") == true)
        }
    }

    func testSaveDistinguishesPreDispatchAndUncertainResults() {
        for message in ["save identity mismatch", "save file missing", "save file changed"] {
            XCTAssertThrowsError(try DocumentSave.interpret(output: "", error: "execution error: glue: \(message) (1012)", status: 1)) {
                XCTAssertTrue(($0 as? DocumentEdit.Failure)?.message.contains("no save was sent") == true)
            }
        }
        for message in ["save identity changed after dispatch", "document still modified after save"] {
            XCTAssertThrowsError(try DocumentSave.interpret(output: "", error: "execution error: glue: \(message) (1013)", status: 1)) {
                XCTAssertTrue(($0 as? DocumentEdit.Failure)?.message.contains("save was sent but") == true)
            }
        }
        for error in ["1012:1013: execution error: /tmp/1004.txt (-1728)", "glue: save file changed (1012) (-1728)", "native save error (1012)", "no number"] {
            XCTAssertThrowsError(try DocumentSave.interpret(output: "", error: error, status: 1)) {
                XCTAssertTrue(($0 as? DocumentEdit.Failure)?.message.contains("result is uncertain") == true)
            }
        }
        XCTAssertEqual(try DocumentSave.interpret(output: "saved\n", error: "1012", status: 0), "saved")
    }

    func testTableNumbersDoNotClaimNothingChanged() {
        for error in ["1007:1009: execution error: formula C2 (-1728)", "native failure (1011)", "payload 1010 1006 (-1728)"] {
            XCTAssertThrowsError(try TableCommand.interpret(output: "", error: error, status: 1)) {
                XCTAssertTrue(($0 as? DocumentEdit.Failure)?.message.contains("result is uncertain") == true)
            }
        }
    }

    func testBrowserDoesNotConfusePathWithGuardOrConsent() {
        for error in ["1001:1743: execution error: /tmp/-1743.txt (-1728)", "Not authorized is document text (-1728)", "native failure (1001)"] {
            XCTAssertThrowsError(try BrowserScript.interpret(output: "", error: error, status: 1)) {
                XCTAssertTrue(($0 as? BrowserScript.Failure)?.message.contains("browser refused the script") == true)
            }
        }
    }
}
