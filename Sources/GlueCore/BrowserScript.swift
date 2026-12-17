import AppKit
import Foundation
import JavaScriptCore

/// Runs JavaScript in the attached browser window's current tab through the browser's own Apple Events
/// command (`execute javascript` in Chromium browsers, `do JavaScript` in Safari).
///
/// In testing, sending script to a tab that is already open left the
/// browser in the background every time (Chrome 0/260 samples, Notion writes 0/100), while creating a tab
/// brought it forward whether the browser was hidden (25 of 26, 6 of 6) or visible behind another app
/// (26 of 26), and creating a window did too. So these commands only ever talk to the tab that is
/// already showing in the attached window and never open, close or switch tabs or windows.
package enum BrowserScript {
    package enum Family: Equatable { case chromium, safari }

    package struct Failure: HandFailure, LocalizedError {
        let message: String
        package let origin: String
        let code: String
        package var reason: String?
        package let scriptError: Int?

        init(message: HandMessage, code: String = "script_failed", scriptError: Int? = nil,
             file: String = #fileID, line: Int = #line) {
            self.init(message: message.text, code: code, scriptError: scriptError, file: file, line: line)
            reason = message.template
        }

        @_disfavoredOverload
        init(message: some StringProtocol, code: String = "script_failed", scriptError: Int? = nil,
             file: String = #fileID, line: Int = #line) {
            self.scriptError = scriptError
            self.message = String(message)
            self.code = code
            origin = handOrigin(file, line)
        }
        package var errorDescription: String? { message }
    }

    /// The page-script command the app's own scripting dictionary offers: Safari-style `do JavaScript`
    /// or the Chromium suite's `execute … javascript`. Any browser that ships either works; an app that
    /// ships neither (an Electron app, TextEdit) has no tab to script.
    package static func family(dictionary sdef: String) -> Family? {
        if sdef.contains("command name=\"do JavaScript\"") { return .safari }
        if sdef.contains("command name=\"execute\""), sdef.contains("parameter name=\"javascript\"") { return .chromium }
        return nil
    }

    /// Ask a JavaScript parser whether the body fits in expression position, without evaluating it.
    package static func functionBody(_ body: String) -> String {
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return body }
        let expression = "return (\n\(body)\n)"
        // "export" parses as a property name or inside literals and comments, but cannot
        // be a statement inside a function. A real return keyword thus keeps body semantics.
        let probe = body.replacingOccurrences(of: #"\breturn\b"#, with: "export", options: .regularExpression)
        let source = JSStringCreateWithUTF8CString("(async function () { return (\n\(probe)\n) })")
        let context = JSGlobalContextCreate(nil)
        defer { JSStringRelease(source); JSGlobalContextRelease(context) }
        return JSCheckScriptSyntax(context, source, nil, 1, nil) ? expression : body
    }

    package static func wrap(_ body: String, key: String, timeout: TimeInterval) -> String {
        """
        (() => {
          const key = \(jsonString(key)), slot = {};
          window[key] = slot;
          slot.timer = setTimeout(() => { delete window[key]; }, \(Int(timeout * 1000) + 1000));
          (async function () {
        \(functionBody(body))
          })().then(value => {
            slot.result = JSON.stringify({ ok: true, value: value ?? null, nothing: value == null });
          }).catch(e => { slot.result = JSON.stringify({ ok: false, error: String(e?.message ?? e) }); });
          return 'started';
        })()
        """
    }

    package static func poll(key: String) -> String {
        """
        (() => {
          const key = \(jsonString(key)), slot = window[key];
          if (!slot) return JSON.stringify({ ok: false, error: 'the page lost the pending script' });
          if (!slot.result) return 'pending';
          clearTimeout(slot.timer);
          delete window[key];
          return slot.result;
        })()
        """
    }

    /// Insert text at the page's caret the way a person's paste does, so editors that only save their own
    /// input events (Notion saved paste 12/12 after reload; DOM edits and `execCommand` were lost on reload)
    /// keep it. Refuses while the tab has focus: a paste moves the selection, and with the person in the
    /// same tab the caret jumped 3 times in 10 even with the selection restored.
    ///
    /// Notion takes a scripted paste a moment later without calling `preventDefault`, so the event alone does
    /// not say whether it landed. Inserting the text directly in the same turn broke its paste too: 0 of 19
    /// pastes survived a reload that way. So a rich editable area gets the event only, and
    /// `pasteSettleBody` looks again after the editor has had its turn and inserts directly only if nothing came.
    package static func pasteBody(_ text: String, key: String) -> String {
        """
        const text = \(jsonString(text));
        const key = \(jsonString(key));
        if (document.hasFocus()) return { refused: "focused" };
        const field = document.activeElement;
        const plain = field && (field.tagName === "TEXTAREA" || (field.tagName === "INPUT" && /^(text|search|url|email|tel|)$/i.test(field.type)));
        const sel = window.getSelection();
        const node = sel && sel.anchorNode;
        let el = node && (node.nodeType === 1 ? node : node.parentElement);
        if (plain || !el || el === document.body || el === document.documentElement) el = field;
        if (!el || el === document.body || el === document.documentElement) return { refused: "no caret" };
        let host = !plain && el.isContentEditable ? el : null;
        while (host?.parentElement?.isContentEditable) host = host.parentElement;
        const range = host && sel && sel.rangeCount ? sel.getRangeAt(0) : null;
        if (host && (!range || !host.contains(range.commonAncestorContainer))) return { refused: "no caret" };
        const data = new DataTransfer();
        data.setData("text/plain", text);
        const event = new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true, composed: true });
        const before = plain ? field.value : host ? host.innerText : null;
        // A second event in the same editor would make both readbacks ambiguous.
        const lock = Symbol.for("glue.pendingPaste");
        if (host?.[lock]) return { refused: "another paste is pending in this editor" };
        if (host) {
          // A cloned DOM Range follows a removed node to its parent. Remember the actual endpoints.
          const { startContainer, startOffset, endContainer, endOffset } = range;
          const p = { host, before, text, lock, expires: Date.now() + 30000,
                      startContainer, startOffset, endContainer, endOffset };
          host[lock] = key;
          window[key] = p;
          p.clear = () => {
            clearTimeout(p.timer);
            if (window[key] === p) delete window[key];
            if (host[lock] === key) delete host[lock];
          };
          p.timer = setTimeout(p.clear, 30000);
        }
        el.dispatchEvent(event);
        if (host) {
          window[key].prevented = event.defaultPrevented;
          return { pending: true };
        }
        if (!el.isConnected) return { uncertain: "the paste target disappeared" };
        if (plain && field.value !== before && field.value.includes(text)) return { path: "paste", length: text.length };
        if (event.defaultPrevented || (plain && field.value !== before))
          return { uncertain: "the page handled the event without confirming the text" };
        if (plain) {
          if (field !== document.activeElement || document.hasFocus()) return { uncertain: "focus changed" };
          const end = field.selectionEnd, start = field.selectionStart;
          field.setRangeText(text, start, end, "end");
          const expected = field.value;
          field.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertFromPaste", data: text }));
          if (!field.isConnected) return { uncertain: "the paste target disappeared" };
          if (field.value !== expected) return { uncertain: "the field changed after paste" };
          return { path: "setRangeText", length: text.length };
        }
        return { refused: "the page did not take the paste and the caret is not in a text field" };
        """
    }

    /// Consume only this request's range. Never replay a paste after the page, editor or caret moved.
    package static func pasteSettleBody(key: String) -> String {
        """
        const key = \(jsonString(key)), p = window[key];
        if (!p) return { uncertain: "the page lost the pending paste" };
        try {
          if (p.host[p.lock] !== key || Date.now() >= p.expires) return { uncertain: "the paste expired" };
          if (!p.host.isConnected || p.host.ownerDocument !== document) return { uncertain: "the paste target disappeared" };
          const after = p.host.innerText;
          if (after !== p.before) {
            if (!after.includes(p.text.replace(/\\r\\n?/g, "\\n"))) return { uncertain: "the editor changed without the requested text" };
            return { path: "paste", length: p.text.length };
          }
          if (p.prevented) return { uncertain: "the editor accepted the event but showed no change" };
          if (document.hasFocus()) return { uncertain: "the tab gained focus" };
          const sel = window.getSelection();
          const range = sel && sel.rangeCount ? sel.getRangeAt(0).cloneRange() : null;
          if (!p.host.isContentEditable || !range || !p.host.contains(range.commonAncestorContainer) ||
              p.startContainer !== range.startContainer || p.endContainer !== range.endContainer ||
              p.startOffset !== range.startOffset || p.endOffset !== range.endOffset)
            return { uncertain: "the paste selection changed" };
          range.deleteContents();
          const inserted = document.createTextNode(p.text);
          range.insertNode(inserted);
          range.setStartAfter(inserted); range.collapse(true);
          sel.removeAllRanges(); sel.addRange(range);
          p.host.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertFromPaste", data: p.text }));
          if (!p.host.isConnected || !p.host.contains(inserted)) return { uncertain: "the pasted text disappeared" };
          return { path: "textNode", length: p.text.length };
        } finally { p.clear(); }
        """
    }

    struct PasteResult: Decodable {
        enum Path: String, Decodable { case paste, textNode, setRangeText }
        let pending: Bool?
        let refused, uncertain: String?
        let path: Path?
        let length: Int?
    }

    static func pasteResult(_ value: String) throws -> PasteResult {
        guard let result = try? JSONDecoder().decode(PasteResult.self, from: Data(value.utf8)) else {
            throw Failure(message: "Cannot confirm the paste. Check the text before retrying", code: "paste_unverified")
        }
        return result
    }

    /// AX and the browser dictionary can use different IDs. Join the live frame and full title once,
    /// then keep the browser's window and tab identifiers for probes and polls. Some AX titles include
    /// the application name. Never treat an arbitrary suffix as decoration.
    static let selectWindow = """
    on selectWindow(candidates, wanted, appLabel, wantedBounds, previous)
      set chosen to missing value
      considering case, diacriticals, hyphens, punctuation and white space
        repeat with candidate in candidates
          set {token, pageTitle, rect} to contents of candidate
          set matched to wanted is "" and previous is not ""
          if wanted is not "" and pageTitle is not "" then
            set matched to wanted is pageTitle
            if appLabel is not "" then
              repeat with separator in {" - ", " – ", " — "}
                if wanted is (pageTitle & separator & appLabel) then set matched to true
              end repeat
            end if
          end if
          if previous is not "" and token is not previous then set matched to false
          if matched and rect is wantedBounds then
            if chosen is not missing value then error "glue: ambiguous browser window" number 1002
            set chosen to contents of candidate
          end if
        end repeat
      end considering
      if chosen is missing value then error "glue: no window of this browser shows the attached tab" number 1001
      return chosen
    end selectWindow
    """

    package static func appleScript(bundleID: String, family: Family) -> String {
        let tab = family == .chromium ? "active tab" : "current tab"
        let title = family == .chromium ? "title" : "name"
        let identifier = family == .chromium ? "id" : "index"
        let command = family == .chromium ? "execute chosenTab javascript js" : "do JavaScript js in chosenTab"
        return """
        \(selectWindow)
        on run argv
          set js to read (POSIX file (item 1 of argv)) as «class utf8»
          set wanted to item 2 of argv
          set appLabel to item 3 of argv
          set wantedBounds to {(item 4 of argv as integer), (item 5 of argv as integer), (item 6 of argv as integer), (item 7 of argv as integer)}
          set previous to item 8 of argv
          set candidates to {}
          tell application id "\(bundleID)"
            repeat with w in windows
              set rect to bounds of w
              if rect is wantedBounds then
                set t to \(tab) of w
                set pageTitle to \(title) of t
                set winID to id of w
                set tabID to \(identifier) of t
                if winID is missing value or tabID is missing value then error "glue: no window of this browser shows the attached tab" number 1001
                set token to (winID as text) & "/" & (tabID as text)
                set end of candidates to {token, pageTitle, rect, contents of w, t, URL of t}
              end if
            end repeat
            set {token, pageTitle, rect, chosenWindow, chosenTab, pageURL} to my selectWindow(candidates, wanted, appLabel, wantedBounds, previous)
            set shown to \(tab) of chosenWindow
            considering case
              set liveToken to (id of chosenWindow as text) & "/" & (\(identifier) of shown as text)
              if liveToken is not token or (bounds of chosenWindow) is not rect or (\(title) of shown) is not pageTitle or (URL of shown) is not pageURL then
                error "glue: no window of this browser shows the attached tab" number 1001
              end if
            end considering
            set replyText to \(command)
            return token & linefeed & (replyText as text)
          end tell
        end run
        """
    }

    /// Turn what came back into a reply, or a failure the model can act on.
    package static func interpret(output: String, error: String, status: Int32) throws -> String {
        let out = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if status != 0 {
            let number = AppleScriptError.number(error)
            if number == -1743 {
                throw Failure(message: "glue is not allowed to control this browser yet. Ask the person to allow glue under System Settings › Privacy & Security › Automation", code: "automation_denied", scriptError: number)
            }
            if error.lowercased().contains("javascript") && (error.contains("turned off") || error.contains("Allow JavaScript")) {
                throw Failure(message: "this browser does not accept JavaScript from Apple Events. Ask the person to turn on View › Developer › Allow JavaScript from Apple Events (Safari: Settings › Developer)", code: "script_disabled", scriptError: number)
            }
            if AppleScriptError.isGuard(error, code: 1002, message: "ambiguous browser window") {
                throw Failure(message: "More than one window matches the attached tab. Move one window or give the tab a distinct title, then read glue state", code: "tab_unavailable", scriptError: number)
            }
            if AppleScriptError.isGuard(error, code: 1001, message: "no window of this browser shows the attached tab") {
                throw Failure(message: "no window of this browser shows the attached tab; read glue state and try again", code: "tab_unavailable", scriptError: number)
            }
            throw Failure(message: "the browser refused the script: " + error.trimmingCharacters(in: .whitespacesAndNewlines), scriptError: number)
        }
        // `missing value` means the script threw before the wrapper could answer, or the page navigated away.
        guard out != "missing value", !out.isEmpty else {
            throw Failure(message: "the page returned nothing; the script may have thrown or the page navigated", code: "script_no_result")
        }
        guard let data = out.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return out }
        if object["ok"] as? Bool == false { throw Failure(message: "the script threw: \(object["error"] ?? "unknown error")", code: "script_exception") }
        let value = object["value"] ?? NSNull()
        if value is NSNull { return object["nothing"] as? Bool == true ? "null\nthe script returned nothing; end it with `return <value>`" : "null" }
        if let text = value as? String { return text }
        if let encoded = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]),
           let text = String(data: encoded, encoding: .utf8) { return text }
        return "\(value)"
    }

    /// A page's alert, confirm, prompt or leave-site dialog holds every script sent to that tab until someone
    /// answers it, and the held script then runs (in Chrome the next `glue js` waited
    /// the full 15 s every time and its edit landed once OK was clicked). Chrome draws it inside the window as a group
    /// with an application-dialog subrole, outside the web area, so a short walk that skips page content finds it.
    ///
    /// A leave-site dialog (`beforeunload`) is not inside the window: Chrome shows it as its own modal AXDialog window
    /// that `glue state` of the attached window does not list; `glue windows` lists it untitled and it can be attached.
    /// Nothing in AX ties that window to the browser window it belongs to, and one left behind by a window being closed
    /// stays modal for good, while scripts in Chrome's other windows keep running. So an outside dialog only refuses when a one-line probe to this tab also gets no answer.
    package struct Dialog: Equatable { let summary: String; let inWindow: Bool }

    package static func openDialog(in window: AXUIElement, pid: pid_t) -> Dialog? {
        if let summary = dialogInside(window) { return Dialog(summary: summary, inWindow: true) }
        let app = AXUIElementCreateApplication(pid)
        for other in ((TargetWindow.attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []).prefix(12) where !CFEqual(other, window) {
            let attributes = HandAttributes(other)
            guard attributes[kAXSubroleAttribute] as? String == "AXDialog",
                  TargetWindow.attribute(other, "AXModal") as? Bool == true else { continue }
            return Dialog(summary: describe(other, title: nil), inWindow: false)
        }
        return nil
    }

    private static func dialogInside(_ window: AXUIElement) -> String? {
        var budget = 400
        func find(_ element: AXUIElement, depth: Int) -> AXUIElement? {
            for child in (TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                guard budget > 0 else { return nil }
                budget -= 1
                let attributes = HandAttributes(child)
                if HandState.isDialog(attributes) { return child }
                if depth < 5, ![kAXScrollAreaRole, "AXWebArea"].contains(attributes.role),
                   let found = find(child, depth: depth + 1) { return found }
            }
            return nil
        }
        guard let dialog = find(window, depth: 1) else { return nil }
        let title = (HandAttributes(dialog)[kAXTitleAttribute] as? String) ?? (HandAttributes(dialog)[kAXDescriptionAttribute] as? String)
        return describe(dialog, title: title)
    }

    package static func describe(_ dialog: AXUIElement, title: String?) -> String {
        // Chrome nests the message seven groups down, inside a scroll area, and the buttons five down
        // (macOS 27): a walk four deep returned the heading alone.
        var texts: [String] = [], buttons: [String] = [], budget = 200
        func collect(_ element: AXUIElement, depth: Int) {
            for child in (TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                guard budget > 0 else { return }
                budget -= 1
                let attributes = HandAttributes(child)
                let label = [attributes[kAXTitleAttribute], attributes[kAXValueAttribute], attributes[kAXDescriptionAttribute]]
                    .compactMap { $0 as? String }.first { !$0.isEmpty }
                if attributes.role == kAXButtonRole { if let label { buttons.append(label) }; continue }
                if attributes.role == kAXStaticTextRole, let label { texts.append(label) }
                // prompt() has no message text: Chrome makes the message the answer field's title.
                if attributes.role == kAXTextFieldRole, let title = attributes[kAXTitleAttribute] as? String, !title.isEmpty {
                    texts.append(title)
                }
                if depth < 10 { collect(child, depth: depth + 1) }
            }
        }
        collect(dialog, depth: 1)
        return dialogSummary(title: title, texts: texts, buttons: buttons)
    }

    package static func dialogSummary(title: String?, texts: [String], buttons: [String]) -> String {
        var parts: [String] = []
        if let title, !title.isEmpty { parts.append("\"\(title)\"") }
        let text = texts.filter { $0 != title }.joined(separator: " ")
        if !text.isEmpty { parts.append("saying \"\(text.count > 160 ? String(text.prefix(160)) + "…" : text)\"") }
        if !buttons.isEmpty { parts.append("with " + buttons.map { "\"\($0)\"" }.joined(separator: " and ")) }
        return parts.isEmpty ? "a dialog" : parts.joined(separator: " ")
    }

    /// `handedOver` is true when the script was already sent and is waiting behind the dialog.
    package static func dialogMessage(_ dialog: Dialog, handedOver: Bool) -> String {
        let head = "the page has a dialog open (\(dialog.summary)), and the browser runs no script in this tab until it is answered. "
        let answer = dialog.inWindow
            ? "read glue state and click one of the dialog's buttons, or ask the person which"
            : "it is its own untitled window of the browser, so attach that one from glue windows and click a button there, or ask the person which"
        if handedOver {
            return head + "This script was already handed over and runs once the dialog is answered, so do not send it again: "
                + answer + ", then read the page"
        }
        return head + "glue did not send the script; " + answer
    }

    /// A hidden browser does not draw a page's alert or confirm at all (Chrome hidden
    /// through System Events): the tab stops answering scripts, AX shows no dialog, and the dialog appears only when the
    /// browser is shown again, which also brings the browser to the front (13/13 samples, against 0/13 with no dialog
    /// waiting). So a hidden browser that does not answer a one-line probe is refused before the script is sent.
    package static func hiddenDialogMessage(handedOver: Bool) -> String {
        let head = "the browser is hidden and this tab is not answering scripts, most often because the page opened an alert or confirm, "
            + "which a hidden browser does not show. Showing the browser draws that dialog and brings the browser to the front, "
            + "so ask the person before doing that. "
        if handedOver {
            return head + "This script was already handed over and runs once the dialog is answered, so do not send it again"
        }
        return head + "glue did not send the script"
    }

    /// Require the actual attached web area's title. Never strip an arbitrary
    /// suffix from the window and never choose a tab by a prefix match.
    static func decoratedPage(window: String, app: String, page: String?) -> String? {
        guard let page, !page.isEmpty, !app.isEmpty else { return nil }
        for separator in [" - ", " – ", " — "] {
            let stem = page + separator + app
            if window == stem + " (Incognito)" { return page }
            let prefix = stem + separator
            if window.hasPrefix(prefix) {
                let profile = window.dropFirst(prefix.count)
                if !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                   !profile.contains(where: { $0.isNewline }) { return page }
            }
        }
        return nil
    }

    @MainActor static func run(target: TargetWindow, body: String, tab: String = "",
                               timeout: TimeInterval = 30) async throws -> (value: String, tab: String) {
        let pid = target.pid, window = target.element
        let outside: Dialog?
        if let dialog = openDialog(in: window, pid: pid) {
            if dialog.inWindow { throw Failure(message: dialogMessage(dialog, handedOver: false)) }
            outside = dialog
        } else {
            outside = nil
        }
        guard let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
              let family = family(dictionary: AppTraits.scriptingDictionary(pid)) else {
            throw Failure(message: "glue js and glue paste work on browser windows (Chrome, Safari, Edge, Brave, Arc, Aside)", code: "unsupported_target")
        }
        let script = appleScript(bundleID: bundleID, family: family)
        guard let windowTitle = TargetWindow.attribute(window, kAXTitleAttribute) as? String,
              !windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let frame = target.screenFrame, !frame.isEmpty else {
            throw Failure(message: "Cannot identify the attached browser window. Read glue state and try again", code: "tab_unavailable")
        }
        // AppleScript addresses a bundle, not a PID. A second copy can have its own identical
        // window and its own independent tab IDs. Never let it stand in for this process.
        for other in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            where other.processIdentifier != pid && !other.isTerminated {
            let app = AXUIElementCreateApplication(other.processIdentifier)
            guard let windows = TargetWindow.attribute(app, kAXWindowsAttribute) as? [AXUIElement],
                  windows.allSatisfy({ window in
                      guard let title = TargetWindow.attribute(window, kAXTitleAttribute) as? String else { return false }
                      return title != windowTitle
                  }) else {
                throw Failure(message: "Cannot distinguish this window from another running copy of the browser", code: "tab_unavailable")
            }
        }
        let bounds = [frame.minX, frame.minY, frame.maxX, frame.maxY].map { String(Int($0.rounded())) }
        var pageTitle: String?
        if family == .chromium {
            let page = WebAccess.page(window)
            if page.ready, page.url?.isEmpty == false {
                pageTitle = decoratedPage(window: windowTitle, app: target.appName, page: page.title)
            }
        }
        var token = tab
        func send(_ source: String, timeout: TimeInterval, polling: Bool = false) async throws -> String? {
            try Task.checkCancellation()
            // The script itself can rename its page. Only polling its private slot may skip the title check.
            if !polling, let pageTitle {
                let live = WebAccess.page(window)
                guard live.ready, live.title == pageTitle,
                      TargetWindow.attribute(window, kAXTitleAttribute) as? String == windowTitle else {
                    throw Failure(message: "the attached page changed", code: "tab_unavailable")
                }
            }
            let args = [polling ? "" : (pageTitle ?? windowTitle), pageTitle == nil ? target.appName : ""] + bounds + [token]
            guard let reply = try await execute(script: script, source: source, arguments: args, timeout: timeout) else { return nil }
            guard let split = reply.firstIndex(of: "\n"), split != reply.startIndex else {
                throw Failure(message: "The browser did not identify the tab that answered", code: "script_no_result")
            }
            token = String(reply[..<split])
            let result = String(reply[reply.index(after: split)...])
            guard result != "missing value" else { throw Failure(message: "The page returned nothing", code: "script_no_result") }
            return result
        }
        let hidden = NSRunningApplication(processIdentifier: pid)?.isHidden == true
        if let outside, try await send("1", timeout: 2) == nil {
            throw Failure(message: dialogMessage(outside, handedOver: false))
        }
        if outside == nil, hidden, try await send("1", timeout: 2) == nil {
            throw Failure(message: hiddenDialogMessage(handedOver: false))
        }
        let key = "__glue_" + UUID().uuidString
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        if try await send(wrap(body, key: key, timeout: timeout), timeout: timeout) != nil {
            while true {
                try Task.checkCancellation()
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw Failure(message: "the script did not settle within \(Int(timeout)) s; it may still finish", code: "script_timeout") }
                guard let output = try await send(poll(key: key), timeout: remaining, polling: true) else { break }
                if output != "pending" { return (try interpret(output: output, error: "", status: 0), token) }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        if NSRunningApplication(processIdentifier: pid)?.isHidden == true, openDialog(in: window, pid: pid) == nil {
            throw Failure(message: hiddenDialogMessage(handedOver: true))
        }
        // The script may have opened the dialog itself (alert() in the body), or one opened while it waited.
        // An outside dialog the probe already cleared belongs to another window and says nothing about this one.
        if let dialog = openDialog(in: window, pid: pid), dialog.inWindow || outside == nil {
            throw Failure(message: dialogMessage(dialog, handedOver: true))
        }
        // A script that was already handed over can still land after this; say so instead of retrying.
        throw Failure(message: AutomationConsent.timeoutMessage(
            "the browser did not answer within \(Int(timeout)) s; the script may still run. Read the page before trying again", pid: pid))
    }

    /// Runs one script through osascript; nil when it did not answer within `timeout`.
    static func execute(script: String, source: String, arguments: [String], timeout: TimeInterval) async throws -> String? {
        try await Task.detached { [owner = HandInput.counter] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            // Files, not pipes: a page can return more than a pipe buffer holds and osascript would block on it.
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("glue-js-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                   attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            // Process decomposes Unicode in argv on macOS. Preserve the exact JS and clipboard
            // text, including deliberately decomposed input, across the osascript boundary.
            let input = folder.appendingPathComponent("input")
            try Data(source.utf8).write(to: input, options: .withoutOverwriting)
            process.arguments = ["-e", script, input.path] + arguments
            let outURL = folder.appendingPathComponent("out"), errURL = folder.appendingPathComponent("err")
            FileManager.default.createFile(atPath: outURL.path, contents: nil)
            FileManager.default.createFile(atPath: errURL.path, contents: nil)
            let out = try FileHandle(forWritingTo: outURL), err = try FileHandle(forWritingTo: errURL)
            defer { try? out.close(); try? err.close() }
            process.standardOutput = out
            process.standardError = err
            owner.route(.pageScript)
            HandInput.mark(owner)
            try process.run()
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
            if process.isRunning {
                process.terminate()
                return nil
            }
            let output = (try? String(contentsOf: outURL, encoding: .utf8)) ?? ""
            let error = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if process.terminationStatus != 0 || trimmed.isEmpty || trimmed == "missing value" {
                return try interpret(output: output, error: error, status: process.terminationStatus)
            }
            return trimmed
        }.value
    }

    package static func jsonString(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text], options: [.fragmentsAllowed])) ?? Data("[\"\"]".utf8)
        let array = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(array.dropFirst().dropLast())
    }
}
