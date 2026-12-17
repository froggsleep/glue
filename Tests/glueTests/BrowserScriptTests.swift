@testable import GlueCore
import XCTest
import WebKit
@testable import glue

final class BrowserScriptTests: XCTestCase {
    func testFamiliesComeFromTheScriptingDictionaryNotTheAppName() {
        let chromium = #"<command name="execute" code="CrSuExJa" description="Execute a piece of javascript."><direct-parameter type="tab"/><parameter name="javascript" code="JvSc" type="text"/></command>"#
        let safari = #"<command name="do JavaScript" code="sfridojs" description="Applies a string of JavaScript code to a document."/>"#
        XCTAssertEqual(BrowserScript.family(dictionary: chromium), .chromium)
        XCTAssertEqual(BrowserScript.family(dictionary: safari), .safari)
        // A generic "execute" without a javascript parameter is not a page-script command.
        XCTAssertNil(BrowserScript.family(dictionary: #"<command name="execute" code="abcdexec"/>"#))
        XCTAssertNil(BrowserScript.family(dictionary: ""))
    }

    func testInstalledBrowsersExposeTheirDictionaryCommand() throws {
        for (path, family) in [("/Applications/Safari.app", BrowserScript.Family.safari),
                               ("/Applications/Google Chrome.app", .chromium)] {
            guard let bundle = Bundle(path: path), let name = bundle.infoDictionary?["OSAScriptingDefinition"] as? String,
                  let sdef = bundle.path(forResource: (name as NSString).deletingPathExtension, ofType: "sdef"),
                  let text = try? String(contentsOfFile: sdef, encoding: .utf8) else { continue }
            XCTAssertEqual(BrowserScript.family(dictionary: text), family, path)
        }
    }

    func testWrapKeepsDeclarationsLocalAndReturnsJSON() {
        let wrapped = BrowserScript.wrap("const a = 1; return a + 1", key: "test", timeout: 30)
        XCTAssertTrue(wrapped.hasPrefix("(() => {"))
        XCTAssertTrue(wrapped.contains("const a = 1; return a + 1"))
        XCTAssertTrue(wrapped.contains("JSON.stringify({ ok: true"))
        XCTAssertTrue(wrapped.contains("ok: false"))
    }

    func testOnlyExpressionsGetImplicitReturn() {
        for source in ["await Promise.resolve(42)", "({ x: ';' })", "'return'", "[1,\n2].join(';')"] {
            XCTAssertTrue(BrowserScript.functionBody(source).hasPrefix("return ("))
        }
        for source in ["return 3", "function f() { return 3 }", "const x = 1", "a(); b()", "a()\nb()", "a();", "// comment"] {
            XCTAssertEqual(BrowserScript.functionBody(source), source)
        }
    }

    func testPasteBodyQuotesTextAndGuardsFocus() {
        let body = BrowserScript.pasteBody("he said \"hi\"\n</script>", key: "test")
        XCTAssertTrue(body.contains(#"const text = "he said \"hi\"\n<\/script>";"#))
        XCTAssertTrue(body.contains("if (document.hasFocus()) return { refused: \"focused\" };"))
        XCTAssertTrue(body.contains("new ClipboardEvent(\"paste\""))
        XCTAssertTrue(body.contains("cancelable: true, composed: true"))
        // A rich editable area gets the event only; the direct insert waits for the settle pass.
        XCTAssertTrue(body.contains("return { pending: true };"))
        XCTAssertFalse(body.contains("createTextNode"))
        XCTAssertTrue(BrowserScript.pasteSettleBody(key: "test").contains("after !== p.before"))
        XCTAssertTrue(BrowserScript.pasteSettleBody(key: "test").contains("if (document.hasFocus()) return { uncertain: \"the tab gained focus\" };"))
    }

    func testAppleScriptTransportPreservesExactJavaScriptAndPasteText() async throws {
        let script = BrowserScript.appleScript(bundleID: "com.google.Chrome", family: .chromium)
        let preamble = try XCTUnwrap(script.components(separatedBy: "on run argv").last?
            .components(separatedBy: "set candidates to {}").first)
        let probe = "on run argv\(preamble)return js\nend run"
        let text = "서울-가😀 é e\u{301} \u{1109}\u{1165} \"quoted\""
        for source in [BrowserScript.pasteBody(text, key: "slot"), "return '\(text)'", String(repeating: "가", count: 100_000)] {
            let reply = try await BrowserScript.execute(script: probe, source: source,
                arguments: ["Title", "Browser", "0", "0", "800", "600", ""], timeout: 5)
            // Swift String equality alone accepts canonical equivalents.
            XCTAssertTrue(try XCTUnwrap(reply).utf8.elementsEqual(source.utf8))
        }
    }

    @MainActor
    func testSelectOnlyTheLiveWindowAndKeepItsTabForPolls() throws {
        let source = BrowserScript.selectWindow + """

        set frameA to {20, 40, 920, 700}
        set frameB to {21, 40, 921, 700}
        set shorter to {"1/1", "Orders", frameA}
        set longer to {"2/1", "Orders 2026", frameA}
        set otherWindow to {"3/1", "Orders 2026", frameA}
        set moved to {"2/1", "Orders 2026", frameB}
        set switched to {"2/2", "Orders 2026", frameA}
        set wanted to "Orders 2026 - Google Chrome"
        set answers to {}
        repeat with c in {{{shorter, longer}, ""}, {{longer, shorter}, ""}, {{shorter}, ""}, {{longer, otherWindow}, ""}, {{moved}, ""}, {{switched}, "2/1"}, {{otherWindow, longer}, "2/1"}}
          try
            set chosen to selectWindow(item 1 of c, wanted, "Google Chrome", frameA, item 2 of c)
            set end of answers to item 1 of chosen
          on error number n
            set end of answers to n as text
          end try
        end repeat
        return answers
        """
        var error: NSDictionary?
        let answers = try XCTUnwrap(NSAppleScript(source: source)).executeAndReturnError(&error)
        if let error { return XCTFail("\(error)") }
        let expected = ["2/1", "2/1", "1001", "1002", "1001", "1001", "2/1"]
        XCTAssertEqual(answers.numberOfItems, expected.count)
        for (i, value) in expected.enumerated() {
            XCTAssertEqual(answers.atIndex(i + 1)?.stringValue, value)
        }
    }

    @MainActor
    func testBothBrowserScriptsCompileAndExecuteOnlyAfterSelection() throws {
        for (bundle, family, command) in [("com.google.Chrome", BrowserScript.Family.chromium, "execute chosenTab javascript js"),
                                          ("com.apple.Safari", .safari, "do JavaScript js in chosenTab")] {
            let script = BrowserScript.appleScript(bundleID: bundle, family: family)
            XCTAssertEqual(script.components(separatedBy: command).count, 2)
            XCTAssertTrue(script.components(separatedBy: "my selectWindow(").last?.contains(command) == true)
            XCTAssertFalse(script.contains("window 1"))
            XCTAssertFalse(script.contains("starts with"))
            XCTAssertFalse(script.contains("end try"))
            guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) != nil else { continue }
            var error: NSDictionary?
            let compiled = try XCTUnwrap(NSAppleScript(source: script)).compileAndReturnError(&error)
            XCTAssertTrue(compiled, "\(String(describing: error))")
        }
    }

    @MainActor
    func testConcurrentPastesHaveIndependentResultsAndRefuseReentry() async throws {
        let page = WKWebView()
        _ = try await page.evaluateJavaScript("""
            document.body.innerHTML = '<div id="a" contenteditable="true"></div><div id="b" contenteditable="true"></div>';
            window.events = [];
            document.addEventListener('paste', e => {
              events.push(e.target.id);
              e.target.textContent = e.clipboardData.getData('text/plain');
            });
            window.enter = id => {
              const el = document.getElementById(id);
              el.focus(); getSelection().collapse(el, 0);
            };
            enter('a');
            """)
        let first = try await evaluatePaste(BrowserScript.pasteBody("first", key: "one"), in: page)
        XCTAssertEqual(first.pending, true)
        let duplicate = try await evaluatePaste(BrowserScript.pasteBody("wrong", key: "blocked"), in: page)
        XCTAssertNotNil(duplicate.refused)
        _ = try await page.evaluateJavaScript("enter('b')")
        let second = try await evaluatePaste(BrowserScript.pasteBody("second😀", key: "two"), in: page)
        XCTAssertEqual(second.pending, true)
        let b = try await evaluatePaste(BrowserScript.pasteSettleBody(key: "two"), in: page)
        XCTAssertEqual(b.path, .paste)
        XCTAssertEqual(b.length, 8)
        let a = try await evaluatePaste(BrowserScript.pasteSettleBody(key: "one"), in: page)
        XCTAssertEqual(a.path, .paste)
        XCTAssertEqual(a.length, 5)
        let replay = try await evaluatePaste(BrowserScript.pasteSettleBody(key: "one"), in: page)
        XCTAssertNotNil(replay.uncertain)
        let state = try await page.evaluateJavaScript("[events.join(''), a.textContent, b.textContent, typeof window.one, typeof window.two]")
        XCTAssertEqual(state as? [String], ["ab", "first", "second😀", "undefined", "undefined"])
    }

    @MainActor
    func testPasteDoesNotWriteToDetachedOrMovedSelection() async throws {
        let page = WKWebView()
        for action in ["a.remove()", "getSelection().collapse(b, 0)", "a.textContent = 'other'", "window.slot.expires = 0", "void 0"] {
            _ = try await page.evaluateJavaScript("""
                document.body.innerHTML = '<div id="a" contenteditable="true"></div><div id="b" contenteditable="true"></div>';
                a.focus(); getSelection().collapse(a, 0)
                """)
            let event = try await evaluatePaste(BrowserScript.pasteBody("서울", key: "slot"), in: page)
            XCTAssertEqual(event.pending, true)
            _ = try await page.evaluateJavaScript(action)
            let result = try await evaluatePaste(BrowserScript.pasteSettleBody(key: "slot"), in: page)
            if action == "void 0" { XCTAssertEqual(result.path, .textNode) }
            else {
                XCTAssertNil(result.path, action)
                XCTAssertNotNil(result.uncertain, action)
            }
            let state = try await page.evaluateJavaScript("[document.body.textContent, typeof window.slot]")
            let expected = action == "void 0" ? "서울" : action.contains("other") ? "other" : ""
            XCTAssertEqual(state as? [String], [expected, "undefined"], action)
        }
    }

    @MainActor
    func testReplacementAtSameCaretAndPlainFieldRemovalAreUncertain() async throws {
        let page = WKWebView()
        _ = try await page.evaluateJavaScript("""
            document.body.innerHTML = '<div id="editor" contenteditable><span>word</span></div><textarea id="field"></textarea>';
            editor.focus(); getSelection().collapse(editor.firstChild.firstChild, 0);
            """)
        let event = try await evaluatePaste(BrowserScript.pasteBody("text", key: "slot"), in: page)
        XCTAssertEqual(event.pending, true)
        _ = try await page.evaluateJavaScript("editor.innerHTML = editor.innerHTML; getSelection().collapse(editor, 0)")
        let result = try await evaluatePaste(BrowserScript.pasteSettleBody(key: "slot"), in: page)
        XCTAssertNotNil(result.uncertain)
        let unchanged = try await page.evaluateJavaScript("editor.textContent")
        XCTAssertEqual(unchanged as? String, "word")
        _ = try await page.evaluateJavaScript("field.focus(); field.addEventListener('input', () => field.remove())")
        let plain = try await evaluatePaste(BrowserScript.pasteBody("text", key: "plain"), in: page)
        XCTAssertNotNil(plain.uncertain)
        XCTAssertNil(plain.path)
    }

    @MainActor
    private func evaluatePaste(_ body: String, in page: WKWebView) async throws -> BrowserScript.PasteResult {
        let value = try await page.evaluateJavaScript("JSON.stringify((() => {\n\(body)\n})())")
        return try BrowserScript.pasteResult(XCTUnwrap(value as? String))
    }

    func testInterpret() throws {
        XCTAssertEqual(try BrowserScript.interpret(output: #"{"ok":true,"value":"Doc"}"#, error: "", status: 0), "Doc")
        XCTAssertEqual(try BrowserScript.interpret(output: #"{"ok":true,"value":{"b":2,"a":1}}"#, error: "", status: 0), #"{"a":1,"b":2}"#)
        XCTAssertEqual(try BrowserScript.interpret(output: #"{"ok":true,"value":null}"#, error: "", status: 0), "null")
        XCTAssertThrowsError(try BrowserScript.interpret(output: #"{"ok":false,"error":"x is not defined"}"#, error: "", status: 0)) {
            XCTAssertTrue($0.localizedDescription.contains("x is not defined"))
        }
        XCTAssertThrowsError(try BrowserScript.interpret(output: "missing value", error: "", status: 0))
        XCTAssertThrowsError(try BrowserScript.interpret(output: "", error: "execution error: Not authorized to send Apple events to Google Chrome. (-1743)", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("Automation"))
        }
        XCTAssertThrowsError(try BrowserScript.interpret(output: "", error: "Executing JavaScript through AppleScript is turned off.", status: 1)) {
            XCTAssertTrue($0.localizedDescription.contains("Allow JavaScript from Apple Events"))
        }
    }

    func testDialogSummaryAndMessages() {
        let summary = BrowserScript.dialogSummary(title: "This page says", texts: ["This page says", "Leave now?"], buttons: ["Cancel", "OK"])
        XCTAssertEqual(summary, #""This page says" saying "Leave now?" with "Cancel" and "OK""#)
        XCTAssertEqual(BrowserScript.dialogSummary(title: nil, texts: [], buttons: []), "a dialog")
        XCTAssertTrue(BrowserScript.dialogSummary(title: nil, texts: [String(repeating: "x", count: 300)], buttons: []).hasSuffix("…\""))
        let inside = BrowserScript.Dialog(summary: summary, inWindow: true)
        let before = BrowserScript.dialogMessage(inside, handedOver: false)
        XCTAssertTrue(before.contains("glue did not send the script"))
        XCTAssertTrue(before.contains("click one of the dialog's buttons"))
        let after = BrowserScript.dialogMessage(inside, handedOver: true)
        XCTAssertTrue(after.contains("do not send it again"))
        XCTAssertTrue(after.contains("runs once the dialog is answered"))
        let leave = BrowserScript.dialogMessage(BrowserScript.Dialog(summary: #""Reload site?""#, inWindow: false), handedOver: true)
        XCTAssertTrue(leave.contains("attach that one from glue windows"))
        XCTAssertFalse(leave.contains("click one of"))
        let hiddenBefore = BrowserScript.hiddenDialogMessage(handedOver: false)
        XCTAssertTrue(hiddenBefore.contains("glue did not send the script"))
        XCTAssertTrue(hiddenBefore.contains("brings the browser to the front"))
        XCTAssertTrue(BrowserScript.hiddenDialogMessage(handedOver: true).contains("do not send it again"))
    }

    func testTimeoutNamesThePendingConsentDialog() {
        let fallback = "the browser did not answer within 15 s; the script may still run. Read the page before trying again"
        let waiting = AutomationConsent.timeoutMessage(fallback, appName: "Safari", state: .notAsked)
        XCTAssertTrue(waiting.contains("whether glue may control Safari"))
        XCTAssertTrue(waiting.contains("click Allow"))
        for state in [AutomationConsent.State.allowed, .denied, .unknown] {
            XCTAssertEqual(AutomationConsent.timeoutMessage(fallback, appName: "Safari", state: state), fallback)
        }
        // A process that is gone keeps the plain reply.
        XCTAssertEqual(AutomationConsent.timeoutMessage(fallback, pid: -1), fallback)
    }

    func testConsentReadThatNeverReturnsIsPending() {
        let fallback = "the app did not answer within 15 s; the edit may still land. Read the document before trying again"
        let pending = AutomationConsent.timeoutMessage(fallback, appName: "TextEdit", state: .pending)
        XCTAssertTrue(pending.contains("has not decided whether glue may control TextEdit"))
        XCTAssertTrue(pending.contains("behind another consent dialog"))

        let release = DispatchSemaphore(value: 0)
        let start = Date()
        let stuck = AutomationConsent.state(bundleID: "test.stuck", wait: 0.2) { _ in release.wait(); return .allowed }
        XCTAssertEqual(stuck, .pending)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        // While the first read is still stuck, a second command does not start another one.
        var started = false
        XCTAssertEqual(AutomationConsent.state(bundleID: "test.stuck", wait: 0.2) { _ in started = true; return .allowed }, .pending)
        XCTAssertFalse(started)
        release.signal()

        XCTAssertEqual(AutomationConsent.state(bundleID: "test.quick", wait: 1) { _ in .notAsked }, .notAsked)
        // Once the stuck read returns, the next read runs again.
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(AutomationConsent.state(bundleID: "test.stuck", wait: 1) { _ in .denied }, .denied)
    }

    func testCommandsParse() throws {
        let js = try HandRequest.parse(["js", "return 1"])
        try js.validate()
        XCTAssertEqual(js.command, "js")
        XCTAssertThrowsError(try HandRequest.parse(["paste"]).validate())
        XCTAssertFalse(Hands.mayOpenWindows("js"))
    }
}
