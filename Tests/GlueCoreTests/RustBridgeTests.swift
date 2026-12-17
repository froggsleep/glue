#if GLUE_RUST
import XCTest
@testable import GlueCore

final class RustBridgeTests: XCTestCase {
    func testPanelRequestsKeepFlagsSeparateFromLiteralText() {
        let input = HandRequest(panel: "panel", token: "private", command: "type",
                                args: ["4", "--pointer"], flags: ["enter": true], actor: "reader",
                                stateToken: "latest")
        XCTAssertEqual(input.rustArguments, ["type", "--enter", "--state-token", "latest", "--", "4", "--pointer"])
        XCTAssertEqual(HandRequest(command: "text", from: 123).rustArguments, ["text", "--from", "123", "--"])
    }

    func testBatchStepsRemainDistinct() {
        let steps = ["select 3 'value 4'", "type 3 '--json'", "wait 2"]
        XCTAssertEqual(HandRequest(command: "do", args: steps).rustArguments, ["do", "--"] + steps)
    }

    func testSessionDefaultAndExplicitOptIn() {
        XCTAssertFalse(Hands().usesRust)
        XCTAssertTrue(Hands(useRust: true).usesRust)
        XCTAssertFalse(Hands().usesRust)
    }
}
#endif
