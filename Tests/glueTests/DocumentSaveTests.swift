@testable import GlueCore
@testable import glue
import XCTest
import AppKit

final class DocumentSaveTests: XCTestCase {
    func testExistingFileIdentityAndReplacement() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("quoted \" name 한글.txt")
        try Data("first".utf8).write(to: file)
        let original = try DocumentSave.identity(document: file.absoluteString)
        XCTAssertEqual(original.path, file.path)
        XCTAssertEqual(original, try DocumentSave.identity(document: file.absoluteString))
        let replacement = dir.appendingPathComponent("new.txt")
        try Data("second".utf8).write(to: replacement)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: replacement, to: file)
        XCTAssertNotEqual(original, try DocumentSave.identity(document: file.absoluteString))
        let link = dir.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try DocumentSave.identity(document: link.absoluteString))
        XCTAssertThrowsError(try DocumentSave.identity(document: dir.absoluteString))
        XCTAssertThrowsError(try DocumentSave.identity(document: dir.appendingPathComponent("missing.txt").absoluteString))
    }

    func testMissingAndNonFileDocumentsRefuse() {
        for value in [nil, "", "Untitled", "https://example.invalid/test.txt", "file://remote.invalid/a.txt"] as [String?] {
            XCTAssertThrowsError(try DocumentSave.identity(document: value))
        }
    }
    func testSupportedSaveScriptsCompileWithoutRunningApps() throws {
        let bundles = ["com.apple.TextEdit", "com.apple.iWork.Pages", "com.apple.iWork.Numbers"]
        guard bundles.allSatisfy({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }) else {
            throw XCTSkip("AppleScript compilation requires the supported apps' scripting dictionaries")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for bundleID in bundles {
            let source = dir.appendingPathComponent(bundleID + ".applescript")
            try DocumentSave.script(bundleID: bundleID).write(to: source, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
            process.arguments = ["-o", dir.appendingPathComponent(bundleID + ".scpt").path, source.path]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, bundleID)
        }
    }

    func testUnsupportedAppsRefuseBeforeScriptCompilation() {
        for bundleID in ["", "com.apple.iWork.Keynote", "com.microsoft.Word", "com.apple.TextEdit\"\nactivate"] {
            XCTAssertThrowsError(try DocumentSave.script(bundleID: bundleID))
        }
    }
}
