@testable import GlueCore
import XCTest
@testable import glue

final class SkillTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    func testSkillFrontmatterParses() throws {
        let text = try String(contentsOf: root.appendingPathComponent("skills/glue/SKILL.md"), encoding: .utf8)
        let lines = text.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "---")
        let end = try XCTUnwrap(lines.dropFirst().firstIndex(of: "---"), "missing closing ---")
        var fields: [String: String] = [:]
        var parent: String?
        for line in lines[1..<end] {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !line.hasPrefix(" ") {
                parent = value.isEmpty ? key : nil
                fields[key] = value
            } else if let parent {
                fields["\(parent).\(key)"] = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
        }
        let version = try String(contentsOf: root.appendingPathComponent("VERSION"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(fields["metadata.glue-version"], version)
        XCTAssertNil(fields["glue-version"])
        XCTAssertEqual(fields["name"], "glue")
        XCTAssertFalse(try XCTUnwrap(fields["description"]).isEmpty)
    }

    func testDocumentedCommandsAreAccepted() throws {
        let text = try String(contentsOf: root.appendingPathComponent("skills/glue/SKILL.md"), encoding: .utf8)
        // Extract the command reference entries, excluding prose and quoted error messages.
        let pattern = try NSRegularExpression(pattern: #"(?m)^- `glue ([a-z-]+)\b"#)
        let matches = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let commands = Set(matches.map { (text as NSString).substring(with: $0.range(at: 1)) })
        XCTAssertGreaterThan(commands.count, 20)
        for command in commands {
            XCTAssertNoThrow(try HandRequest.parse([command]), command)
        }
        try HandRequest.parse(["skill"]).validate()
        XCTAssertThrowsError(try HandRequest.parse(["skill", "extra"]).validate())
        XCTAssertThrowsError(try HandRequest.parse(["skill", "--full"]))
        XCTAssertThrowsError(try HandStep.parse(["skill"])[0].request())
        XCTAssertTrue(Hands.panelCommands.contains("glue skill"))
        XCTAssertFalse(Hands.commands.contains("glue skill"))
    }

    func testBundledSkillAndMissingResource() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let contents = directory.appendingPathComponent("glue.app/Contents")
        let resources = contents.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let executable = contents.appendingPathComponent("MacOS/glue")
        XCTAssertThrowsError(try HandClient.skill(executable: executable)) {
            XCTAssertEqual($0.localizedDescription, "the bundled glue skill is missing; rebuild or reinstall glue.app")
        }
        let source = try Data(contentsOf: root.appendingPathComponent("skills/glue/SKILL.md"))
        try source.write(to: resources.appendingPathComponent("SKILL.md"))
        XCTAssertEqual(try HandClient.skill(executable: executable), source)
    }
}
