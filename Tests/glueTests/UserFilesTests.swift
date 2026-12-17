@testable import GlueCore
import XCTest
@testable import glue

final class UserFilesTests: XCTestCase {
    private func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glue-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testBarePathLinksOpenAsFiles() throws {
        let work = try temp()
        defer { try? FileManager.default.removeItem(at: work) }
        try Data("x".utf8).write(to: work.appendingPathComponent("report.pdf"))
        let bare = UserFiles.resolvedLink(URL(string: "/Users/x/Library/Application%20Support/glue/work/a.pdf")!, workDirectory: work)
        XCTAssertEqual(bare.scheme, "file")
        XCTAssertEqual(bare.path, "/Users/x/Library/Application Support/glue/work/a.pdf")
        XCTAssertEqual(UserFiles.resolvedLink(URL(string: "~/Downloads/a.pdf")!, workDirectory: work).path, NSHomeDirectory() + "/Downloads/a.pdf")
        XCTAssertEqual(UserFiles.resolvedLink(URL(string: "report.pdf")!, workDirectory: work).path,
                       work.standardizedFileURL.appendingPathComponent("report.pdf").path)
        XCTAssertEqual(UserFiles.resolvedLink(URL(string: "example.com/page")!, workDirectory: work).absoluteString, "https://example.com/page")
        XCTAssertEqual(UserFiles.resolvedLink(URL(string: "https://a.b/c")!, workDirectory: work).absoluteString, "https://a.b/c")
        XCTAssertEqual(UserFiles.resolvedLink(URL(string: "file:///tmp/a%20b.pdf")!, workDirectory: work).path, "/tmp/a b.pdf")
    }

    func testLinkWithSpacesSurvivesMarkdown() {
        XCTAssertEqual(UserFiles.encodeLinkSpaces("see [the file](/tmp/a b/c d.pdf) now"), "see [the file](/tmp/a%20b/c%20d.pdf) now")
        XCTAssertEqual(UserFiles.encodeLinkSpaces("[x](</tmp/a b.pdf>)"), "[x](</tmp/a b.pdf>)")
        XCTAssertEqual(UserFiles.encodeLinkSpaces("[a](x) and [b](y z)"), "[a](x) and [b](y%20z)")
        XCTAssertEqual(UserFiles.encodeLinkSpaces("no link ] ( here"), "no link ] ( here")
        let rendered = Markdown.inlineAttributed("[DPA](/tmp/a b/dpa.pdf)", font: .systemFont(ofSize: 13))
        XCTAssertEqual(rendered.string, "DPA")
        let link = rendered.attribute(.link, at: 0, effectiveRange: nil) as? URL
        XCTAssertEqual(link?.scheme, "file")
        XCTAssertEqual(link?.path, "/tmp/a b/dpa.pdf")
    }

    func testSaveCopiesOutWithoutReplacing() throws {
        let work = try temp(), downloads = try temp()
        defer { try? FileManager.default.removeItem(at: work); try? FileManager.default.removeItem(at: downloads) }
        try Data("one".utf8).write(to: work.appendingPathComponent("a.pdf"))
        let first = try UserFiles.save("a.pdf", workDirectory: work, downloads: downloads)
        XCTAssertEqual(first.lastPathComponent, "a.pdf")
        XCTAssertEqual(first.deletingLastPathComponent().path, downloads.path)
        let second = try UserFiles.save(work.appendingPathComponent("a.pdf").path, workDirectory: work, downloads: downloads)
        XCTAssertEqual(second.lastPathComponent, "a 2.pdf")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "one")
        let named = try UserFiles.save("a.pdf", as: "DPA review.pdf", workDirectory: work, downloads: downloads)
        XCTAssertEqual(named.lastPathComponent, "DPA review.pdf")
        XCTAssertThrowsError(try UserFiles.save("missing.pdf", workDirectory: work, downloads: downloads))
        XCTAssertThrowsError(try UserFiles.save("a.pdf", as: "../x.pdf", workDirectory: work, downloads: downloads))
        XCTAssertThrowsError(try UserFiles.save(work.path, workDirectory: work, downloads: downloads))
    }

    func testSaveIsAPanelCommandWithOneOrTwoArguments() throws {
        try HandRequest.parse(["save", "a.pdf"]).validate()
        try HandRequest.parse(["save", "a.pdf", "b.pdf"]).validate()
        XCTAssertThrowsError(try HandRequest.parse(["save"]).validate())
        XCTAssertThrowsError(try HandRequest.parse(["save", "a", "b", "c"]).validate())
        XCTAssertThrowsError(try HandRequest.parse(["save", "a.pdf", "--full"]))
        XCTAssertThrowsError(try HandStep.parse(["save a.pdf"])[0].request())
        XCTAssertTrue(Hands.panelCommands.contains("glue save"))
        XCTAssertFalse(Hands.commands.contains("glue save"))
    }

    func testStagedAttachmentsAreCopiedUnderTheWorkFolder() throws {
        let source = try temp(), attachments = try temp()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: attachments) }
        try Data("png".utf8).write(to: source.appendingPathComponent("shot.png"))
        try Data("doc".utf8).write(to: source.appendingPathComponent("notes.txt"))
        let files = [source.appendingPathComponent("shot.png"), source.appendingPathComponent("notes.txt")]
        let staged = try UserFiles.stage(files, into: attachments, now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(staged.map(\.lastPathComponent), ["shot.png", "notes.txt"])
        XCTAssertTrue(staged.allSatisfy { $0.path.hasPrefix(attachments.path) && FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(UserFiles.isImage(staged[0]))
        XCTAssertFalse(UserFiles.isImage(staged[1]))
        let again = try UserFiles.stage([files[0]], into: attachments, now: Date(timeIntervalSince1970: 0))
        XCTAssertNotEqual(again[0].deletingLastPathComponent(), staged[0].deletingLastPathComponent(), "a second question gets its own folder")
        let lines = UserFiles.promptLines(staged, provider: .claude)
        XCTAssertEqual(lines.first, "<attachments>")
        XCTAssertTrue(lines[2].hasSuffix("(read this image file)"))
        XCTAssertTrue(lines[3].hasSuffix("(a file to read with your tools)"))
        XCTAssertEqual(lines.last, "</attachments>")
        XCTAssertNil(UserFiles.summary([]))
        XCTAssertEqual(UserFiles.summary(staged), "2 files")
        XCTAssertEqual(UserFiles.summary([staged[0]]), "shot.png")
        XCTAssertEqual(try UserFiles.stage([], into: attachments), [])
        XCTAssertEqual(UserFiles.promptLines([], provider: .codex), [])
    }
}
