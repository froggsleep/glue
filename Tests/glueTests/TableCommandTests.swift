@testable import GlueCore
import XCTest
@testable import glue

final class TableCommandTests: XCTestCase {
    private func child(_ script: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", script]
        return process
    }

    func testTableCommandDrainsBothStreamsAndMarksDeliveryOnce() async throws {
        try await HandInput.$counter.withValue(HandInput.Counter()) {
            let process = child("print STDOUT 'o' x 262144; print STDERR 'e' x 262144;")
            let result = try await TableCommand.execute(process, pid: -1, timeout: 2)
            XCTAssertEqual(result, String(repeating: "o", count: 262144))
            XCTAssertFalse(process.isRunning)
            XCTAssertEqual(HandInput.sent, 1)
        }
    }

    func testLargeTableErrorPreservesOriginalRefusal() async throws {
        let process = child("print STDERR 'e' x 262144; print STDERR ': glue: no selection (1006)'; exit 1;")
        do {
            _ = try await TableCommand.execute(process, pid: -1, timeout: 2)
            XCTFail("expected a refusal")
        } catch let failure as DocumentEdit.Failure {
            XCTAssertTrue(failure.message.contains("no table on this sheet has a selection"))
        }
        XCTAssertFalse(process.isRunning)
    }

    func testTableTimeoutReapsChildAndWarnsBeforeRetry() async throws {
        let process = child("$SIG{TERM}='IGNORE'; sleep 10;")
        do {
            _ = try await TableCommand.execute(process, pid: -1, timeout: 0.2)
            XCTFail("expected a timeout")
        } catch let failure as DocumentEdit.Failure {
            XCTAssertTrue(failure.message.contains("Inspect the table before trying again"))
        }
        XCTAssertFalse(process.isRunning)
    }

    func testMenuPathsMapToNumbersCommands() {
        XCTAssertEqual(TableCommand.action(menu: ["Table", "Add Row Below"]), .rowBelow)
        XCTAssertEqual(TableCommand.action(menu: ["table", " add column before "]), .columnBefore)
        XCTAssertEqual(TableCommand.action(menu: ["Table", "Transpose Rows and Columns"]), .transpose)
        XCTAssertEqual(TableCommand.action(menu: ["Table", "Unmerge Cells"]), .unmerge)
        XCTAssertNil(TableCommand.action(menu: ["Table", "Delete Row"]))
        XCTAssertNil(TableCommand.action(menu: ["Edit", "Add Row Below"]))
        XCTAssertNil(TableCommand.action(menu: ["Table", "Add Row Below", "x"]))
        XCTAssertEqual(TableCommand.action(menu: ["Table", "Autofill Cells", "Autofill Down"]), .fillDown)
        XCTAssertEqual(TableCommand.action(menu: ["table", "autofill cells", " Autofill Left "]), .fillLeft)
        XCTAssertNil(TableCommand.action(menu: ["Table", "Autofill Cells", "Autofill from Row Above"]))
        XCTAssertNil(TableCommand.action(menu: ["Table", "Autofill Cells", "Merge"]))
        XCTAssertNil(TableCommand.action(menu: ["Table", "Autofill Down"]))
    }

    func testDataFormatNamesMapToNumbersFormats() {
        XCTAssertEqual(TableCommand.dataFormat("Percentage"), "percent")
        XCTAssertEqual(TableCommand.dataFormat(" currency "), "currency")
        XCTAssertEqual(TableCommand.dataFormat("Date & Time"), "date and time")
        XCTAssertEqual(TableCommand.dataFormat("Star Rating"), "rating")
        XCTAssertEqual(TableCommand.dataFormat("Pop-Up Menu"), "pop up menu")
        XCTAssertNil(TableCommand.dataFormat("Bold"))
        XCTAssertNil(TableCommand.dataFormat(""))
        XCTAssertTrue(TableCommand.appleScript.contains("set format of s to percent"))
        XCTAssertTrue(TableCommand.formatReply("Percentage", "x").contains("path: apple-events"))
        XCTAssertThrowsError(try TableCommand.interpret(output: "", error: "execution error: glue: format not taken (1011)", status: 1)) {
            XCTAssertTrue(($0 as? DocumentEdit.Failure)?.message.contains("kept the cells' old data format") == true)
        }
    }

    func testOptionArrowsMapToRowAndColumnCommands() {
        XCTAssertEqual(TableCommand.action(key: "alt+down"), .rowBelow)
        XCTAssertEqual(TableCommand.action(key: "Option+Up"), .rowAbove)
        XCTAssertEqual(TableCommand.action(key: "opt+left"), .columnBefore)
        XCTAssertEqual(TableCommand.action(key: "alt+right"), .columnAfter)
        XCTAssertNil(TableCommand.action(key: "down"))
        XCTAssertNil(TableCommand.action(key: "cmd+down"))
        XCTAssertNil(TableCommand.action(key: "alt+shift+down"))
    }

    func testScriptTakesItsWordsAsArguments() {
        XCTAssertTrue(TableCommand.appleScript.contains("item 2 of argv"))
        XCTAssertTrue(TableCommand.appleScript.contains("number 1004"))
        for action in TableCommand.Action.allCases where action.rawValue.hasPrefix("add") {
            XCTAssertTrue(TableCommand.appleScript.contains("\"\(action.rawValue)\""))
        }
    }

    func testRefusalsReadAsSentences() {
        XCTAssertThrowsError(try TableCommand.interpret(output: "", error: "glue: no selection (1006)", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("select cells first"))
        }
        XCTAssertThrowsError(try TableCommand.interpret(output: "", error: "glue: person in document (1004)", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("person is working"))
        }
        XCTAssertThrowsError(try TableCommand.interpret(output: "", error: "2197:2220: execution error: Numbers got an error: The selected cells cannot be merged (-10000)", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("cannot merge this selection"))
            XCTAssertFalse($0.localizedDescription.contains("execution error"))
        }
        XCTAssertThrowsError(try TableCommand.interpret(output: "", error: "2228:2253: execution error: Numbers got an error: The selected cells cannot be unmerged (-10000)", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("nothing to unmerge"))
        }
        XCTAssertThrowsError(try TableCommand.interpret(output: "", error: "88:120: execution error: glue: formula C2 (1007)", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("source cell C2 holds a formula"))
        }
        XCTAssertThrowsError(try TableCommand.interpret(output: "", error: "execution error: glue: one line (1009)", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("nothing to fill"))
        }
        XCTAssertTrue(TableCommand.reply(.fillDown, "x").contains("filled the selection down"))
        XCTAssertEqual(try TableCommand.interpret(output: "23 rows, 7 columns; selected C4:C4\n", error: "", status: 0), "23 rows, 7 columns; selected C4:C4")
    }
}
