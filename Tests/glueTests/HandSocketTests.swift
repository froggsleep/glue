@testable import GlueCore
import XCTest
import Darwin
import WebKit
import AppKit
@testable import glue

final class HandSocketTests: XCTestCase {
    private func receive(_ text: String, limit: Int) throws -> HandReply {
        try receive(HandReply(text: text), limit: limit)
    }

    private func receive(_ reply: HandReply, limit: Int) throws -> HandReply {
        var pair: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw HandError("socketpair failed") }
        let reader = pair[0], writer = pair[1]
        HandSocket.configure(reader)
        HandSocket.configure(writer)
        defer { Darwin.close(reader) }
        DispatchQueue.global().async {
            defer { Darwin.close(writer) }
            try? HandSocket.write(reply, to: writer)
        }
        return try JSONDecoder().decode(HandReply.self, from: HandSocket.readLine(reader, limit: limit))
    }

    func testLargeStructuredReplySurvivesWireWithoutTruncation() throws {
        let text = String(repeating: "한글😀\n", count: 110_000)
        XCTAssertGreaterThan(text.utf8.count, HandSocket.maxBytes)
        let reply = try receive(text, limit: HandSocket.maxReplyBytes)
        XCTAssertTrue(reply.ok)
        XCTAssertEqual(reply.text, text)
    }

    @MainActor func testPagePromiseThroughPollAndReplySocket() async throws {
        let page = WKWebView()
        func script(_ source: String) async throws -> String {
            let output = try await page.evaluateJavaScript(source)
            return try XCTUnwrap(output as? String)
        }
        let key = "glue-large-result"
        let start = BrowserScript.wrap("await new Promise(resolve => window.endTest = resolve)", key: key, timeout: 30)
        let started = try await script(start)
        XCTAssertEqual(started, "started")
        let pending = try await script(BrowserScript.poll(key: key))
        XCTAssertEqual(pending, "pending")
        _ = try await script("window.endTest('a'.repeat(1048575) + 'Z'); 'done'")
        let settled = try await script(BrowserScript.poll(key: key))
        let text = try BrowserScript.interpret(output: settled, error: "", status: 0)
        let received = try receive(text, limit: HandSocket.maxReplyBytes)
        XCTAssertEqual(received.text, String(repeating: "a", count: 1048575) + "Z")
        let cleaned = try await script("typeof window['glue-large-result']")
        XCTAssertEqual(cleaned, "undefined")

        for (body, expected) in [("return Promise.reject(new Error('declined'))", "the script threw: declined"),
                                 ("const a = 1", "null\nthe script returned nothing; end it with `return <value>`")] {
            _ = try await script(BrowserScript.wrap(body, key: key, timeout: 30))
            let result = try await script(BrowserScript.poll(key: key))
            let message: String
            do { message = try BrowserScript.interpret(output: result, error: "", status: 0) }
            catch { message = error.localizedDescription }
            XCTAssertEqual(message, expected)
        }
    }

    private final class BrowserAttachment: HandAttachment, HandConversation {
        let id = UUID()
        let target: TargetWindow?
        var handConversation: any HandConversation { self }
        let hands = true
        var acting = false
        let handActorName = "measurement"
        init(_ window: AXUIElement, app: NSRunningApplication) { target = TargetWindow(element: window, app: app) }
        func noteAction(_ text: String) {}
    }

    @MainActor func testLiveMegabyteScriptThroughHandsAndSocket() async throws {
        guard let pid = ProcessInfo.processInfo.environment["GLUE_MEASURE_BROWSER_PID"].flatMap(Int32.init) else {
            throw XCTSkip("requires a browser with a glue-batch-fixture page and JavaScript Apple Events enabled")
        }
        let app = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        let windows = TargetWindow.attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement]
        let window = try XCTUnwrap(windows?.first {
            (TargetWindow.attribute($0, kAXTitleAttribute) as? String)?.hasPrefix("glue-batch-fixture") == true
        })
        let attachment = BrowserAttachment(window, app: app)
        let hands = Hands()
        let request = HandRequest(command: "js", args: ["Promise.resolve('x'.repeat(1048575) + 'Z')"])
        let reply = await withCheckedContinuation { continuation in
            hands.run(request, on: attachment) { continuation.resume(returning: $0) }
        }
        let received = try receive(reply, limit: HandSocket.maxReplyBytes)
        XCTAssertTrue(received.ok, received.error ?? "")
        XCTAssertTrue(received.text == String(repeating: "x", count: 1048575) + "Z")
        print("Live page → Hands → HandSocket:", received.text?.utf8.count ?? 0, "bytes")
    }

    func testRequestBoundStillRejectsOversizedMessage() {
        XCTAssertThrowsError(try receive(String(repeating: "x", count: HandSocket.maxBytes + 1), limit: HandSocket.maxBytes))
    }

    func testNewlineCannotBypassBoundInLastReadChunk() {
        XCTAssertThrowsError(try receive("123456789", limit: 8))
    }
}
