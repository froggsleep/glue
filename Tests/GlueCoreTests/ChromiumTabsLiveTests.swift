import AppKit
import ApplicationServices
import XCTest
import GlueCore

/// Real Chromium, real accessibility. Start a throwaway browser and a local page server, then:
/// GLUE_CHROMIUM_PID=<pid> GLUE_PAGES=http://127.0.0.1:8799 swift test --filter ChromiumTabsLiveTests
final class ChromiumTabsLiveTests: XCTestCase {
    /// Chromium owns helper windows too; only a real browser window attaches.
    @MainActor private func attachBrowserWindow(_ session: GlueSession, pid: Int32) async throws {
        let windows = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]])
        for window in windows where window[kCGWindowOwnerPID as String] as? Int32 == pid && window[kCGWindowLayer as String] as? Int == 0 {
            guard let number = window[kCGWindowNumber as String] as? UInt32 else { continue }
            if (try? await session.attach(processID: pid, windowID: number)) != nil { return }
        }
        XCTFail("no browser window of pid \(pid) attached")
    }

    @MainActor func testOpenCheckAddressCloseOwnTabsAndPageText() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let pid = env["GLUE_CHROMIUM_PID"].flatMap(Int32.init), let pages = env["GLUE_PAGES"] else {
            throw XCTSkip("needs a throwaway Chromium and page server")
        }
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        try await attachBrowserWindow(session, pid: pid)
        session.actionsEnabled = true

        func run(_ args: String...) async -> (ok: Bool, text: String, code: String?) {
            let reply = await session.perform(args)
            let line = "\(args.joined(separator: " ")) → ok=\(reply.ok) code=\(reply.code ?? "-") \((reply.text ?? reply.error ?? "").prefix(170))"
            print("LIVE", line.replacingOccurrences(of: "\n", with: " | "))
            return (reply.ok, reply.text ?? reply.error ?? "", reply.code)
        }

        // The tab this test did not open is safe, and a run of opens never needs a state read between them.
        let foreign = await run("close-tab")
        XCTAssertEqual(foreign.code, "foreign_tab")
        for page in ["b.html", "c.html", "a.html"] {
            let opened = await run("open", "--new-tab", "\(pages)/\(page)")
            XCTAssertTrue(opened.ok, opened.text)
            XCTAssertTrue(opened.text.contains("· verified"), opened.text)
        }

        let accent = await run("open", "--new-tab", "\(pages)/in/café.html")
        XCTAssertTrue(accent.ok, accent.text)
        let redirect = await run("open", "--new-tab", "\(pages)/redir")
        XCTAssertEqual(redirect.code, "address_mismatch", redirect.text)
        XCTAssertTrue(redirect.text.contains("a.html"), redirect.text)

        let first = await run("open", "--new-tab", "\(pages)/long.html")
        XCTAssertTrue(first.ok, first.text)
        let page = await run("text")
        XCTAssertTrue(page.text.contains("continue with glue text --from 20000"), String(page.text.suffix(120)))
        XCTAssertFalse(page.text.contains("THE-END"))
        var from = 20_000
        var ending = false
        while !ending, from < 200_000 {
            let next = await run("text", "--from", String(from))
            ending = next.text.contains("THE-END")
            from += 20_000
        }
        XCTAssertTrue(ending, "paging must reach the end of the page")

        for _ in 0..<6 {
            let closed = await run("close-tab")
            XCTAssertTrue(closed.ok, closed.text)
        }
        let original = await run("close-tab")
        XCTAssertEqual(original.code, "foreign_tab", "the person's tab must stay")
        await session.detach()
    }

    /// The person works in another app while the agent opens and closes tabs.
    @MainActor func testBackgroundOpenCloseStaysQuiet() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let pid = env["GLUE_CHROMIUM_PID"].flatMap(Int32.init), let pages = env["GLUE_PAGES"] else {
            throw XCTSkip("needs a throwaway Chromium and page server")
        }
        let rounds = env["GLUE_ROUNDS"].flatMap(Int.init) ?? 15
        let session = GlueSession(captureDirectory: FileManager.default.temporaryDirectory)
        try await attachBrowserWindow(session, pid: pid)
        session.actionsEnabled = true
        let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var failures: [String] = []
        for round in 0..<rounds {
            for command in [["open", "--new-tab", "\(pages)/b.html?r=\(round)"], ["close-tab"]] {
                let reply = await session.perform(command)
                if !reply.ok { failures.append("\(round) \(command[0]): \(reply.code ?? "-") \((reply.error ?? "").prefix(120))") }
                else { print("LIVE", round, command[0], (reply.text ?? "").prefix(90).replacingOccurrences(of: "\n", with: " | ")) }
            }
        }
        print("LIVE failures", failures.count, failures)
        if env["GLUE_PERSON_MOVES"] == nil {
            XCTAssertTrue(failures.isEmpty)
            XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, frontBefore)
        }
        await session.detach()
    }
}
