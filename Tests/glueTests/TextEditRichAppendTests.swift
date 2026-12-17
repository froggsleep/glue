@testable import GlueCore
@testable import glue
import XCTest
import AppKit

final class TextEditRichAppendTests: XCTestCase {
    // Regression for the Helvetica-Bold suffix that Foundation composed.
    // String equality alone accepts NFC, so compare both code-unit representations.
    func testExactRTFPreservesHelveticaBoldDecomposedSuffix() throws {
        let suffix = "\nNFD_e\u{0301}"
        let font = try XCTUnwrap(NSFont(name: "Helvetica-Bold", size: 18))
        let color = NSColor(srgbRed: 0.75, green: 0.1, blue: 0.15, alpha: 1)
        // Obtain the native RTF color representation, as the live append path does.
        let native = NSAttributedString(string: "e", attributes: [.font: font, .foregroundColor: color])
        let nativeData = try native.data(from: NSRange(location: 0, length: native.length),
                                        documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let nativeDecoded = try NSAttributedString(data: nativeData,
                        options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        let attributes = nativeDecoded.attributes(at: 0, effectiveRange: nil)
            .filter { $0.key == .font || $0.key == .foregroundColor }
        let data = try XCTUnwrap(DocumentEdit.textEditExactRTF(suffix, attributes: attributes))
        let decoded = try NSAttributedString(data: data,
                        options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        XCTAssertEqual(Array(decoded.string.utf8), Array(suffix.utf8))
        XCTAssertEqual(Array(decoded.string.utf16), Array(suffix.utf16))
        for index in 0..<decoded.length {
            let actual = decoded.attributes(at: index, effectiveRange: nil)
                .filter { $0.key == .font || $0.key == .foregroundColor }
            XCTAssertTrue(NSDictionary(dictionary: actual).isEqual(to: attributes), "Attributes at \(index)")
        }
    }

    func testExactRTFPreservesUnicodeAndRTFControlCharacters() throws {
        let suffix = "\n한글🙂e\u{0301}\t{brace}\\slash\r\n끝🧩\n"
        let font = try XCTUnwrap(NSFont(name: "Helvetica-Bold", size: 18))
        let data = try XCTUnwrap(DocumentEdit.textEditExactRTF(suffix, attributes: [.font: font]))
        let decoded = try NSAttributedString(data: data,
                        options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        XCTAssertEqual(Array(decoded.string.utf8), Array(suffix.utf8))
        XCTAssertEqual(Array(decoded.string.utf16), Array(suffix.utf16))
        // This checks the payload, not TextEdit's live font substitution or native Save.
    }

    func testRichReceiptPreservesBodyBytesAndExistingWarnings() throws {
        let body = "glue-rich-append-v1\n한글🙂e\u{0301}\n\n"
        let reply = try DocumentEdit.textEditReply("glue-rich-append-v1\nglue-full-v1\n" + body + "\n", operation: .append)
        XCTAssertEqual(Array(reply.text.utf8), Array(body.utf8))
        XCTAssertTrue(reply.textEditAppendInheritsColor)
        XCTAssertTrue(reply.textEditAppendHasNoUndo)
        XCTAssertTrue(reply.description.contains("does not restore the earlier caret"))
        XCTAssertTrue(reply.textEditRTFSaveMayComposeAccents)
    }
    func testFallbackRetainsItsFormattingDisclosure() throws {
        let reply = try DocumentEdit.textEditReply("glue-full-v1\nplain\n", operation: .append)
        XCTAssertFalse(reply.textEditAppendInheritsColor)
        XCTAssertTrue(reply.description.contains("Text color and other rich-text attributes are not inherited"))
    }
    func testRichExcerptIsStillAnExcerpt() throws {
        let reply = try DocumentEdit.textEditReply("glue-rich-append-v1\nglue-excerpt-v1\nbody\n", operation: .append)
        XCTAssertTrue(reply.excerpt)
        XCTAssertEqual(reply.text, "body")
    }
    func testRichMarkerIsRejectedForOtherOperations() {
        XCTAssertThrowsError(try DocumentEdit.textEditReply("glue-rich-append-v1\nglue-full-v1\nbody\n", operation: .text))
    }
    func testSourceChangeIsDistinguishedFromUnknownFailures() {
        for (error, expected) in [
            ("execution error: glue: append source changed (1014)", "the document changed while glue prepared the append; glue did not write."),
            ("execution error: native error (1014)", "the edit result is uncertain"),
            ("execution error: glue: append source changed (-1728)", "the edit result is uncertain")
        ] {
            do {
                _ = try DocumentEdit.interpret(output: "", error: error, status: 1, family: .textEdit)
                XCTFail("Expected failure")
            } catch let failure as DocumentEdit.Failure {
                XCTAssertTrue(failure.message.hasPrefix(expected), failure.message)
            } catch { XCTFail("Unexpected error: \(error)") }
        }
    }
}
