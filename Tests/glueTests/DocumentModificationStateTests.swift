@testable import GlueCore
import XCTest
@testable import glue

final class DocumentModificationStateTests: XCTestCase {
    func testStateReportsWindowScopeWithoutDocumentCleanClaim() {
        var state = HandState(entries: [])
        state.documentModification = .init(pid: 123, document: "/owned/a.txt", windowEdited: false,
            source: "window AXCloseButton.AXEdited", reason: "window scope only")
        XCTAssertTrue(state.output(since: nil, full: true).contains("window edited=false · document modification unknown"))
        state.documentModification = .init(pid: 123, document: "/owned/a.txt", windowEdited: nil,
            source: "unavailable", reason: "document changed")
        XCTAssertFalse(state.output(since: nil, full: true).contains("window edited="))
    }
}
