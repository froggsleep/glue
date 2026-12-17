import XCTest
import Darwin
@testable import GlueCore
@testable import glue

final class HandClientTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var endpoint: URL { directory.appendingPathComponent("hand.port") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func runCLI(_ args: [String], status: Int32, serve: (() throws -> Void)? = nil) throws -> (String, String) {
        let process = Process()
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("glue")
        process.executableURL = executable
        process.arguments = args
        process.environment = ["GLUE_TEST_HAND_PORT_FILE": endpoint.path, "HOME": directory.path,
                               "CFFIXED_USER_HOME": directory.path, "GLUE_AGENT": "test"]
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try serve?()
        let stdout = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, status, "\(args) \(stdout) \(stderr)")
        return (stdout, stderr)
    }

    private func json(_ output: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    }

    func testIsolatedCLI() throws {
        for (args, status, error) in [
            (["type", "8", "-h"], 2, "not running"), (["type", "--", "--help"], 2, "not running"),
            (["type", "--", "-h"], 2, "not running"), (["type", "hello", "--enter"], 2, "not running"),
            (["log", "--", "--json"], 1, "usage: glue log"), (["log", "--", "--help"], 1, "usage: glue log"),
            (["state", "--window=--json"], 2, "not running"), (["click"], 1, "usage: glue click"),
            (["doc", "save", "extra"], 1, "usage: glue doc"), (["wait", "60001"], 1, "60000"),
            (["do", "type 'unclosed"], 1, "usage: glue do"), (["attach", "--window", "X"], 1, "usage: glue attach"),
            (["version", "--as"], 1, "usage: glue version"), (["skill", "--reader", "r"], 1, "usage: glue skill"),
            (["help", "nonsense"], 1, "unknown help topic"), (["clik"], 1, "glue click?")
        ] {
            let (out, err) = try runCLI(args, status: Int32(status))
            XCTAssertEqual(out, "", args.description)
            XCTAssertTrue(err.contains(error), err)
        }
        for args in [["--as", "test", "click", "--bad", "--json"], ["click", "--window", "--json", "12"],
                     ["type", "8", "text", "--enter", "--json"], ["do", "type 8 AAA; key notakey", "--json"],
                     ["do", "key a; type 8 AAA --enter", "--json"]] {
            let (out, err) = try runCLI(args, status: 1)
            XCTAssertEqual(err, "")
            let reply = try json(out)
            XCTAssertEqual(reply["ok"] as? Bool, false)
            XCTAssertEqual(reply["code"] as? String, "invalid_request")
            XCTAssertEqual(reply["delivery"] as? String, "not_delivered")
            XCTAssertEqual(reply["retry"] as? String, "safe")
            if args.first == "do" { XCTAssertTrue((reply["error"] as? String)?.contains("step 2") == true) }
        }
        for args in [["help", "click"], ["click", "--help"], ["click", "-h"]] {
            let (out, err) = try runCLI(args, status: 0)
            XCTAssertEqual(out, try HandHelp.topic("click") + "\n")
            XCTAssertEqual(err, "")
        }
        for args in [["version"], ["--version"], ["-V"], ["version", "--as=--json"]] {
            let (out, err) = try runCLI(args, status: 0)
            XCTAssertEqual(out, "glue dev\n")
            XCTAssertEqual(err, "")
        }
    }

    func testAllHelpTopics() throws {
        let (overview, err) = try runCLI(["help"], status: 0)
        XCTAssertEqual(err, "")
        XCTAssertTrue(overview.hasPrefix("glue lets you"))
        XCTAssertEqual(Set(HandRequest.signatures.keys), Set(HandRequest.flagsByCommand.keys))
        for (command, flags) in HandRequest.flagsByCommand {
            XCTAssertTrue(overview.contains("  glue " + command + " "), command)
            let topic = try HandHelp.topic(command)
            XCTAssertTrue(topic.hasPrefix("usage: glue " + command))
            XCTAssertTrue(topic.contains("\n  glue " + command))
            for flag in flags { XCTAssertTrue(topic.contains("--" + flag), flag) }
            for line in topic.split(separator: "\n") where line.hasPrefix("  glue ") {
                let example = try XCTUnwrap(HandStep.parse([String(line)]).first)
                let request = try HandRequest.parse(Array(example.words.dropFirst()))
                XCTAssertEqual(request.command, command)
                try request.validate()
                if command == "do" { _ = try HandStep.plan(request.args, foreground: true) }
            }
        }
    }

    func testVersionGateAndReplyOnSocketPair() throws {
        let current = HandClient.current
        let newer = HandVersion(version: "0.4", build: "300", protocolVersion: 2)
        let oldRequest = Data(#"{"command":"click","panel":"","token":"t","args":["8"],"flags":{}}"#.utf8)
        let legacy = try JSONDecoder().decode(HandRequest.self, from: oldRequest)
        XCTAssertNil(HandSocket.protocolRefusal(client: legacy.client, server: current))
        let refusal = try XCTUnwrap(HandSocket.protocolRefusal(client: newer, server: current))
        XCTAssertEqual(refusal.code, "protocol_mismatch")
        XCTAssertEqual(refusal.delivery, .notDelivered)
        XCTAssertEqual(refusal.retry, .safe)
        for server in [nil, current, HandVersion(version: "0.3", build: "247"), newer] {
            var pair: [Int32] = [0, 0]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw HandError("socketpair failed") }
            defer { Darwin.close(pair[0]); Darwin.close(pair[1]) }
            var response = HandReply(text: "ok")
            response.server = server
            try HandSocket.write(response, to: pair[0])
            var warnings: [String] = []
            let received = try HandClient.readReply(pair[1]) { warnings.append($0) }
            XCTAssertEqual(received.ok, server != newer)
            if server == newer {
                XCTAssertEqual(received.code, "protocol_mismatch")
                XCTAssertEqual(received.delivery, .notDelivered)
            }
            if server == current || server == newer { XCTAssertTrue(warnings.isEmpty) }
            else {
                XCTAssertEqual(warnings.count, 1)
                let warning = try XCTUnwrap(warnings.first)
                XCTAssertTrue(warning.contains(server?.label ?? "older"))
                XCTAssertTrue(warning.contains(current.label) && warning.contains("quit and reopen glue"))
            }
        }
    }

    func testVersionExchange() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.ENOTSOCK) }
        defer { Darwin.close(listener) }
        HandSocket.configure(listener)
        guard HandSocket.address(port: 0, { Darwin.bind(listener, $0, $1) }) == 0, listen(listener, 1) == 0 else {
            if errno == EPERM || errno == EACCES { throw XCTSkip("sandbox blocked loopback listener") }
            throw HandError("could not start test listener")
        }
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        XCTAssertEqual(result, 0)
        try "\(UInt16(bigEndian: address.sin_port)) test-token\n".write(to: endpoint, atomically: true, encoding: .utf8)

        let current = HandVersion(version: "dev", build: "")
        let previous = HandVersion(version: "0.3.0", build: "247")
        let other = HandVersion(version: "0.4", build: "300", protocolVersion: 2)
        for (server, action, warning) in [(nil, false, "older"), (nil, true, "older"),
                                          (current, true, ""), (previous, false, "0.3.0 (247)"),
                                          (HandVersion(version: "dev", build: "123"), true, "dev (123)"),
                                          (other, true, "")] as [(HandVersion?, Bool, String)] {
            let args = action ? ["type", "8", "-h", "--json"] : ["state", "--json"]
            let (out, err) = try runCLI(args, status: server == other ? 1 : 0) {
                var pollfd = Darwin.pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                guard poll(&pollfd, 1, 3000) == 1 else { throw HandError("CLI never connected") }
                let fd = accept(listener, nil, nil)
                guard fd >= 0 else { throw HandError("could not accept client") }
                defer { Darwin.close(fd) }
                let request = try JSONDecoder().decode(HandRequest.self, from: HandSocket.readLine(fd))
                XCTAssertEqual(request.token, "test-token")
                XCTAssertEqual(request.client, current)
                XCTAssertEqual(request.args, action ? ["8", "-h"] : [])
                var response = HandReply(text: action ? "typed" : #"{"complete":true}"#)
                if let server, let refusal = HandSocket.protocolRefusal(client: request.client, server: server) {
                    response = refusal
                }
                response.server = server
                try HandSocket.write(response, to: fd)
            }
            let reply = try json(out)
            if server == other {
                XCTAssertEqual(reply["code"] as? String, "protocol_mismatch")
                XCTAssertEqual(reply["delivery"] as? String, "not_delivered")
                XCTAssertEqual(reply["retry"] as? String, "safe")
            } else {
                XCTAssertEqual(reply[action ? "ok" : "complete"] as? Bool, true)
                XCTAssertNil(reply["server"])
            }
            if warning.isEmpty { XCTAssertEqual(err, "") }
            else {
                XCTAssertEqual(err.split(separator: "\n").count, 1)
                XCTAssertTrue(err.contains(warning) && err.contains("glue dev") && err.contains("quit and reopen glue"), err)
            }
        }
    }
}
