@testable import GlueCore
@testable import glue
import XCTest
import AppKit
import ApplicationServices

/// Opt-in: writes cells of an explicitly named Numbers test window and prints each reply.
final class DocumentEditLiveTests: XCTestCase {
    func testNumbersCellWrites() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let window = env["GLUE_DOC_NUMBERS_WINDOW"].flatMap(Int.init), let pid = env["GLUE_DOC_NUMBERS_PID"].flatMap(Int32.init),
              let cells = env["GLUE_DOC_CELLS"] else {
            throw XCTSkip("Set a Numbers test window number, its pid and the cells to write")
        }
        // "<cell>=<value>;…"
        for pair in cells.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            do {
                let reply = try await DocumentEdit.run(["cell", parts[0], parts[1]], pid: pid, windowNumber: window)
                print("GLUE_DOC_LIVE ok \(parts[0]) -> \(reply)")
            } catch {
                print("GLUE_DOC_LIVE error \(parts[0]) -> \(error.localizedDescription)")
            }
        }
    }

    /// Opt-in: the caller must observe input and own the named local test document.
    func testTextEditAppendReceipt() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["GLUE_TEST_OWNED_DOCUMENT"], let pid = env["GLUE_TEST_TEXTEDIT_PID"].flatMap(Int32.init) else {
            throw XCTSkip("Set the owned local TextEdit document path and PID")
        }
        guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == "com.apple.TextEdit" else {
            XCTFail("Expected TextEdit process"); return
        }
        let ax = AXUIElementCreateApplication(pid)
        let windows = TargetWindow.attribute(ax, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let matches = windows.filter {
            guard let doc = TargetWindow.attribute($0, kAXDocumentAttribute) as? String else { return false }
            return URL(string: doc)?.path == path
        }
        XCTAssertEqual(matches.count, 1)
        let window = try XCTUnwrap(matches.first)
        let number = Int(try XCTUnwrap(BackgroundKeyRelay.exactNumber(window)))
        func fixtureText(_ key: String, fallback: String) throws -> String {
            guard let encoded = env[key + "_UTF8_BASE64"] else { return env[key] ?? fallback }
            let bytes = try XCTUnwrap(Data(base64Encoded: encoded))
            return try XCTUnwrap(String(data: bytes, encoding: .utf8))
        }
        let original = try fixtureText("GLUE_TEST_TEXTEDIT_BASE", fallback: "BASE_A")
        let addition = try fixtureText("GLUE_TEST_TEXTEDIT_APPEND", fallback: "APPENDED")
        let request = try JSONSerialization.data(withJSONObject: ["base_utf8": Array(original.utf8), "append_utf8": Array(addition.utf8)], options: [.sortedKeys])
        FileHandle.standardOutput.write(Data("GLUE_REQUEST_UTF8 ".utf8) + request + Data("\n".utf8))
        let reply = try await DocumentEdit.runReply(["append", addition], pid: pid, windowNumber: number)
        // String equality permits canonical equivalence; preserve the exact requested text.
        XCTAssertEqual(Array(reply.text.utf8), Array((original + "\n" + addition).utf8))
        XCTAssertTrue(reply.textEditAppendHasNoUndo)
        XCTAssertTrue(reply.description.contains("does not restore the earlier caret"))
        if let boundary = env["GLUE_TEST_CARET_BOUNDARY"] {
            // Test-only boundary after the real append. Production has no follow-up
            // selection write; input here must remain as the caller left it.
            print("GLUE_APPEND_COMPLETED_NO_RESTORE mono_ns=\(DispatchTime.now().uptimeNanoseconds)")
            try Data("ready".utf8).write(to: URL(fileURLWithPath: boundary + ".ready"))
            let deadline = Date().addingTimeInterval(8)
            while !FileManager.default.fileExists(atPath: boundary + ".continue"), Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            guard FileManager.default.fileExists(atPath: boundary + ".continue") else { XCTFail("Boundary input did not finish"); return }
            guard let expected = env["GLUE_TEST_EXPECTED_SELECTION"],
                  let body = env["GLUE_TEST_EXPECTED_BODY"] else { XCTFail("Expected reclaim state is required"); return }
            var pending = [window], editors = [AXUIElement]()
            while let element = pending.popLast() {
                if TargetWindow.attribute(element, kAXRoleAttribute) as? String == kAXTextAreaRole as String {
                    editors.append(element)
                } else { pending += TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
            }
            XCTAssertEqual(editors.count, 1)
            let editor = try XCTUnwrap(editors.first)
            XCTAssertEqual(TargetWindow.attribute(editor, kAXValueAttribute) as? String, body)
            let value = try XCTUnwrap(TargetWindow.attribute(editor, kAXSelectedTextRangeAttribute))
            guard CFGetTypeID(value) == AXValueGetTypeID() else { XCTFail("Missing selected range"); return }
            var range = CFRange()
            XCTAssertTrue(AXValueGetValue(value as! AXValue, .cfRange, &range))
            XCTAssertEqual("\(range.location),\(range.length)", expected)
            print("GLUE_RECLAIM_PRESERVED mono_ns=\(DispatchTime.now().uptimeNanoseconds) selection=\(expected)")
        }
        print("GLUE_RECEIPT_BEGIN\n" + reply.description + "\nGLUE_RECEIPT_END")
    }

    /// Opt-in: runs one glue doc command ("<op>|<arg>|…") in an explicitly named test window of any supported app.
    func testDocumentCommand() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let window = env["GLUE_DOC_WINDOW"].flatMap(Int.init), let pid = env["GLUE_DOC_PID"].flatMap(Int32.init),
              let args = env["GLUE_DOC_ARGS"] else {
            throw XCTSkip("Set a test window number, its pid and the glue doc arguments")
        }
        do {
            let reply = try await DocumentEdit.run(args.components(separatedBy: "|"), pid: pid, windowNumber: window)
            print("GLUE_DOC_LIVE ok \(reply.replacingOccurrences(of: "\n", with: "\\n"))")
        } catch {
            print("GLUE_DOC_LIVE error \(error.localizedDescription)")
        }
    }
}
