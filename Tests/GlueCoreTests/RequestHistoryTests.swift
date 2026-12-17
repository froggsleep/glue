import XCTest
@testable import GlueCore

final class RequestHistoryTests: XCTestCase {
    // Command shapes only. Unknown commands were recovered from the error;
    // --from's offset wasn't retained. No original input or script is replayed.
    @MainActor func testHostExamples() async throws {
        let examples: [([String], Int)] = [
            (["help"],14), (["windows"],2), (["close-tab"],10),
            (["list"],1), (["see"],1), (["look"],1), (["read"],1), (["snapshot"],1),
            (["state","--all"],1), (["text","--from","20000"],5),
            (["js document.title"],1), (["js location.href"],1), (["js"],1),
            (["click"],9), (["click","label"],3), (["scroll","down"],2), (["scroll","2"],2),
            (["scroll"],1), (["screenshot","file.png"],4), (["paste"],1), (["paste","1","text"],1),
            (["focus","123"],2), (["doc"],2), (["select","12"],1)
        ]
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        var results = [String:Int]()
        for (args,count) in examples {
            let outcome: String
            do {
                let command = try HandRequest.parse(args)
                try command.validate()
                let wire = GlueProtocol.Request(id: "check", args: args)
                if args == ["help"] {
                    let reply = await session.handle(wire)
                    outcome = reply.ok ? "help" : "unsupported"
                } else if GlueProtocol.refusal(for: wire) != nil {
                    outcome = "unsupported"
                } else { outcome = "accepted" }
            } catch { outcome = "invalid" }
            results[outcome, default: 0] += count
        }
        await session.detach()
        XCTAssertEqual(results, ["help":14, "accepted":20, "invalid":32, "unsupported":2])
        XCTAssertEqual(results.values.reduce(0,+),68)
    }
}
