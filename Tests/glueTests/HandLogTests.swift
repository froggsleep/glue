@testable import GlueCore
import XCTest
@testable import glue

final class HandLogTests: XCTestCase {
    override func setUp() { HandLog.timeZone = TimeZone(identifier: "UTC")! }
    override func tearDown() { HandLog.timeZone = .current }

    func testActionLogUsesTemporaryDirectory() {
        XCTAssertEqual(HandLog.directory.deletingLastPathComponent(), FileManager.default.temporaryDirectory)
    }

    func testPanelSnapshotReaderSurvivesExplicitActor() throws {
        let env = ["GLUE_PANEL": "panel", "GLUE_PANEL_READER": HandActor.panel("Sol")]
        for step in ["click 12", "select 8 8"] {
            var request = try HandRequest.parse(["--as", "codex", "--window", "Fixture", "do", step])
            request.panel = "panel"
            HandClient.identify(&request, environment: env)
            XCTAssertEqual(request.actor, "codex")
            XCTAssertEqual(request.reader, HandActor.panel("Sol"))
            request.reader = "other"
            HandClient.identify(&request, environment: env)
            XCTAssertEqual(request.reader, "other")
            request.panel = "another"
            request.reader = nil
            HandClient.identify(&request, environment: env)
            XCTAssertNil(request.reader)
        }
    }

    func testGlobalActorParsing() throws {
        for words in [["--as", "Alex", "--window", "Notes", "click", "12"],
                      ["click", "--window", "Notes", "12", "--as", "Alex"]] {
            let request = try HandRequest.parse(words)
            XCTAssertEqual(request.actor, "Alex")
            XCTAssertEqual(request.window, "Notes")
            XCTAssertEqual(request.args, ["12"])
        }
        let batch = try HandRequest.parse(["--as", "outer", "do", "--as inner click 12; type --as writer 'hello'"])
        XCTAssertEqual(batch.actor, "outer")
        let steps = try HandStep.parse(batch.args)
        XCTAssertEqual(try steps[0].request().actor, "inner")
        XCTAssertEqual(try steps[1].request().actor, "writer")
        XCTAssertEqual(try steps[1].request().args, ["hello"])
        XCTAssertNil(try HandRequest.parse(["type", "--", "--as"]).actor)
        XCTAssertThrowsError(try HandRequest.parse(["state", "--as"]))
        XCTAssertThrowsError(try HandRequest.parse(["--as", "Alex"]))
        XCTAssertEqual(try HandRequest.parse(["log", "3", "--json", "--as", "Alex"]).flags, ["json": true])
    }

    func testActorFallbackOrder() {
        let lookup: (Int32) -> HandActor.ProcessEntry? = { pid in
            [30: .init(name: "/bin/zsh", parent: 20), 20: .init(name: "/usr/bin/codex", parent: 1)][pid]
        }
        XCTAssertEqual(HandActor.resolve(explicit: "Alex", environment: ["GLUE_AGENT": "env"], parent: 30, lookup: lookup), "Alex")
        XCTAssertEqual(HandActor.resolve(explicit: nil, environment: ["GLUE_AGENT": "env"], parent: 30, lookup: lookup), "env")
        XCTAssertEqual(HandActor.resolve(explicit: nil, environment: [:], parent: 30, lookup: lookup), "codex")
        XCTAssertEqual(HandActor.resolve(explicit: nil, environment: ["GLUE_AGENT": ""], parent: 30, lookup: { _ in .init(name: "/bin/zsh", parent: 1) }), "zsh")
        XCTAssertEqual(HandActor.resolve(explicit: nil, environment: [:], parent: 30, lookup: { _ in nil }), "unknown")
        var calls = 0
        _ = HandActor.resolve(explicit: nil, environment: [:], parent: 100, lookup: { pid in
            calls += 1
            return .init(name: "shell", parent: pid - 1)
        })
        XCTAssertEqual(calls, 8)
    }

    func testIdentityWireCompatibility() throws {
        let old = Data(#"{"panel":"","token":"token","command":"state","args":[],"flags":{}}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(HandRequest.self, from: old).actor)
        var request = try HandRequest.parse(["state", "--as", "Alex"])
        request.audit = HandAudit(request)
        let data = try JSONEncoder().encode(request)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("audit"))
        let decoded = try JSONDecoder().decode(HandRequest.self, from: data)
        XCTAssertEqual(decoded.actor, "Alex")
        XCTAssertEqual(decoded.callerPID, getpid())
    }

    func testRecordEncodingRedactionAndTruncation() throws {
        var request = HandRequest(panel: "panel", token: "NEVER-LOG-TOKEN", command: "type", args: ["p@ssword"],
                                  flags: ["enter": true], window: "Notes", actor: "Alex", callerPID: 42)
        let started = Date(timeIntervalSince1970: 0)
        let reply = "typed p@ssword " + String(repeating: "x", count: 5000)
        let record = HandLogRecord(request: request, reply: HandReply(text: reply), started: started,
                                   ended: started.addingTimeInterval(0.125), secrets: ["p@ssword"], requestID: "id", stepIndex: 2)
        let data = try JSONEncoder().encode(record)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["timestamp"] as? String, "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(json["actor"] as? String, "Alex")
        XCTAssertEqual(json["callerPID"] as? Int, 42)
        XCTAssertEqual(json["panelID"] as? String, "panel")
        XCTAssertEqual(json["command"] as? String, "type")
        XCTAssertEqual(json["args"] as? [String], ["[secret: 8 chars]"])
        XCTAssertEqual(json["flags"] as? [String: Bool], ["enter": true])
        XCTAssertEqual(json["window"] as? String, "Notes")
        XCTAssertEqual(json["outcome"] as? String, "ok")
        XCTAssertEqual(json["replyOriginalLength"] as? Int, reply.count)
        XCTAssertEqual(json["durationMS"] as? Double, 125)
        XCTAssertEqual(json["stepIndex"] as? Int, 2)
        XCTAssertEqual(record.reply.count, 4096)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("p@ssword"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(request.token))
        request = HandRequest(command: "set", args: ["12", "p@ssword"])
        let audit = HandAudit(request)
        XCTAssertEqual(audit.clean("p@ssword"), "[secret: 8 chars]") // unresolved destination
        audit.privacy(request, secure: false)
        XCTAssertEqual(audit.clean("p@ssword"), "p@ssword")
        audit.privacy(request, secure: true)
        audit.privacy(request, secure: false)
        XCTAssertEqual(audit.clean("p@ssword"), "[secret: 8 chars]") // a later step cannot unredact an earlier secret
        let failed = HandLogRecord(request: request, reply: HandReply(error: "failed p@ssword"), started: started, secrets: audit.secrets)
        XCTAssertEqual(failed.outcome, "error")
        XCTAssertEqual(failed.reply, "failed [secret: 8 chars]")
    }

