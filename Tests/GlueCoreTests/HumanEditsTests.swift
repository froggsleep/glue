import XCTest
import ApplicationServices
@testable import GlueCore

final class HumanEditsTests: XCTestCase {
    func testEvidence() {
        let now = Date()
        let ended = now.addingTimeInterval(-10)
        // glue's own request in flight is never the person.
        XCTAssertNil(HumanEdits.evidence(changedAt: now, acting: true, agentEnded: ended, inputAt: now, watching: true))
        // With Input Monitoring, only input after the request and just before the change counts.
        XCTAssertEqual(HumanEdits.evidence(changedAt: now, acting: false, agentEnded: ended, inputAt: now.addingTimeInterval(-1), watching: true), .input)
        XCTAssertNil(HumanEdits.evidence(changedAt: now, acting: false, agentEnded: ended, inputAt: nil, watching: true))
        XCTAssertNil(HumanEdits.evidence(changedAt: now, acting: false, agentEnded: ended, inputAt: now.addingTimeInterval(-20), watching: true))
        XCTAssertNil(HumanEdits.evidence(changedAt: now, acting: false, agentEnded: now.addingTimeInterval(-1),
                                         inputAt: now.addingTimeInterval(-2), watching: true)) // glue's own synthetic input
        // Without it, timing alone: the request's aftermath is skipped, later changes are "unknown".
        XCTAssertNil(HumanEdits.evidence(changedAt: now, acting: false, agentEnded: now.addingTimeInterval(-0.5), inputAt: nil, watching: false))
        XCTAssertEqual(HumanEdits.evidence(changedAt: now, acting: false, agentEnded: ended, inputAt: nil, watching: false), .unknown)
    }

    func testChangesBecomeOneRecordAfterTheAgentRequest() throws {
        let saved = HandLog.directory
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("glue-human-\(UUID().uuidString)")
        HandLog.directory = folder
        defer { HandLog.flush(); HandLog.directory = saved; try? FileManager.default.removeItem(at: folder) }

        let pid: pid_t = 999_999
        let element = AXUIElementCreateApplication(pid)
        let edits = HumanEdits(pid: pid, panelID: "panel")
        let now = Date()
        edits.change(element, kAXValueChangedNotification, acting: false, at: now) // before any agent request
        edits.lastAgent = .init(host: "example-host", wireID: "w-9", requestID: "req-9", ended: now.addingTimeInterval(-5))
        HumanInput.note(pid: pid, at: now.addingTimeInterval(-0.2))
        edits.change(element, kAXValueChangedNotification, acting: false, at: now)
        edits.change(element, kAXValueChangedNotification, acting: false, at: now.addingTimeInterval(0.3))
        edits.change(element, kAXValueChangedNotification, acting: true, at: now.addingTimeInterval(0.4))
        edits.change(element, kAXLayoutChangedNotification, acting: false, at: now.addingTimeInterval(0.5))
        edits.flush()
        HandLog.flush()

        let lines = try HandLog.read(count: 10, directory: folder)
        XCTAssertEqual(lines.count, 1)
        let record = try JSONDecoder().decode(HandLogRecord.self, from: Data(lines[0].utf8))
        XCTAssertEqual(record.command, "human")
        XCTAssertEqual(record.actor, "person")
        XCTAssertEqual(record.args.first, "value")
        XCTAssertEqual(record.host, "example-host")
        XCTAssertEqual(record.afterWireID, "w-9")
        XCTAssertEqual(record.afterRequestID, "req-9")
        XCTAssertEqual(try XCTUnwrap(record.afterMS), 5000, accuracy: 1)
        XCTAssertNil(record.wireID)
        XCTAssertTrue(["input", "unknown"].contains(record.evidence ?? ""))
        XCTAssertTrue(record.reply.contains("2 changes"), record.reply)
    }
}
