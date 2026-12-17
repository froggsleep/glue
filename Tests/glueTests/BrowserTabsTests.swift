@testable import GlueCore
import XCTest

final class BrowserTabsTests: XCTestCase {
    func testAddressesABrowserRewritesStillMatch() {
        for (asked, shown) in [
            ("https://github.com/octocat", "https://www.github.com/octocat/"),
            ("https://www.example.com/in/sam/", "https://www.example.com/in/sam/?region=ca"),
            ("http://example.com", "https://example.com/"),
            ("https://example.com/menu/café", "https://example.com/menu/caf%C3%A9"),
            ("https://example.com/menu/cafe\u{301}", "https://example.com/menu/caf%C3%A9"),
            ("https://example.com/a#part", "https://example.com/a"),
            ("about:blank", "about:blank"),
        ] {
            XCTAssertTrue(Hands.sameAddress(requested: asked, shown: shown), "\(asked) → \(shown)")
        }
    }

    func testAnotherPageIsNotTheAddressAskedFor() {
        for (asked, shown) in [
            ("https://www.example.com/in/sam/", "https://www.example.com/in/"),
            ("https://example.com/a", "https://example.com/login?next=/a"),
            ("https://example.com/a?id=1", "https://example.com/a?id=2"),
            ("https://example.com/a", "https://example.org/a"),
            ("http://127.0.0.1:8799/a", "http://127.0.0.1:8798/a"),
            ("https://example.com/a", "chrome://newtab/"),
        ] {
            XCTAssertFalse(Hands.sameAddress(requested: asked, shown: shown), "\(asked) → \(shown)")
        }
    }

    func testTextPagesCoverEveryCharacterOnce() {
        let whole = String(repeating: "가b", count: 25)
        var from = 0
        var read = ""
        while true {
            let page = Capture.page(whole, from: from, limit: 20)
            read += page.text
            guard let next = page.nextFrom else { break }
            XCTAssertTrue(page.rendered.hasSuffix("continue with glue text --from \(next)]"))
            from = next
        }
        XCTAssertEqual(read, whole)
    }

    func testTextPageAtTheEnd() {
        XCTAssertEqual(Capture.page("abc", from: 0, limit: 3).rendered, "abc")
        XCTAssertEqual(Capture.page("abc", from: 3, limit: 3).rendered, "no readable text after character 3")
        XCTAssertEqual(Capture.page("", from: 0).rendered, "no readable text")
    }

    func testFromOnlyContinuesAWholePageRead() throws {
        XCTAssertEqual(try HandRequest.parse(["text", "--from", "20000"]).from, 20_000)
        XCTAssertThrowsError(try HandRequest.parse(["text", "word", "--from", "20000"]))
        XCTAssertThrowsError(try HandRequest.parse(["state", "--from", "20000"]))
        XCTAssertThrowsError(try HandRequest.parse(["text", "--from", "-1"]))
        XCTAssertThrowsError(try HandRequest.parse(["text", "--from"]))
    }

    func testCloseTabTakesNoArgumentsAndReportsDelivery() throws {
        XCTAssertNoThrow(try HandRequest.parse(["close-tab"]).validate())
        XCTAssertThrowsError(try HandRequest.parse(["close-tab", "3"]).validate())
        XCTAssertTrue(Hands.reportsDelivery("close-tab"))
    }

    func testRestoreFailureAfterAnActionIsNamed() {
        struct Lost: Error {}
        XCTAssertThrowsError(try BackgroundKeyRelay.completed(action: .success("sent"), restoration: .failure(Lost()))) {
            XCTAssertEqual(($0 as? HandError)?.code, BackgroundKeyRelay.inputNotRestored)
        }
    }
}