    func testEscapedRepliesAndOverlappingSecrets() {
        let secret = "a\"b\nc"
        XCTAssertEqual(HandLog.redact("value=" + HandState.quote(secret), secrets: [secret]), "value=\"[secret: 5 chars]\"")
        XCTAssertEqual(HandLog.redact("ab a", secrets: ["a", "ab"]), "[secret: 2 chars] [secret: 1 chars]")
        XCTAssertEqual(HandLog.redact("", secrets: [""]), "[secret: 0 chars]")
        XCTAssertEqual(HandLog.redact("typed [secret: 1 chars]", secrets: ["a"]), "typed [secret: 1 chars]")
    }

    func testBatchEscapesDoNotLeakSecrets() throws {
        let request = try HandRequest.parse(["do", #"type 'hello'\''world'; set 12 "line\"two""#])
        let audit = HandAudit(request)
        let record = HandLogRecord(request: request, reply: HandReply(text: "ok"), started: Date(), secrets: audit.secrets)
        XCTAssertFalse(record.args.joined().contains("hello"))
        XCTAssertFalse(record.args.joined().contains("line"))
        XCTAssertTrue(record.args.joined().contains("[secret:"))
    }

    func testFormattingAndPanelNotes() throws {
        var record = HandLogRecord(request: HandRequest(command: "click", args: ["12"], actor: "Alex"),
                                   reply: HandReply(text: "ok"), started: Date(timeIntervalSince1970: 0))
        record.appName = "Chrome"
        record.windowTitle = "Notes\nDraft"
        let line = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        XCTAssertEqual(try HandLog.format(line), "00:00:00.000 · Alex · Chrome — Notes\\nDraft · click 12 · ok")
        let own = HandActor.panel("Sonnet")
        XCTAssertEqual(HandActor.note("Clicked Send", actor: own, ownActor: own), "Clicked Send")
        XCTAssertEqual(HandActor.note("clicked [12] button \"Send\"", actor: "Alex", ownActor: own), "Alex · clicked [12] button \"Send\"")
    }

    func testFilePermissionsAndReadingAcrossDays() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (index, time) in [0.0, 86400.0, 86401.0].enumerated() {
            let request = HandRequest(command: "click", args: [String(index)], actor: "Alex")
            let record = HandLogRecord(request: request, reply: HandReply(text: "ok"), started: Date(timeIntervalSince1970: time))
            try HandLog.write(record, directory: directory)
        }
        let today = directory.appendingPathComponent("actions-1970-01-02.jsonl")
        let attrs = try FileManager.default.attributesOfItem(atPath: today.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let handle = try FileHandle(forWritingTo: today)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{unfinished".utf8))
        try handle.close()
        let now = Date(timeIntervalSince1970: 86402)
        let lines = try HandLog.read(count: 3, directory: directory, now: now)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(try lines.map { try JSONDecoder().decode(HandLogRecord.self, from: Data($0.utf8)).args[0] }, ["0", "1", "2"])
        XCTAssertEqual(try HandLog.read(count: 1, directory: directory, now: now).count, 1)
        XCTAssertEqual(try HandLog.read(count: 0, directory: directory, now: now), [])
    }
}

extension HandLogTests {
    func testPanelHangulCompositionIsLimitedToTextWrites() throws {
        var env = ["GLUE_PANEL": "panel", "GLUE_PANEL_READER": "reader"]
        let raw = "제주 5\n합계 35".decomposedStringWithCanonicalMapping + " e\u{301} ᄀ"
        let expected = "제주 5\n합계 35 e\u{301} ᄀ"
        for command in ["type", "set", "select", "find"] {
            var request = HandRequest(panel: "panel", command: command, args: ["8", raw])
            HandClient.identify(&request, environment: env)
            XCTAssertTrue(request.args[1].utf8.elementsEqual((["type","set"].contains(command) ? expected : raw).utf8))
        }
        var batch = HandRequest(panel: "panel", command: "do")
        HandClient.identify(&batch, environment: env)
        let decoded = try JSONDecoder().decode(HandRequest.self, from: JSONEncoder().encode(batch))
        var step = HandRequest(command: "type", args: [raw])
        step.preparePanelText(decoded.composePanelHangul == true)
        XCTAssertTrue(step.args[0].utf8.elementsEqual(expected.utf8))
        for literal in [false, true] {
            if literal { env["GLUE_LITERAL_TEXT"] = "1" }
            var request = HandRequest(panel: literal ? "panel" : "", command: "type", args: [raw])
            HandClient.identify(&request, environment: env)
            XCTAssertTrue(request.args[0].utf8.elementsEqual(raw.utf8))
        }
    }
}
