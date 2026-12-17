import GlueCore
import Foundation
import XCTest
@testable import glue

/// Drive the actual pipes without using a login, network, or a person's files.
final class RunnerTests: XCTestCase {
    private var directory: URL!
    private var runner: Runner!
    private let codex = Selection(model: ModelChoice(provider: .codex, model: "gpt-6.1-sol"), effort: "medium")

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let script = directory.appendingPathComponent("agent")
        try Self.agent.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        runner = Runner { _ in script }
    }

    override func tearDownWithError() throws {
        runner?.stop()
        try FileManager.default.removeItem(at: directory)
    }

    private struct Reply {
        var text = ""
        var error: String?
        var session: String?
        var pid: pid_t? { text.split(separator: "|").first.flatMap { pid_t($0) } }
    }

    private func ask(_ prompt: String, _ selection: Selection, session: String? = nil,
                     panel: String = "panelA", hands: Bool = true, images: [URL] = []) -> Reply {
        let ended = expectation(description: "turn complete")
        var reply = Reply(session: session)
        runner.run(prompt: prompt, images: images, selection: selection, session: session, panel: panel, hands: hands) {
            XCTAssertTrue(Thread.isMainThread)
            switch $0 {
            case .session(let id): reply.session = id
            case .text(let text): reply.text += text
            case .failed(let reason): reply.error = reason
            case .finished: ended.fulfill()
            }
        }
        wait(for: [ended], timeout: 6)
        XCTAssertFalse(runner.isRunning)
        reply.text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return reply
    }

    private func assertStopped(_ pid: pid_t) {
        let limit = Date().addingTimeInterval(3)
        while kill(pid, 0) == 0 && Date() < limit {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(kill(pid, 0) == -1 && errno == ESRCH)
    }

    private func idleProcess(_ choice: Selection) throws -> pid_t {
        let file = directory.appendingPathComponent("boots")
        let previous = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        runner.prepare(selection: choice, panel: "panelA", hands: true)
        let limit = Date().addingTimeInterval(4)
        while Date() < limit {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            if text.count > previous.count, let pid = pid_t(text.dropFirst(previous.count).trimmingCharacters(in: .whitespacesAndNewlines)) { return pid }
        }
        throw NSError(domain: "ProcessStartTimeout", code: 1)
    }

    func testAttachStartsProcessWithoutPrompt() throws {
        for choice in [Selection.fallback, codex] {
            let pid = try idleProcess(choice)
            XCTAssertFalse(runner.isRunning)
            let requests = directory.appendingPathComponent("requests")
            let before = (try? Data(contentsOf: requests)) ?? Data()
            runner.prepare(selection: choice, panel: "panelA", hands: true)
            RunLoop.current.run(until: Date().addingTimeInterval(0.08))
            XCTAssertEqual((try? Data(contentsOf: requests)) ?? Data(), before)
            let reply = ask("one", choice)
            XCTAssertEqual(reply.pid, pid)
            XCTAssertEqual(reply.text, "\(pid)|panelA|1|one")
            runner.stop()
            assertStopped(pid)
        }
    }

    func testUnusedPreparationCanStopAndCannotCrossPermissions() throws {
        for choice in [Selection.fallback, codex] {
            let unused = try idleProcess(choice)
            runner.stop()
            assertStopped(unused)
            let other = try idleProcess(choice)
            let reply = ask("read", choice, hands: false)
            XCTAssertNotEqual(try XCTUnwrap(reply.pid), other)
            assertStopped(other)
            runner.stop()
        }
    }

    private func records(_ name: String) -> [String] {
        let file = directory.appendingPathComponent(name)
        return ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func waitForThread() throws -> pid_t {
        let end = Date().addingTimeInterval(3)
        while Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            if records("rpc").contains("thread/start"), let pid = records("boots").first.flatMap({ pid_t($0) }) {
                return pid
            }
        }
        throw NSError(domain: "ThreadStartTimeout", code: 1)
    }

    func testPreparingCodexOpensOnlyOneEmptyThreadAndUsesItOnSend() throws {
        runner.prepare(selection: codex, panel: "panelA", hands: true)
        let pid = try waitForThread()
        runner.prepare(selection: codex, panel: "panelA", hands: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertFalse(runner.isRunning)
        XCTAssertEqual(records("rpc"), ["initialize", "initialized", "thread/start"])
        XCTAssertTrue(records("requests").isEmpty)
        let reply = ask("안녕\none", codex, images: [directory.appendingPathComponent("first.png")])
        XCTAssertEqual(reply.session, "session-\(pid)")
        XCTAssertEqual(reply.pid, pid)
        XCTAssertEqual(ask("second", codex, session: reply.session).text, "\(pid)|panelA|2|second")
        XCTAssertEqual(records("rpc"), ["initialize", "initialized", "thread/start", "turn/start", "turn/start"])
    }

    func testImmediateSendJoinsHandshakeExactlyOnce() throws {
        runner.prepare(selection: codex, panel: "panelA", hands: true)
        let reply = ask("first", codex)
        XCTAssertEqual(reply.text, "\(try XCTUnwrap(reply.pid))|panelA|1|first")
        XCTAssertEqual(records("rpc"), ["initialize", "initialized", "thread/start", "turn/start"])
        XCTAssertEqual(records("requests"), ["first"])
        XCTAssertEqual(records("boots").count, 1)
    }

    func testPreparedThreadNeverOverridesRestoredSession() throws {
        runner.prepare(selection: codex, panel: "panelA", hands: true)
        let pid = try waitForThread()
        let reply = ask("resume", codex, session: "saved")
        XCTAssertNotEqual(reply.pid, pid)
        XCTAssertEqual(reply.session, "saved")
        XCTAssertNil(reply.error)
        assertStopped(pid)
        XCTAssertEqual(records("rpc").suffix(2), ["thread/resume", "turn/start"])
    }

    func testDiscardPreparedThreadAcrossPermissionChange() throws {
        runner.prepare(selection: codex, panel: "panelA", hands: true)
        let pid = try waitForThread()
        let reply = ask("read", codex, hands: false)
        XCTAssertNotEqual(try XCTUnwrap(reply.pid), pid)
        XCTAssertNil(reply.error)
        assertStopped(pid)
        XCTAssertEqual(records("requests"), ["read"])
    }

    func testInvalidPreparedSandboxDoesNotReceiveUserInput() {
        runner.prepare(selection: codex, panel: "mismatch", hands: true)
        let reply = ask("private", codex, panel: "mismatch")
        XCTAssertNotNil(reply.error)
        XCTAssertNil(reply.session)
        XCTAssertEqual(records("rpc"), ["initialize", "initialized", "thread/start"])
        XCTAssertTrue(records("requests").isEmpty)
    }

    func testIdlePreparationExpiresAndNextSendStartsNormally() throws {
        runner.prepare(selection: codex, panel: "panelA", hands: true, unusedTimeout: 1)
        let pid = try waitForThread()
        assertStopped(pid)
        XCTAssertTrue(records("requests").isEmpty)
        let reply = ask("first", codex)
        XCTAssertNotEqual(try XCTUnwrap(reply.pid), pid)
        XCTAssertNil(reply.error)
        XCTAssertEqual(records("requests"), ["first"])
    }

    func testExpiryCannotStopUsedConnection() throws {
        runner.prepare(selection: codex, panel: "panelA", hands: true, unusedTimeout: 0.1)
        let reply = ask("first", codex)
        let pid = try XCTUnwrap(reply.pid)
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        XCTAssertEqual(ask("second", codex, session: reply.session).pid, pid)
    }

    func testIdleClaudeProcessExpiresWithoutAPrompt() throws {
        runner.prepare(selection: .fallback, panel: "panelA", hands: true, unusedTimeout: 1)
        let pid = try idleProcess(.fallback)
        RunLoop.current.run(until: Date().addingTimeInterval(1.1))
        assertStopped(pid)
        XCTAssertTrue(records("requests").isEmpty)
    }

    func testStopUnusedThread() throws {
        runner.prepare(selection: codex, panel: "panelA", hands: true)
        let pid = try waitForThread()
        runner.stop()
        assertStopped(pid)
        XCTAssertEqual(records("boots").count, 1)
        XCTAssertFalse(runner.isRunning)
        XCTAssertTrue(records("requests").isEmpty)
    }

    func testFailedPreparationDoesNotPoisonNextRequest() throws {
        runner.prepare(selection: codex, panel: "exitOnce", hands: false)
        let pid = try waitForThread()
        assertStopped(pid)
        let reply = ask("read", codex, panel: "exitOnce", hands: false)
        XCTAssertNotEqual(try XCTUnwrap(reply.pid), pid)
        XCTAssertNil(reply.error)
        XCTAssertEqual(records("requests"), ["read"])
    }

    func testTwoTurnsUseOneProcessPerProviderAndStopClosesIt() throws {
        for choice in [Selection.fallback, codex] {
            let first = ask("안녕\none", choice, images: [directory.appendingPathComponent("first.png")])
            let pid = try XCTUnwrap(first.pid, first.error ?? "")
            let session = try XCTUnwrap(first.session)
            XCTAssertEqual(first.text, "\(pid)|panelA|1|안녕\none")
            XCTAssertEqual(kill(pid, 0), 0)
            let second = ask("-again 😀", choice, session: session)
            XCTAssertEqual(second.session, session)
            XCTAssertEqual(second.text, "\(pid)|panelA|2|-again 😀")
            XCTAssertNil(second.error)
            runner.stop()
            assertStopped(pid)
            let reopened = ask("resume", choice, session: session)
            XCTAssertEqual(reopened.session, session)
            XCTAssertNotEqual(reopened.pid, pid)
            XCTAssertTrue(reopened.text.hasSuffix("|1|resume"))
            runner.stop()
        }
    }

    func testSwitchPanelPermissionsModelAndEffort() throws {
        let first = ask("hello", codex)
        let a = try XCTUnwrap(first.pid)
        let b = try XCTUnwrap(ask("other", codex, panel: "panelB").pid)
        XCTAssertNotEqual(a, b)
        assertStopped(a)
        let read = ask("read", codex, panel: "panelB", hands: false)
        let c = try XCTUnwrap(read.pid)
        XCTAssertNotEqual(b, c)
        assertStopped(b)
        var selected = codex
        selected.effort = "low"
        let d = try XCTUnwrap(ask("low", selected, session: read.session, panel: "panelB", hands: false).pid)
        assertStopped(c)
        selected.model.model = "gpt-6-luna"
        let e = try XCTUnwrap(ask("model", selected, session: read.session, panel: "panelB", hands: false).pid)
        assertStopped(d)
        _ = ask("change", .fallback)
        assertStopped(e)
    }

    func testPanelKeepsSessionsAcrossProviderSwitchAndStopsOnPermissionChange() throws {
        let settings = Settings.shared
        let original = settings.selection, hands = settings.hands
        defer { settings.selection = original; settings.hands = hands }
        let chat = ChatModel(runner: runner)
        chat.panelID = "panelA"
        chat.sendScreen = false
        func send(_ text: String) throws -> pid_t {
            chat.send(text)
            let deadline = Date().addingTimeInterval(6)
            while chat.running && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            let message = try XCTUnwrap(chat.messages.last)
            XCTAssertFalse(chat.running)
            XCTAssertEqual(message.kind, .agent)
            XCTAssertTrue(message.body.hasSuffix("|\(text)"))
            return try XCTUnwrap(message.body.split(separator: "|").first.flatMap { pid_t($0) })
        }
        chat.selection = .fallback
        let first = try send("one")
        XCTAssertEqual(try send("two"), first)
        chat.selection = codex
        assertStopped(first)
        let second = try send("three")
        XCTAssertEqual(try send("four"), second)
        chat.hands.toggle()
        assertStopped(second)
        let third = try send("resume")
        chat.selection = .fallback
        assertStopped(third)
        let fourth = try send("resume")
        chat.stop()
        assertStopped(fourth)
    }

    func testIdleExitResumesOnNextMessage() throws {
        for choice in [Selection.fallback, codex] {
            let first = ask("bye", choice)
            let pid = try XCTUnwrap(first.pid)
            assertStopped(pid)
            let next = ask("resume", choice, session: first.session)
            XCTAssertNil(next.error)
            XCTAssertNotEqual(next.pid, pid)
            XCTAssertTrue(next.text.hasSuffix("|1|resume"))
        }
    }

    func testFailureNeverReplaysAndNextRequestResumes() throws {
        for choice in [Selection.fallback, codex] {
            let first = ask("start", choice)
            let failed = ask("exit", choice, session: first.session)
            XCTAssertNotNil(failed.error)
            XCTAssertEqual(failed.text, "")
            let next = ask("resume", choice, session: first.session)
            XCTAssertNotEqual(next.pid, first.pid)
            XCTAssertTrue(next.text.hasSuffix("|1|resume"))
            XCTAssertEqual(ask("fail", choice, session: first.session).error, "expected failure")
        }
        let log = try String(contentsOf: directory.appendingPathComponent("requests"), encoding: .utf8)
        XCTAssertEqual(log.split(separator: "\n").filter { $0 == "exit" }.count, 2)
    }

    func testStopDuringTurnAndLateMessagesDoNotFinishNextTurn() throws {
        for choice in [Selection.fallback, codex] {
            let first = ask("start", choice)
            let pid = try XCTUnwrap(first.pid)
            let received = expectation(description: "partial answer")
            var finished = 0
            runner.run(prompt: "pause", selection: choice, session: first.session, panel: "panelA", hands: true) {
                switch $0 {
                case .text: received.fulfill()
                case .failed: XCTFail("cancel should not be an error")
                case .finished: finished += 1
                default: break
                }
            }
            wait(for: [received], timeout: 5)
            XCTAssertTrue(runner.isRunning)
            runner.stop()
            let next = ask("resume", choice, session: first.session)
            XCTAssertTrue(next.text.hasSuffix("|1|resume"))
            assertStopped(pid)
            XCTAssertEqual(finished, 1)
        }
    }

    func testStopBeforeCaptureWillNotLaunchAPendingRequest() {
        let chat = ChatModel(runner: runner)
        chat.send("cancel")
        chat.stop()
        XCTAssertFalse(chat.running)
        XCTAssertEqual(chat.messages.map(\.kind), [.user])
        let drained = expectation(description: "drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
        XCTAssertFalse(runner.isRunning)
    }

    func testLargeInputAndDiagnosticStreamDoNotBlockEachOther() {
        let large = String(repeating: "부산", count: 48000)
        let answer = ask(large, .fallback)
        XCTAssertNil(answer.error)
        XCTAssertTrue(answer.text.hasSuffix(large))
    }

    func testClicksExpandsOnlyPlainLabelsIntoExistingBatch() throws {
        XCTAssertEqual(try HandRequest.expandClicks(["clicks", "Start here", "7", "7", "실행"]),
                       ["click \"@Start here\"", "click \"@7\"", "click \"@7\"", "click \"@실행\""])
        XCTAssertEqual(try HandRequest.expandClicks(["do", "click @OK"]), ["do", "click @OK"])
        XCTAssertThrowsError(try HandRequest.expandClicks(["clicks"]))
        for bad in ["", "@7", "--as", " ", " X", "7; key a", "a\nb", "a\"b", "a\\b"] {
            XCTAssertThrowsError(try HandRequest.expandClicks(["clicks", "OK", bad]))
        }
    }

    private static let agent = #"""
    #!/usr/bin/python3
    import json, os, sys, time
    from pathlib import Path
    def emit(**data):
        print(json.dumps(data, ensure_ascii=False), flush=True)
    panel = os.environ["GLUE_PANEL"]
    assert os.environ["GLUE_AGENT"] == os.environ["GLUE_PANEL_READER"]
    pid = os.getpid()
    with open(Path(__file__).with_name("boots"),"a") as f: print(pid,file=f)
    args = sys.argv
    resume = args[args.index("--resume")+1] if "--resume" in args else None
    session = resume or "session-" + str(pid)
    n = 0
    sys.stderr.write("x" * 150000)
    for line in sys.stdin:
        d = json.loads(line)
        method = d.get("method")
        if method:
            with open(Path(__file__).with_name("rpc"), "a") as f: print(method, file=f)
        if method == "initialize":
            emit(id=d["id"], result={})
            continue
        if method == "initialized": continue
        if method in ("thread/start", "thread/resume"):
            p = d["params"]
            assert not set(p).intersection(("input", "text", "images", "prompt"))
            if panel == "exitOnce" and len(Path(__file__).with_name("boots").read_text().splitlines()) == 1:
                sys.exit(1)
            resume = p.get("threadId")
            session = resume or session
            hands = p["sandbox"] == "workspace-write"
            if panel == "mismatch": hands = not hands
            assert p["approvalPolicy"] == "never"
            emit(id=d["id"], result=dict(thread=dict(id=session), sandbox=dict(type="workspaceWrite" if hands else "readOnly",networkAccess=hands)))
            continue
        n += 1
        if method == "turn/start":
            p = d["params"]
            assert p["threadId"] == session
            prompt = p["input"][-1]["text"]
            assert len(p["input"]) == (2 if prompt == "안녕\none" else 1)
            if len(p["input"]) == 2: assert p["input"][0]["path"].endswith("/first.png")
            if prompt == "read": assert not hands
            if prompt == "low": assert p["effort"] == "low"
            if prompt == "model": assert p["model"] == "gpt-6-luna"
            turn = str(n)
            emit(id=d["id"], result=dict(turn=dict(id=turn)))
            emit(method="turn/completed", params=dict(threadId=session,turn=dict(id="old",status="completed")))
            emit(method="item/completed", params=dict(threadId="other",turnId=turn,item=dict(type="agentMessage",text="wrong")))
        else:
            assert d["type"] == "user" and d["message"]["role"] == "user"
            assert args[args.index("--input-format")+1] == "stream-json"
            prompt = d["message"]["content"]
            emit(type="system",subtype="init",session_id=session)
        with open(Path(__file__).with_name("requests"),"a") as f: print(prompt,file=f)
        if prompt == "exit": sys.exit(1)
        if prompt == "resume": assert resume
        text = f"{pid}|{panel}|{n}|{prompt}"
        bad = prompt == "fail"
        if method:
            emit(method="item/completed",params=dict(threadId=session,turnId=turn,item=dict(type="agentMessage",text=text)))
            if prompt == "pause": time.sleep(10)
            emit(method="turn/completed",params=dict(threadId=session,turn=dict(id=turn,status="failed" if bad else "completed",error=dict(message="expected failure"))))
        else:
            emit(type="stream_event",event=dict(delta=dict(type="text_delta",text=text)))
            if prompt == "pause": time.sleep(10)
            emit(type="result",session_id=session,is_error=bad,result="expected failure" if bad else text)
        if prompt == "bye": sys.exit(0)
    """#
}
