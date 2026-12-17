@testable import GlueCore
import XCTest
@testable import glue

final class ChatStoreTests: XCTestCase {
    private var original: URL!

    override func setUp() {
        original = ChatStore.directory
        ChatStore.directory = FileManager.default.temporaryDirectory.appendingPathComponent("glue-chats-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: ChatStore.directory)
        ChatStore.directory = original
    }

    func testKeyNeedsAWindowNumber() {
        XCTAssertEqual(ChatStore.key(pid: 42, windowNumber: 7), "42-7")
        XCTAssertNil(ChatStore.key(pid: 42, windowNumber: nil))
    }

    func testRoundTripKeepsMessagesAndSessions() throws {
        var question = Message(kind: .user, author: "Sam", body: "what is this page", attachment: "Read window")
        question.date = Date(timeIntervalSince1970: 1_000)
        let answer = Message(kind: .agent, author: "Opus", body: "## Dashboard\n- one")
        let note = Message(kind: .note, author: "", body: "Moved to Chrome", noteDetail: "Studio")
        ChatStore.save([question, answer, note], sessions: [.claude: "abc"], to: "1-2")

        let loaded = try XCTUnwrap(ChatStore.load("1-2"))
        XCTAssertEqual(loaded.messages.map(\.body), ["what is this page", "## Dashboard\n- one", "Moved to Chrome"])
        XCTAssertEqual(loaded.messages.map(\.kind), [.user, .agent, .note])
        XCTAssertEqual(loaded.messages[0].date, question.date)
        XCTAssertEqual(loaded.messages[0].attachment, "Read window")
        XCTAssertEqual(loaded.messages[2].noteDetail, "Studio")
        XCTAssertEqual(loaded.sessions[.claude], "abc")
        XCTAssertNil(ChatStore.load("9-9"))

        ChatStore.remove("1-2")
        XCTAssertNil(ChatStore.load("1-2"))
    }

    func testRestoreOnlyFillsAnEmptyPanel() {
        ChatStore.save([Message(kind: .user, author: "Sam", body: "before restart")], sessions: [:], to: "3-4")
        let busy = ChatModel()
        busy.messages = [Message(kind: .user, author: "Sam", body: "already here")]
        busy.restore(from: "3-4")
        XCTAssertEqual(busy.messages.map(\.body), ["already here"])

        let fresh = ChatModel()
        fresh.restore(from: "3-4")
        XCTAssertEqual(fresh.messages.map(\.body), ["before restart"])
    }

    func testSaveNowWritesUnderTheCurrentKey() throws {
        let chat = ChatModel()
        chat.messages = [Message(kind: .user, author: "Sam", body: "hello")]
        chat.storeKey = "5-6"
        chat.saveNow()
        XCTAssertEqual(try XCTUnwrap(ChatStore.load("5-6")).messages.map(\.body), ["hello"])
    }

    func testPruneDropsGoneAppsGoneWindowsAndStaleFiles() throws {
        let hello = [Message(kind: .user, author: "Sam", body: "hello")]
        for key in ["100-1", "200-1", "300-1", "100-2"] { ChatStore.save(hello, sessions: [:], to: key) }
        let old = Date().addingTimeInterval(-8 * 24 * 3600)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: ChatStore.url("300-1").path)
        ChatStore.prune(isRunning: { $0 != 200 }, windowExists: { _, number in number != 2 })
        XCTAssertNotNil(ChatStore.load("100-1"))
        XCTAssertNil(ChatStore.load("200-1"))
        XCTAssertNil(ChatStore.load("300-1"))
        XCTAssertNil(ChatStore.load("100-2"))
    }

    func testAnEmptyConversationLeavesNoFile() {
        ChatStore.save([Message(kind: .user, author: "Sam", body: "hello")], sessions: [:], to: "7-8")
        ChatStore.save([], sessions: [:], to: "7-8")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ChatStore.url("7-8").path))
    }

    func testPruneDropsEmptyFilesLeftByOlderBuilds() throws {
        try FileManager.default.createDirectory(at: ChatStore.directory, withIntermediateDirectories: true)
        try Data(#"{"messages":[],"sessions":{}}"#.utf8).write(to: ChatStore.url("9-9"))
        ChatStore.prune(isRunning: { _ in true }, windowExists: { _, _ in true })
        XCTAssertFalse(FileManager.default.fileExists(atPath: ChatStore.url("9-9").path))
    }
}
