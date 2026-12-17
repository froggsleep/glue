@testable import GlueCore
import XCTest
@testable import glue

final class CapturePruneTests: XCTestCase {
    func testRemovesOnlyOldScreenshots() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("glue-prune-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let now = Date()
        func file(_ name: String, age: TimeInterval) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try Data().write(to: url)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
            return url
        }
        let old = try file("window-old.png", age: 25 * 60 * 60)
        let fresh = try file("window-fresh.png", age: 60)
        let other = try file("notes.txt", age: 25 * 60 * 60)

        XCTAssertEqual(Capture.prune(dir, now: now), 1)
        XCTAssertFalse(fm.fileExists(atPath: old.path))
        XCTAssertTrue(fm.fileExists(atPath: fresh.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
    }

    func testMissingDirectoryIsQuiet() {
        XCTAssertEqual(Capture.prune(URL(fileURLWithPath: "/nonexistent/glue-\(UUID().uuidString)")), 0)
    }
}
