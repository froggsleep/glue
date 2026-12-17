import XCTest
@testable import glue

final class PanelEngineTests: XCTestCase {
    @MainActor func testPanelDefaultsDoNotPersistOrChangeForegroundControl() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        for major in [15, 26, 27, 28] {
            let settings = Settings(defaults: store, macOSMajorVersion: major)
            #if GLUE_RUST
            XCTAssertTrue(settings.rustPanels)
            #else
            XCTAssertFalse(settings.rustPanels)
            #endif
            XCTAssertFalse(settings.foregroundControl)
            XCTAssertNil(store.object(forKey: "rustPanels"))
        }
    }

    func testMovingPictureRequiresMatchingCompleteControls() {
        let state = "state-token: a\n[0] window\n[1] button Open\nfull · 2 elements"
        XCTAssertTrue(WindowPreview.sameControls(state, state.replacingOccurrences(of: ": a", with: ": b")))
        XCTAssertFalse(WindowPreview.sameControls(state, state.replacingOccurrences(of: "Open", with: "Close")))
        XCTAssertFalse(WindowPreview.sameControls(state, state.replacingOccurrences(of: "[1]", with: "[3]")))
        for invalid in ["", "state-token: a\n", "state-token: a\n[1] button Open",
                        state + "\ncut short · further elements unobserved",
                        state + "\nState changed during observation", state + "\n… 2 omitted (use --full)"] {
            XCTAssertFalse(WindowPreview.sameControls(invalid, invalid))
        }
    }

    #if GLUE_RUST
    @MainActor func testSwiftRollbackAndExplicitChoiceSurviveRelaunch() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let first = Settings(defaults: store, macOSMajorVersion: 15)
        XCTAssertTrue(first.rustPanels)
        first.rustPanels = false
        XCTAssertFalse(Settings(defaults: store, macOSMajorVersion: 15).rustPanels)
        let next = Settings(defaults: store, macOSMajorVersion: 27)
        XCTAssertFalse(next.rustPanels)
        next.rustPanels = true
        XCTAssertTrue(Settings(defaults: store, macOSMajorVersion: 26).rustPanels)
        XCTAssertTrue(Settings(defaults: store, macOSMajorVersion: 27).rustPanels)
        XCTAssertFalse(next.foregroundControl)
    }
    #endif
}
