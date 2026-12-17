import XCTest
@testable import GlueCore

final class CommandParityTests: XCTestCase {
    func testDecorationsNeedExactAttachedPage() {
        func match(_ title: String, _ page: String? = "Orders") -> String? {
            BrowserScript.decoratedPage(window: title, app: "Google Chrome", page: page)
        }
        XCTAssertEqual(match("Orders - Google Chrome (Incognito)"), "Orders")
        XCTAssertEqual(match("Orders – Google Chrome – Profile A"), "Orders")
        XCTAssertNil(match("Orders 2 - Google Chrome (Incognito)"))
        XCTAssertNil(match("Orders - Google Chrome (Incognito)", nil))
        XCTAssertNil(match("Orders - Google Chrome (random)"))
        XCTAssertNil(match("Orders - Google Chrome - "))
        XCTAssertNil(match("Orders - Google Chrome - A", "Orders - Google Chrome - A"))
    }
    func testPreflightBeforeTheFirstStep() throws {
        for bad in ["key notakey", "key bad+a", "key cmd++", "type 8 text --enter", "click -1", "set -1 a",
                    "hover inf,0", "scroll bad up", "scroll 1 up inf", "drag 1 0,nan", "wait 60001",
                    "select bad title", "press -1 AXPress", "click 1 --bad", "type 'unclosed", "type -h"] {
            XCTAssertThrowsError(try HandStep.plan(["type 8 AAA; " + bad], foreground: true), bad) {
                XCTAssertEqual(($0 as? HandError)?.code, "invalid_request")
                XCTAssertTrue($0.localizedDescription.contains("step 2"), bad)
                XCTAssertTrue($0.localizedDescription.contains("Nothing ran"), bad)
            }
        }
        let plan = try HandStep.plan(["type 8 -h; type -- --help; type -- --json; key ctrl+comma; wait 60000"], foreground: true)
        XCTAssertEqual(try plan[0].request().args, ["8", "-h"])
        XCTAssertEqual(try plan[1].request().args, ["--help"])
        XCTAssertNil(try plan[2].request().flags["json"])
        for name in Hands.keys.keys { try HandRequest(command: "key", args: ["shift+" + name]).validate() }
        for good in [["click", "0"], ["hover", "1,-20"], ["drag", "1", "2,-4"], ["scroll", "1", "down", "1e308"],
                     ["type", "text", "--enter"], ["text", "--from", String(Int.max)]] {
            try HandRequest.parse(good).validate()
        }
        for bad in [["actions", "-1"], ["type", "8", "text", "--enter"], ["click", "4294967296"],
                    ["wait", String(UInt64.max)], ["key", "ctrl+notakey"], ["doc", "save", "extra"]] {
            XCTAssertThrowsError(try HandRequest.parse(bad).validate())
        }
        for special in [["clicks", "Start here", "Go"], ["rename-tab Old New 'Sheet > Rename Sheet…'"], ["go-line 42"]] {
            XCTAssertNoThrow(try HandStep.plan(special, foreground: true, panelExtensions: true))
        }
    }

    func testPlanRejectsInvalidLaterStep() throws {
        for bad in ["state", "wait -1", "wait 999999999999999", "press 1", "scroll 1 down nan", "menu bad", "focus", "press 1 AXRaise", "drag 1 2 --pointer"] {
            XCTAssertThrowsError(try HandStep.plan(["press 2 AXPress", bad], foreground: false),bad)
        }
        XCTAssertEqual(try HandStep.plan(["focus", "wait 0"],foreground:true).count,2)
        XCTAssertEqual(try HandStep.plan(["select 1 word; type 1 replacement"],foreground:false).count,2)
    }
}
