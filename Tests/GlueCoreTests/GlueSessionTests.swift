import XCTest
import GlueCore

final class GlueSessionTests: XCTestCase {
    @MainActor func testEngineDefaultsAndHostOverride() async {
        #if GLUE_RUST
        let available = true
        #else
        let available = false
        #endif
        XCTAssertEqual(GlueEngine.rustAvailable, available)
        for major in [15, 26, 27, 28] {
            XCTAssertEqual(GlueEngine.preferred(macOSMajorVersion: major), available ? .rust : .swift)
            XCTAssertEqual(GlueEngine.preferred(rust: false, macOSMajorVersion: major), .swift)
            XCTAssertEqual(GlueEngine.preferred(rust: true, macOSMajorVersion: major), available ? .rust : .swift)
        }
        let directory = FileManager.default.temporaryDirectory
        let session = GlueSession(captureDirectory: directory)
        let swift = GlueSession(captureDirectory: directory, panelEngine: .swift)
        let rust = GlueSession(captureDirectory: directory, panelEngine: .rust)
        XCTAssertEqual(session.panelEngine, .preferred())
        XCTAssertEqual(swift.panelEngine, .swift)
        XCTAssertEqual(rust.panelEngine, available ? .rust : .swift)
        for binding in [session, swift, rust] {
            XCTAssertFalse(binding.actionsEnabled)
            binding.cancelCurrentRequest()
            let result = await binding.perform(["state"])
            XCTAssertEqual(result.code, "no_window")
            await binding.detach()
        }
    }

    @MainActor func testDetachedSessionRefusesActionsWithoutTouchingAnApp() async {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        session.actionsEnabled = true
        let result = await session.perform(["type", "must not be sent"])
        XCTAssertFalse(result.ok)
        XCTAssertNotNil(result.error)
        XCTAssertFalse(session.isAttached)
        await session.detach()
        XCTAssertFalse(session.actionsEnabled)
        XCTAssertNil(session.frame)
    }

    @MainActor func testContextIsNilWithoutAWindowAndNeedsNoActionGrant() async {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        let context = await session.context()
        XCTAssertNil(context)
        XCTAssertFalse(session.actionsEnabled)
        XCTAssertEqual(GlueContext.characterLimit, 20_000)
    }

    @MainActor func testHostCannotAttachToItself() async {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        do {
            try await session.attach(processID: getpid(), windowID: 0)
            XCTFail("self attachment must be refused")
        } catch {
            XCTAssertFalse(session.isAttached)
        }
    }

    @MainActor func testInvalidRequestAndIndependentHostPermissions() async {
        let first = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        let second = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        first.actionsEnabled = true
        XCTAssertFalse(second.actionsEnabled)
        XCTAssertNotEqual(first.id, second.id)
        let invalid = await first.perform(["not-a-command"])
        XCTAssertFalse(invalid.ok)
        XCTAssertTrue(invalid.error?.contains("unknown command") == true)
        await first.detach()
        await second.stop()
    }
    @MainActor func testCancellationBeforeDispatchDoesNotStartAnAction() async {
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        var notes: [String] = []
        session.onAction = { notes.append($0) }
        let task = Task { @MainActor in await session.perform(["type", "must not be sent"]) }
        task.cancel()
        let result = await task.value
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.error, "stopped")
        XCTAssertTrue(notes.isEmpty)
    }

}
