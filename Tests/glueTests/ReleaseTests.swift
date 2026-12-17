@testable import GlueCore
import XCTest
@testable import glue

final class ReleaseTests: XCTestCase {
    func testUpdatePolicy() {
        let key = Data(repeating: 1, count: 32).base64EncodedString()
        XCTAssertNil(UpdatePolicy.disabledReason(publicKey: key, developerID: true))
        for key in [nil, "", "invalid", Data(repeating: 1, count: 31).base64EncodedString()] as [String?] {
            XCTAssertNotNil(UpdatePolicy.disabledReason(publicKey: key, developerID: true))
            XCTAssertNotNil(UpdatePolicy.disabledReason(publicKey: key, developerID: false))
        }
        XCTAssertNotNil(UpdatePolicy.disabledReason(publicKey: key, developerID: false))
    }

    func testVersionThroughCLISymlink() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let contents = directory.appendingPathComponent("glue.app/Contents")
        let executable = contents.appendingPathComponent("MacOS/glue")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: executable)
        let info = ["CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "42"]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        let link = directory.appendingPathComponent("glue")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: executable)
        XCTAssertEqual(HandClient.version(executable: link), "glue 1.2.3 (42)")
        XCTAssertEqual(HandClient.version(executable: nil), "glue dev")
    }

    func testVersionIsLocalOnly() throws {
        XCTAssertEqual(HandClient.version(info: nil), "glue dev")
        XCTAssertEqual(HandClient.version(info: ["CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "42"]),
                       "glue 1.2.3 (42)")
        try HandRequest.parse(["version"]).validate()
        XCTAssertThrowsError(try HandRequest.parse(["version", "extra"]).validate())
        XCTAssertThrowsError(try HandRequest.parse(["version", "--full"]))
        XCTAssertThrowsError(try HandStep.parse(["version"])[0].request())
        XCTAssertTrue(Hands.panelCommands.contains("glue version"))
        XCTAssertFalse(Hands.commands.contains("glue version"))
    }
}
