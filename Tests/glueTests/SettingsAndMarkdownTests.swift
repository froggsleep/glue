@testable import GlueCore
import AppKit
import Combine
import SwiftUI
import XCTest
@testable import glue

final class SettingsAndMarkdownTests: XCTestCase {
    @MainActor
    func testPanelVisualSnapshots() throws {
        guard let destination = ProcessInfo.processInfo.environment["GLUE_UI_SNAPSHOTS"] else {
            throw XCTSkip("Set GLUE_UI_SNAPSHOTS for panel renders")
        }
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
        let model = ChatModel()
        model.targetApp = "Test window"
        model.messages = [Message(kind: .user, author: "User", body: "Fill in the sign-up form.\n\nUse the name Sam, choose the weekly plan, and leave the newsletter box unchecked. Check every field before you stop. Tell me if the page asks for anything else.")]
        for width in [380, 640] {
            for phase in ["working", "complete"] {
                model.running = phase == "working"
                if model.running { model.noteAction("Pressed TAB") }
                else { model.messages.append(Message(kind: .agent, author: "Agent", body: "Done. I checked every field.")) }
                let host = NSHostingView(rootView: ChatView(model: model, onDetach: {}).background(Color.white).environment(\.colorScheme, .light))
                host.frame = NSRect(x: 0, y: 0, width: width, height: 720)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: .aqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
                host.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: destination + "/panel-\(width)-\(phase).png"))
                if phase == "complete" { model.messages.removeLast() }
            }
        }
    }

    func testNewQuestionScrollsEvenWithAgentPlaceholder() {
        let old = Message(kind: .user, author: "User", body: "Old question")
        let question = Message(kind: .user, author: "User", body: "New question")
        let placeholder = Message(kind: .agent, author: "Agent", body: "")
        XCTAssertTrue(TranscriptView.hasNewQuestion(before: [old], after: [old, question, placeholder]))
        XCTAssertFalse(TranscriptView.hasNewQuestion(before: [old, question, placeholder],
                                                     after: [old, question, placeholder, Message(kind: .note, author: "", body: "Pressed TAB")]))
    }

    func testActionsDoNotBuryReplyInTranscript() {
        let reply = Message(kind: .agent, author: "Agent", body: "All done")
        let actions = (0..<40).map { _ in Message(kind: .note, author: "", body: "Pressed TAB") }
        let moved = Message(kind: .note, author: "", body: "Moved to Chrome")
        let built = Transcript.build([reply] + actions + [moved], working: false).text.string
        XCTAssertTrue(built.contains("All done"))
        XCTAssertTrue(built.contains("Moved to Chrome"))
        XCTAssertFalse(built.contains("Pressed TAB"))
        let model = ChatModel()
        model.running = true
        model.noteAction("Pressed TAB")
        model.noteAction("Inserted text")
        XCTAssertEqual(model.currentAction, "Inserted text")
        XCTAssertTrue(model.messages.isEmpty)
        model.running = false
        XCTAssertNil(model.currentAction)
    }

    func testSettingsDefaultsAndPersistence() {
        let suite = "glue-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.background, 50)
        XCTAssertEqual(settings.textSize, 13)
        XCTAssertFalse(settings.pinned)
        XCTAssertTrue(settings.hands)
        XCTAssertFalse(settings.foregroundControl)
        XCTAssertEqual(settings.screenshotSize, 1600)
        XCTAssertEqual(settings.keepScreenshots, 7)
        var changes: [Double] = []
        let observation = settings.$background.sink { changes.append($0) }
        settings.background = 100
        settings.textSize = 14
        settings.pinned = true
        settings.hands = false
        settings.foregroundControl = true
        settings.screenshotSize = 2000
        settings.keepScreenshots = 0
        defaults.synchronize()
        let restored = Settings(defaults: UserDefaults(suiteName: suite)!)
        XCTAssertEqual(restored.background, 100)
        XCTAssertEqual(restored.typography.body, 14)
        XCTAssertTrue(restored.pinned)
        XCTAssertFalse(restored.hands)
        XCTAssertTrue(restored.foregroundControl)
        XCTAssertEqual(restored.screenshotSize, 2000)
        XCTAssertEqual(restored.keepScreenshots, 0)
        XCTAssertEqual(changes, [50, 100])
        withExtendedLifetime(observation) {}
    }

    func testLegacyPanelDefaultsStayIndependent() {
        let settings = Settings.shared
        let pinned = settings.pinned, hands = settings.hands
        defer { settings.pinned = pinned; settings.hands = hands }
        settings.pinned = false
        settings.hands = true
        let first = ChatModel()
        first.pinned = true
        first.hands = false
        let second = ChatModel()
        XCTAssertTrue(second.pinned)
        XCTAssertFalse(second.hands)
        settings.pinned = false
        settings.hands = true
        XCTAssertTrue(first.pinned)
        XCTAssertFalse(first.hands)
    }

    func testTableParsingAndBoundaries() {
        let text = """
        Before
        | Name | Center | Total |
        | --- | :--: | --: |
        | **Alpha** | `beta` | 12 |
        | escaped \\| pipe | only two |

        After
        """
        XCTAssertEqual(Markdown.blocks(text), [
            .paragraph("Before"),
            .table(header: ["Name", "Center", "Total"],
                   rows: [["**Alpha**", "`beta`", "12"], ["escaped \\| pipe", "only two", ""]],
                   alignments: [.left, .center, .right]),
            .paragraph("After"),
        ])
        XCTAssertEqual(Markdown.blocks("| a | b |\n| nope | -- |"), [.paragraph("| a | b |\n| nope | -- |")])
        XCTAssertEqual(Markdown.blocks("```\n| a |\n| -- |\n```"), [.code("| a |\n| -- |")])
    }

    func testTableStylesTruncationAndTextKit2Selection() {
        // A table that fits keeps its columns on tab stops.
        let fits = Markdown.attributed("| Name | Center | Total |\n| --- | :--: | --: |\n| **Alpha** | `beta` | 12 |", width: 300)
        XCTAssertFalse(fits.string.contains("|"))
        XCTAssertTrue(fits.string.contains("Alpha"))
        let style = fits.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as! NSParagraphStyle
        XCTAssertEqual(style.tabStops.map(\.alignment), [.left, .center, .right])
        XCTAssertLessThanOrEqual(style.tabStops.last!.location, 300)
        let alpha = (fits.string as NSString).range(of: "Alpha").location
        let font = fits.attribute(.font, at: alpha, effectiveRange: nil) as! NSFont
        XCTAssertGreaterThan(NSFontManager.shared.weight(of: font), NSFontManager.shared.weight(of: .systemFont(ofSize: 13)))
        // One that does not fit is stacked row by row instead of cut off.
        let source = "| Name | Center | Total |\n| --- | :--: | --: |\n| **Alpha** | `beta` | 12 |\n| \(String(repeating: "Long 👩🏽‍💻 ", count: 40)) | Middle | 12345 |"
        let text = Markdown.attributed(source, width: 300)
        XCTAssertFalse(text.string.contains("|"))
        XCTAssertFalse(text.string.contains("…"))
        XCTAssertTrue(text.string.contains("Middle"))
        XCTAssertTrue(text.string.contains("12345"))
        let view = TranscriptTextView(usingTextLayoutManager: true)
        view.frame = NSRect(x: 0, y: 0, width: 328, height: 400)
        view.textContainerInset = CGSize(width: 14, height: 12)
        view.textContainer?.lineFragmentPadding = 0
        view.textStorage!.setAttributedString(text)
        view.textLayoutManager!.ensureLayout(for: view.textLayoutManager!.documentRange)
        XCTAssertNotNil(view.textLayoutManager)
        view.setSelectedRange(NSRange(location: 0, length: text.length))
        XCTAssertEqual(view.selectedRange().length, text.length)
        XCTAssertEqual(view.textStorage!.attributedSubstring(from: view.selectedRange()).string, text.string)
        XCTAssertLessThanOrEqual(view.textLayoutManager!.usageBoundsForTextContainer.width, 301)
    }

    func testNoteLegibilityAndTypography() {
        let message = Message(kind: .note, author: "", body: "Moved to Google Chrome",
                              noteDetail: String(repeating: "Title", count: 20))
        let note = Transcript.note(message)
        let bodyIndex = (note.string as NSString).range(of: "Moved").location
        XCTAssertNotNil(note.attribute(.attachment, at: 0, effectiveRange: nil))
        XCTAssertEqual(note.attribute(.foregroundColor, at: bodyIndex, effectiveRange: nil) as? NSColor, .secondaryLabelColor)
        XCTAssertEqual((note.attribute(.font, at: bodyIndex, effectiveRange: nil) as? NSFont)?.pointSize, 11)
        let style = note.attribute(.paragraphStyle, at: bodyIndex, effectiveRange: nil) as! NSParagraphStyle
        XCTAssertEqual(style.alignment, .center)
        XCTAssertEqual(style.lineBreakMode, .byTruncatingMiddle)
        XCTAssertEqual(style.paragraphSpacingBefore, 6)
        XCTAssertEqual(style.paragraphSpacing, 6)
        XCTAssertTrue(note.string.contains("…"))
        XCTAssertEqual(note.string.components(separatedBy: " — ").last!.count, 48)
        for prefix in ["Clicked", "Typed", "Pressed", "Set", "Scrolled", "Focused", "Waited", "Let go", "New Codex session"] {
            let note = Transcript.note(Message(kind: .note, author: "", body: prefix))
            XCTAssertNotNil(note.attribute(.attachment, at: 0, effectiveRange: nil), prefix)
        }
        let large = Transcript.build([Message(kind: .agent, author: "Agent", body: "Body\n\n```\ncode\n```")],
                                     working: false, typography: Typography(body: 14)).text
        let body = (large.string as NSString).range(of: "Body").location
        let code = (large.string as NSString).range(of: "code").location
        XCTAssertEqual((large.attribute(.font, at: body, effectiveRange: nil) as? NSFont)?.pointSize, 14)
        XCTAssertEqual((large.attribute(.font, at: code, effectiveRange: nil) as? NSFont)?.pointSize, 12.5)
    }
}
