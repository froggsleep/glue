@testable import GlueCore
@testable import glue
import XCTest

final class DocumentEditTests: XCTestCase {
    func testParse() throws {
        XCTAssertEqual(try DocumentEdit.parse(["text", "hello"]).0, .text)
        XCTAssertEqual(try DocumentEdit.parse(["paragraph", "2", "x"]).1, ["2", "x"])
        XCTAssertEqual(try DocumentEdit.parse(["cell", "B12", "3"]).0, .cell)
        XCTAssertThrowsError(try DocumentEdit.parse(["paragraph", "0", "x"]))
        XCTAssertThrowsError(try DocumentEdit.parse(["cell", "12", "x"]))
        XCTAssertEqual(try DocumentEdit.parse(["cell", "B12", "3"]).1, ["B12", "3", "", ""])
        XCTAssertEqual(try DocumentEdit.parse(["cell", "Table 2::C4", "x"]).1, ["C4", "x", "Table 2", ""])
        XCTAssertEqual(try DocumentEdit.parse(["cell", "Sheet 2 :: Table 1::A1", "x"]).1, ["A1", "x", "Table 1", "Sheet 2"])
        XCTAssertThrowsError(try DocumentEdit.parse(["cell", "::A1", "x"]))
        XCTAssertThrowsError(try DocumentEdit.parse(["cell", "a::b::c::A1", "x"]))
        XCTAssertThrowsError(try DocumentEdit.parse(["cell", "Table 2::12", "x"]))
        XCTAssertThrowsError(try DocumentEdit.parse(["append"]))
        XCTAssertThrowsError(try DocumentEdit.parse(["delete", "x"]))
    }

    func testFamilies() {
        XCTAssertEqual(DocumentEdit.family(bundleID: "com.apple.iWork.Numbers"), .numbers)
        XCTAssertNil(DocumentEdit.family(bundleID: "com.google.Chrome"))
        XCTAssertTrue(DocumentEdit.supports(.cell, .numbers))
        XCTAssertFalse(DocumentEdit.supports(.text, .numbers))
        XCTAssertFalse(DocumentEdit.supports(.cell, .pages))
    }

    func testScriptTakesWordsAsArguments() {
        let script = DocumentEdit.appleScript(.numbers, bundleID: "com.apple.iWork.Numbers")
        XCTAssertTrue(script.contains("item 3 of argv"))
        XCTAssertTrue(script.contains("to range kept"))
        XCTAssertTrue(script.contains("item 6 of argv"))
        XCTAssertTrue(script.contains("set active sheet of d to sheet homeName of d"))
        XCTAssertThrowsError(try DocumentEdit.interpret(output: "", error: "glue: no table (1009)", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("no table"))
        }
        XCTAssertTrue(script.contains("number 1004"))
    }

    func testWordFindsTheWindowByCaption() {
        XCTAssertEqual(DocumentEdit.family(bundleID: "com.microsoft.Word"), .word)
        XCTAssertTrue(DocumentEdit.supports(.paragraph, .word))
        XCTAssertFalse(DocumentEdit.supports(.cell, .word))
        let script = DocumentEdit.appleScript(.word, bundleID: "com.microsoft.Word")
        XCTAssertTrue(script.contains("item k of caps is wanted"))
        XCTAssertFalse(script.contains("as integer\n          set op"))
        XCTAssertTrue(script.contains("number 1007"))
        XCTAssertTrue(script.contains("insert paragraph at end of text object of d"))
        XCTAssertThrowsError(try DocumentEdit.interpret(output: "", error: "glue: same caption (1007)", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("same title"))
        }
    }

