@testable import GlueCore
import XCTest
import AppKit
@testable import glue

final class HandReportTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var opened: [URL] = []

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func record(_ command: String, _ second: Int = 0, panel: String = "panel", failed: Bool = false) -> HandLogRecord {
        let request = HandRequest(panel: panel, command: command)
        let reply = failed ? HandReply(error: "failure", code: "stale_element").delivered(.notDelivered) : HandReply(text: "ok")
        let start = Date(timeIntervalSince1970: Double(second))
        return HandLogRecord(request: request, reply: reply, started: start, ended: start.addingTimeInterval(0.025))
    }

    private func write(_ record: HandLogRecord) throws {
        try HandLog.write(record, directory: folder)
    }

    private func output(_ args: String...) throws -> String {
        try HandReport.output(HandRequest.parse(["report"] + args), directory: folder) {
            opened.append($0)
            return true
        }
    }

    private func object(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    func testOnlyAllowlistedDataReachesAllThreeOutputs() throws {
        var r = record("CANARYcommand", failed: true)
        r.timestamp = "2001-01-01CANARYtime"
        r.actor = "CANARYactor"
        r.callerPID = 987654321
        r.targetPID = 987654322
        r.panelID = "CANARYpanel"
        r.windowTitle = "CANARYtitle"
        r.args = ["CANARYtyped", "https://CANARYurl", "/tmp/CANARYpath"]
        r.flags = ["CANARYflag": true]
        r.window = "CANARYwindow"
        r.app = "CANARYselector"
        r.delivery = "CANARYdelivery"
        r.retry = "CANARYretry"
        r.code = "CANARYcode"
        r.reply = "CANARYreply"
        r.replyOriginalLength = 987654323
        r.version = "0.3.1 (42) CANARYversion"
        r.engine = "CANARYengine"
        r.stepIndex = 987654324
        r.requestID = "CANARYrequest"
        r.host = "CANARYhost"
        r.machine = "CANARYmachine"
        r.wireID = "CANARYwire"
        r.evidence = "CANARYevidence"
        r.afterRequestID = "CANARYprevious"
        r.afterWireID = "CANARYpreviousWire"
        r.afterMS = 987654325
        var previous = r
        previous.appName = "CANARYotherApp"
        previous.bundleID = "CANARYotherBundle"
        previous.outcome = "CANARYoutcome"
        try write(previous)
        r.appName = "Example"
        r.bundleID = "org.example"
        try write(r)

        let markdown = try output()
        let json = try output("--json")
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(try output("--open"), markdown)
        XCTAssertEqual(opened.count, 1)
        let url = try XCTUnwrap(opened.first)
        for text in [markdown, json, try XCTUnwrap(url.absoluteString.removingPercentEncoding)] {
            XCTAssertFalse(text.contains("CANARY"))
            XCTAssertFalse(text.contains("98765432"))
            XCTAssertFalse(text.contains("2001-01-01"))
            XCTAssertTrue(text.contains("Example"))
            XCTAssertTrue(text.contains("org.example"))
            XCTAssertTrue(text.contains("before posting"))
        }
        let report = try object(json)
        XCTAssertNil(report["engine"])
        XCTAssertEqual(report["version"] as? String, "unknown")
        let step = try XCTUnwrap((report["steps"] as? [[String: Any]])?.last)
        XCTAssertEqual(step["argumentCount"] as? Int, 3)
        XCTAssertEqual(step["flags"] as? [String], ["app", "unknown", "window"])
        for field in ["command", "code", "retry", "delivery"] {
            XCTAssertEqual(step[field] as? String, "unknown")
        }
    }

    func testLatestFailureAndEarlierStepsInLogOrderAcrossDaysAndChunks() throws {
        try write(record("set", failed: true))
        try write(record("state", 86400))
        try write(record("find", 86401, panel: "other", failed: true))
        var click = record("click", 86402)
        click.flags = ["double": true, "right": false, "enter": true, "unexpected": true]
        click.args = ["1"]
        try write(click)
        var failure = record("type", 86403, failed: true)
        failure.version = "0.3.1 (42)"
        failure.engine = "rust"
        try write(failure)
        var later = record("js", 86404)
        later.args = [String(repeating: "x", count: 140000)]
        try write(later)
        for command in HandRequest.localCommands { try write(record(command, 86405, failed: true)) }

        let report = try XCTUnwrap(HandReport.latest(count: 2, directory: folder))
        XCTAssertEqual(report.steps.map(\.command), ["state", "click", "type", "js"])
        XCTAssertEqual(report.steps.map(\.relativeMS), [-3000, -1000, 0, 1000])
        XCTAssertEqual(report.steps[1].flags, ["double", "unknown"])
        XCTAssertEqual(report.steps.last?.durationMS, 25)
        XCTAssertTrue(report.markdown.contains("glue 0.3.1 (42)"))
        XCTAssertTrue(report.markdown.contains("rust"))
        XCTAssertTrue(report.markdown.contains("error | stale_element | not_delivered | safe | 25"))
        XCTAssertEqual(try HandReport.latest(count: 0, directory: folder)?.steps.count, 2)
        XCTAssertEqual(try HandReport.latest(count: 3, directory: folder)?.steps.first?.command, "set")
    }

    func testTargetlessFailureNeverBorrowsAnotherTargetOrGroupsEmptyPanels() throws {
        var older = record("state", panel: "", failed: true)
        older.appName = "Other"
        try write(older)
        try write(record("attach", panel: "", failed: true))
        let report = try XCTUnwrap(HandReport.latest(count: 10, directory: folder))
        XCTAssertEqual(report.appName, "unknown")
        XCTAssertEqual(report.bundleID, "unknown")
        XCTAssertEqual(report.steps.map(\.command), ["attach"])
        XCTAssertNil(report.engine)
    }

    func testRefusalsRemainInPanelHistoryButCannotHideAnActionFailure() throws {
        var typo = record("invalid", failed: true)
        typo.code = "invalid_request"
        var malformed = record("click", failed: true)
        malformed.code = "invalid_request"
        var host = record("windows", failed: true)
        host.code = "unsupported_command"
        host.appName = "Attached"
        var version = record("state", failed: true)
        version.code = "unsupported_protocol"
        let refusals = [typo, malformed, host, version]
        for refusal in refusals { try write(refusal) }
        XCTAssertEqual(try output("--open"), "The log contains no failed actions.")
        XCTAssertTrue(opened.isEmpty)

        var action = record("press", failed: true)
        action.appName = "Example"
        action.code = "invalid_request"
        try write(action)
        for refusal in refusals { try write(refusal) }
        typo.appName = "Attached"
        try write(typo)
        let report = try XCTUnwrap(HandReport.latest(count: 10, directory: folder))
        XCTAssertEqual(report.appName, "Example")
        XCTAssertEqual(report.steps.map(\.command), ["unknown", "click", "windows", "state", "press"])
        XCTAssertEqual(report.steps.map(\.code), (refusals + [action]).map(\.code))
    }

    func testWindowDiscoveryFailuresNeedNoTarget() throws {
        for (command, code) in [("attach", "no_window"), ("windows", "permission_required")] {
            var failure = record(command, panel: "", failed: true)
            failure.code = code
            try write(failure)
            XCTAssertEqual(try HandReport.latest(count: 0, directory: folder)?.steps.last?.command, command)
        }
    }

    func testNoFailureDoesNotOpenOrProduceAnEmptyReport() throws {
        XCTAssertEqual(try output("--open"), "The log contains no failed actions.")
        try write(record("state"))
        try write(record("report", failed: true))
        let json = try object(output("--open", "--json"))
        XCTAssertEqual(json["message"] as? String, "The log contains no failed actions.")
        XCTAssertNil(json["steps"])
        XCTAssertTrue(opened.isEmpty)
    }

    func testMarkdownAndFormUseTheSameEscapedAppAndMatchingFieldID() throws {
        var failure = record("type", failed: true)
        failure.appName = "C++ [a](b) *c* | `d`\n<#> & e"
        try write(failure)
        let markdown = try output("--open")
        XCTAssertTrue(markdown.contains(##"C\+\+ \[a\]\(b\) \*c\* \| \`d\` \<\#\> \& e"##), markdown)
        let url = try XCTUnwrap(opened.first)
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "github.com")
        XCTAssertEqual(url.path, "/froggsleep/glue/issues/new")
        XCTAssertFalse(url.absoluteString.contains("+"))
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.map(\.name), ["template", "report"])
        XCTAssertEqual(items.first?.value, "bug_report.yml")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let form = try String(contentsOf: root.appendingPathComponent(".github/ISSUE_TEMPLATE/bug_report.yml"), encoding: .utf8)
        XCTAssertTrue(form.contains("    id: \(items[1].name)\n"))
        XCTAssertTrue(markdown.hasSuffix(try XCTUnwrap(items[1].value)))
    }

    func testOnlyOldestStepsDropToFitURL() throws {
        for i in 0..<100 { try write(record(i == 0 ? "find" : "state", i)) }
        try write(record("click", 100, failed: true))
        let normal = try object(output("--json"))
        XCTAssertEqual((normal["steps"] as? [Any])?.count, 11)
        let full = try object(output("100", "--json"))
        XCTAssertEqual((full["steps"] as? [Any])?.count, 101)
        let trimmed = try object(output("--open", "100", "--json"))
        let steps = try XCTUnwrap(trimmed["steps"] as? [[String: Any]])
        XCTAssertEqual(steps.last?["command"] as? String, "click")
        XCTAssertEqual(steps.first?["command"] as? String, "state")
        XCTAssertEqual(trimmed["omittedSteps"] as? Int, 101 - steps.count)
        let url = try XCTUnwrap(opened.first)
        XCTAssertLessThanOrEqual(url.absoluteString.utf8.count, 8000)
        let text = try XCTUnwrap(url.absoluteString.removingPercentEncoding)
        XCTAssertTrue(text.contains("steps to fit"))
        XCTAssertTrue(text.contains("click"))
        XCTAssertFalse(text.contains("find"))
    }

    func testArgumentsAndIdentifierBoundaries() throws {
        for args in [[], ["0"], ["100", "--json", "--open"], ["--open", "4"]] {
            try HandRequest.parse(["report"] + args).validate()
        }
        for args in [["-1"], ["101"], ["NaN"], ["1", "2"], ["--full"], ["--window", "x"], ["--reader", "x"]] {
            XCTAssertThrowsError(try HandRequest.parse(["report"] + args).validate())
        }
        XCTAssertThrowsError(try HandRequest.parse(["log", "--open"]))
        XCTAssertThrowsError(try HandStep.parse(["report"])[0].request())
        XCTAssertTrue(Hands.panelCommands.contains("glue report"))
        for code in ["", "UPPER", "a-b", "a.b", "code\n", "4bad", "a b", "é", String(repeating: "a", count: 65)] {
            var failure = record("click", failed: true)
            failure.code = code
            XCTAssertEqual(HandReport.Step(failure, relativeMS: 0).code, "unknown")
        }
    }

    func testPanelSelectorsAndCompatibilityCodes() throws {
        try Attachments.checkTitle("What’s New in Notes", requested: "WHAT'S new")
        XCTAssertThrowsError(try Attachments.checkTitle("Inbox", requested: "Budget")) {
            XCTAssertEqual(Hands.failureCode($0), "panel_window_mismatch")
            for word in ["Inbox", "Budget", "GLUE_PANEL", "--window"] { XCTAssertTrue($0.localizedDescription.contains(word)) }
        }
        for name in ["log", "skill", "version"] {
            for flag in ["--reader", "--window"] {
                XCTAssertThrowsError(try HandRequest.parse([name, flag, "test"]).validate())
            }
        }
        for code in ["panel_window_mismatch", "protocol_mismatch"] {
            var failure = record("click", failed: true)
            failure.code = code
            XCTAssertEqual(HandReport.Step(failure, relativeMS: 0).code, code)
        }
    }

    func testAllDiagnosticStringsAreUntrustedEvenOnSuccess() throws {
        var fields = [String: Any]()
        for field in Mirror(reflecting: HandDiagnostics()).children {
            let name = try XCTUnwrap(field.label)
            if type(of: field.value) == String?.self { fields[name] = "CANARY/\(name)" }
            if type(of: field.value) == [String]?.self { fields[name] = ["CANARY/\(name)"] }
        }
        let input = "CANARYreason"
        fields["reason"] = HandError("The app declined \(input)").reason
        XCTAssertNotNil(fields["origin"])
        XCTAssertNotNil(fields["routes"])
        for failed in [true, false] {
            for command in ["type", "key", "menu", "scroll"] {
                var r = record(command, panel: "CANARYpanel", failed: failed)
                r.appName = "CANARY/name"
                r.bundleID = "CANARY/bundle"
                r.args = ["CANARYinput", "CANARYvalue"]
                r.flags = ["CANARYflag": true]
                r.actor = "CANARYagent"
                r.app = "CANARYselector"
                r.window = "CANARYwindow"
                r.windowTitle = "CANARYtitle"
                r.reply = "CANARYreply"
                r.version = "CANARYversion"
                r.code = "canary_code"
                r.retry = "CANARYretry"
                r.delivery = "CANARYdelivery"
                r.engine = "CANARYengine"
                r.requestID = "CANARYrequest"
                r.machine = "CANARYmachine"
                r.host = "CANARYhost"
                r.wireID = "CANARYwire"
                r.evidence = "CANARYevidence"
                r.afterWireID = "CANARYwire"
                r.afterRequestID = "CANARYrequest"
                r.diagnostics = try JSONDecoder().decode(HandDiagnostics.self, from: JSONSerialization.data(withJSONObject: fields))
                if command == "type" { r.diagnostics?.length = "1-10" }
                try write(r)
                let markdown = try failed ? output("--open") : output("--last", "--open")
                let json = try failed ? output("--json") : output("--last", "--json")
                let url = try XCTUnwrap(opened.last?.absoluteString.removingPercentEncoding)
                for text in [markdown, json, url] {
                    XCTAssertFalse(text.lowercased().contains("canary"), text)
                    XCTAssertTrue(text.contains("custom"))
                }
            }
        }
    }

    func testLastIgnoresReadsAndCountsRetriesBeyondVisibleRows() throws {
        try write(record("press", failed: true))
        for n in 1...6 { try write(record("click", n)) }
        try write(record("type", 7))
        for name in ["state", "find", "text", "actions", "screenshot", "wait", "windows", "human", "do"] {
            try write(record(name, 8))
        }
        var doc = record("doc", 9)
        doc.args = ["objects"]
        try write(doc)
        let old = try XCTUnwrap(HandReport.latest(count: 0, directory: folder, now: Date(timeIntervalSince1970: 7200)))
        XCTAssertEqual(old.age, "2 h ago")
        XCTAssertEqual(old.laterActions, 7)
        XCTAssertEqual(old.laterSucceeded, 7)
        XCTAssertEqual(old.steps.map(\.relativeMS), [0, 1000, 2000, 3000])
        XCTAssertTrue(old.markdown.contains("This panel ran 7 more actions. 7 succeeded."))
        let last = try XCTUnwrap(HandReport.latest(count: 0, last: true, directory: folder))
        XCTAssertEqual(last.steps.filter(\.chosen).map(\.command), ["type"])
        XCTAssertEqual(last.laterActions, 0)
        XCTAssertTrue(last.markdown.contains("▶ type"))
    }

    func testSuccessfulActionHintAndOldRecord() throws {
        var r = record("click")
        r.diagnostics = nil
        try write(r)
        XCTAssertTrue(try output().contains("--last"))
        let json = try object(output("--last", "--json"))
        XCTAssertEqual((json["environment"] as? [String: Any])?.count, 0)
        XCTAssertFalse(try output("--last").contains("macOS"))
    }

    func testOriginAndReasonSurviveWrappingAndLogging() throws {
        let user = "CANARY"
        let line = #line + 1
        let inner = HandError("element \(user) is not a field", code: "not_a_field")
        XCTAssertEqual(inner.origin, "HandReportTests.swift:\(line)")
        XCTAssertEqual(inner.message, "element CANARY is not a field")
        XCTAssertEqual(inner.reason, "element … is not a field")
        XCTAssertNil(HandError(user).reason)
        let outer = HandError("step failed: " + inner.message, code: inner.code, wrapping: inner)
        let reply = HandReply(error: outer.message, code: outer.code, cause: outer)
        var r = HandLogRecord(request: HandRequest(command: "set"), reply: reply, started: Date())
        XCTAssertEqual(r.diagnostics?.origin, inner.origin)
        try write(r)
        XCTAssertTrue(try output().contains("element … is not a field"))
        XCTAssertFalse(try output("--json").contains(user))
        for site in ["/tmp/Hands.swift:23", "subdir/input.rs:1", "Hands.swift:-1", "a.rs:0", "a.rs:1\n"] {
            r.diagnostics?.origin = site
            XCTAssertNil(HandReport.Step(r, relativeMS: 0).origin)
        }
    }

    func testSecureAndUnknownDestinationsHaveNoTextShape() throws {
        let request = HandRequest(command: "type", args: ["a한日🙂\n"])
        var d = HandDiagnostics()
        d.arguments(request, publicText: false)
        XCTAssertNil(d.length)
        XCTAssertNil(d.scripts)
        XCTAssertNil(d.newline)
        d.arguments(request, publicText: true)
        XCTAssertEqual(d.length, "1-10")
        XCTAssertEqual(d.scripts, ["ASCII", "CJK", "Hangul", "emoji"])
        XCTAssertEqual(d.newline, true)
        var r = record("type")
        d.subrole = "AXSecureTextField"
        r.diagnostics = d
        let step = HandReport.Step(r, relativeMS: nil)
        XCTAssertNil(step.length)
        XCTAssertNil(step.scripts)
        XCTAssertNil(step.newline)
        XCTAssertNil(HandDiagnostics.safeKey("a"))
        XCTAssertNil(HandDiagnostics.safeKey("cmd+CANARY"))
        XCTAssertEqual(HandDiagnostics.safeKey("cmd+shift+a"), "cmd+shift+a")
        XCTAssertEqual(HandDiagnostics.safeKey("return"), "return")
    }

    private final class NamedAttachment: HandAttachment, HandConversation {
        let id = UUID()
        let target: TargetWindow?
        var handConversation: any HandConversation { self }
        let hands = true
        var acting = false
        let handActorName = "test"
        init(_ app: NSRunningApplication) {
            target = TargetWindow(element: AXUIElementCreateApplication(app.processIdentifier), app: app)
        }
        func noteAction(_ text: String) {}
    }

    @MainActor func testShortSecretLeavesAppNameBundleAndPanelIntact() throws {
        HandLog.flush()
        let original = HandLog.directory
        HandLog.directory = folder
        defer { HandLog.flush(); HandLog.directory = original }
        let app = NSRunningApplication.current
        let attachment = NamedAttachment(app)
        let name = try XCTUnwrap(attachment.target?.appName)
        // A letter from the app name, and a hex letter when it has one, so the panel's UUID can hold it too.
        let letter = try XCTUnwrap(name.first { "abcdef".contains($0) } ?? name.first)
        let request = HandRequest(command: "type", args: ["4", String(letter)])
        let audit = HandAudit(request)
        audit.target(attachment)
        audit.engine = .swift
        audit.privacy(request, secure: true)
        audit.finish(HandReply(error: "typed \(letter)", code: "stale_element"))
        HandLog.flush()
        let records = try String(contentsOf: folder.appendingPathComponent(
            try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder.path).first)), encoding: .utf8)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(records.utf8)) as? [String: Any])
        XCTAssertEqual(json["appName"] as? String, name)
        XCTAssertEqual(json["bundleID"] as? String, app.bundleIdentifier)
        XCTAssertEqual(json["panelID"] as? String, attachment.id.uuidString)
        XCTAssertEqual(json["args"] as? [String], ["4", "[secret: 1 chars]"])
        XCTAssertEqual(json["reply"] as? String, "typed [secret: 1 chars]")
    }

    @MainActor func testBatchStepsKeepSeparateObservationsAndSecrets() throws {
        HandLog.flush()
        let original = HandLog.directory
        HandLog.directory = folder
        defer { HandLog.flush(); HandLog.directory = original }
        let audit = HandAudit(HandRequest(panel: "here", command: "do", args: ["set 3 CANARY; type 4 PASSWORD"]))
        audit.engine = .swift
        let field = AXUIElementCreateApplication(101)
        var state = HandState(entries: [])
        state.sourceNodes = [
            .init(element: AXUIElementCreateApplication(102), attributes: .init(values: ["AXRole": "AXWebArea"]), depth: 0),
            .init(element: field, attributes: .init(values: ["AXRole": "AXTextField", "AXTitle": "CANARY", "AXValue": "CANARY"]), depth: 1)
        ]
        let first = HandRequest(command: "set", args: ["3", "CANARY"])
        audit.before = state
        audit.control = field
        audit.privacy(first, secure: false)
        audit.finish(HandReply(text: "CANARY"), step: first, index: 1)
        audit.beginStep()
        let second = HandRequest(command: "type", args: ["4", "PASSWORD"])
        audit.details.role = "AXSecureTextField"
        audit.privacy(second, secure: true)
        let cause = HandError("Secure field \(second.args[0])", code: "secure_field")
        audit.finish(HandReply(error: "CANARY", code: cause.code, cause: cause), step: second, index: 2)
        audit.finish(HandReply(error: "batch CANARY", code: cause.code, cause: cause))
        HandLog.flush()
        let report = try XCTUnwrap(HandReport.latest(count: 2, directory: folder))
        XCTAssertEqual(report.steps.map(\.role), ["AXTextField", "AXSecureTextField"])
        XCTAssertEqual(report.steps.filter(\.chosen).map(\.command), ["type"])
        XCTAssertEqual(report.steps.first?.web, true)
        XCTAssertEqual(report.steps.map(\.length), ["1-10", nil])
        XCTAssertEqual(report.steps.map(\.origin), [nil, cause.origin])
        XCTAssertFalse(try output("--json").contains("CANARY"))
        XCTAssertFalse(try output().contains("PASSWORD"))
    }

    func testTrimmingPreservesSelectedDetailAndRecordedEnvironment() throws {
        for n in 0..<100 { try write(record("state", n)) }
        var r = record("set", 100, failed: true)
        var d = HandDiagnostics()
        d.appVersion = "11.2"
        d.appBuild = "999"
        d.macOS = "14.3"
        d.osBuild = "23D56"
        d.model = "Mac14,3"
        d.role = "AXTextField"
        d.routes = ["axFocus", "axValue", "CANARY"]
        d.origin = "input.rs:787"
        r.diagnostics = d
        try write(r)
        try write(record("click", 101))
        _ = try output("100", "--open")
        let url = try XCTUnwrap(opened.first)
        let text = try XCTUnwrap(url.absoluteString.removingPercentEncoding)
        XCTAssertLessThanOrEqual(url.absoluteString.utf8.count, 8000)
        for value in ["11.2", "999", "14.3", "23D56", "Mac14,3", "AXTextField", "axFocus → axValue",
                      "input.rs:787", "▶ set", "Paste the full", "click"] {
            XCTAssertTrue(text.contains(value), value)
        }
        XCTAssertFalse(text.contains("CANARY"))
    }

    @MainActor func testWindowFixtureThroughAvailableEngines() async throws {
        guard AXIsProcessTrusted() else { throw XCTSkip("No Accessibility access to run the window fixture") }
        guard let pid = ProcessInfo.processInfo.environment["GLUE_STATE_FIXTURE_PID"].flatMap(Int32.init) else {
            throw XCTSkip("Requires the standalone WindowStateFixture")
        }
        let windows = try XCTUnwrap(TargetWindow.attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement])
        let window = try XCTUnwrap(windows.first { TargetWindow.attribute($0, kAXTitleAttribute) as? String == "glue state reuse fixture" })
        let number = try XCTUnwrap(BackgroundKeyRelay.exactNumber(window))
        HandLog.flush()
        let original = HandLog.directory
        HandLog.directory = folder
        defer { HandLog.flush(); HandLog.directory = original }
        for engine: GlueEngine in GlueEngine.rustAvailable ? [.swift, .rust] : [.swift] {
            let session = GlueSession(captureDirectory: folder, panelEngine: engine)
            try await session.attach(processID: pid, windowID: number)
            session.actionsEnabled = true
            let state = await session.perform(["state"])
            let line = try XCTUnwrap(state.text?.split(separator: "\n").first { $0.contains("Fixture amount") })
            let id = try XCTUnwrap(line.split(separator: "[").last?.split(separator: "]").first)
            let result = await session.perform(["set", String(id), "CANARY\(engine.rawValue)"])
            XCTAssertTrue(result.ok, result.error ?? "")
            HandLog.flush()
            let json = try output("--last", "--json")
            XCTAssertEqual(try object(json)["engine"] as? String, engine.rawValue)
            for text in [json, try output("--last", "--open"), try XCTUnwrap(opened.last?.absoluteString.removingPercentEncoding)] {
                for value in ["CANARY", "Fixture amount", "glue state reuse fixture"] { XCTAssertFalse(text.contains(value)) }
            }
            await session.detach()
        }
    }

    func testReviewEveryStringFieldBeforePublishingIt() throws {
        // A new output field needs both a validator and a canary above.
        func strings(_ value: Any) -> Set<String> {
            Set(Mirror(reflecting: value).children.compactMap { child in
                let t = type(of: child.value)
                return t == String.self || t == String?.self || t == [String].self || t == [String]?.self ? child.label : nil
            })
        }
        try write(record("click", failed: true))
        let report = try XCTUnwrap(HandReport.latest(count: 0, directory: folder))
        XCTAssertEqual(strings(report), ["version", "engine", "appName", "bundleID", "age", "notice"])
        XCTAssertEqual(strings(report.environment), ["macOS", "osBuild", "chip", "model", "architecture", "language",
                                                    "appVersion", "appBuild", "appArchitecture", "toolkits", "windowRole", "windowSubrole"])
        XCTAssertEqual(strings(try XCTUnwrap(report.steps.first)), ["command", "flags", "outcome", "code", "delivery",
            "retry", "agent", "origin", "reason", "changedProperty", "propertyStatus", "role", "subrole", "ancestors", "actions", "routes", "verification",
            "length", "scripts", "key", "direction"])
    }

    #if GLUE_RUST
    @MainActor func testRustPanelReceiptsReachTheReportIndividually() throws {
        HandLog.flush()
        let original = HandLog.directory
        HandLog.directory = folder
        defer { HandLog.flush(); HandLog.directory = original }
        var request = HandRequest(panel: "rust-panel", command: "do", args: ["type 1 CANARY; press 2 AXPress"])
        let audit = HandAudit(request)
        audit.engine = .rust
        request.audit = audit
        RustPanel.logSteps([
            ["ok": true, "delivery": "delivered_unverified", "started": 17, "duration": 0.1, "publicText": true,
             "diagnostics": ["role": "AXTextField", "routes": ["axText"]]],
            ["ok": false, "delivery": "not_delivered", "started": 18, "duration": 0.25, "origin": "input.rs:787",
             "code": "disabled", "diagnostics": ["role": "AXButton", "actions": ["AXPress", "CANARY"],
                                                 "reason": "element is disabled", "axError": -25206]]
        ], request: request)
        audit.finish(HandReply(error: "CANARY", code: "disabled"))
        HandLog.flush()
        let report = try XCTUnwrap(HandReport.latest(count: 2, directory: folder))
        XCTAssertEqual(report.steps.map(\.role), ["AXTextField", "AXButton"])
        XCTAssertEqual(report.steps.map(\.durationMS), [100, 250])
        XCTAssertEqual(report.steps.map(\.relativeMS), [-1000, 0])
        XCTAssertEqual(report.steps.map(\.length), ["1-10", nil])
        XCTAssertEqual(report.steps.map(\.retry), ["unsafe", "unsafe"])
        XCTAssertEqual(report.steps.last?.origin, "input.rs:787")
        XCTAssertEqual(report.steps.last?.reason, "element is disabled")
        XCTAssertEqual(report.steps.last?.axError, -25206)
        XCTAssertEqual(report.steps.last?.actions, ["AXPress"])
        XCTAssertFalse(try output("--last", "--json").contains("CANARY"))
    }
    #endif

    func testOnlyLiteralSegmentsReachTheReason() throws {
        let secret = "CANARY"
        let inner = HandError("inner \(secret)")
        let nested: HandMessage = "nested \(secret)"
        let formatted = String(format: "formatted %@", secret)
        let cases = [
            HandError("String \(secret) failed"),
            HandError("Error \(inner) failed"),
            HandError("Message \(nested) failed"),
            HandError("Formatting \(formatted) failed"),
            HandError("Nested \("sub-message \(secret)") failed")
        ]
        XCTAssertEqual(cases.map(\.reason), ["String … failed", "Error … failed", "Message … failed",
                                           "Formatting … failed", "Nested … failed"])
        for error in cases {
            XCTAssertTrue(error.message.contains(secret))
            XCTAssertFalse(try XCTUnwrap(error.reason).contains(secret))
        }
        XCTAssertEqual(HandError("plain").reason, "plain")
        XCTAssertEqual(HandReply(error: "direct \(secret)").reason, "direct …")
        XCTAssertNil(HandReply(error: "prefix " + secret).reason)
        XCTAssertEqual(DocumentEdit.Failure(message: "plain").reason, "plain")
        XCTAssertNil(HandError("prefix " + secret).reason)
        XCTAssertNil(HandError(formatted).reason)
        XCTAssertNil(HandError(inner.localizedDescription).reason)
        XCTAssertNil(DocumentEdit.Failure(message: "prefix " + secret).reason)
        XCTAssertEqual(BrowserScript.Failure(message: "Script \(inner)").reason, "Script …")
    }

    func testReasonEscapingAndStructuralLimits() throws {
        let secret = "CANARY"
        let cause = HandError("New failure | **bold** <tag> [link](url) \(secret)")
        let reply = HandReply(error: cause.message, cause: cause)
        var r = HandLogRecord(request: HandRequest(command: "click"), reply: reply, started: Date())
        try write(r)
        let markdown = try output("--open")
        for text in [markdown, try XCTUnwrap(opened.last?.absoluteString.removingPercentEncoding)] {
            XCTAssertTrue(text.contains(#"New failure \| \*\*bold\*\* \<tag\> \[link\]\(url\) …"#), text)
            XCTAssertFalse(text.contains(secret))
        }
        let json = try object(output("--json"))
        XCTAssertEqual((json["steps"] as? [[String: Any]])?.first?["reason"] as? String, cause.reason)
        for invalid in ["line\nbreak", "line\rbreak", "bad\tcharacter", "bad\u{202e}", "bad\u{2028}", String(repeating: "x", count: 401)] {
            r.diagnostics?.reason = invalid
            XCTAssertNil(HandReport.Step(r, relativeMS: 0).reason)
        }
    }

    func testCallSitesAndForegroundChange() throws {
        let line = #line + 1
        let error = Hands.foregroundChanged(linkURL: "CANARY")
        XCTAssertEqual(error.origin, "HandReportTests.swift:\(line)")
        XCTAssertEqual(Hands.failureCode(error), "foreground_changed")
        XCTAssertNil(error.reason)
        let optionLine = #line + 1
        let option = Hands.optionFailure(["CANARY"], wanted: "missing")
        XCTAssertEqual(option.origin, "HandReportTests.swift:\(optionLine)")
        XCTAssertNil(option.reason)
        let guardLine = #line + 1
        XCTAssertThrowsError(try Hands.withForegroundControl(allowed: false) {}) {
            XCTAssertEqual(($0 as? HandError)?.origin, "HandReportTests.swift:\(guardLine)")
        }
        XCTAssertEqual(Hands.failureCode(BackgroundTextRelay.TextMatchFailure.missing("CANARY")), "not_found")
    }

    func testNumericErrorsSurviveWrappingAndValidation() throws {
        func logged(_ error: Error) throws -> HandLogRecord {
            let wrapped = HandError("batch: " + error.localizedDescription, code: Hands.failureCode(error), wrapping: error)
            let reply = HandReply(error: wrapped.message, code: wrapped.code, cause: wrapped)
            let decoded = try JSONDecoder().decode(HandReply.self, from: JSONEncoder().encode(reply))
            return HandLogRecord(request: HandRequest(command: "press"), reply: decoded, started: Date())
        }
        let ax = HandAXActionError(action: "CANARY", code: -25206)
        var row = try logged(ax)
        XCTAssertEqual(row.diagnostics?.origin, ax.origin)
        try write(row)
        XCTAssertTrue(try output().contains("AX error -25206"))
        XCTAssertFalse(try output("--json").contains("CANARY"))
        for status in [0, -1, -25215, 25206, Int.min] {
            row.diagnostics?.axError = status
            XCTAssertNil(HandReport.Step(row, relativeMS: nil).axError)
        }
        for call: () throws -> String in [
            { try BrowserScript.interpret(output: "", error: "CANARY (-1743)", status: 1) },
            { try DocumentEdit.interpret(output: "", error: "CANARY (-1743)", status: 1) },
            { try DocumentSave.interpret(output: "", error: "CANARY (-1743)", status: 1) },
            { try TableCommand.interpret(output: "", error: "CANARY (-1743)", status: 1) }
        ] {
            do {
                _ = try call()
                XCTFail("Expected automation error")
            } catch {
                let record = try logged(error)
                XCTAssertEqual(record.diagnostics?.scriptError, -1743)
                XCTAssertEqual(record.code, "automation_denied")
                try write(record)
                XCTAssertTrue(try output().contains("Script error -1743"))
                XCTAssertFalse(try output("--json").contains("CANARY"))
            }
        }
        for status in [0, Int.max, Int.min] {
            row.diagnostics?.scriptError = status
            XCTAssertNil(HandReport.Step(row, relativeMS: nil).scriptError)
        }
    }

    @MainActor func testRustActionReceiptsKeepEvidenceEvenWhenNothingChanges() throws {
        let original = HandLog.directory
        HandLog.flush()
        HandLog.directory = folder
        defer { HandLog.flush(); HandLog.directory = original }
        for (command, evidence) in [("key", "unverified"), ("click", "effect"), ("set", "readback"), ("type", "readback")] {
            let request = HandRequest(panel: "test", command: command, args: ["CANARY"])
            let audit = HandAudit(request)
            audit.engine = .rust
            let changed = evidence == "unverified" ? 0 : 2
            let receipt: [String: Any] = [
                "ok": true, "text": "CANARY", "delivery": changed == 0 ? "delivered_unverified" : "delivered_verified",
                "diagnostics": ["appeared": 0, "disappeared": 0, "changed": changed, "focusChanged": false,
                                "windowChanged": true, "settleMS": 53, "verification": evidence]
            ]
            let reply = try JSONDecoder().decode(HandReply.self, from: JSONSerialization.data(withJSONObject: receipt))
            audit.finish(reply.settled(acting: true))
        }
        HandLog.flush()
        let report = try XCTUnwrap(HandReport.latest(count: 4, last: true, directory: folder))
        XCTAssertEqual(report.steps.map(\.command), ["key", "click", "set", "type"])
        XCTAssertEqual(report.steps.map(\.changed), [0, 2, 2, 2])
        XCTAssertTrue(report.steps.allSatisfy { $0.settleMS == 53 && $0.focusChanged == false && $0.windowChanged == true })
        XCTAssertTrue(report.markdown.contains("unverified 0+ 0- 0~"))
        XCTAssertTrue(report.markdown.contains("effect 0+ 0- 2~"))
        XCTAssertTrue(report.markdown.contains("readback 0+ 0- 2~"))
        XCTAssertEqual(report.markdown.components(separatedBy: "Evidence counts").count, 2)
        XCTAssertFalse(report.markdown.contains("CANARY"))
    }
}
