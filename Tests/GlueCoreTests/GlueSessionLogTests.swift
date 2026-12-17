import XCTest
@testable import GlueCore

/// Every host writes the glue app's action records: same fields, same files.
final class GlueSessionLogTests: XCTestCase {
    private var saved: URL!
    private var folder: URL!

    override func setUp() {
        saved = HandLog.directory
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("glue-log-\(UUID().uuidString)")
        HandLog.directory = folder
    }

    override func tearDown() {
        HandLog.flush()
        HandLog.directory = saved
        try? FileManager.default.removeItem(at: folder)
    }

    private func records() throws -> [HandLogRecord] {
        HandLog.flush()
        return try HandLog.read(count: 50, directory: folder).map {
            try JSONDecoder().decode(HandLogRecord.self, from: Data($0.utf8))
        }
    }

    @MainActor func testSessionRequestsAndRefusalsAreRecordedWithHostAndWireID() async throws {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        session.hostName = "example-host"
        session.actionsEnabled = true
        _ = await session.handle(GlueProtocol.Request(id: "w-1", args: ["type", "p@ssword-typed"]), actor: "Alex")
        _ = await session.handle(GlueProtocol.Request(id: "w-2", args: ["windows"]), actor: "Alex")
        _ = await session.handle(GlueProtocol.Request(id: "w-3", args: ["state", "--window", "Notes"]), actor: "Alex")
        _ = await session.handle(GlueProtocol.Request(id: "w-4", stop: true), actor: "Alex")
        _ = await session.handle(GlueProtocol.Request(version: 99, id: "w-5", args: ["state"]), actor: "Alex")
        _ = await session.handle(Data(#"{"id":"w-6","args":"hidden-words"}"#.utf8), actor: "Alex")
        _ = await session.handle(GlueProtocol.Request(id: "w-7", args: ["clik", "12"]), actor: "Alex")

        let all = try records()
        XCTAssertEqual(all.map(\.wireID), ["w-1", "w-2", "w-3", "w-4", "w-5", "w-6", "w-7"])
        XCTAssertEqual(Set(all.map(\.host)), ["example-host"])
        XCTAssertEqual(Set(all.map(\.actor)), ["Alex"])
        XCTAssertTrue(all.allSatisfy { $0.machine?.isEmpty == false && $0.outcome == "error" })
        XCTAssertEqual(all.map(\.command), ["type", "windows", "state", "stop", "state", "invalid", "invalid"])
        XCTAssertEqual(all.map(\.code), ["no_window", "unsupported_command", "invalid_request", "not_running",
                                         "unsupported_protocol", "invalid_request", "invalid_request"])
        let text = try String(contentsOf: try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first))
        XCTAssertFalse(text.contains("p@ssword-typed"), text)
        XCTAssertFalse(text.contains("hidden-words"))
        // A mistyped command keeps its name in the error, which is what shows an agent guessing.
        XCTAssertTrue(all.last?.reply.contains("clik") == true)
    }

    @MainActor func testPlainPerformIsRecordedWithoutWireID() async throws {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        _ = await session.perform(["state"])
        let record = try XCTUnwrap(try records().last)
        XCTAssertEqual(record.host, "host")
        XCTAssertNil(record.wireID)
        XCTAssertEqual(record.actor, "Host")
        XCTAssertEqual(record.command, "state")
    }
}