    func testObjectsAreNamedByNumber() throws {
        XCTAssertEqual(try DocumentEdit.parse(["objects"]).1, [""])
        XCTAssertEqual(try DocumentEdit.parse(["move", "2", "300, -40"]).1, ["2", "300", "-40"])
        XCTAssertEqual(try DocumentEdit.parse(["size", "1", "200,150"]).1, ["1", "200", "150"])
        XCTAssertThrowsError(try DocumentEdit.parse(["size", "1", "0,150"]))
        XCTAssertThrowsError(try DocumentEdit.parse(["move", "0", "1,1"]))
        XCTAssertThrowsError(try DocumentEdit.parse(["move", "1", "300"]))
        XCTAssertThrowsError(try DocumentEdit.parse(["objects", "1"]))
        XCTAssertEqual(DocumentEdit.family(bundleID: "com.apple.iWork.Keynote"), .keynote)
        XCTAssertTrue(DocumentEdit.supports(.move, .keynote))
        XCTAssertFalse(DocumentEdit.supports(.text, .keynote))
        XCTAssertTrue(DocumentEdit.supports(.size, .pages))
        XCTAssertTrue(DocumentEdit.supports(.append, .pages))
        XCTAssertFalse(DocumentEdit.supports(.objects, .textEdit))
        XCTAssertFalse(DocumentEdit.supports(.objects, .numbers))
        let keynote = DocumentEdit.appleScript(.keynote, bundleID: "com.apple.iWork.Keynote", operation: .move)
        XCTAssertTrue(keynote.contains("set holder to current slide of d"))
        XCTAssertTrue(keynote.contains("number 1004"))
        let lockLine = try XCTUnwrap(keynote.components(separatedBy: "\n").firstIndex { $0.contains("number 1011") })
        let lines = keynote.components(separatedBy: "\n")
        XCTAssertFalse(lines[lockLine - 1].trimmingCharacters(in: .whitespaces) == "try", "1011 must not be raised inside the try that reads locked")
        XCTAssertTrue(lines[lockLine].trimmingCharacters(in: .whitespaces).hasPrefix("if isLocked then"))
        XCTAssertTrue(keynote.contains(#"" text \"" & t & "\"""#))
        let pages = DocumentEdit.appleScript(.pages, bundleID: "com.apple.iWork.Pages", operation: .objects)
        XCTAssertTrue(pages.contains("set holder to d\n"))
        XCTAssertFalse(pages.contains("body text of d"))
        XCTAssertTrue(DocumentEdit.appleScript(.pages, bundleID: "com.apple.iWork.Pages").contains("body text of d"))
        XCTAssertThrowsError(try DocumentEdit.interpret(output: "", error: "glue: no object (1010)", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("glue doc objects"))
        }
        XCTAssertThrowsError(try DocumentEdit.interpret(output: "", error: "glue: locked object (1011)", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("locked"))
        }
    }

    func testParagraphReturnsReadAsLines() {
        XCTAssertEqual(DocumentEdit.replyLines("a\rb\n", .pages), "a\nb\n")
        XCTAssertEqual(DocumentEdit.replyLines("a\rb", .word), "a\nb")
        XCTAssertEqual(DocumentEdit.replyLines("a\nb", .textEdit), "a\nb")
    }

    func testOpenCellEditorRefuses() {
        XCTAssertTrue(DocumentEdit.editorOpen(focusedRole: "AXTextArea", focusedWindowTitle: "Budget.numbers", windowTitle: "Budget.numbers"))
        XCTAssertFalse(DocumentEdit.editorOpen(focusedRole: "AXTable", focusedWindowTitle: "Budget.numbers", windowTitle: "Budget.numbers"))
        XCTAssertFalse(DocumentEdit.editorOpen(focusedRole: "AXTextArea", focusedWindowTitle: "other.numbers", windowTitle: "Budget.numbers"))
        XCTAssertFalse(DocumentEdit.editorOpen(focusedRole: nil, focusedWindowTitle: nil, windowTitle: "Budget.numbers"))
        XCTAssertTrue(DocumentEdit.editorOpenMessage.contains("did not write"))
    }

    func testRefusalAndErrors() {
        XCTAssertThrowsError(try DocumentEdit.interpret(output: "", error: "glue: person in document (1004)", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("did not write"))
        }
        XCTAssertEqual(try DocumentEdit.interpret(output: "a\n", error: "", status: 0), "a")
    }

    func testTextEditTitleCollisionRequiresDistinctExistingFiles() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let a = dir.appendingPathComponent("same 한글.txt")
        let b = dir.appendingPathComponent("other.txt")
        let link = dir.appendingPathComponent("hardlink.txt")
        let symbolic = dir.appendingPathComponent("symbolic.txt")
        try Data("a".utf8).write(to: a)
        try Data("b".utf8).write(to: b)
        try fm.linkItem(at: a, to: link)
        try fm.createSymbolicLink(at: symbolic, withDestinationURL: a)
        let script = DocumentEdit.textEditFileIdentityScript + """

        on run argv
          return my textEditFilesAreDistinct(item 1 of argv, item 2 of argv)
        end run
        """
        for (target, distinct) in [(b, true), (a, false), (link, false), (symbolic, false),
                                    (dir.appendingPathComponent("missing.txt"), false), (dir, false)] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script, a.path, target.path]
            let output = Pipe(), error = Pipe()
            process.standardOutput = output
            process.standardError = error
            try process.run()
            process.waitUntilExit()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let diagnostic = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(process.terminationStatus, 0, diagnostic)
            XCTAssertEqual(text.trimmingCharacters(in: .whitespacesAndNewlines), String(distinct), target.path)
        }
    }

    func testTextEditParagraphPreservesNativeTerminator() throws {
        let source = DocumentEdit.appleScript(.textEdit, bundleID: "com.apple.TextEdit")
        let start = try XCTUnwrap(source.range(of: "set old to paragraph n of text of d\n"))
        let end = try XCTUnwrap(source.range(of: "if my textEditTextIsIdentical(old as text, a2)", range: start.upperBound..<source.endIndex))
        let preservation = String(source[start.upperBound..<end.lowerBound])
        let script = """
        on run argv
          set old to item 1 of argv
          set a2 to item 2 of argv
          \(preservation)
          return id of a2
        end run
        """
        for (old, suffix) in [("middle\n", "\n"), ("middle\r\n", "\r\n"),
                              ("middle\r", "\r"), ("middle\u{2029}", "\u{2029}"),
                              ("\n", "\n"), ("\r\n", "\r\n"), ("", ""),
                              ("last", ""), ("line\u{2028}", ""), ("한글\r", "\r")] {
            let replacement = "바꿈"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script, old, replacement]
            let output = Pipe(), error = Pipe()
            process.standardOutput = output
            process.standardError = error
            try process.run()
            process.waitUntilExit()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let diagnostic = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(process.terminationStatus, 0, diagnostic)
            let actual = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").compactMap {
                UInt32($0.trimmingCharacters(in: .whitespaces))
            }
            let result = String(String.UnicodeScalarView(actual.compactMap(UnicodeScalar.init)))
            XCTAssertEqual(result, replacement + suffix, old.debugDescription)
        }
    }

    func testTextEditReceiptPreservesTextAndCannotBeSpoofedByBody() throws {
        for body in ["", "\nhello\n\n", "glue-excerpt-v1\nnot a receipt", "한글😀\r\n"] {
            let reply = try DocumentEdit.textEditReply("glue-full-v1\n" + body + "\n")
            XCTAssertEqual(reply.text, body)
            XCTAssertFalse(reply.excerpt)
        }
        XCTAssertThrowsError(try DocumentEdit.textEditReply("unframed output")) {
            XCTAssertTrue($0.localizedDescription.contains("may have landed"))
        }
    }

    func testNativeTextEditReceiptBoundsUnicodeAndLabelsOmissions() async throws {
        let fm = FileManager.default
        let file = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: file) }
        let script = DocumentEdit.textEditReplyScript + """

        on run argv
          set body to read POSIX file (item 1 of argv) as «class utf8»
          return my textEditReply(body)
        end run
        """
        for (body, excerpt) in [("\nsmall\n", false), (String(repeating: "가", count: 20000), false),
                                (String(repeating: "가", count: 20001), true),
                                (String(repeating: "😀", count: 50000), true)] {
            try Data(body.utf8).write(to: file)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script, file.path]
            let result = try await DocumentProcess.run(process, timeout: 3, outputLimit: 100000)
            XCTAssertEqual(result.status, 0, result.error)
            let reply = try DocumentEdit.textEditReply(result.output)
            XCTAssertEqual(reply.excerpt, excerpt)
            XCTAssertTrue(body.hasPrefix(reply.text))
            if excerpt {
                XCTAssertLessThanOrEqual(reply.text.utf8.count, 80000)
                XCTAssertTrue(reply.description.contains("remaining text omitted"))
                XCTAssertFalse(reply.description.contains("It now reads"))
            } else { XCTAssertEqual(reply.text, body) }
        }
    }

    func testAppendReceiptSeparatesUndoLimitFromDocumentText() throws {
        let body = "\n한글😀\n"
        for (marker, excerpt) in [("glue-full-v1", false), ("glue-excerpt-v1", true)] {
            let output = marker + "\n" + body + "\n"
            let reply = try DocumentEdit.textEditReply(output, operation: .append)
            XCTAssertEqual(reply.text, body)
            XCTAssertEqual(reply.excerpt, excerpt)
            XCTAssertTrue(reply.description.hasPrefix("TextEdit does not create a separate Undo step for this background append."))
            XCTAssertTrue(reply.description.contains("Command-Z may undo earlier typing, or undo an earlier whole-text replacement along with this append."))
            XCTAssertTrue(reply.description.contains("does not restore the earlier caret after appending."))
            XCTAssertTrue(reply.description.hasSuffix(body))
            if excerpt { XCTAssertTrue(reply.description.contains("remaining text omitted")) }
            for operation in [DocumentEdit.Operation.text, .paragraph] {
                XCTAssertFalse(try DocumentEdit.textEditReply(output, operation: operation).description.contains("Undo step for this background append"))
                XCTAssertFalse(try DocumentEdit.textEditReply(output, operation: operation).description.contains("earlier caret"))
            }
        }
        XCTAssertThrowsError(try DocumentEdit.textEditReply("not a receipt", operation: .append))
    }

    func testTextEditAppendTransportPreservesExactUTF8() async throws {
        let script = "use framework \"Foundation\"\nuse scripting additions\n"
            + DocumentEdit.textEditAppendInputScript + """

            on run argv
              return my textEditAppendText(item 1 of argv)
            end run
            """
        for body in ["", "ASCII", "한글", "한글", "é", "e\u{0301}",
                     "추가_15🚀a\u{0301}\n끝_🙂u\u{0308}", "\"quoted\"\\line\r\n\n"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script, DocumentEdit.textEditAppendArgument(body)]
            let result = try await DocumentProcess.run(process, timeout: 3)
            XCTAssertEqual(result.status, 0, result.error)
            XCTAssertEqual(Array(result.output.utf8), Array((body + "\n").utf8))
        }
    }

    func testCommandParses() throws {
        try HandRequest.parse(["doc", "cell", "A1", "3"]).validate()
        try HandRequest.parse(["doc", "cell", "Sheet 2::Table 1::A1", "3"]).validate()
        XCTAssertThrowsError(try HandRequest.parse(["doc"]).validate())
    }
}
