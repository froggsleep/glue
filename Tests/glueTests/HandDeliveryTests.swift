@testable import GlueCore
import XCTest
import AppKit
@testable import glue

final class HandDeliveryTests: XCTestCase {
    func testOnlyUndeliveredIsSafeToRetry() {
        XCTAssertEqual(HandReply(error: "x").delivered(.notDelivered).retry, .safe)
        XCTAssertEqual(HandReply(error: "x").delivered(.deliveredUnverified).retry, .unsafe)
        XCTAssertEqual(HandReply(text: "ok").delivered(.deliveredVerified).retry, .unsafe)
    }

    func testErrorsThatNeverReachedHandsSentNothing() {
        let acting = HandReply(error: "glue is quitting").settled(acting: true)
        XCTAssertEqual(acting.delivery, .notDelivered)
        XCTAssertEqual(acting.retry, .safe)
        XCTAssertEqual(acting.code, "failed")

        let read = HandReply(error: "no panel", code: "no_window").settled(acting: false)
        XCTAssertNil(read.delivery)
        XCTAssertEqual(read.retry, .safe)
        XCTAssertEqual(read.code, "no_window")

        // What Hands already decided is kept, and a success gains nothing.
        let landed = HandReply(error: "x", code: "failed").delivered(.deliveredUnverified).settled(acting: true)
        XCTAssertEqual(landed.retry, .unsafe)
        XCTAssertNil(HandReply(text: "ok").settled(acting: true).retry)
    }

    func testTextErrorsEndWithTheRetryLine() {
        let reply = HandReply(error: "x", code: "stale_element").delivered(.notDelivered)
        XCTAssertEqual(reply.deliveryLine, "delivery: not_delivered · retry: safe · code: stale_element")
        XCTAssertNil(HandReply(text: "ok").deliveryLine)
    }

    func testJSONFlagIsLimitedToCommandsThatReportDelivery() throws {
        XCTAssertEqual(try HandRequest.parse(["click", "12", "--json"]).flags["json"], true)
        XCTAssertEqual(try HandRequest.parse(["do", "click 1; key return", "--json"]).flags["json"], true)
        for read in [["find", "Sign in"], ["text"], ["actions", "3"], ["screenshot"], ["windows"]] {
            XCTAssertEqual(try HandRequest.parse(read + ["--json"]).flags["json"], true, read.joined(separator: " "))
        }
        XCTAssertThrowsError(try HandRequest.parse(["wait", "--json"]))
        for command in ["click", "type", "set", "key", "select", "menu", "do", "js", "paste", "doc"] {
            XCTAssertTrue(Hands.reportsDelivery(command), command)
        }
        for command in ["state", "find", "text", "screenshot", "actions", "wait"] {
            XCTAssertFalse(Hands.reportsDelivery(command), command)
        }
    }

    func testEnvelopeCarriesFieldsWithStableKeys() throws {
        let reply = HandReply(error: "element 12 was replaced", code: "stale_element").delivered(.notDelivered)
        let text = String(decoding: try HandClient.envelope(reply, command: "click"), as: UTF8.self)
        XCTAssertEqual(text, #"{"code":"stale_element","command":"click","delivery":"not_delivered","error":"element 12 was replaced","ok":false,"retry":"safe"}"#)
    }

    func testRepliesAndLogKeepFieldsAcrossTheWire() throws {
        let reply = HandReply(text: "ok · clicked [3]").delivered(.deliveredVerified)
        let decoded = try JSONDecoder().decode(HandReply.self, from: JSONEncoder().encode(reply))
        XCTAssertEqual(decoded.delivery, .deliveredVerified)
        XCTAssertEqual(decoded.retry, .unsafe)

        let record = HandLogRecord(request: HandRequest(command: "click", args: ["3"]), reply: reply, started: Date())
        XCTAssertEqual(record.delivery, "delivered_verified")
        XCTAssertEqual(record.retry, "unsafe")
        // Records written before these fields still decode.
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as! [String: Any]
        old["delivery"] = nil; old["retry"] = nil; old["code"] = nil
        XCTAssertNoThrow(try JSONDecoder().decode(HandLogRecord.self, from: JSONSerialization.data(withJSONObject: old)))
    }

    func testInputCountsWritesButNotFocus() {
        let app = AXUIElementCreateApplication(getpid())
        let before = HandInput.sent
        HandInput.set(app, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        XCTAssertEqual(HandInput.sent, before)
        // The call fails on this process, but it left glue, so it counts.
        HandInput.perform(app, "AXGlueTestNoSuchAction" as CFString)
        HandInput.set(app, "AXGlueTestNoSuchAttribute" as CFString, kCFBooleanTrue)
        XCTAssertEqual(HandInput.sent, before + 2)
    }

    func testJSONLineDropsMissingValues() throws {
        let missing: String? = nil
        let line = try Hands.jsonLine(["path": "/tmp/a.png", "query": missing as Any, "limits": ["cut_short"], "complete": false])
        XCTAssertEqual(line, #"{"complete":false,"limits":["cut_short"],"path":"/tmp/a.png"}"#)
    }
}

extension HandDeliveryTests {
    func testFailedStepKeepsReasonAndPriorDelivery() {
        let code = Hands.failureCode(HandError("changed", code: "stale_element"))
        XCTAssertEqual(code, "stale_element")
        let failure = HandReply(error: "changed", code: code)
        let stopped = Hands.stepReply(failure, sent: false, batchSent: true)
        XCTAssertEqual(stopped.code, "stale_element")
        XCTAssertEqual(stopped.delivery, .notDelivered)
        XCTAssertEqual(stopped.retry, .unsafe)
        XCTAssertEqual(Hands.stepReply(failure, sent: false, batchSent: false).retry, .safe)
        XCTAssertEqual(Hands.stepReply(failure, sent: true, batchSent: true).delivery, .deliveredUnverified)
        XCTAssertEqual(Hands.failureCode(CancellationError()), "stopped")
        XCTAssertEqual(Hands.failureCode(Capture.CaptureError.windowNotFound), "capture_unavailable")
        XCTAssertThrowsError(try BrowserScript.interpret(output: "missing value", error: "", status: 0)) {
            XCTAssertEqual(Hands.failureCode($0), "script_no_result")
        }
    }
}
