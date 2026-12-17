import XCTest
@testable import GlueCore

final class GlueProtocolTests: XCTestCase {
    func testActionLogUsesTemporaryDirectory() {
        XCTAssertEqual(HandLog.directory.deletingLastPathComponent(), FileManager.default.temporaryDirectory)
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testCapabilitiesListOnlySessionCommands() throws {
        let caps = GlueProtocol.capabilities
        XCTAssertEqual(caps.version, GlueProtocol.version)
        XCTAssertEqual(caps.supported, [1])
        let names = Set(caps.commands.map(\.name))
        XCTAssertTrue(names.isSuperset(of: ["state", "find", "click", "type", "text", "screenshot", "do"]))
        XCTAssertTrue(names.isDisjoint(with: ["windows", "attach", "detach", "chat", "save", "log", "report", "help", "skill", "version"]))
        XCTAssertEqual(caps.commands.first { $0.name == "click" }?.acts, true)
        XCTAssertEqual(caps.commands.first { $0.name == "state" }?.acts, false)
        XCTAssertEqual(caps.commands.first { $0.name == "state" }?.flags, ["full", "json", "screenshot"])
        let wire = try json(GlueProtocol.capabilitiesJSON())
        XCTAssertEqual(wire["protocol"] as? Int, 1)
    }

    func testRequestUsesProtocolKeyAndRoundTrips() throws {
        let request = GlueProtocol.Request(id: "r1", args: ["click", "12", "--double"])
        let data = try JSONEncoder().encode(request)
        XCTAssertEqual(try json(data)["protocol"] as? Int, 1)
        XCTAssertEqual(try JSONDecoder().decode(GlueProtocol.Request.self, from: data), request)
    }

    @MainActor func testUnsupportedProtocolIsRefusedBeforeTheSession() async {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        let reply = await session.handle(GlueProtocol.Request(version: 99, id: "a", args: ["state"]))
        XCTAssertEqual(reply.id, "a")
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(reply.code, "unsupported_protocol")
        XCTAssertEqual(reply.retry, "safe")
        await session.detach()
    }

    @MainActor func testHostHelpOnlyListsSessionCommands() async {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        for flag in ["help", "--help", "-h"] {
            let reply = await session.handle(GlueProtocol.Request(id: "help", args: [flag]))
            XCTAssertTrue(reply.ok)
            XCTAssertTrue(reply.text?.contains("glue click") == true)
            XCTAssertFalse(reply.text?.contains("glue attach") == true)
        }
        await session.detach()
    }

    @MainActor func testAppCommandsAreRefusedForAHost() async {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        for args in [["windows"], ["attach", "3"], ["chat"], ["report", "--open"], ["--window", "x", "detach"]] {
            let reply = await session.handle(GlueProtocol.Request(id: "b", args: args))
            XCTAssertEqual(reply.code, "unsupported_command", "\(args)")
        }
        await session.detach()
    }

    @MainActor func testDetachedSessionRefusesAnActionOverTheWire() async throws {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        session.actionsEnabled = true
        var notes: [String] = []
        session.onAction = { notes.append($0) }
        let body = try JSONEncoder().encode(GlueProtocol.Request(id: "c", args: ["type", "must not be sent"]))
        let reply = try JSONDecoder().decode(GlueProtocol.Response.self, from: await session.handle(body, actor: "Alex"))
        XCTAssertEqual(reply.id, "c")
        XCTAssertFalse(reply.ok)
        XCTAssertNotNil(reply.error)
        XCTAssertTrue(notes.isEmpty)
        await session.detach()
    }

    @MainActor func testMalformedBodiesGetAnInvalidRequestReply() async throws {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        let garbage = try json(await session.handle(Data("not json".utf8)))
        XCTAssertEqual(garbage["code"] as? String, "invalid_request")
        XCTAssertEqual(garbage["id"] as? String, "")
        let missing = try json(await session.handle(Data(#"{"id":"d","args":"state"}"#.utf8)))
        XCTAssertEqual(missing["code"] as? String, "invalid_request")
        XCTAssertEqual(missing["id"] as? String, "d")
        let empty = try JSONDecoder().decode(GlueProtocol.Response.self,
                                             from: await session.handle(try JSONEncoder().encode(GlueProtocol.Request(id: "e", args: []))))
        XCTAssertEqual(empty.code, "invalid_request")
        await session.detach()
    }

    @MainActor func testHostlessFlagsAreRefused() async {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        for args in [["state", "--window", "Notes"], ["--as", "Someone", "state"]] {
            let reply = await session.handle(GlueProtocol.Request(id: "f", args: args))
            XCTAssertEqual(reply.code, "invalid_request", "\(args)")
            XCTAssertTrue(reply.error?.contains("no meaning") == true)
        }
        await session.detach()
    }

    func testStopRequestsOmitArgsOnTheWire() throws {
        let data = try JSONEncoder().encode(GlueProtocol.Request(id: "g", stop: true))
        let wire = try json(data)
        XCTAssertEqual(wire["stop"] as? Bool, true)
        XCTAssertNil(wire["args"])
        XCTAssertEqual(try JSONDecoder().decode(GlueProtocol.Request.self, from: data), GlueProtocol.Request(id: "g", stop: true))
        let plain = try JSONDecoder().decode(GlueProtocol.Request.self, from: Data(#"{"protocol":1,"id":"h","args":["state"]}"#.utf8))
        XCTAssertFalse(plain.stop)
    }

    @MainActor func testStopWithoutARunningRequestSaysSo() async {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        let reply = await session.handle(GlueProtocol.Request(id: "i", stop: true))
        XCTAssertEqual(reply.code, "not_running")
        let mixed = await session.handle(GlueProtocol.Request(id: "i", args: ["state"], stop: true))
        XCTAssertEqual(mixed.code, "invalid_request")
        await session.detach()
    }

    @MainActor func testStopMatchesOnlyTheRunningId() async {
        // A real running request needs an attached window, which unit tests cannot grant;
        // this checks the id matching and that the id is released when a request ends.
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        session.runningWireID = "k"
        let other = await session.handle(GlueProtocol.Request(id: "other", stop: true))
        XCTAssertEqual(other.code, "not_running")
        let stopped = await session.handle(GlueProtocol.Request(id: "k", stop: true))
        XCTAssertTrue(stopped.ok)
        session.runningWireID = nil
        _ = await session.handle(GlueProtocol.Request(id: "l", args: ["state"]))
        XCTAssertNil(session.runningWireID)
        await session.detach()
    }

    func testRepliesCarryTheCapturesTheyName() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glue-proto-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        try png.write(to: dir.appendingPathComponent("window-A.png"))
        try png.write(to: dir.appendingPathComponent("window-B.png"))
        let files = try XCTUnwrap(GlueProtocol.files(named: "saved /private\(dir.path)/window-A.png", in: dir))
        XCTAssertEqual(files.map { ($0.path as NSString).lastPathComponent }, ["window-A.png"])
        XCTAssertEqual(files.first?.type, "image/png")
        XCTAssertEqual(Data(base64Encoded: files.first?.base64 ?? ""), png)
        XCTAssertNil(GlueProtocol.files(named: "no picture here", in: dir))
        XCTAssertNil(GlueProtocol.files(named: nil, in: dir))
    }
}
