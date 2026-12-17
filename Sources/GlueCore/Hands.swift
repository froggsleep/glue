import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Hands and their last numbered state belong to one attachment.
package final class Hands {
    package let configuration: HandConfiguration
    #if GLUE_RUST
    private let rust: RustPanel?
    package var usesRust: Bool { rust != nil }
    #else
    package var usesRust: Bool { false }
    #endif

    package init(configuration: HandConfiguration = HandConfiguration(), useRust: Bool = false) {
        self.configuration = configuration
        #if GLUE_RUST
        rust = useRust ? RustPanel() : nil
        #endif
    }

    @MainActor package func panelContext(_ target: TargetWindow) async -> WindowContext {
        #if GLUE_RUST
        if let rust { return await rust.context(target, configuration) }
        #endif
        return await Capture.context(of: target, into: configuration.captureDirectory,
                                     readWindowText: false, maxDimension: configuration.screenshotSize())
    }
    /// The app binary doubles as the command; shells spawned by claude rebuild PATH from the profile,
    /// so the prompt names the full path as well.
    package static let commandPath = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path

    /// Local commands for CLI help. The panel model only receives commands below.
    package static let panelCommands = """
    Windows
      glue windows      List windows and panel IDs
      glue attach       Attach by ID or app name
      glue detach       Remove a panel
      glue chat         Read panel messages
      glue save         Copy a file to Downloads
    Help and history
      glue log          Read recent actions
      glue report       Review a failure or the last action
      glue version      Show the installed version
      glue skill        Print the bundled agent instructions
      glue help         Show commands or get help with one command
    """

    /// Keep this compact summary for the panel model and host sessions.
    package static let commands = """
      glue state                list elements (diff; --full for all; --json for common state)
      glue find "Sign in"       elements whose label or value contains the text, with their ancestors — use on large windows
      glue click 12             press element 12 (--right, --double, --pointer) · glue click 340,120 clicks a point
      glue type "hello" --enter type into the focused field · glue set 12 "text" sets a field's value
      glue type 12 "hello"       insert at field 12's selection without taking focus (--enter is not supported)
      glue key "cmd+t"          send a key combo · glue scroll 12 down 2 · glue press 12 AXShowMenu
      glue menu "File > Save"   choose a menu bar item of the attached window's app
      glue select 12 "Option 2" choose by complete title in a dropdown or list (in a text field: select that text; several texts select several passages)
      glue hover 12 · glue drag 12 30 [--pointer]
      glue text ["word"]        the page's text, out-of-view parts too (only lines near "word"); cut at 20,000 characters, --from N reads on
      glue open example.com     go to an address and check the window arrived (--new-tab opens a Chromium tab without raising its window)
      glue close-tab            close the Chromium tab in front, only if glue open --new-tab opened it
      glue do 'click 12; type "x"; key return'   several actions in one call (one diff at the end)
      glue screenshot           a fresh picture · glue wait 800 · glue focus (requires foreground control)
      Errors from actions end with "delivery: … · retry: … · code: …"; retry only when it says safe.
      Add --json to an action for {ok, text, error, delivery, retry, code}.
      Foreground control is off by default. Do not use focus, AXRaise or --pointer to bypass a blocked action.
      Keep working through supported background actions; report an action that cannot run in the background.
    """

    private var actor = "unknown"
    private var audit: HandAudit?
    /// The person's own changes to the observed window, between agent requests.
    private var human: HumanEdits?
    private var actionSecure = false
    private var actionSecret: String?
    private var store = WindowStateStore()
    // Legacy action-specific readback checks use this adapter; published state lives in the store.
    private var state: HandState? {
        get { store.comparisonBaseline }
        set { store.comparisonBaseline = newValue }
    }
    private var windowState: WindowState? {
        get { store.current }
        set { store.current = newValue }
    }
    private var reader = "unknown"
    private var foregroundAtRequestStart: pid_t?
    private var personKeyGuard: PersonKeyGuard?
    /// The app's windows when an action that may open one started; a page dialog is told apart by being new.
    private var windowsAtRequestStart: [AXUIElement]?
    /// The address of a Chromium link this request pressed, so a raised browser can be explained with it.
    private var pressedLinkURL: String?
    /// When this request let a background menu open (foreground control off), for the note about the person's input.
    private var menuSince: Date?
    private var closedMenuInputNote = ""
    package var collectionMetrics: WindowStateStore.Metrics { store.metrics }
    private var stateAttachmentID = UUID().uuidString
    private var actionStateRequestID: UUID?
    /// A verified text selection made by this attachment; never the other window's key field.
    private var backgroundTextDestination: AXUIElement?
    /// This request's input is sent and it will read its own result back; see `checkForeground`.
    private var resultReadBackLater = false
    /// Tabs `open --new-tab` made in this window. `close-tab` closes nothing else.
    private var openedTabs: [AXUIElement] = []
    private var backgroundSetDestination: AXUIElement?
    /// The last `find` read: it numbers elements without becoming the listing later diffs compare against.
    private var found: HandState?
    private var registry = HandRegistry()
    private var retainedPopupOptions: RetainedPopupOptions?
    /// Pop-ups whose menu items stayed actionable after their menu closed (Pages' Line spacing).
    /// Learned from the app's own behavior after a confirmed selection, never from its name.
    private var retainingPopups = Set<HandRegistry.Key>()
    private var observer: HandObserver?
    private var observedTarget: TargetWindow?
    private var task: Task<Void, Never>?
    private var resetReply: HandReply?
    private var refreshedPreflight = false
    private var batching = false
    private var batchStep = 0
    /// The window just before the latest action was sent, for telling a page that changed in place from one about to load.
    private var preflightRead: HandState?
    /// The last click went through AXPress, so an unchanged window may mean the page wanted a real pointer.
    private var pressedLast = false
    private var hoverNote: String?
    private var pendingObservation: HandObservation?
    private var pendingTextEdit: HandTextEdit?
    private var evidence = HandEvidence()
    private var batchEvidence = HandBatchEvidence()
    /// The last set wrote a slider several times until it got there, so it was applied, not just shown.
    private var rewroteSlider = false
    /// Set after a drag whose result accessibility cannot confirm; said with a picture.
    private var pendingDragNote: String?
    /// The last drag was posted to a native app behind another one; said only if nothing changed.
    private var backgroundDragNote: String?
    private var observations: [String] = []
    /// What each action of the current request did, named the way the listing names it; the reply's
    /// first line, so the model (and anyone reading the log) sees what a number turned out to be.
    private var acted: [String] = []
    private var requestID: UUID?
    private var reply: ((HandReply) -> Void)?
    private weak var attachment: (any HandAttachment)?

    package static let windowUnavailableMessage = """
    The attached window is no longer available; it may have closed or been replaced.
    Run `glue windows`, attach to the intended window, and inspect its state before repeating an action. An action can take effect before its original window disappears.
    """

    /// A window that closes mid-request ends it. Whatever already ran is named first, so a Quit or
    /// Close that worked does not read as a failure (Image Capture Quit).
    package static func goneMessage(acted: [String], appName: String?) -> String {
        var lines: [String] = []
        if !acted.isEmpty { lines.append("ok · " + acted.joined(separator: "; ")) }
        if let appName {
            lines.append("\(appName) quit, so the attached window is gone. Run `glue windows` before acting again.")
        } else {
            lines.append(windowUnavailableMessage)
        }
        return lines.joined(separator: "\n")
    }

    /// No running-application record is not proof of a quit: Finder, alive all along, was reported as
    /// quit while it stalled on a fresh Info window right after ⌘I. The process has to be gone.
    private static func quitApp(_ target: TargetWindow) -> String? {
        appQuit(terminated: NSRunningApplication(processIdentifier: target.pid)?.isTerminated,
                processGone: kill(target.pid, 0) == -1 && errno == ESRCH) ? target.appName : nil
    }

    package static func appQuit(terminated: Bool?, processGone: Bool) -> Bool {
        terminated == true || processGone
    }

    package static func unresponsiveMessage(_ app: String) -> String {
        "\(app) is not responding to accessibility right now, so glue cannot read or act on its window. The window may still be open, and an earlier action may already have taken effect. Wait, then run `glue state` before repeating anything."
    }

    /// Finder stops answering for a moment while a fresh Info window fetches its sizes, right after ⌘I
    /// went through. Name what already ran so the next step is reading state, not pressing ⌘I again.
    package static func unresponsiveMessage(_ app: String, acted: [String]) -> String {
        acted.isEmpty ? unresponsiveMessage(app) : "ok · " + acted.joined(separator: "; ") + "\n" + unresponsiveMessage(app)
    }

    /// The error for a window whose frame could not be read, right after the failed read.
    package static func unavailable(_ target: TargetWindow, file: String = #fileID, line: Int = #line) -> HandError {
        let stalled = target.isUnresponsive
        return HandError(stalled ? unresponsiveMessage(target.appName) : windowUnavailableMessage,
                         code: stalled ? "app_unresponsive" : "window_gone",
                         axError: target.frameError == .success ? nil : target.frameError.rawValue, file: file, line: line)
    }

    package func reset(windowGone: Bool = false) {
        #if GLUE_RUST
        rust?.reset()
        #endif
        HandTiming.mark("hands_reset")
        // Reset revokes this binding even while the cancelled task retains its old panel.
        // Stop keeps the binding so guarded restoration can still return its saved window.
        attachment = nil
        HandTiming.mark("task_cancel_requested")
        task?.cancel()
        resetReply = HandReply(error: windowGone ? Self.goneMessage(acted: acted, appName: observedTarget.flatMap(Self.quitApp)) : "stopped",
                               code: windowGone ? "window_gone" : "stopped")
        if task == nil { finish(resetReply!) }
        store = WindowStateStore()
        stateAttachmentID = UUID().uuidString
        backgroundTextDestination = nil
        backgroundSetDestination = nil
        openedTabs.removeAll()
        retainedPopupOptions = nil
        retainingPopups.removeAll()
        found = nil
        registry = HandRegistry()
        observer?.invalidate()
        observer = nil
        observedTarget = nil
        human?.flush()
        human = nil
    }

    package func stop() {
        #if GLUE_RUST
        rust?.stop()
        #endif
        HandTiming.mark("task_cancel_requested")
        task?.cancel()
        if task == nil { finish(HandReply(error: "stopped", code: "stopped")) }
    }

    /// A detach acknowledgement must follow key release and relay cleanup, not just cancellation.
    @MainActor package func waitUntilFinished() async {
        let running = task
        await running?.value
    }

    package func run(_ request: HandRequest, on attachment: any HandAttachment, reply: @escaping (HandReply) -> Void) {
        let acting = Self.reportsDelivery(request.command)
        if self.reply == nil { human?.flush() }
        guard self.reply == nil else {
            reply(HandReply(error: "a hands request is already running; wait or press Stop", code: "busy").settled(acting: acting)); return
        }
        guard let target = attachment.target else {
            reply(HandReply(error: "this panel is free; drop it on a window to act", code: "no_window").settled(acting: acting)); return
        }
        guard attachment.handConversation.hands else {
            reply(HandReply(error: "hands are off for this panel", code: "hands_off").settled(acting: acting)); return
        }
        refreshedPreflight = false
        actor = request.actor ?? "unknown"
        reader = request.reader ?? actor
        foregroundAtRequestStart = NSWorkspace.shared.frontmostApplication?.processIdentifier
        resultReadBackLater = false
        pressedLinkURL = nil
        windowsAtRequestStart = nil
        audit = request.audit
        let requestID = UUID()
        self.requestID = requestID
        actionStateRequestID = nil
        batching = request.command == "do"
        evidence = HandEvidence()
        batchEvidence = HandBatchEvidence()
        batchStep = 0
        self.reply = reply
        self.attachment = attachment
        // A read that fails before execute() must not report the previous request's actions as its own:
        // `state` on a stalled app printed "ok · clicked …" from the click before it.
        acted = []
        menuSince = nil
        closedMenuInputNote = ""
        attachment.handConversation.acting = true
        task = HandInput.$counter.withValue(HandInput.Counter()) {
            Task { @MainActor in
                await self.runRequest(request, id: requestID, acting: acting, target: target, attachment: attachment)
            }
        }
    }

    @MainActor private func runRequest(_ request: HandRequest, id requestID: UUID, acting: Bool,
                                       target: TargetWindow, attachment: any HandAttachment) async {
        request.audit?.details.foreground = configuration.foregroundControl()
        request.audit?.engine = usesRust ? .rust : .swift
        #if GLUE_RUST
        if let rust {
            observe(target)
            let result = await rust.run(request, window: target, config: configuration, chat: attachment.handConversation)
            finish(result, requestID: requestID)
            return
        }
        #endif
        defer { self.personKeyGuard = nil }
        var windowsBefore: [AXUIElement]?
        var orderBefore: [(number: Int, pid: pid_t, bounds: CGRect)]?
        var keyGuard: PersonKeyGuard?
        do {
            observe(target)
            try check(target)
            if Self.mayOpenWindows(request.command) {
                windowsBefore = Self.appWindows(target.pid)
                if !configuration.foregroundControl() {
                    orderBefore = Self.screenOrder()
                    keyGuard = PersonKeyGuard(person: Self.personKeyWindow(target), target: target, existing: windowsBefore)
                    self.personKeyGuard = keyGuard
                }
            }
            windowsAtRequestStart = windowsBefore
            let text = try await execute(request, target: target, chat: attachment.handConversation)
            HandTiming.mark("execute_finished")
            try check(target)
            let keyNote = (await keyGuard?.finish() ?? "") + closedMenuInputNote + Self.menuInputNote(since: menuSince)
            if Self.mutatesState(request.command) { try checkForeground(target) }
            var value = HandReply(text: text + refreshNote + Self.openedWindows(since: windowsBefore, target: target)
                                  + (await Self.raisedNote(before: orderBefore, target: target)) + keyNote)
            if acting {
                HandTiming.mark("reply_notes_finished")
                value = value.delivered(HandInput.sent == 0 ? .notDelivered
                                        : verified(requestID) ? .deliveredVerified : .deliveredUnverified)
            }
            if batching { value.text = (value.text ?? "") + batchEvidence.summary }
            finish(value, requestID: requestID)
        } catch {
            store.invalidate()
            if actionStateRequestID == requestID {
                windowState?.lastAction?.outcome = error is BackgroundKeyRelay.Handover ? "handedOver" : "unverifiedAfterError"
            }
            // An action that reported an error may still have opened a window; name it too.
            let keyNote = (await keyGuard?.finish() ?? "") + closedMenuInputNote + Self.menuInputNote(since: menuSince)
            let opened = (error is CancellationError ? "" : Self.openedWindows(since: windowsBefore, target: target)
                + (await Self.raisedNote(before: orderBefore, target: target))) + keyNote
            let description = error.localizedDescription
            let unresponsive = description == Self.unresponsiveMessage(target.appName)
            var quit = Self.quitApp(target)
            // An app that is shutting down stops answering before it exits (Weather > Quit Weather).
            if unresponsive, !acted.isEmpty {
                for _ in 0..<10 where quit == nil {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    quit = Self.quitApp(target)
                }
            }
            let message = description == Self.windowUnavailableMessage || (unresponsive && quit != nil)
                ? Self.goneMessage(acted: acted, appName: quit)
                : unresponsive ? Self.unresponsiveMessage(target.appName, acted: acted) : description
            let code = error is CancellationError ? "stopped"
                : description == Self.windowUnavailableMessage || (unresponsive && quit != nil) ? "window_gone"
                : unresponsive ? "app_unresponsive" : Self.failureCode(error)
            var value = HandReply(error: error is CancellationError ? "stopped" : message + opened + refreshNote, code: code, cause: error)
            if acting { value = value.delivered(HandInput.sent == 0 ? .notDelivered : .deliveredUnverified) }
            else { value.retry = .safe }
            if batching, !(error is CancellationError) { value.error = (value.error ?? "") + batchEvidence.summary }
            finish(value, requestID: requestID)
        }
    }

    private var refreshNote: String { refreshedPreflight ? "\nstate was refreshed once before acting" : "" }

    /// Commands whose reply says whether anything reached the app: the acting ones, plus page scripts and
    /// document commands, which can change what they touch.
    package static func reportsDelivery(_ command: String) -> Bool {
        mutatesState(command) || ["js", "paste", "doc"].contains(command)
    }

    package static func failureCode(_ error: Error) -> String {
        if error is CancellationError { return "stopped" }
        if error is POSIXError || error is CocoaError { return "io_error" }
        if error is BackgroundKeyRelay.Handover { return "focus_lost" }
        if let document = error as? DocumentEdit.Failure { return document.code }
        if error is HandAXActionError { return "ax_error" }
        if let text = error as? BackgroundTextRelay.Failure {
            switch text.kind {
            case .ignored, .verificationFailed: return "text_unverified"
            case .multipleNotKept: return "selection_unverified"
            case .unsupported: return "not_a_field"
            case .wrongWindow: return "other_window_focused"
            case .unavailable, .invalidRange, .multipleUnsupported: return "selection_unavailable"
            }
        }
        if let script = error as? BrowserScript.Failure { return script.code }
        if let match = error as? BackgroundTextRelay.TextMatchFailure {
            switch match {
            case .missing: return "not_found"
            case .ambiguous: return "ambiguous"
            case .overlapping: return "invalid_request"
            }
        }
        if let capture = error as? Capture.CaptureError {
            switch capture {
            case .windowNotFound: return "capture_unavailable"
            case .encode: return "capture_encoding"
            }
        }
        return (error as? HandError)?.code ?? "failed"
    }

    // A step's delivery is independent of earlier input. Retry safety applies
    // to the entire batch and still accounts for all previous steps.
    package static func stepReply(_ reply: HandReply, sent: Bool, batchSent: Bool,
                                  evidence: HandEvidence = HandEvidence()) -> HandReply {
        var result = reply.delivered(evidence.delivery(sent: sent, succeeded: reply.ok))
        if batchSent { result.retry = .unsafe }
        return result
    }

    private func captureEvidence() {
        guard let audit else { return }
        audit.details.routes = HandInput.counter.routes
        audit.details.axError = HandInput.counter.axError ?? audit.details.axError
        if evidence.readback != nil { audit.details.verification = "readback" }
        else if evidence.directlyConfirmed { audit.details.verification = "direct" }
        if let start = foregroundAtRequestStart, let front = NSWorkspace.shared.frontmostApplication {
            audit.details.frontChanged = start != front.processIdentifier
        }
    }

    private func verified(_ id: UUID) -> Bool {
        guard actionStateRequestID == id else { return false }
        return batching ? batchEvidence.confirmed : evidence.confirmed
    }

    package static func mayOpenWindows(_ command: String) -> Bool {
        ["click", "key", "press", "type", "select", "set", "drag", "menu", "do"].contains(command)
    }

    private static func appWindows(_ pid: pid_t) -> [AXUIElement] {
        TargetWindow.attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    /// An Info panel or document window can open beside the attached one while the attached
    /// window itself stays unchanged. Name it; acting there still needs an explicit attach.
    private static func openedWindows(since before: [AXUIElement]?, target: TargetWindow) -> String {
        guard let before else { return "" }
        let opened = appWindows(target.pid)
            .filter { window in !CFEqual(window, target.element) && !before.contains { CFEqual($0, window) } }
            .map { (role: TargetWindow.attribute($0, kAXRoleAttribute) as? String,
                    title: TargetWindow.attribute($0, kAXTitleAttribute) as? String) }
        return newWindowNote(app: target.appName, titles: openedWindowTitles(opened))
    }

    /// Finder lists its desktop as an AXScrollArea among its windows, and it reads as a new element after
    /// many actions. Only real windows count; anything else would be named as an untitled window nobody can attach.
    package static func openedWindowTitles(_ opened: [(role: String?, title: String?)]) -> [String] {
        opened.filter { $0.role == kAXWindowRole }.map { $0.title ?? "" }
    }

    package static func newWindowNote(app: String, titles: [String]) -> String {
        guard !titles.isEmpty else { return "" }
        // `glue windows` shows an empty title as nothing, so count untitled windows instead of inventing a name.
        let titled = titles.filter { !$0.isEmpty }
        let untitled = titles.count - titled.count
        var names = titled.prefix(3).map(HandState.quote)
        if titled.count > 3 { names.append("\(titled.count - 3) more") }
        if untitled > 0 { names.append(untitled == 1 ? "1 without a title" : "\(untitled) without a title") }
        if titles.count == 1 {
            return "\n\(app) opened a new window (\(names[0])). It is not attached; run `glue windows` and attach to it to act there."
        }
        return "\n\(app) opened \(titles.count) new windows (\(names.joined(separator: ", "))). None is attached; run `glue windows` and attach the one you want to act in."
    }

    private func finish(_ value: HandReply, requestID: UUID? = nil) {
        if let requestID, self.requestID != requestID { return }
        if let id = self.requestID, actionStateRequestID == id {
            windowState?.lastAction?.requestedChangeObserved = value.delivery == .deliveredVerified
        }
        self.requestID = nil
        batching = false
        pendingTextEdit = nil
        pendingObservation = nil
        if audit?.engine == .swift { captureEvidence() }
        var value = value
        // A closed window replaces the plain "stopped"; what was sent before it still stands.
        if value.error == "stopped", let reset = resetReply, reset.error != "stopped" {
            value.error = reset.error
            value.origin = reset.origin
            value.reason = reset.reason
            value.code = "window_gone"
        }
        resetReply = nil
        let completion = reply
        reply = nil
        task = nil
        if let audit {
            human?.lastAgent = HumanEdits.AgentMark(host: audit.host, wireID: audit.wireID, requestID: audit.id, ended: Date())
        }
        audit = nil
        attachment?.handConversation.acting = false
        attachment = nil
        completion?(value)
    }

    private func check(_ target: TargetWindow, readFrame: Bool = true, file: String = #fileID, line: Int = #line) throws {
        try Task.checkCancellation()
        try checkAttachment(target, readFrame: readFrame, file: file, line: line)
    }

    private func checkAttachment(_ target: TargetWindow, readFrame: Bool = true, file: String = #fileID, line: Int = #line) throws {
        guard attachment?.target === target else { throw HandError(Self.windowUnavailableMessage, code: "window_gone", file: file, line: line) }
        if readFrame, target.screenFrame == nil { throw Self.unavailable(target, file: file, line: line) }
    }

    @MainActor private func checkForeground(_ target: TargetWindow, file: String = #fileID, line: Int = #line) throws {
        guard !configuration.foregroundControl(), foregroundAtRequestStart != target.pid else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == foregroundAtRequestStart else {
            // Everyone keeps using their Mac. Going to another app after `open` sent its keys changes nothing
            // about the result, which `open` reads from the page; the browser raising itself still counts.
            if resultReadBackLater, NSWorkspace.shared.frontmostApplication?.processIdentifier != target.pid { return }
            windowState?.lastAction?.outcome = "foregroundChanged"
            let chromium = WebAccess.isChromiumFamily(target.pid)
            throw Self.foregroundChanged(linkURL: chromium ? pressedLinkURL : nil,
                                         pageDialog: chromium ? newPageDialog(target) : nil, file: file, line: line)
        }
    }

    /// Chrome shows alert, confirm and prompt as a window of its own beside the browser window (AXWindow, subrole
    /// AXUnknown, titled "<origin> says", not modal) and raises the app to do it, even when the page was told to
    /// open it over CDP with no glue call at all. A new non-standard window with a
    /// button that appeared during this request is that dialog; summarize it so the reply says what is waiting.
    @MainActor private func newPageDialog(_ target: TargetWindow) -> String? {
        guard let before = windowsAtRequestStart else { return nil }
        for window in Self.appWindows(target.pid) where !CFEqual(window, target.element) && !before.contains(where: { CFEqual($0, window) }) {
            guard TargetWindow.attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
                  TargetWindow.attribute(window, kAXSubroleAttribute) as? String != kAXStandardWindowSubrole else { continue }
            let summary = BrowserScript.describe(window, title: TargetWindow.attribute(window, kAXTitleAttribute) as? String)
            if summary.contains(" with \"") { return summary }
        }
        return nil
    }

    package static func foregroundChanged(linkURL: String? = nil, pageDialog: String? = nil,
                                          file: String = #fileID, line: Int = #line) -> HandError {
        HandError(foregroundChangedMessage(linkURL: linkURL, pageDialog: pageDialog),
                  code: "foreground_changed", file: file, line: line)
    }

    /// Chromium raises its own window when a pressed link opens a new tab or window (target=_blank,
    /// window.open), and the accessibility tree does not say beforehand which links do (AXLink
    /// exposes AXURL but no target). Name the address and the background way.
    package static func foregroundChangedMessage(linkURL: String?, pageDialog: String? = nil) -> String {
        let base = "the foreground app changed during this background request; an earlier action may have taken effect. Inspect the result before continuing"
        // Answering the dialog from the background leaves the foreground where it is; only showing it raises.
        if let pageDialog, !pageDialog.isEmpty {
            return base + ". The browser raised itself to show a page dialog (\(pageDialog)) — Chrome brings its window forward for an alert, confirm or prompt in the tab on screen, and the page does not show beforehand which controls open one, so this step cannot stay in the background. The dialog is its own window: attach it from glue windows and click one of its buttons, or ask the person which; answering it does not raise the browser again"
        }
        guard let linkURL, !linkURL.isEmpty else { return base }
        return base + ". The browser raised itself after a link was pressed — links that open a new tab or window do that, and the page does not show which ones beforehand. The link points to \(linkURL); to open it in a new tab without raising the browser, use glue open \(HandState.quote(linkURL)) --new-tab"
    }

    @MainActor private func execute(_ request: HandRequest, target: TargetWindow, chat: any HandConversation) async throws -> String {
        let args = request.args
        let flag = { request.flags[$0] == true }
        try request.validate()
        let registry = self.registry
        HandTiming.mark("execute_begin_" + request.command)
        _ = try await HandWalk.perform { registry.prepare(target.pid) }
        HandTiming.mark("prepare_finished")
        try check(target)
        // Set when the action started loading a new page: how long it took, or that it is still loading.
        var navigation = NavigationResult()
        acted = []
        observations = []
        pendingObservation = nil
        if Self.mutatesState(request.command), windowState == nil { _ = try await read(target) }
        let basedOnRevision = windowState?.revision ?? 0
        if Self.mutatesState(request.command) {
            actionStateRequestID = requestID
            windowState?.lastAction = .init(command: request.command, basedOnRevision: basedOnRevision, outcome: "requested")
        }
        switch request.command {
        case "state":
            try check(target)
            let next = try await read(target, full: flag("full"))
            var prefix = ""
            if flag("screenshot") { prefix = "screenshot: \(try await pictureReply(target))\n" }
            if flag("json") {
                state = next
                guard var snapshot = windowState else { throw HandError("window state unavailable", code: "incomplete_state") }
                if !flag("full") { snapshot.capListing() }
                store.remember(reader, visibleIDs: snapshot.coverage.omitted > 0 ? Set(snapshot.elements.map(\.id)) : nil)
                return try commonJSON(snapshot, await readLimits(target, coverage: snapshot.coverage))
            }
            return prefix + listing(next, full: flag("full")) + (await unbuiltPageNote(target))
        case "find":
            let fullReads = store.metrics.fullReads
            var current = try await read(target, full: true, offscreen: true)
            found = current
            func result() async throws -> String {
                guard flag("json") else { return try commonFind(args[0]) }
                let limits = await readLimits(target, coverage: windowState?.coverage)
                return try commonFind(args[0], json: limits)
            }
            do {
                do { return try await result() }
                catch let miss as HandError where miss.code == "not_found" && store.metrics.fullReads == fullReads {
                    // A cached or partial tree cannot establish absence. Refresh once,
                    // without sending input or reusing the previous match numbers.
                    store.invalidate()
                    current = try await read(target, full: true, offscreen: true, force: true)
                    found = current
                    return try await result()
                }
            } catch {
                if current.entries.contains(where: { [kAXPopUpButtonRole, "AXComboBox"].contains($0.role) && $0.content.contains(" expanded") }) {
                    throw HandError(error.localizedDescription + "\nAn expanded menu may not expose its options to accessibility.\n" + (try await verificationPicture(target)), code: (error as? HandError)?.code, wrapping: error)
                }
                let note = await unbuiltPageNote(target)
                if !note.isEmpty { throw HandError(error.localizedDescription + note, code: "page_missing_covered", wrapping: error) }
                throw error
            }
        case "screenshot":
            return try await pictureReply(target, json: flag("json"))
        case "js":
            // Runs in the tab already showing; never opens, closes or switches tabs (that brings the browser forward, hidden or visible).
            try Self.refuseScriptWhileMenuOpen(target)
            let value = try await BrowserScript.run(target: target, body: args[0]).value
            store.invalidate()
            note(chat, "Ran a script in the page")
            return value
        case "doc":
            if args.first?.lowercased() == "save" {
                guard args.count == 1 else { throw HandRequest.invalid("use glue doc save without a destination; Save As is not supported", command: "doc") }
                let document = TargetWindow.attribute(target.element, kAXDocumentAttribute) as? String
                guard document == target.documentAtAttachment else {
                    throw HandError("the document path changed since attachment; no save was sent. Inspect it and attach again", code: "save_source_changed")
                }
                let number = BackgroundKeyRelay.exactNumber(target.element).map(Int.init)
                let value = try await DocumentSave.run(pid: target.pid, windowNumber: number, document: document, windowTitle: target.currentTitle)
                try check(target)
                store.invalidate()
                note(chat, "Saved the existing document through the app's commands")
                return value
            }
            // A paragraph edit through the document's own text area keeps the app's Undo step (TextEdit's
            // Apple Events replacement cannot). Where that route does not apply or the app
            // ignores it (Pages' body keeps its text), the app's Apple Events commands below take the edit.
            if ["paragraph", "text", "append"].contains(args.first?.lowercased() ?? "") {
                let edited: String?
                do { edited = try replaceParagraphThroughAccessibility(args, target: target) } catch { store.invalidate(); throw error }
                if let value = edited {
                    store.invalidate()
                    note(chat, "Replaced a text range through accessibility")
                    return "edited the text range through accessibility (path: accessibility); the attached document's selection moved to the edited range. It now reads:\n" + value
                }
            }
            // Writes through the app's own text, cell and object commands, so the app stays behind (TextEdit, Pages, Word, Numbers, Keynote).
            // A failed reply can follow a completed write. Never retain the pre-write cache in that case.
            defer { if args.first?.lowercased() != "objects" { store.invalidate() } }
            let value = try await DocumentEdit.runReply(args, pid: target.pid, windowNumber: target.exactWindowNumber, windowTitle: target.title)
            if args.first?.lowercased() == "objects" {
                return "objects read through the app's Apple Events commands (path: apple-events), numbered for glue doc move and glue doc size:\n" + value.text
            }
            note(chat, "Edited the document through the app's commands")
            return "edited through the app's Apple Events commands (path: apple-events); no key was typed and the app stayed where it was. " + value.description
        case "paste":
            // The page's own focus check missed the person: with Chrome frontmost the tab still said hasFocus() false
            // and 5 of 5 pastes went in. Refuse while the browser itself is the front app.
            if target.isFrontmost {
                throw HandError("the person is using this browser, so glue did not paste; a paste moves their caret. Wait until they switch to another app", code: "busy")
            }
            try Self.refuseScriptWhileMenuOpen(target)
            defer { store.invalidate() }
            let key = "__gluePaste_" + UUID().uuidString
            var paste = try await BrowserScript.run(target: target, body: BrowserScript.pasteBody(args[0], key: key))
            var result = try BrowserScript.pasteResult(paste.value)
            if result.pending == true {
                // Give an editor that handles paste on its next turn time to take it before looking again.
                try await Task.sleep(nanoseconds: 400_000_000)
                try check(target)
                guard !target.isFrontmost else {
                    throw HandError("The browser came forward while the paste was pending. Check the text before retrying", code: "paste_unverified")
                }
                try Self.refuseScriptWhileMenuOpen(target)
                paste = try await BrowserScript.run(target: target, body: BrowserScript.pasteSettleBody(key: key), tab: paste.tab)
                result = try BrowserScript.pasteResult(paste.value)
            }
            if let reason = result.refused {
                if reason == "focused" {
                    throw HandError("the person has this tab focused, so glue did not paste. Wait until they leave the tab", code: "busy")
                }
                if reason == "no caret" {
                    throw HandError("nothing was pasted. Put the caret in a text field with glue click, then paste again", code: "paste_refused")
                }
                throw HandError("Glue skipped the paste because " + reason, code: "paste_refused")
            }
            guard let path = result.path, result.length == args[0].utf16.count else {
                let reason = result.uncertain ?? "the editor did not return the expected result"
                throw HandError("Glue couldn't confirm the paste because \(reason). Check the text before retrying", code: "paste_unverified")
            }
            let value = paste.value
            if path == .textNode {
                note(chat, "Inserted \(args[0].count) characters into the page directly")
                return value + "\nThe page did not take the paste, so glue inserted the text directly. An editor that saves only its own input will drop it on reload: read the page after a reload before relying on it."
            }
            note(chat, "Pasted \(args[0].count) characters into the page")
            return value + "\nA web editor may show text it does not save. Confirm by reading the page again, after a reload for editors such as Notion. The paste is now the newest step in the editor's undo history (in Notion the person's next ⌘Z removes it before their own typing), so tell them what you pasted."
        case "text":
            if windowState == nil { _ = try await read(target) }
            // A search reads the whole page already; a plain read pages through it.
            let page: Capture.TextPage
            if let query = args.first, !query.isEmpty { page = await Capture.searchPage(target.element, query: query) }
            else { page = await Capture.readablePage(target.element, from: request.from ?? 0) }
            let recorded = store.recordText(page.rendered, source: args.first.map { "AX text query: " + $0 } ?? "AX text query")
            guard flag("json") else { return recorded }
            let limits = await readLimits(target, cutShort: page.cutShort, more: page.nextFrom != nil)
            return try Self.jsonLine(["text": recorded, "query": args.first as Any, "stateToken": windowState?.token as Any,
                                      "complete": limits.complete, "limits": limits.limits,
                                      "truncated": page.nextFrom != nil, "nextFrom": page.nextFrom as Any])
        case "actions":
            _ = try await read(target)
            let names = try actions(await element(args[0], target: target))
            let recorded = store.recordActions(names, id: Int(args[0]) ?? -1)
            guard flag("json") else { return recorded }
            return try Self.jsonLine(["element": Int(args[0]) as Any, "actions": names, "stateToken": windowState?.token as Any])
        case "do":
            let steps = try HandStep.plan(args, foreground: configuration.foregroundControl())
            // An attached sheet holds key focus inside the target, so the batch relay cannot prove focus.
            // Its steps run one by one through the sheet's own controls, as single commands do.
            if !configuration.foregroundControl(), !target.isFrontmost, !WebAccess.isChromiumFamily(target.pid),
               steps.contains(where: { ["key", "type", "menu"].contains($0.words.first ?? "") }),
               !BackgroundKeyRelay.hasAttachedSheet(target),
               let first = steps.first {
                navigation = try await withNativeInputFocus(first.request(), target: target) {
                    try await self.performBatch(steps, request: request, target: target, chat: chat)
                }
            } else {
                navigation = try await performBatch(steps, request: request, target: target, chat: chat)
            }
        default:
            let watch = try await navigationWatch(request, target: target)
            do {
                if !configuration.foregroundControl(), !target.isFrontmost,
                   ["type", "key"].contains(request.command), TableCommand.isNumbers(target.pid),
                   !HandState.documentFormulaEditors(inWindow: target.element).isEmpty {
                    try await withNativeInputFocus(request, target: target) {
                        try await self.perform(request, target: target, chat: chat)
                    }
                } else { try await perform(request, target: target, chat: chat) }
            } catch let error as HandAXActionError {
                windowState?.lastAction?.outcome = "unverifiedAfterError"
                // AX can report an error after an app has already acted (TextEdit Replace All).
                // Preserve the error, but show the settled result instead of implying no effect.
                let current = try await settled(target)
                let changed = state.map { !current.matches($0) } ?? false
                try await observeResult(current, target: target)
                let result = error.localizedDescription + observationLines() + "\n" + listing(current) + (try await relatedWindowState(target)) + "\n" + (try await verificationPicture(target))
                if changed { return "observed changes despite an accessibility error; verify the result.\n" + result }
                throw HandError(result, code: "ax_error", wrapping: error)
            }
            navigation = try await followNavigation(watch, target: target)
        }
        store.invalidate()
        windowState?.lastAction?.outcome = "commandReturned"
        let next = try await settled(target, observedSince: navigation.quietSince, confirmTargets: request.command == "open" && request.flags["new-tab"] == true)
        try await observeResult(next, target: target)
        if request.command == "focus", !target.isFrontmostWindow {
            throw HandError("the attached window lost focus", code: "foreground_changed")
        }
        let result = listing(next) + (navigation.note.map { "\n" + $0 } ?? "")
        return okLine() + observationLines() + "\n" + result + (try await unchangedHint(request.command, result: result, target: target))
    }

    /// Single formula continuations and native batches share the same acquisition
    /// boundary: validate the observed receiver, acquire focus, then compare again.
    @MainActor private func withNativeInputFocus<T>(_ first: HandRequest, target: TargetWindow,
                                                    action: () async throws -> T) async throws -> T {
        let resumesFormula = ["type", "key"].contains(first.command)
        try await preflight(first, target: target, allowingFormulaAcquisition: resumesFormula)
        try requireFormulaInputFocus(target, allowingAcquisition: resumesFormula)
        guard let before = windowState else { throw HandError("window state unavailable", code: "incomplete_state") }
        let editors = HandState.documentFormulaEditors(inWindow: target.element)
        let formulaSelections: [(AXUIElement, NSRange)] = try before.elements.compactMap { entry in
            guard entry.presence == "present", let field = registry.element(entry.id),
                  TargetWindow.attribute(field, kAXSubroleAttribute) as? String == "AXFormulaTextArea",
                  editors.contains(where: { BackgroundKeyRelay.lies(field, in: $0) }) else { return nil }
            return (field, try BackgroundTextRelay(field: field, window: target.element).selection())
        }
        return try await BackgroundKeyRelay(target: target, validateOwnership: { try self.checkKeyRelayOwnership(target) },
            validateRestoration: { try self.checkKeyRelayContext(target) }).runBatch {
            self.store.invalidate()
            try await self.quiet(target, within: 0.4)
            _ = try await self.read(target, force: true)
            guard let current = self.windowState else { throw HandError("window state unavailable", code: "incomplete_state") }
            try WindowStateStore.validate(expected: before, current: current,
                ids: WindowStateStore.dependencies(for: first, expected: before, current: current),
                allowingOwnFocusChange: true, allowingWindowTitleChange: WindowStateStore.allowsWindowTitleChange(first))
            for (field, selection) in formulaSelections {
                guard try BackgroundTextRelay(field: field, window: target.element).selection() == selection else {
                    throw HandError("the formula editor selection changed while acquiring input focus; no action was sent", code: "stale_element")
                }
            }
            self.store.remember(self.reader)
            return try await action()
        }
    }

    @MainActor private func performBatch(_ steps: [HandStep], request: HandRequest,
                                          target: TargetWindow, chat: any HandConversation) async throws -> NavigationResult {
        let runningRequest = requestID
        let audit = request.audit
        for (index, step) in steps.enumerated() {
            audit?.beginStep()
            batchStep = index
            evidence = HandEvidence()
            pendingTextEdit = nil
            let sentBeforeStep = HandInput.sent
            func logStep(_ result: HandReply, action: HandRequest, started: Date) {
                let sent = HandInput.sent
                let reply = Self.stepReply(result, sent: sent != sentBeforeStep, batchSent: sent != 0,
                                           evidence: evidence)
                if let delivery = reply.delivery { batchEvidence.record(delivery) }
                captureEvidence()
                audit?.finish(reply, step: action, index: index + 1, started: started)
            }
            let started = Date()
            if let attachment { audit?.target(attachment) }
            var action = (try? HandRequest.parse(step.words)) ?? HandRequest(command: "invalid", args: [step.source])
            action.actor = action.actor ?? request.actor
            action.callerPID = request.callerPID
            action.reader = request.reader
            action.preparePanelText(request.composePanelHangul == true)
            actor = action.actor ?? "unknown"
            let actedBefore = acted.count
            let observedBefore = observations.count
            do {
                try check(target)
                _ = try step.request()
                let request = action
                let before = index < steps.count - 1 && observer?.available != true ? try await read(target) : nil
                let watch = try await navigationWatch(request, target: target)
                try await perform(request, target: target, chat: chat)
                let navigation = try await followNavigation(watch, target: target)
                try checkForeground(target)
                if index < steps.count - 1 {
                    if request.command == "open", request.flags["new-tab"] == true {
                        try await observeResult(try await settled(target, confirmTargets: true), target: target)
                    } else if observer?.available == true {
                        let start = Date()
                        try await quiet(target, within: 0.4, observedSince: navigation.quietSince)
                        audit?.details.settleMS = Int(Date().timeIntervalSince(start) * 1000)
                        if pendingObservation != nil || pendingDragNote != nil || pendingTextEdit != nil {
                            try await observeResult(try await read(target, force: true), target: target)
                        }
                    } else {
                        try await observeResult(try await settled(target, within: 0.4, changedFrom: before), target: target)
                    }
                } else {
                    windowState?.lastAction?.outcome = "commandReturned"
                    let next = try await settled(target, observedSince: navigation.quietSince, confirmTargets: request.command == "open" && request.flags["new-tab"] == true)
                    try await observeResult(next, target: target)
                    logStep(HandReply(text: acted.dropFirst(actedBefore).joined(separator: "; ") + observationLines(since: observedBefore)), action: action, started: started)
                    return navigation
                }
                _ = try await read(target, force: true)
                store.remember(reader)
                logStep(HandReply(text: acted.dropFirst(actedBefore).joined(separator: "; ") + observationLines(since: observedBefore)), action: action, started: started)
            } catch {
                let code = Self.failureCode(error)
                logStep(HandReply(error: error is CancellationError ? "stopped" : error.localizedDescription, code: code, cause: error),
                        action: action, started: started)
                guard requestID == runningRequest else { throw error }
                // Earlier steps have already acted; report their effects even when this step fails.
                let current: HandState?
                if error is HandAXActionError { current = try? await settled(target) }
                else { current = try? await read(target, allowCancelled: true) }
                guard requestID == runningRequest else { throw error }
                let changed = current.flatMap { next in state.map { !next.matches($0) } } ?? false
                let diff = current.map { listing($0) } ?? "Current window state is unavailable; later batch steps were not sent."
                let reason = error is CancellationError ? "stopped" : error.localizedDescription
                if error is HandAXActionError, changed {
                    throw HandError("batch stopped at step \(index + 1); the window changed despite an accessibility error. Remaining steps were not run.\n\(reason)\n\(diff)\n" + ((try? await verificationPicture(target)) ?? ""), code: code, wrapping: error)
                }
                throw HandError("step \(index + 1) (\(audit?.clean(([action.command] + action.args).joined(separator: " ")) ?? action.command)) failed: \(reason)\(observationLines())\n\(diff)", code: code, wrapping: error)
            }
        }
        return NavigationResult()
    }

    /// The note and picture to add when the last action left accessibility unchanged.
    @MainActor private func unchangedHint(_ command: String, result: String, target: TargetWindow) async throws -> String {
        guard Self.listingUnchanged(result) else { return "" }
        if command == "drag", let backgroundDragNote { return "\n" + backgroundDragNote + "\n" + (try await verificationPicture(target)) }
        if command == "hover", let hoverNote { return "\n" + hoverNote }
        if command == "click", pressedLast {
            return "\nAccessibility information is unchanged; the screen may have changed. Inspect this picture before retrying.\n" + (try await verificationPicture(target))
        }
        if command == "type" {
            return "\nAccessibility information is unchanged; typed content may not be exposed here. Inspect this picture before typing again.\n" + (try await verificationPicture(target))
        }
        return ""
    }

    @MainActor private func perform(_ request: HandRequest, target: TargetWindow, chat: any HandConversation) async throws {
        if request.flags["pointer"] == true { try requireForegroundControl() }
        pendingObservation = nil
        pendingDragNote = nil
        backgroundDragNote = nil
        rewroteSlider = false
        actionSecure = false
        actionSecret = nil
        if ["type", "set"].contains(request.command) {
            markPrivacy(request, target: target)
        }
        try request.validate()
        if Self.mutatesState(request.command) {
            try personKeyGuard?.checkForReclaim()
            try checkForeground(target)
            try BackgroundKeyRelay.validateAccess(to: target)
            try await preflight(request, target: target)
            // State collection can suspend. Recheck the person's window choice before acting,
            // even when the batch just read and remembered their new text or caret.
            try personKeyGuard?.checkForReclaim()
        }
        // Even errors can partially mutate the app. Never let a later read reuse the pre-action view.
        defer { if Self.mutatesState(request.command) { store.invalidate() } }
        let args = request.args
        let flag = { request.flags[$0] == true }
        switch request.command {
        case "wait":
            let ms = args.first.flatMap(Int.init) ?? (args.isEmpty ? 500 : -1)
            note(chat, "Waited \(ms) ms")
            try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            try check(target)
        case "click":
            let right = flag("right"), double = flag("double"), pointer = flag("pointer")
            pressedLast = false
            backgroundTextDestination = nil
            backgroundSetDestination = nil
            // A right-click opens the element's context menu; in a background window AXShowMenu opens the
            // same menu without the real pointer (TextEdit's text area). Its items are then chosen
            // with `glue click N`. Elements without AXShowMenu still take the pointer path below.
            if right, !double, !pointer, !configuration.foregroundControl(), !WebAccess.isChromiumFamily(target.pid),
               !args[0].contains(",") {
                let element = try await element(args[0], target: target)
                try check(target)
                var candidate: AXUIElement? = element, owner: AXUIElement?
                for _ in 0..<3 {
                    guard let node = candidate, HandState.contains(node, in: target) else { break }
                    if actions(node).contains("AXShowMenu") { owner = node; break }
                    candidate = HandState.element(TargetWindow.attribute(node, kAXParentAttribute))
                }
                if let owner {
                    try requireEnabled(owner, id: args[0])
                    // AXShowMenu orders the app's window to the front of the screen, over the frontmost app's
                    // windows (Pages and TextEdit rose over Keynote). That is a raise, so it waits
                    // for foreground control when the person's front app has a window above the target.
                    if Self.raiseWouldCoverFront(target) {
                        throw Self.coverRefusal(target, "Opening this context menu raises the window over the front app's window.")
                    }
                    try await waitForRestingHands("This context menu opens in a background app.")
                    try check(target)
                    do {
                        try perform("AXShowMenu", on: owner)
                    } catch let error as HandAXActionError where error.code == AXError.cannotComplete.rawValue {
                        // Pages answers only after its menu closes, so the call times out while the menu is open;
                        // the check below decides.
                    }
                    var opened = false
                    for _ in 0..<10 where !opened {
                        try await Task.sleep(nanoseconds: 50_000_000)
                        opened = Self.menuOnScreen(pid: target.pid)
                    }
                    guard opened else { throw HandError("element \(args[0]) took the context-menu request but no menu appeared; nothing was chosen", code: "menu_unavailable") }
                    note(chat, "Opened the context menu of \(label(owner))",
                         reply: "opened the context menu of \(named(owner)); choose an item with glue click N")
                    break
                }
            }
            // A file-panel filename looks like a text field, but double-click opens it.
            // The remote panel accepts AXOpen; process-directed pointer clicks are ignored.
            if !right, double, !pointer, !args[0].contains(","),
               let sheet = try nativeDialog(target) {
                let item = try await element(args[0], target: target)
                if HandState.contains(item, inWindow: sheet), actions(item).contains("AXOpen") {
                    try check(target)
                    try requireEnabled(item, id: args[0])
                    try performClosingDialog("AXOpen", on: item, dialog: sheet, target: target)
                    note(chat, "Opened dialog item", reply: "sent the dialog item's open action; inspect the resulting document")
                    break
                }
            }
            if !right, !double, !pointer, !args[0].contains(","),
               let sheet = try nativeDialog(target) {
                let field = try await element(args[0], target: target)
                if Self.isTextRole(field), HandState.contains(field, inWindow: sheet),
                   let (list, item) = Self.selectableListItem(of: field) {
                    try requireEnabled(field, id: args[0])
                    var selectionList = list, selectionItem = item, selectionField = field
                    var status = HandInput.set(selectionList, kAXSelectedChildrenAttribute as CFString, [selectionItem] as CFArray)
                    // A newly populated file column can expose an AXList proxy that advertises
                    // writable selection but rejects the write. Re-resolve the same visible field
                    // inside the focused native sheet before retrying this idempotent selection once.
                    if status == .attributeUnsupported,
                       let refreshed = Self.dialogField(matching: field, in: sheet),
                       let selection = Self.selectableListItem(of: refreshed) {
                        try checkForeground(target)
                        guard let active = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedWindowAttribute)),
                              CFEqual(active, sheet) else {
                            throw HandError("the active dialog changed while resolving the item; no second selection was sent", code: "stale_element")
                        }
                        selectionField = refreshed; selectionList = selection.list; selectionItem = selection.item
                        status = HandInput.set(selectionList, kAXSelectedChildrenAttribute as CFString, [selectionItem] as CFArray)
                    }
                    var confirmed = false
                    for _ in 0..<25 {
                        try check(target)
                        let selected = TargetWindow.attribute(selectionList, kAXSelectedChildrenAttribute) as? [AXUIElement] ?? []
                        if selected.count == 1, selected.contains(where: {
                            CFEqual($0, selectionItem) || HandState.contains(selectionField, inWindow: $0)
                        }) { confirmed = true; break }
                        try await Task.sleep(nanoseconds: 20_000_000)
                    }
                    // An exact single-item readback proves the requested selection.
                    // A setter error alone must not override that verified state.
                    guard confirmed else {
                        throw HandError("the dialog did not confirm item selection (AX \(status.rawValue)); inspect its state before retrying", code: "selection_unverified", axError: status.rawValue)
                    }
                    note(chat, "Selected dialog item", reply: "selected \(named(field)) in the dialog · verified", confirmed: true)
                    break
                }
                if [kAXStaticTextRole, kAXTextFieldRole, kAXImageRole].contains(TargetWindow.attribute(field, kAXRoleAttribute) as? String ?? ""),
                   HandState.contains(field, inWindow: sheet), let row = Self.selectableRow(of: field) {
                    try requireEnabled(field, id: args[0])
                    let status = HandInput.set(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                    var confirmed = false
                    for _ in 0..<25 {
                        try check(target)
                        if TargetWindow.attribute(row, kAXSelectedAttribute) as? Bool == true { confirmed = true; break }
                        try await Task.sleep(nanoseconds: 20_000_000)
                    }
                    guard status == .success, confirmed else {
                        throw HandError("the dialog did not confirm row selection; inspect its state before retrying", code: "selection_unverified")
                    }
                    note(chat, "Selected dialog row", reply: "selected the row of \(named(field)) in the dialog · verified", confirmed: true)
                    break
                }
            }
            // Accessible text uses verified caret/word ranges, including Chromium.
            // Other controls continue through their existing action or pointer paths.
            if !configuration.foregroundControl(), !right, !pointer {
                let location = try await point(args[0], target: target).point
                let hit = args[0].contains(",") ? try await backgroundTextAt(location, target: target) : try await element(args[0], target: target)
                // A grid can select a direct image child through AX without moving the real pointer.
                if !double, let item = hit, !args[0].contains(","),
                   TargetWindow.attribute(item, kAXRoleAttribute) as? String == kAXImageRole,
                   let grid = HandState.element(TargetWindow.attribute(item, kAXParentAttribute)),
                   TargetWindow.attribute(grid, kAXRoleAttribute) as? String == "AXGrid" {
                    var writable = DarwinBoolean(false)
                    if AXUIElementIsAttributeSettable(grid, kAXSelectedChildrenAttribute as CFString, &writable) == .success,
                       writable.boolValue {
                        let selectItem = { () throws -> String in
                            try self.check(target)
                            guard !Self.menuTakesInput(pid: target.pid), HandState.contains(grid, in: target),
                                  HandState.contains(item, in: target),
                                  (TargetWindow.attribute(grid, kAXChildrenAttribute) as? [AXUIElement])?.contains(where: { CFEqual($0, item) }) == true else {
                                throw HandError("the grid or its item changed; no selection was sent", code: "stale_element")
                            }
                            try self.requireEnabled(item, id: args[0])
                            let status = HandInput.set(grid, kAXSelectedChildrenAttribute as CFString, [item] as CFArray)
                            try self.check(target)
                            let selected = TargetWindow.attribute(grid, kAXSelectedChildrenAttribute) as? [AXUIElement] ?? []
                            guard selected.count == 1, CFEqual(selected[0], item) else {
                                throw HandError("the grid did not confirm item selection (AX \(status.rawValue)); inspect its state before retrying", code: "selection_unverified", axError: status.rawValue)
                            }
                            return ""
                        }
                        if !target.isFrontmost { _ = try BackgroundKeyRelay(target: target).run(selectItem) }
                        else { _ = try selectItem() }
                        note(chat, "Selected \(label(item))", reply: "selected the grid item \(named(item)) · verified", confirmed: true)
                        break
                    }
                }
                // A name cell in a table row (Finder's list view) is a text field, but a person's click on an
                // row selects the row, including when it is already selected. An unfocused name cell
                // is not the inline rename editor; trying to place a caret there fails.
                if !WebAccess.isChromiumFamily(target.pid), !double, let field = hit, !args[0].contains(","),
                   TargetWindow.attribute(field, kAXFocusedAttribute) as? Bool != true,
                   let row = Self.selectableRow(of: field),
                   Self.isTextRole(field) || (TargetWindow.attribute(field, kAXRoleAttribute) as? String == kAXImageRole &&
                       HandState.element(TargetWindow.attribute(row, kAXParentAttribute)).flatMap { TargetWindow.attribute($0, kAXRoleAttribute) as? String } == kAXOutlineRole) {
                    guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; no row was selected", code: "menu_open") }
                    let selectRow = { () throws -> String in
                        // Like a click, establish the list as this window's keyboard responder.
                        // Selection alone left Finder's Rename command with no editor to open.
                        var parent = HandState.element(TargetWindow.attribute(row, kAXParentAttribute))
                        for _ in 0..<4 {
                            guard let node = parent else { break }
                            if [kAXOutlineRole, kAXTableRole].contains(TargetWindow.attribute(node, kAXRoleAttribute) as? String ?? "") {
                                _ = HandInput.set(node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                                break
                            }
                            parent = HandState.element(TargetWindow.attribute(node, kAXParentAttribute))
                        }
                        guard HandInput.set(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success,
                              TargetWindow.attribute(row, kAXSelectedAttribute) as? Bool == true else {
                            throw HandError("the list did not confirm selection of element \(args[0]); inspect its state before retrying", code: "selection_unverified")
                        }
                        return ""
                    }
                    if !target.isFrontmost { _ = try BackgroundKeyRelay(target: target).run(selectRow) }
                    else { _ = try selectRow() }
                    note(chat, "Selected the row of \(label(field))", reply: "selected the row of \(named(field)) · verified", confirmed: true)
                    break
                }
                // Finder's column view has no rows: each name is a text field in a group of the column's
                // list. Clicking it selects that item; caret placement fails there (3/3).
                if !WebAccess.isChromiumFamily(target.pid), !double, let field = hit, !args[0].contains(","),
                   Self.isTextRole(field), TargetWindow.attribute(field, kAXFocusedAttribute) as? Bool != true,
                   let (item, list) = Self.columnItem(of: field) {
                    guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; no item was selected", code: "menu_open") }
                    let selectItem = { () throws -> String in
                        _ = HandInput.set(list, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                        let selected = HandInput.set(list, kAXSelectedChildrenAttribute as CFString, [item] as CFArray) == .success
                            ? TargetWindow.attribute(list, kAXSelectedChildrenAttribute) as? [AXUIElement] ?? [] : []
                        guard selected.count == 1, CFEqual(selected[0], item) else {
                            throw HandError("the column did not confirm selection of element \(args[0]); inspect its state before retrying", code: "selection_unverified")
                        }
                        return ""
                    }
                    if !target.isFrontmost { _ = try BackgroundKeyRelay(target: target).run(selectItem) }
                    else { _ = try selectItem() }
                    note(chat, "Selected \(label(field))", reply: "selected the item of \(named(field)) in its column · verified", confirmed: true)
                    break
                }
                if !WebAccess.isChromiumFamily(target.pid), !double, let cell = hit, !args[0].contains(","), TargetWindow.attribute(cell, kAXRoleAttribute) as? String == "AXCell",
                   let table = Self.cellSelectingTable(cell) {
                    guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; no cell was selected", code: "menu_open") }
                    try selectCellThroughKeyRelay(cell, table: table, target: target)
                    backgroundTextDestination = nil
                    note(chat, "Selected \(label(cell))", reply: "selected cell [\(args[0])] · verified; glue type replaces its value, key alt+return edits it", confirmed: true)
                    break
                }
                // A filename is also a text field, but double-click opens it. Only text areas
                // use the word-selection adapter; other double-clicks keep their existing path.
                if let field = hit, Self.isTextRole(field),
                   !double || TargetWindow.attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole {
                    guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; no text cursor was moved", code: "menu_open") }
                    try requireEnabled(field, id: args[0])
                    let relay = BackgroundTextRelay(field: field, window: target.element)
                    if double {
                        if !target.isFrontmost, isTextObject(field) {
                            let entered = try doubleClickTextObject(field, at: location, target: target)
                            backgroundTextDestination = entered.field
                            let selected = entered.selection
                            note(chat, "Double-clicked text object", reply: "double-click sent to the text object; editor selection is \(selected.location)–\(NSMaxRange(selected)). Inspect its state before typing")
                        } else {
                            let selected = try relay.selectWord(at: location)
                            if WebAccess.isChromiumFamily(target.pid) { _ = try relay.focusKeepingSelection() }
                            backgroundTextDestination = field
                            note(chat, "Selected word", reply: "selected word in \(named(field)) at \(selected.location)–\(NSMaxRange(selected)) · verified", confirmed: true)
                        }
                        break
                    }
                    do {
                        try relay.placeCaret(at: location)
                        if WebAccess.isChromiumFamily(target.pid) {
                            // Chromium can accept a caret range without focusing its contenteditable.
                            // A successful click must also leave subsequent typing in this field.
                            _ = try relay.focusKeepingSelection()
                        }
                    } catch let failure as BackgroundTextRelay.Failure where failure.kind == .unsupported && !args[0].contains(",") {
                        // The element's centre is often page margin, not text. Focus it with the selection it
                        // already has rather than guessing a position.
                        let kept = try relay.focusKeepingSelection()
                        backgroundTextDestination = field
                        note(chat, "Focused text field", reply: "focused \(named(field)) keeping its selection at \(kept.location)\(kept.length > 0 ? "–\(NSMaxRange(kept))" : "") · verified. Click a point on the text to move the cursor", confirmed: true)
                        break
                    }
                    backgroundTextDestination = field
                    note(chat, "Moved text cursor", reply: "moved text cursor in \(named(field)) · verified", confirmed: true)
                    break
                }
            }
            if !args[0].contains(",") {
                let element = try await element(args[0], target: target)
                try check(target)
                // Xcode's gutter test diamonds report AXEnabled false yet run their test on a real click;
                // --pointer leaves the call to the app, as a person's click would.
                if !right, !pointer { try requireEnabled(element, id: args[0], pointerHint: true) }
                // Named before acting: a press that loads a page takes the element's attributes with it.
                let shown = named(element), plain = label(element)
                // A real click outside an open menu only closes the menu; an accessibility press went through and
                // left TextEdit's typeface menu tracking, the state that wedged the app once its window was
                // minimized. Refuse like `type` does; --pointer sends the real click.
                if !right, !double, !pointer, Self.menuTakesInput(pid: target.pid), !Self.insideMenu(element) {
                    throw HandError("a menu is open in this app; a real click here would only close it, so nothing was pressed. "
                        + "Choose an item with `glue click N`, or close the menu with `glue key escape`, then click again.", code: "menu_open")
                }
                // A posted right-click raises its window over the app's other windows. The app being in front does
                // not make the window the person's: a Chrome window behind their Notion window came up over it.
                if right, !pointer, !configuration.foregroundControl(), target.isFrontmost, Self.raiseWouldCoverFront(target) {
                    throw HandError(Self.backgroundOnlyMessage + " (This right-click raises the window over the app's front window.)", code: "foreground_required")
                }
                if right, !pointer { try await waitForRestingHands("This right-click opens a context menu.") }
                let canPressDirectly = !right && !double && !pointer && !Self.inFloatingMenu(element, target: target)
                    && actions(element).contains(kAXPressAction) && !Self.isTextRole(element)
                // A web accessibility press dispatches the control's action without a pointer click.
                // Only the pointer path needs Chrome's active-window preparation.
                if !canPressDirectly {
                    try await uncoverWebWindow(target, press: !Self.isTextRole(element))
                }
                var done = (note: "Clicked \(plain)", reply: "clicked \(shown)")
                if !right, !double {
                    pendingObservation = HandObservation.capture(element, id: args[0], requested: nil)
                }
                // Finder's search suggestions are a menu listed as a window of its own; AXPress on its items
                // fails with -25205 and does nothing, while a real click picks the suggestion.
                let floating = !right && !double && !pointer && Self.inFloatingMenu(element, target: target)
                if !right, !double, !pointer, !floating, actions(element).contains(kAXPressAction), !Self.isTextRole(element) {
                    let wasClosed = Self.closedMenu(element)
                    let role = TargetWindow.attribute(element, kAXRoleAttribute) as? String
                    if !configuration.foregroundControl(), role == kAXPopUpButtonRole,
                       TargetWindow.attribute(element, "AXExpanded") as? Bool != true, Self.raiseWouldCoverFront(target) {
                        throw Self.coverRefusal(target, "Opening this pop-up menu raises the window over the front app's window.")
                    }
                    if role == kAXPopUpButtonRole, TargetWindow.attribute(element, "AXExpanded") as? Bool != true {
                        try await waitForRestingHands("This click opens a pop-up menu.")
                    }
                    let valueBefore = TargetWindow.attribute(element, kAXValueAttribute)
                    let sortBefore = Self.sortDirections(beside: element)
                    do {
                        try perform(kAXPressAction, on: element)
                    } catch let error as HandAXActionError {
                        // Create ML's SwiftUI checkboxes answer AXPress with -25205 and toggle anyway;
                        // the error stopped a `do` of three ticks after the first. The box's own value is the proof.
                        // Finder's list-view disclosure triangles do the same and expand anyway.
                        var after: AnyObject?
                        for _ in 0..<4 where !Self.pressToggled(role: role, before: valueBefore, after: after) {
                            try await Task.sleep(nanoseconds: 80_000_000)
                            after = TargetWindow.attribute(element, kAXValueAttribute)
                        }
                        guard Self.pressToggled(role: role, before: valueBefore, after: after) else { throw error }
                        let what = role == kAXRadioButtonRole ? "button" : role == kAXDisclosureTriangleRole ? "disclosure" : "box"
                        observations.append("[\(args[0])] · the app reported accessibility error \(error.code) but the \(what) changed")
                    }
                    pressedLast = true
                    if let sortBefore, try await retrySort(element, before: sortBefore, id: args[0], target: target) {
                        observations.append("[\(args[0])] · accessibility press left the sort as it was; clicked the header with the pointer")
                        pressedLast = false
                    }
                    if wasClosed, try await retryMenuOpen(element, id: args[0], target: target) {
                        observations.append("menu [\(args[0])] · accessibility press left it collapsed; tried one pointer click")
                        pressedLast = false
                    }
                } else if !right, !double, !pointer, !target.isFrontmost, !Self.isTextRole(element),
                          let row = Self.selectableRow(of: element) {
                    // A table in a background window ignores a posted click (Activity Monitor kept its old
                    // selection); selecting the row through accessibility is what the click would do.
                    guard HandInput.set(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success else {
                        throw HandError("could not select the row of element \(args[0]); run `glue focus` and click it again", code: "selection_unverified")
                    }
                    done = ("Selected the row of \(plain)", "selected the row of \(shown)")
                } else {
                    // Numbers' table canvas drops a posted click while the app is in the background and keeps
                    // its old selection, so a following `type` filled the wrong cell. A real
                    // pointer click brings the app forward first, and so does --pointer. Chrome is no
                    // exception: its background window spends a posted click on raising itself and the page
                    // never gets it (the earlier pass was a Playwright window, which keeps focus).
                    if pointer, !target.isFrontmost {
                        try await bringForward(target, app: AXUIElementCreateApplication(target.pid), failure: "no click was sent")
                    }
                    try await click(at: await point(args[0], target: target).point, target: target, right: right, double: double)
                    if right {
                        var opened = false
                        for _ in 0..<10 where !opened {
                            try await Task.sleep(nanoseconds: 50_000_000)
                            opened = Self.menuOnScreen(pid: target.pid)
                        }
                        done.reply = opened ? Self.contextMenuOpenedReply(shown) : "right-clicked \(shown); no context menu appeared"
                    }
                    // A background Chromium window drops the first left click when nothing in it has
                    // focus yet (measured), and a field partly covered by another element
                    // takes the click on the cover; either way it is focused through accessibility.
                    if !right, !double, Self.isTextRole(element) {
                        try await Task.sleep(nanoseconds: 80_000_000)
                        if TargetWindow.attribute(element, kAXFocusedAttribute) as? Bool != true {
                            if actions(element).contains(kAXPressAction) { try? perform(kAXPressAction, on: element) }
                            _ = HandInput.set(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                        }
                    }
                }
                note(chat, done.note, reply: done.reply)
            } else {
                try await uncoverWebWindow(target, press: true, failure: "nothing was clicked")
                let location = try await point(args[0], target: target).point
                try requirePostedPointer(target, at: location)
                try await uncoverWebWindow(target)
                // --pointer was ignored on a point: Keynote's theme chooser behind GarageBand kept its
                // selection and the reply said "ok". As with `click N --pointer`, a real
                // pointer click brings the app forward first.
                if pointer, !target.isFrontmost {
                    try await bringForward(target, app: AXUIElementCreateApplication(target.pid), failure: "no click was sent")
                    try await click(at: location, target: target, right: right, double: double)
                    note(chat, "Clicked \(args[0])")
                } else if let pressed = try await pressElement(at: location, target: target, right: right, double: double) {
                    note(chat, "Clicked \(pressed)")
                } else {
                    try await click(at: location, target: target, right: right, double: double)
                    note(chat, "Clicked \(args[0])")
                    // A background app's collection or canvas drops a posted click (Keynote's theme tiles,
                    // Numbers' table), and accessibility cannot show whether it landed.
                    if !target.isFrontmost, !WebAccess.isChromiumFamily(target.pid) {
                        observations.append("the app is in the background and nothing at this point takes an accessibility press; some views ignore a click until their app is in front. If a screenshot shows no change, repeat with --pointer")
                    }
                }
            }
        case "type":
            if args.count == 2 || (!configuration.foregroundControl() &&
                (!WebAccess.isChromiumFamily(target.pid) || backgroundTextDestination != nil)) {
                guard !flag("enter") else { throw HandError("background text insertion cannot submit a field with Return; nothing was typed. Omit --enter and use an accessible submit button", code: "unsupported") }
                guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open in this app; close it before inserting text", code: "menu_open") }
                if args.count == 1, !target.isFrontmost, let overlay = BackgroundKeyRelay.focusedOverlay(on: target) {
                    // An open formula editor holds the caret; its field lives in the overlay, not the target.
                    let field = try typeIntoOverlay(args[0], overlay: overlay, target: target)
                    note(chat, "Inserted text", reply: "inserted \(args[0].count) characters into \(named(field)) of the app's open editor · verified", confirmed: true)
                    break
                }
                if args.count == 1, !target.isFrontmost, backgroundTextDestination == nil, backgroundSetDestination == nil,
                   let (table, cell) = Self.selectedSpreadsheetCell(target) {
                    let field = try typeIntoSelectedCell(args[0], cell: cell, table: table, target: target)
                    backgroundTextDestination = field
                    markPrivacy(request, target: target, element: field)
                    note(chat, "Inserted text", reply: "typed \(args[0].count) characters into the selected cell, which now holds them in its editor · verified; key return commits, key escape cancels", confirmed: true)
                    break
                }
                let field = try await backgroundTextField(target, id: args.count == 2 ? args[0] : nil)
                // Resolving an explicit field suspends after preflight. Revalidate input
                // ownership at dispatch, before either AX insertion or the key-relay fallback.
                try check(target)
                try personKeyGuard?.checkForReclaim()
                try checkForeground(target)
                try BackgroundKeyRelay.validateAccess(to: target)
                markPrivacy(request, target: target, element: field)
                if !actionSecure {
                    pendingTextEdit = HandTextEdit.capture(field, in: target.element, inserting: args.last!)
                }
                var path = ""
                do {
                    if !target.isFrontmost, WebAccess.isChromiumFamily(target.pid), Self.isWebContent(field),
                       TargetWindow.attribute(field, kAXFocusedAttribute) as? Bool == true {
                        try await typeThroughKeyRelay(args.last!, into: field, target: target)
                        path = " by app-local keys"
                    } else {
                        try BackgroundTextRelay(field: field, window: target.element).insert(args.last!) {
                            try check(target)
                            try personKeyGuard?.checkForReclaim()
                            try checkForeground(target)
                        }
                    }
                } catch let failure as BackgroundTextRelay.Failure where failure.kind == .ignored {
                    try await typeThroughKeyRelay(args.last!, into: field, target: target)
                    path = " by app-local keys"
                }
                backgroundTextDestination = field
                backgroundSetDestination = nil
                note(chat, "Inserted text", reply: "inserted \(args.last!.count) characters into \(named(field))\(path) · verified", confirmed: true)
                break
            }
            let chunks = try Self.unicodeChunks(args[0])
            // An open pop-up menu takes every key: with TextEdit's typeface menu open, `type "zz"` replied
            // "typed" while the menu jumped to fonts starting with Z and the text area stayed empty.
            // Browsers are left out: their suggestion lists open while typing.
            if Self.menuTakesInput(pid: target.pid) {
                throw HandError("a menu is open in this app, so typed keys would go to the menu, not to a field; nothing was typed. "
                    + "Choose an item with `glue click N`, or close the menu with `glue key escape`, then type again.", code: "menu_open")
            }
            try await keyboardFocus(target)
            markPrivacy(request, target: target)
            if !configuration.foregroundControl(), !target.isFrontmost, WebAccess.isChromiumFamily(target.pid),
               !actionSecure, !flag("enter"),
               let field = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedUIElementAttribute)),
               Self.isTextRole(field), HandState.contains(field, in: target) {
                try verifySetDestination(target)
                try await typeThroughKeyRelay(args[0], into: field, target: target)
                backgroundTextDestination = field
                backgroundSetDestination = nil
                note(chat, "Typed text", reply: "typed \(args[0].count) characters into \(named(field)) by app-local keys · verified", confirmed: true)
                break
            }
            // Pin the receiver before the first key. A second field in this
            // window can acquire focus between characters or before Return.
            let app = AXUIElementCreateApplication(target.pid)
            func receiver() -> AXUIElement? {
                HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute))
            }
            let original = receiver().flatMap { Self.isTextRole($0) ? $0 : nil }
            func checkReceiver() throws {
                try check(target)
                try personKeyGuard?.checkForReclaim()
                try checkForeground(target)
                if let original {
                    guard let field = receiver(), CFEqual(field, original), HandState.contains(field, in: target) else {
                        throw HandError("the text field lost focus; input stopped. Inspect the field before retrying", code: "focus_lost")
                    }
                }
            }
            let typedField = original.flatMap { field in
                actionSecure ? nil : BackgroundTextRelay(field: field, window: target.element)
            }
            let planned = try? typedField?.expectedInsertion(args[0])
            if flag("enter"), typedField != nil, planned == nil {
                throw HandError("cannot verify this field's selection. No text or Return was sent", code: "text_unverified")
            }
            if let original, let planned, let role = TargetWindow.attribute(original, kAXRoleAttribute) as? String {
                pendingTextEdit = HandTextEdit(element: original, role: role, expected: planned.expected)
            }
            let destination = typeDestination(target)
            // Clock's timer picker names the hours slider as focused while that slider says AXFocused=false,
            // and the selected minutes slider takes the digits. Keep the siblings' values so the
            // reply can name the one that changed instead of sending the agent to click and type again.
            var siblings: [(element: AXUIElement, value: String?)] = []
            if !destination.isEmpty,
               let focused = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedUIElementAttribute)),
               TargetWindow.attribute(focused, kAXFocusedAttribute) as? Bool == false,
               let parent = HandState.element(TargetWindow.attribute(focused, kAXParentAttribute)) {
                siblings = ((TargetWindow.attribute(parent, kAXChildrenAttribute) as? [AXUIElement]) ?? []).map { ($0, Self.valueText($0)) }
            }
            note(chat, actionSecure ? "Typed \(HandLog.secret(args[0]))" : "Typed \(args[0].count) characters", reply: "typed \(HandState.quote(actionSecure ? HandLog.secret(args[0]) : (args[0].count > 60 ? String(args[0].prefix(59)) + "…" : args[0])))\(flag("enter") ? " + Return" : "")\(destination)")
            var inserted = ""
            for units in chunks {
                try check(target)
                try await keyboardFocus(target)
                try checkReceiver()
                if let typedField, let planned {
                    let prefix = HandTextEdit.progress(before: planned.before, range: planned.range, inserted: inserted)
                    // A window can queue key events faster than the control publishes its caret.
                    // Wait for the preceding edit without replaying it or sending a subsequent key.
                    var ready = false
                    for attempt in 0..<11 {
                        try checkReceiver()
                        if BackgroundTextRelay.exactText(try typedField.text(), prefix.text),
                           try typedField.selection() == prefix.selection {
                            ready = true
                            break
                        }
                        if attempt < 10 { try await Task.sleep(nanoseconds: 15_000_000) }
                    }
                    guard ready else {
                        throw HandError("the text or selection changed during input. No further keys were sent", code: "text_mismatch")
                    }
                    try checkReceiver()
                }
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                    throw HandError("could not create a keyboard event")
                }
                units.withUnsafeBufferPointer {
                    down.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                    up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                }
                try postKeyboard(down, target: target)
                try postKeyboard(up, target: target)
                inserted += String(decoding: units, as: UTF16.self)
                try await Task.sleep(nanoseconds: 4_000_000)
            }
            // Typing on a selected object can open an editor for it: Preview's new text box takes the
            // first key and shows the text in a fresh text area. Then the warning was wrong.
            if !destination.isEmpty, !actionSecure, let last = acted.indices.last {
                func holdsText() -> Bool {
                    guard let field = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedUIElementAttribute)),
                          Self.isTextRole(field) else { return false }
                    return (TargetWindow.attribute(field, kAXValueAttribute) as? String)?.contains(args[0]) == true
                }
                // The editor shows the text a moment after the last key.
                var holds = holdsText()
                for _ in 0..<6 where !holds {
                    try await Task.sleep(nanoseconds: 50_000_000)
                    holds = holdsText()
                }
                if holds { acted[last] = acted[last].replacingOccurrences(of: destination, with: "") + "; it opened a text editor, which now holds the text" }
                else if let index = Self.onlyChanged(before: siblings.map(\.value), after: siblings.map { Self.valueText($0.element) }) {
                    let element = siblings[index].element
                    let id = state?.entries.first(where: { CFEqual($0.element, element) }).map { "[\($0.number)] " } ?? ""
                    acted[last] = acted[last].replacingOccurrences(of: destination, with: "")
                        + Self.focusMismatchNote(name: id + label(element), value: Self.valueText(element) ?? "")
                }
            }
            if flag("enter") {
                if let edit = pendingTextEdit {
                    // Do not submit a partial edit. Return itself cannot be
                    // verified by the value present immediately before it.
                    var matched = false
                    for attempt in 0..<11 {
                        try checkReceiver()
                        if edit.matches(HandObservation.currentValue(edit.element)) == true { matched = true; break }
                        if attempt < 10 { try await Task.sleep(nanoseconds: 20_000_000) }
                    }
                    guard matched else {
                        throw HandError("the field did not confirm the edit; Return was not sent. Inspect the field before retrying", code: "text_unverified")
                    }
                }
                try await keyboardFocus(target)
                try checkReceiver()
                if let edit = pendingTextEdit, edit.matches(HandObservation.currentValue(edit.element)) != true {
                    throw HandError("the edited text changed before Return; Return was not sent", code: "text_unverified")
                }
                pendingTextEdit = nil
                try key("return", target: target)
            }
        case "set":
            let element = try await element(args[0], target: target)
            // Resolving the field can outlive the person's delegation of this window.
            try check(target)
            try personKeyGuard?.checkForReclaim()
            try checkForeground(target)
            try BackgroundKeyRelay.validateAccess(to: target)
            try requireEnabled(element, id: args[0])
            markPrivacy(request, target: target, element: element)
            let role = TargetWindow.attribute(element, kAXRoleAttribute) as? String
            // Numbers can write a named cell without entering keyboard focus. Other spreadsheet
            // cells still use the app-local relay when their tables support exact selection.
            if role == "AXCell", !configuration.foregroundControl(), !target.isFrontmost, !WebAccess.isChromiumFamily(target.pid),
               let table = Self.cellSelectingTable(element) {
                guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; nothing was written", code: "menu_open") }
                let shown: String
                if TableCommand.isNumbers(target.pid) {
                    shown = try await setNumbersCellThroughDocument(args[1], cell: element, table: table, target: target)
                } else {
                    shown = try setCellThroughKeyRelay(args[1], cell: element, table: table, target: target)
                }
                backgroundSetDestination = nil
                backgroundTextDestination = nil
                note(chat, actionSecure ? "Set [\(args[0])] \(HandLog.secret(args[1]))" : "Set \(label(element))",
                     reply: actionSecure ? "set [\(args[0])] \(HandLog.secret(args[1]))" : "set cell [\(args[0])] · the app shows \(HandState.quote(shown)) · verified", confirmed: true)
                break
            }
            // Numbers' Format sidebar Data Format pop-up raises the window to open, so it is refused in the background;
            // the selection's format property is the same setting, and Apple Events name this window by id.
            // The pop-up has no title; state names it from the label beside it, and its help says what it does.
            if role == kAXPopUpButtonRole, TableCommand.isNumbers(target.pid),
               (TargetWindow.attribute(element, kAXHelpAttribute) as? String)?.hasPrefix(TableCommand.dataFormatHelp) == true {
                let result = try await TableCommand.setFormat(args[1], pid: target.pid, windowNumber: target.exactWindowNumber)
                note(chat, "Set data format \(args[1])", reply: TableCommand.formatReply(args[1], result))
                break
            }
            guard role == kAXTextFieldRole || role == kAXTextAreaRole || role == "AXComboBox" || role == kAXIncrementorRole || role == kAXSliderRole
                    || role == DateTimeValue.role else {
                throw HandError("element \(args[0]) is not a field", code: "not_a_field")
            }
            // A date picker takes a date; the request is compared with the picker in the form it draws.
            var date: Date?
            if role == DateTimeValue.role {
                guard let current = TargetWindow.attribute(element, kAXValueAttribute) as? Date,
                      let parsed = DateTimeValue.parse(args[1], replacing: current) else {
                    throw HandError("element \(args[0]) is a date picker; give a time such as \"22:30\" or \"10:30 PM\", a date such as \"2026-10-14\", or both", code: "invalid_request")
                }
                if let why = DateTimeValue.outOfRange(parsed, min: TargetWindow.attribute(element, kAXMinValueAttribute) as? Date,
                                                      max: TargetWindow.attribute(element, kAXMaxValueAttribute) as? Date,
                                                      parts: DateTimeValue.parts(element, date: parsed)) {
                    throw HandError("element \(args[0]) is a date picker; \(why). Nothing was changed", code: "invalid_request")
                }
                date = parsed
            }
            if role == kAXSliderRole, WebAccess.isChromiumFamily(target.pid), !target.isFrontmost {
                // Chrome can retain a range's old AX value after form.reset(). Focusing the
                // control refreshes that value without changing it or raising the window.
                let before = Self.number(TargetWindow.attribute(element, kAXValueAttribute))
                if HandInput.set(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                    try await Task.sleep(nanoseconds: 120_000_000)
                    try check(target)
                    if before != Self.number(TargetWindow.attribute(element, kAXValueAttribute)) {
                        throw HandError("the slider value refreshed after focus; read state before setting it. No value was written", code: "stale_element")
                    }
                }
            }
            let requested = date.map { DateTimeValue.shown($0, parts: DateTimeValue.parts(element, date: $0)) } ?? args[1]
            pendingObservation = actionSecure ? nil : HandObservation.capture(element, id: args[0], requested: requested)
            var settable = DarwinBoolean(false)
            let status = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
            if status == .success { audit?.details.settable = settable.boolValue }
            guard status == .success, settable.boolValue else {
                if role == kAXSliderRole || role == kAXIncrementorRole {
                    // Numbers' Decimals and Keynote's opacity steppers take no value writes, only AXIncrement and
                    // AXDecrement. Step toward a number instead of handing the agent N presses.
                    if let wanted = Double(args[1]), wanted.isFinite,
                       let current = Self.number(TargetWindow.attribute(element, kAXValueAttribute)) {
                        let action = Self.stepAction(current: current, wanted: wanted)
                        if action == nil || actions(element).contains(action!) {
                            if let action {
                                if !(WebAccess.isChromiumFamily(target.pid) && role == kAXSliderRole && Self.isWebContent(element)) {
                                    try await uncoverWebWindow(target, failure: "nothing was stepped")
                                }
                                try await step(element, id: args[0], from: current, to: wanted, with: action, target: target,
                                               why: "takes no value writes")
                            }
                            note(chat, "Set \(label(element))", reply: "set \(named(element))")
                            break
                        }
                    }
                    let adjustments = ["AXIncrement", "AXDecrement"].filter { actions(element).contains($0) }
                    let next = adjustments.isEmpty
                        ? "run `glue actions \(args[0])` to inspect supported actions, or focus the window and drag the visible slider"
                        : adjustments.map { "`glue press \(args[0]) \($0)`" }.joined(separator: " or ")
                    throw HandError("element \(args[0]) does not allow direct value writes; use \(next). Read its value after adjusting", code: "value_not_settable", axError: status.rawValue)
                }
                throw HandError("element \(args[0]) has no settable value; click it and use glue type", code: "value_not_settable", axError: status.rawValue)
            }
            // A local document paragraph can expose an addressed selection write even
            // when its app-level focused group still names another document. This
            // route never acquires keyboard focus and never relaxes the key proof.
            if !configuration.foregroundControl(), !target.isFrontmost,
               try replaceWholeTextThroughAccessibility(args[1], field: element, target: target) {
                backgroundSetDestination = nil
                backgroundTextDestination = element
                note(chat, actionSecure ? "Set [\(args[0])] \(HandLog.secret(args[1]))" : "Set \(label(element))",
                     reply: actionSecure ? "set [\(args[0])] \(HandLog.secret(args[1]))" : "set \(named(element)) through accessibility · verified", confirmed: true)
                break
            }
            let value = try date.map { $0 as CFDate } ?? Self.accessibilityValue(args[1], role: role ?? "")
            // Chromium web text fields accept AXValue in a covered window; range inputs may
            // need the AXIncrement/AXDecrement fallback below. Neither path needs a raise.
            // Keep the normal readback verification; do not raise the browser before this write.
            if !(WebAccess.isChromiumFamily(target.pid)
                 && (Self.isTextRole(element) || role == kAXSliderRole) && Self.isWebContent(element)) {
                try await uncoverWebWindow(target, failure: "nothing was written")
            }
            // AppKit tells the app about a new field value only through the active field editor: an unfocused
            // search field shows the text but never searches (Dictionary, fixture).
            if (target.isFrontmost || configuration.foregroundControl()), Self.focusesBeforeSet(role: role, focused: TargetWindow.attribute(element, kAXFocusedAttribute) as? Bool) {
                // A field in a window that is not key never gets the field editor: with Pages' Find & Replace
                // key, the font size field showed "18" while the selection kept 11 pt, and the stale value was
                // applied later when the panel closed.
                if !WebAccess.isChromiumFamily(target.pid) {
                    let registry = self.registry
                    let app = try await HandWalk.perform { registry.app(target.pid) }
                    try await raiseOverFloatingPanel(target, app: app)
                }
                _ = HandInput.set(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                try await Task.sleep(nanoseconds: 60_000_000)
                try check(target)
            }
            // Chromium contenteditable accepts AXValue without an input event, leaving the
            // page's saved model unchanged. Replace web text through the existing key relay.
            if !configuration.foregroundControl(), !target.isFrontmost,
               WebAccess.isChromiumFamily(target.pid), Self.isTextRole(element), Self.isWebContent(element) {
                guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; nothing was written", code: "menu_open") }
                // Set replaces the whole field, so focusing may move its previous caret.
                // The key relay below establishes and verifies the full replacement range.
                guard HandInput.set(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
                    throw HandError("the field could not be focused; nothing was written", code: "focus_lost")
                }
                try checkKeyRelayOwnership(target)
                // Select the whole field only after the window holds app-local key focus: some editors cannot
                // confirm a selection before it (Obsidian's CodeMirror) and others reset it on that transition
                // (VS Code's textarea). The relay selects and verifies the full range there.
                backgroundTextDestination = try await typeThroughKeyRelay(args[1], into: element, target: target, replacingWholeField: true)
                backgroundSetDestination = nil
                note(chat, actionSecure ? "Set [\(args[0])] \(HandLog.secret(args[1]))" : "Set \(label(element))",
                     reply: actionSecure ? "set [\(args[0])] \(HandLog.secret(args[1]))" : "set \(named(element)) by app-local keys")
                break
            }
            let numberBefore = Self.number(TargetWindow.attribute(element, kAXValueAttribute))
            let focusedWindow = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedWindowAttribute))
            let sheet = focusedWindow.flatMap { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXSheetRole ? $0 : nil }
            let written: AXError
            if !configuration.foregroundControl(), let sheet, Self.isTextRole(element) {
                guard HandState.contains(sheet, in: target), BackgroundTextRelay.belongs(element, to: sheet) else {
                    throw HandError("that field is outside the active dialog; nothing was written", code: "outside_dialog")
                }
                backgroundSetDestination = nil
                backgroundTextDestination = element
                written = HandInput.set(element, kAXValueAttribute as CFString, value)
            } else if !configuration.foregroundControl(), !target.isFrontmost,
                      role == kAXTextAreaRole,
                      let parent = HandState.element(TargetWindow.attribute(element, kAXParentAttribute)),
                      TargetWindow.attribute(parent, kAXRoleAttribute) as? String == "AXLayoutItem",
                      let canvas = HandState.element(TargetWindow.attribute(parent, kAXParentAttribute)),
                      TargetWindow.attribute(canvas, kAXRoleAttribute) as? String == "AXLayoutArea" {
                // Canvas text in a layout item is a placeholder until AXPress opens its editor (Keynote).
                // AXValue on the placeholder reports success without updating the document.
                try checkKeyRelayOwnership(target)
                let focused = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedUIElementAttribute))
                let alreadyEditing = focused.map { CFEqual($0, element) } == true
                    && TargetWindow.attribute(element, kAXFocusedAttribute) as? Bool == true
                    && TargetWindow.attribute(element, kAXSelectedTextRangeAttribute) != nil
                if !alreadyEditing {
                    guard actions(element).contains("AXPress"),
                          HandInput.perform(element, "AXPress" as CFString) == .success else {
                        throw HandError("the slide text editor could not be opened; no text was written", code: "editor_unavailable")
                    }
                }
                try await Task.sleep(nanoseconds: 60_000_000)
                try checkKeyRelayOwnership(target)
                // An unselected canvas item uses the first press to select the object. Only
                // after focus is confirmed on that exact selected parent can another advertised
                // press enter its text editor. Keep the editor identity checks below unchanged.
                if !alreadyEditing,
                   let selected = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedUIElementAttribute)),
                   CFEqual(selected, parent), HandState.contains(parent, in: target),
                   TargetWindow.attribute(parent, kAXSelectedAttribute) as? Bool == true,
                   actions(element).contains("AXPress") {
                    try checkKeyRelayOwnership(target)
                    guard HandInput.perform(element, "AXPress" as CFString) == .success else {
                        throw HandError("the selected canvas text editor could not be opened; no text was written", code: "editor_unavailable")
                    }
                    try await Task.sleep(nanoseconds: 60_000_000)
                    try checkKeyRelayOwnership(target)
                }
                guard let field = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedUIElementAttribute)),
                      Self.isTextRole(field), HandState.contains(field, in: target),
                      BackgroundTextRelay.belongs(field, to: parent),
                      TargetWindow.attribute(field, kAXFocusedAttribute) as? Bool == true else {
                    throw HandError("the opened editor does not belong to the selected slide text; no text was written", code: "stale_element")
                }
                backgroundSetDestination = nil
                backgroundTextDestination = nil
                // Replace within the exact editor while its window has app-local key focus.
                pendingObservation = actionSecure ? nil : HandObservation.capture(field, id: args[0], requested: requested)
                backgroundTextDestination = try await typeThroughKeyRelay(args[1], into: field, target: target, replacingWholeField: true)
                note(chat, "Set slide text", reply: "set slide text by app-local keys · verified", confirmed: true)
                break
            } else if !configuration.foregroundControl(), !target.isFrontmost,
                      AppTraits.uses(.qt, pid: target.pid), role == kAXTextAreaRole {
                // Qt's accessibility bridge shows an AXValue edit without passing it through the editor's
                // document: the modified state resets and Save stays disabled (Qt Creator).
                // The readback matches, so nothing after the write can tell. Use the exact editor's keys.
                backgroundSetDestination = nil
                backgroundTextDestination = nil
                backgroundTextDestination = try await typeThroughKeyRelay(args[1], into: element, target: target, replacingWholeField: true)
                note(chat, "Set \(target.appName) text", reply: "set \(target.appName) text by app-local keys · verified", confirmed: true)
                break
            } else if !configuration.foregroundControl(), !target.isFrontmost,
               !WebAccess.isChromiumFamily(target.pid), Self.isTextRole(element) {
                // A value write alone can leave the document as first responder. Establish the
                // field editor locally, without activating the foreground application.
                backgroundSetDestination = element
                backgroundTextDestination = nil
                let before = TargetWindow.attribute(element, kAXValueAttribute) as? String
                var declined: String?
                var result = AXError.failure
                _ = try BackgroundKeyRelay(target: target, validateOwnership: {
                    try self.checkKeyRelayOwnership(target)
                }, validateRestoration: { try self.checkKeyRelayContext(target) }).run {
                    _ = HandInput.set(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    Thread.sleep(forTimeInterval: 0.06)
                    // Some text areas accept AXFocused but keep another field as the
                    // responder. Their advertised press can establish this destination
                    // before attempting the value write; its return value is not proof.
                    if !self.setDestinationConfirmed(target, directWebValue: true),
                       role == kAXTextAreaRole, self.actions(element).contains(kAXPressAction),
                       let before, TargetWindow.attribute(element, kAXValueAttribute) as? String == before {
                        try self.checkKeyRelayOwnership(target)
                        guard HandState.contains(element, in: target) else { throw BackgroundTextRelay.Failure(.wrongWindow) }
                        let status = HandInput.perform(element, kAXPressAction as CFString)
                        for _ in 0..<25 where status == .success {
                            Thread.sleep(forTimeInterval: 0.02)
                            try self.checkKeyRelayOwnership(target)
                            guard TargetWindow.attribute(element, kAXValueAttribute) as? String == before else {
                                throw BackgroundTextRelay.Failure(.verificationFailed)
                            }
                            if self.setDestinationConfirmed(target, directWebValue: true) { break }
                        }
                    }
                    guard self.setDestinationConfirmed(target, directWebValue: true) else {
                        declined = "focus was not confirmed"
                        return ""
                    }
                    // Focus and its readback can outlive the person's delegation.
                    try self.checkKeyRelayOwnership(target)
                    result = HandInput.set(element, kAXValueAttribute as CFString, value)
                    return ""
                }
                if declined == nil, result != .success { declined = "was refused (\(result.rawValue))" }
                if declined == nil, date == nil, let before, before != args[1],
                   await Self.valueStayed(element, at: before) { declined = "was accepted but left the value unchanged" }
                if let declined {
                    // Apps that never confirm this focus (BBEdit keeps AXFocused false; LibreOffice reports its
                    // document group), refuse the write, or answer success and keep the old value (BBEdit,
                    // Writer, Calc grid cells) all leave the field as it was. The same request goes
                    // through the window's own keys, with that route's full destination proof.
                    NSLog("hands: set value write %@; writing through the window's own keys", declined)
                    try check(target)
                    backgroundSetDestination = nil
                    let cell = try await setThroughWindowKeys(args[1], field: element, target: target)
                    backgroundTextDestination = cell ? nil : element
                    note(chat, actionSecure ? "Set [\(args[0])] \(HandLog.secret(args[1]))" : "Set \(label(element))",
                         reply: actionSecure ? "set [\(args[0])] \(HandLog.secret(args[1]))" : "set \(named(element)) by app-local keys · verified", confirmed: true)
                    break
                }
                written = result
                if written == .success { backgroundTextDestination = element }
            } else {
                written = HandInput.set(element, kAXValueAttribute as CFString, value)
            }
            guard written == .success else {
                // Preview's PDF form fields call the value settable, then fail every write (-25200).
                let next = role == kAXSliderRole || role == kAXIncrementorRole
                    ? "run `glue actions \(args[0])` to step it instead" : "click it and use glue type"
                throw HandError("the app refused a value for element \(args[0]) (accessibility error \(written.rawValue)); \(next)", code: "ax_error", axError: written.rawValue)
            }
            if role == kAXSliderRole || role == kAXIncrementorRole, let wanted = Double(args[1]), let numberBefore,
               Self.isWebContent(element) {
                try await stepIfIgnored(element, id: args[0], from: numberBefore, to: wanted, target: target)
            } else if role == kAXSliderRole || role == kAXIncrementorRole, let wanted = Double(args[1]), let numberBefore {
                try await rewriteWhileApproaching(element, id: args[0], value: value, from: numberBefore, to: wanted, target: target)
            }
            note(chat, actionSecure ? "Set [\(args[0])] \(HandLog.secret(args[1]))" : "Set \(label(element))",
                 reply: actionSecure ? "set [\(args[0])] \(HandLog.secret(args[1]))" : "set \(named(element))")
        case "key":
            // Numbers' ⌥-arrow row and column shortcuts run as its own Apple Events commands on this window's
            // selection, so they also work while another Numbers document is main.
            if TableCommand.isNumbers(target.pid), let action = TableCommand.action(key: args[0]) {
                let shown = try await TableCommand.run(action, pid: target.pid, windowNumber: target.exactWindowNumber)
                note(chat, "Ran \(action.rawValue)", reply: TableCommand.reply(action, shown))
                break
            }
            if !configuration.foregroundControl(),
               (!WebAccess.isChromiumFamily(target.pid) || ["escape", "esc"].contains(args[0].lowercased())),
               let handled = try await BackgroundKeyRelay.handleSheetKey(args[0], target: target) {
                note(chat, "Used dialog control", reply: handled.text, confirmed: handled.confirmed)
                break
            }
            // A selected spreadsheet cell is not a text editor. Backspace clears its value,
            // using the same exact-cell targeting and readback as `set N ""`.
            if !configuration.foregroundControl(), !target.isFrontmost, !WebAccess.isChromiumFamily(target.pid),
               ["backspace", "delete"].contains(args[0].lowercased()),
               BackgroundKeyRelay.focusedOverlay(on: target) == nil,
               let (table, cell) = Self.selectedSpreadsheetCell(target) {
                guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; no cell was cleared", code: "menu_open") }
                let shown: String
                if TableCommand.isNumbers(target.pid) {
                    shown = try await setNumbersCellThroughDocument("", cell: cell, table: table, target: target)
                } else {
                    shown = try setCellThroughKeyRelay("", cell: cell, table: table, target: target)
                }
                guard shown.isEmpty else { throw HandError("the cell did not become empty; inspect it before retrying", code: "text_unverified") }
                backgroundSetDestination = nil
                backgroundTextDestination = nil
                note(chat, "Cleared selected cell", reply: "cleared the selected cell · verified", confirmed: true)
                break
            }
            if !configuration.foregroundControl(), !WebAccess.isChromiumFamily(target.pid),
               ["cmd+a", "command+a", "backspace"].contains(args[0].lowercased()),
               // An open formula editor takes these keys itself; its field is not in the target window.
               target.isFrontmost || BackgroundKeyRelay.focusedOverlay(on: target) == nil {
                guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; no text selection or deletion was made", code: "menu_open") }
                let field = try await backgroundTextField(target)
                // Selection/deletion changes the person's editing state just as typing does.
                try check(target)
                try personKeyGuard?.checkForReclaim()
                try checkForeground(target)
                try BackgroundKeyRelay.validateAccess(to: target)
                let relay = BackgroundTextRelay(field: field, window: target.element)
                if args[0].lowercased() == "backspace" {
                    // backspace() leaves the character it meant to delete selected when the write is ignored.
                    do {
                        try relay.backspace {
                            // AX selection verification is synchronous; recheck ownership
                            // before deleting the selection that is current after that wait.
                            try check(target)
                            try personKeyGuard?.checkForReclaim()
                            try checkForeground(target)
                            try BackgroundKeyRelay.validateAccess(to: target)
                        }
                    } catch let failure as BackgroundTextRelay.Failure where failure.kind == .ignored {
                        try await typeThroughKeyRelay("", into: field, target: target)
                    }
                } else { try relay.selectAll() }
                backgroundTextDestination = field
                note(chat, "Edited text selection", reply: "\(args[0]) in \(named(field)) · verified", confirmed: true)
                break
            }
            if !configuration.foregroundControl(), !target.isFrontmost, !WebAccess.isChromiumFamily(target.pid) {
                // Escape is how a person dismisses a context menu; the open menu in the window takes AXCancel.
                if args[0].lowercased() == "escape", Self.menuTakesInput(pid: target.pid) {
                    let menus = try await HandWalk.perform { () -> [AXUIElement] in
                        var found: [AXUIElement] = []
                        Capture.walk(target.element, budget: 2_000, seconds: 0.5) { node, attributes, _ in
                            if attributes.role == kAXMenuRole { found.append(node); return false }
                            return true
                        }
                        return found
                    }
                    for menu in menus where actions(menu).contains(kAXCancelAction) { try? perform(kAXCancelAction, on: menu) }
                    for _ in 0..<20 where Self.menuTakesInput(pid: target.pid) { try await Task.sleep(nanoseconds: 25_000_000) }
                    guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open outside the attached window and did not close; no key was sent", code: "menu_open") }
                    note(chat, "Closed the menu", reply: "closed the open menu · verified", confirmed: true)
                    break
                }
                guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; no key was sent", code: "menu_open") }
                let relay = try BackgroundKeyRelay(target: target)
                let title = try relay.run {
                    if Self.requiresFieldDestination(args[0]) { try self.verifySetDestination(target) }
                    return try key(args[0], target: target, background: relay)
                }
                if ["tab", "shift+tab", "return", "enter", "escape", "esc"].contains(args[0].lowercased()) {
                    backgroundSetDestination = nil
                    backgroundTextDestination = nil
                }
                note(chat, "Sent \(title)", reply: "sent \(title) to the background window; inspect its state to confirm the result")
                break
            }
            // An Electron editor whose window names one existing local file for its focused editor (VS Code)
            // saves through that exact editor window, not a browser Save As dialog. Keep this separate from
            // browser keys and recheck the editor/file on every relay dispatch. A window that names no such
            // file (a browser page, a notes app) keeps the browser key routes below.
            if !configuration.foregroundControl(), !target.isFrontmost, WebAccess.isChromiumFamily(target.pid),
               ["cmd+s", "command+s"].contains(args[0].lowercased()),
               let field = try? await backgroundTextField(target),
               let document = try? Self.localEditorDocument(field: field, target: target) {
                func localDocument() throws -> String { try Self.localEditorDocument(field: field, target: target) }
                func validateSave() throws {
                    guard !Self.menuTakesInput(pid: target.pid), try self.nativeSheet(target) == nil,
                          TargetWindow.attribute(target.element, kAXModalAttribute) as? Bool != true else {
                        throw HandError("a menu or dialog is open; no save key was sent", code: "input_blocked")
                    }
                    guard try localDocument() == document else { throw HandError("the local editor changed; no save key was sent", code: "document_changed") }
                    try self.checkKeyRelayOwnership(target)
                }
                try validateSave()
                let relay = try BackgroundKeyRelay(target: target, validateOwnership: { try validateSave() })
                let title = try relay.run { try key(args[0], target: target, background: relay) }
                note(chat, "Sent \(title)", reply: "sent \(title) to the background local editor; inspect the file to confirm the save")
                break
            }
            // Tab switching and history navigation address the browser window, not its focused page control.
            // Keep modal/menu and exact-window checks; never activate or raise the app.
            if !configuration.foregroundControl(), !target.isFrontmost, WebAccess.isChromiumFamily(target.pid),
               (["ctrl+tab", "control+tab", "ctrl+shift+tab", "control+shift+tab",
                 "cmd+[", "command+[", "cmd+]", "command+]"] +
                ["cmd", "command"].flatMap { modifier in (1...9).map { "\(modifier)+\($0)" } }).contains(args[0].lowercased()) {
                guard !Self.menuTakesInput(pid: target.pid), try nativeSheet(target) == nil else {
                    throw HandError("a menu or dialog is open; no browser navigation key was sent", code: "input_blocked")
                }
                let relay = try BackgroundKeyRelay(target: target)
                let title = try relay.run { try key(args[0], target: target, background: relay) }
                backgroundTextDestination = nil
                backgroundSetDestination = nil
                note(chat, "Sent \(title)", reply: "sent \(title) to the background browser window; inspect its selected tab and page to confirm the result")
                break
            }
            if !configuration.foregroundControl(), !target.isFrontmost, WebAccess.isChromiumFamily(target.pid),
               (["cmd+z", "command+z", "cmd+shift+z", "command+shift+z"] +
                ["cmd", "command"].flatMap { modifier in
                    ["left", "right", "up", "down"].flatMap { direction in
                        ["\(modifier)+\(direction)", "\(modifier)+shift+\(direction)"]
                    }
                }).contains(args[0].lowercased()) {
                guard !Self.menuTakesInput(pid: target.pid), try nativeSheet(target) == nil else {
                    throw HandError("a menu or dialog is open; no text editing key was sent", code: "input_blocked")
                }
                let field = try await backgroundTextField(target)
                let relay = try BackgroundKeyRelay(target: target)
                let title = try relay.run {
                    guard Self.isTextRole(field),
                          TargetWindow.attribute(field, kAXFocusedAttribute) as? Bool == true,
                          HandState.contains(field, in: target) else {
                        throw HandError("the text field lost focus; no text editing key was sent", code: "focus_lost")
                    }
                    return try key(args[0], target: target, background: relay)
                }
                backgroundTextDestination = nil
                backgroundSetDestination = nil
                note(chat, "Sent \(title)", reply: "sent \(title) to the background text field; inspect its state to confirm the result")
                break
            }
            if !configuration.foregroundControl(), !target.isFrontmost, WebAccess.isChromiumFamily(target.pid),
               ["cmd+a", "command+a"].contains(args[0].lowercased()) {
                let field = try await backgroundTextField(target)
                let text = BackgroundTextRelay(field: field, window: target.element)
                let relay = try BackgroundKeyRelay(target: target)
                _ = try relay.run {
                    guard TargetWindow.attribute(field, kAXFocusedAttribute) as? Bool == true,
                          HandState.contains(field, in: target) else { throw HandError("the text field lost focus; no key was sent", code: "focus_lost") }
                    _ = try self.key(args[0], target: target, background: relay)
                    let all = NSRange(location: 0, length: (try text.text() as NSString).length)
                    for _ in 0..<10 where (try? text.selection()) != all { Thread.sleep(forTimeInterval: 0.02) }
                    guard try text.selection() == all else { throw BackgroundTextRelay.Failure(.verificationFailed) }
                    return ""
                }
                backgroundTextDestination = field
                note(chat, "Selected all text", reply: "selected all text in \(named(field)) · verified", confirmed: true)
                break
            }
            if !configuration.foregroundControl(), !target.isFrontmost, WebAccess.isChromiumFamily(target.pid),
               !args[0].lowercased().split(separator: "+").contains(where: { ["cmd", "command"].contains(String($0)) }) {
                // Chrome reports DOM focus on the control while AXFocusedUIElement is absent
                // for its inactive app. Address its exact window, then check the live control.
                let relay = try BackgroundKeyRelay(target: target)
                let title = try relay.run {
                    let focused = (self.state?.entries ?? []).map(\.element).filter {
                        TargetWindow.attribute($0, kAXFocusedAttribute) as? Bool == true &&
                        TargetWindow.attribute($0, kAXRoleAttribute) as? String != kAXWindowRole &&
                        HandState.contains($0, in: target)
                    }
                    guard !focused.isEmpty else { throw HandError("this window has no confirmed focused control; no key was sent", code: "no_focus") }
                    let keyName = args[0].lowercased().split(separator: "+").last.map(String.init) ?? ""
                    if ["up", "down", "space", "return", "enter"].contains(keyName),
                       focused.contains(where: { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXPopUpButtonRole }),
                       Self.raiseWouldCoverFront(target) {
                        throw Self.coverRefusal(target, "This key opens a pop-up over the front app.")
                    }
                    if ["up", "down", "space", "return", "enter"].contains(keyName),
                       focused.contains(where: { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXPopUpButtonRole }) {
                        // The key goes out inside the relay, which cannot wait, so busy hands refuse at once.
                        if !configuration.foregroundControl() {
                            guard Self.personHandsResting() else { throw HandError(Self.handsBusyRefusal("This key opens a pop-up menu."), code: "busy") }
                            self.menuSince = Date()
                        }
                    }
                    return try self.key(args[0], target: target, background: relay)
                }
                backgroundSetDestination = nil
                backgroundTextDestination = nil
                note(chat, "Sent \(title)", reply: "sent \(title) to the background window; inspect its state to confirm the result")
                break
            }
            try await uncoverWebWindow(target, shortcut: args[0].lowercased().contains("cmd+") && args[0].lowercased() != "cmd+a", failure: "no key was sent")
            try await keyboardFocus(target, windowSuffices: true)
            if args[0].lowercased() == "cmd+a", try await selectAllInFocusedField(target) {
                note(chat, "Pressed ⌘A")
            } else if WebAccess.isChromiumFamily(target.pid), let chosen = try chooseChromiumMenuShortcut(args[0], target: target) {
                // A ⌘ shortcut posted to Chrome's process answered ok and did nothing on one test Mac even with
                // the window in front (⌘R, ⌘[ and ⌘] 0/9). The menu item the
                // shortcut stands for is the same command and either runs or refuses.
                note(chat, "Chose \(chosen.titles.joined(separator: " › ")) (\(chosen.glyphs))",
                     reply: "chose \(HandState.quote(chosen.titles.joined(separator: " > "))), the menu item for \(chosen.glyphs)")
            } else {
                let title = try key(args[0], target: target)
                note(chat, "Pressed \(title)")
            }
        case "scroll":
            let pages = args.count == 3 ? Double(args[2]) : 1
            guard let pages, pages.isFinite, pages > 0 else { throw HandError("scroll pages must be a number greater than 0", code: "invalid_request") }
            let location = try await point(args[0], target: target)
            try check(target)
            // A page is what the scrolling container shows, not the height of the element named.
            var pageHeight = location.height
            if !args[0].contains(","), let window = target.screenFrame {
                var current: AXUIElement? = try await element(args[0], target: target)
                var container: CGRect?
                for _ in 0..<40 {
                    guard let node = current else { break }
                    let role = TargetWindow.attribute(node, kAXRoleAttribute) as? String
                    if role == kAXScrollAreaRole || role == "AXWebArea", let frame = HandState.frame(node) {
                        container = frame
                        break
                    }
                    current = HandState.element(TargetWindow.attribute(node, kAXParentAttribute))
                }
                pageHeight = Self.scrollPageHeight(container: container, window: window, element: location.height,
                                                   content: contentBounds(target, window: window).height)
            }
            let distance = min(Double(Int32.max), Double(pageHeight) * 0.85 * pages)
            let vertical = args[1] == "up" ? distance : args[1] == "down" ? -distance : 0
            let horizontal = args[1] == "left" ? distance : args[1] == "right" ? -distance : 0
            try requirePostedPointer(target, at: location.point)
            // Address Chromium's wheel event to the attached window without raising it.
            if !WebAccess.isChromiumFamily(target.pid) {
                try await uncoverWebWindow(target, failure: "nothing was scrolled")
            }
            let event = try scrollEvent(at: location.point, window: try windowRecord(target, at: location.point), vertical: vertical, horizontal: horizontal)
            event.send(toPid: target.pid)
            note(chat, "Scrolled \(args[1])")
        case "press":
            let element = try await element(args[0], target: target)
            try check(target)
            try requireEnabled(element, id: args[0])
            guard actions(element).contains(args[1]) else { throw HandError("element \(args[0]) has no \(args[1]) action; run `glue actions \(args[0])`", code: "invalid_request") }
            let opensPopup = args[1] == "AXShowMenu" || (args[1] == kAXPressAction
                && TargetWindow.attribute(element, kAXRoleAttribute) as? String == kAXPopUpButtonRole
                && TargetWindow.attribute(element, "AXExpanded") as? Bool != true)
            if !configuration.foregroundControl(), opensPopup, Self.raiseWouldCoverFront(target) {
                throw Self.coverRefusal(target, "Opening this menu raises the window over the front app's window.")
            }
            if opensPopup { try await waitForRestingHands("This press opens a menu.") }
            if !configuration.foregroundControl(), !target.isFrontmost,
               WebAccess.isChromiumFamily(target.pid), args[1] == "AXOpen",
               let sheet = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedWindowAttribute)),
               TargetWindow.attribute(sheet, kAXRoleAttribute) as? String == kAXSheetRole,
               HandState.contains(element, inWindow: sheet) {
                throw HandError(Self.backgroundOnlyMessage + " (Opening an item in this browser's native file dialog activates the browser.)", code: "foreground_required")
            }
            if args[1] == "AXOpen", let dialog = try nativeDialog(target), HandState.contains(element, inWindow: dialog) {
                try performClosingDialog(args[1], on: element, dialog: dialog, target: target)
            } else {
                try perform(args[1], on: element)
            }
            if args[1] == kAXPressAction, WebAccess.isChromiumFamily(target.pid), Self.isTextRole(element) {
                backgroundTextDestination = element
                backgroundSetDestination = nil
            }
            note(chat, "Pressed \(args[1]) on \(label(element))", reply: "pressed \(args[1]) on \(named(element))")
        case "hover":
            let location = try await point(args[0], target: target).point
            let window = try windowRecord(target, at: location)
            if configuration.foregroundControl(), target.isFrontmost, Self.topWindow(at: location) == window.number {
                // Chromium takes hover only from the real pointer: a posted move reaches it but changes
                // no :hover state, while a posted click does (measured). In front, move the
                // pointer itself, as a person would; the window must not be covered there.
                for offset in [CGFloat(-2), 0] {
                    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: location.x + offset, y: location.y),
                            mouseButton: .left)?.send(tap: .cghidEventTap)
                    try await Task.sleep(nanoseconds: 40_000_000)
                }
                hoverNote = nil
            } else {
                try requirePostedPointer(target, at: location)
                for offset in [CGFloat(-2), 0] {
                    try mouseEvent(.mouseMoved, at: CGPoint(x: location.x + offset, y: location.y), window: window, button: 0, clicks: 0, flags: [])
                        .send(toPid: target.pid)
                    try await Task.sleep(nanoseconds: 40_000_000)
                }
                hoverNote = configuration.foregroundControl()
                    ? "the window is not on top at that point, so hover was posted to it; browsers only react to the real pointer — if nothing appeared, run glue focus and hover again"
                    : "Hover was posted to the app without moving your pointer. Some apps ignore posted hover; if nothing changed, this hover cannot currently be completed in the background."
                // AppKit shows no tooltip while its app is inactive (Pages toolbar), so a
                // person's hover would show nothing either; the tooltip's text is the element's help.
                if !args[0].contains(","), let help = Self.tooltip(of: try await element(args[0], target: target)) {
                    observations.append("[\(args[0])] · tooltip text (from accessibility; the app shows no tooltip while in the background): \"\(help)\"")
                }
            }
            note(chat, "Hovered \(args[0])")
        case "drag":
            if !configuration.foregroundControl() {
                let from = try await point(args[0], target: target).point
                let to: CGPoint
                do {
                    to = try await point(args[1], target: target).point
                } catch let error as HandError where error.message == "the point is outside this window" {
                    // A drag that ends in another window (text dropped into a second document) got only the bare
                    // point error, which says neither that nothing moved nor what to do instead.
                    throw HandError(Self.backgroundDragOutsideRefusal, code: "point_outside")
                }
                guard let field = try await backgroundTextAt(from, target: target),
                      let endField = try await backgroundTextAt(to, target: target), CFEqual(field, endField) else {
                    throw HandError(Self.backgroundDragRefusal("the drag does not start and end in one accessible text field"), code: "not_a_field")
                }
                guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; no text was selected", code: "menu_open") }
                try requireEnabled(field, id: args[0])
                let relay = BackgroundTextRelay(field: field, window: target.element)
                do {
                    try relay.select(from: from, to: to)
                } catch let failure as BackgroundTextRelay.Failure where failure.kind == .unsupported || failure.kind == .unavailable {
                    // An iWork shape has no accessibility element of its own, so a drag on a shape that lies over a
                    // title placeholder lands on the placeholder's text, which cannot be selected from behind.
                    throw HandError(Self.backgroundDragRefusal("the drag starts on \(named(field)), whose text cannot be selected in the background"), code: "unsupported_target")
                }
                if WebAccess.isChromiumFamily(target.pid) { _ = try relay.focusKeepingSelection() }
                backgroundTextDestination = field
                note(chat, "Selected text", reply: "selected text in \(named(field)) · verified", confirmed: true)
                break
            }
            try requireForegroundControl()
            let source = args[0].contains(",") ? nil : try await element(args[0], target: target)
            let slider = source.map { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXSliderRole } ?? false
            let nativeSlider = slider && !WebAccess.isChromiumFamily(target.pid)
            var from = try await point(args[0], target: target).point
            // A slider's center is the track, not necessarily the thumb.
            if nativeSlider, let source,
               let raw = TargetWindow.attribute(source, "AXActivationPoint"),
               CFGetTypeID(raw) == AXValueGetTypeID() {
                var activation = CGPoint.zero
                if AXValueGetValue(raw as! AXValue, .cgPoint, &activation),
                   let frame = HandState.frame(source), frame.contains(activation),
                   target.screenFrame?.contains(activation) == true { from = activation }
            }
            let to = try await point(args[1], target: target).point
            let window = try windowRecord(target, at: from)
            // An HTML drag-and-drop runs a native drag session that follows the real pointer, so in front
            // the pointer itself drags; behind, posted events still move mouse-event draggables.
            func endpointsVisible() -> Bool {
                target.isFrontmost && Self.topWindow(at: from) == window.number && Self.topWindow(at: to) == window.number
            }
            var real = endpointsVisible()
            // Chrome drops mouse events posted to it while another app is in front: a mouse-drag box in a raw
            // Chrome page moved 0 px from behind, partly or fully covered, and 150 px in front.
            if !real, WebAccess.isChromiumFamily(target.pid) {
                try await bringForward(target, app: AXUIElementCreateApplication(target.pid), failure: "no drag was sent")
                try await Task.sleep(nanoseconds: 80_000_000)
                real = endpointsVisible()
                guard real else {
                    throw HandError("the drag endpoints are hidden even with the window in front; uncover them and drag again. No drag was sent", code: "obscured")
                }
                observations.append("brought the window forward first: Chrome ignores a drag sent while another app is in front")
            }
            let pointer = flag("pointer")
            if real || pointer { try requireForegroundControl() }
            if (nativeSlider || pointer), !real {
                throw HandError("pointer drag needs an unobstructed foreground window; run `glue focus` and uncover the drag endpoints. No drag was sent", code: "obscured")
            }
            if !real {
                try requirePostedPointer(target, at: from)
                // A date picker's clock hand behind Finder stayed put and the reply said "ok · dragged";
                // after `glue focus` the same drag moved it. Preview's sidebar still takes posted drags.
                backgroundDragNote = "the drag path was behind another window, so the drag was posted to the app; some views (date pickers, canvases) ignore a drag until their app is in front. If this picture shows no change, run `glue focus` and drag again"
            }
            func post(_ type: NSEvent.EventType, _ at: CGPoint) throws {
                if real {
                    if type != .leftMouseUp {
                        try check(target)
                        guard target.isFrontmost, Self.topWindow(at: at) == window.number else {
                            throw HandError("the drag path is no longer visible in the attached window; drag stopped", code: "stale_element")
                        }
                    }
                    let cg: CGEventType = type == .leftMouseDown ? .leftMouseDown : type == .leftMouseUp ? .leftMouseUp : .leftMouseDragged
                    guard let event = CGEvent(mouseEventSource: nil, mouseType: cg, mouseCursorPosition: at, mouseButton: .left) else {
                        throw HandError("could not create a drag event")
                    }
                    event.send(tap: .cghidEventTap)
                } else {
                    try mouseEvent(type, at: at, window: window, button: 0, clicks: 1, flags: []).send(toPid: target.pid)
                }
            }
            if real { CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: from, mouseButton: .left)?.send(tap: .cghidEventTap) }
            try await Task.sleep(nanoseconds: 40_000_000)
            try post(.leftMouseDown, from)
            var lastPoint = from
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
                for step in 1...16 {
                    let t = CGFloat(step) / 16
                    let nextPoint = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
                    try post(.leftMouseDragged, nextPoint)
                    lastPoint = nextPoint
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                try await Task.sleep(nanoseconds: 80_000_000)
                try post(.leftMouseUp, to)
            } catch {
                // Never leave the button held: a stopped drag still lets go.
                try? post(.leftMouseUp, lastPoint)
                throw error
            }
            if slider, pointer || Self.isWebContent(source!) {
                pendingDragNote = "drag events sent; application result unverified. Slider accessibility values may be stale. Inspect the visible thumb and selected label, then verify any Apply result before repeating the drag."
            } else if pointer {
                pendingDragNote = "drag events sent; application result unverified. Check the picture: did what you dragged move to where you meant? If not, the element's frame may not match what is drawn; compare positions in the picture before repeating the drag."
            }
            note(chat, "Dragged \(args[0]) to \(args[1])")
        case "select":
            let element = try await element(args[0], target: target)
            try check(target)
            try requireEnabled(element, id: args[0])
            // A pop-up named by its value takes the new value as its name; name it as it was asked about.
            let (shown, spoken) = (label(element), named(element))
            // Do not open a menu (or uncover a web window) just to keep its current value.
            if TargetWindow.attribute(element, kAXRoleAttribute) as? String == kAXPopUpButtonRole,
               TargetWindow.attribute(element, kAXValueAttribute) as? String == args[1] {
                note(chat, "Kept \(HandState.quote(args[1])) in \(shown)",
                     reply: "already selected \(HandState.quote(args[1])) in \(spoken) · verified", confirmed: true)
                break
            }
            // Type-ahead fires change events for intermediate options. Resolve
            // the full title and press the option once, or leave the value alone.
            let backgroundPopup = !target.isFrontmostWindow
                && Self.isWebContent(element)
                && TargetWindow.attribute(element, kAXRoleAttribute) as? String == kAXPopUpButtonRole
            if backgroundPopup, Self.menuTakesInput(pid: target.pid) {
                throw HandError("a menu is open; no option was chosen", code: "menu_open")
            }
            // In a text area or field, choosing text means selecting those words, as a person drags over them.
            let textRole = (TargetWindow.attribute(element, kAXRoleAttribute) as? String).map { $0 == kAXTextAreaRole || $0 == kAXTextFieldRole } ?? false
            if args.count > 2 {
                guard textRole else { throw HandError("several texts can be selected only in a text area or field; a dropdown or list takes one option. Nothing was chosen", code: "invalid_request") }
                guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; no text was selected", code: "menu_open") }
                let wanted = Array(args.dropFirst())
                let ranges = try BackgroundTextRelay(field: element, window: target.element).select(texts: wanted)
                backgroundTextDestination = element
                let spans = ranges.map { "\($0.location)–\($0.location + $0.length)" }.joined(separator: ", ")
                note(chat, "Selected \(wanted.count) passages in \(shown)",
                     reply: "selected \(wanted.map(HandState.quote).joined(separator: ", ")) at \(spans) in \(spoken) · verified", confirmed: true)
                break
            }
            if textRole {
                guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; no text was selected", code: "menu_open") }
                let selected = try selectBackgroundText(args[1], in: element, target: target)
                let range = selected.range
                backgroundTextDestination = selected.field
                note(chat, "Selected \(HandState.quote(args[1])) in \(shown)",
                     reply: "selected \(HandState.quote(args[1])) at \(range.location)–\(range.location + range.length) in \(spoken) · verified", confirmed: true)
                break
            }
            // A covered page's <select> opens with only its current option readable.
            // Right after it comes forward the page is still waking up, and pressing the select then
            // leaves it shut; give it a moment so the press opens it.
            if try await uncoverWebWindow(target, failure: "nothing was chosen") {
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            let chosen = try await choose(args[1], in: element, id: args[0], target: target, exact: backgroundPopup)
            note(chat, "Chose \(HandState.quote(chosen.title)) in \(shown)", reply: "chose \(HandState.quote(chosen.title)) in \(spoken)", confirmed: chosen.confirmed)
        case "open":
            let newTab = flag("new-tab")
            let backgroundNavigation = !configuration.foregroundControl() && !target.isFrontmost
                && WebAccess.isChromiumFamily(target.pid)
            if newTab || backgroundNavigation {
                guard WebAccess.isChromiumFamily(target.pid) else {
                    throw HandError("--new-tab is currently supported on Chromium browser windows; no action was sent", code: "unsupported")
                }
                guard try nativeSheet(target) == nil else {
                    throw HandError("close the active dialog before opening a tab; no action was sent", code: "outside_dialog")
                }
            } else if !target.isFrontmost { try requireForegroundControl() }
            // A browser window's address field sits in its toolbar, outside the page; fill it and press Return there.
            guard WebAccess.isWebEngine(target.pid) else {
                throw HandError("glue open works on browser windows", code: "unsupported_target")
            }
            let field = try await HandWalk.perform { () -> AXUIElement? in
                var found: AXUIElement?
                var toolbarDepth: Int?
                Capture.walk(target.element) { element, attributes, depth in
                    if let level = toolbarDepth, depth <= level { toolbarDepth = nil }
                    if attributes.role == "AXWebArea" { return false }
                    if attributes.role == kAXToolbarRole { toolbarDepth = depth }
                    if found == nil, toolbarDepth != nil, attributes.role == kAXTextFieldRole,
                       attributes[kAXSubroleAttribute] as? String != "AXSearchField" { found = element }
                    return found == nil
                }
                return found
            }
            guard let field else { throw HandError("the attached window exposes no address field. Read state to check the window and any open dialog before navigating", code: "address_field_missing") }
            var url = args[0]
            if !url.contains("://"), !url.hasPrefix("about:") { url = "https://" + url }
            let window = target.element
            let pageBefore = try await HandWalk.perform { WebAccess.page(window) }
            let tabsBefore = try await HandWalk.perform { Self.tabStrip(window) }
            if newTab || backgroundNavigation {
                // Chrome's New Tab button/command explicitly shows its window. The address field's
                // Option-Return opens and selects a tab without that window activation request.
                // Hold the exact app-local window before focusing its address field: another browser
                // window may have been key when this request began.
                let relay = try BackgroundKeyRelay(target: target)
                try Self.toleratingLostRestore { try relay.run {
                    guard HandState.contains(field, in: target) else {
                        throw HandError("the address field no longer belongs to this window; no input was sent", code: "stale_element")
                    }
                    guard HandInput.set(field, kAXValueAttribute as CFString, url as CFString) == .success else {
                        throw HandError("could not fill the address field", code: "address_input_unverified")
                    }
                    try self.perform(kAXPressAction, on: field)
                    Thread.sleep(forTimeInterval: 0.06)
                    guard TargetWindow.attribute(field, kAXFocusedAttribute) as? Bool == true,
                          TargetWindow.attribute(field, kAXValueAttribute) as? String == url else {
                        throw HandError("the address field lost focus or did not retain the requested address; no key was sent", code: "address_input_unverified")
                    }
                    let sent = try self.key(newTab ? "alt+return" : "return", target: target, background: relay)
                    self.resultReadBackLater = true
                    return sent
                } }
                backgroundTextDestination = nil
                backgroundSetDestination = nil
            } else {
                _ = HandInput.set(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                guard HandInput.set(field, kAXValueAttribute as CFString, url as CFString) == .success else {
                    throw HandError("could not fill the address field", code: "address_input_unverified")
                }
                try await Task.sleep(nanoseconds: 60_000_000)
                guard TargetWindow.attribute(field, kAXFocusedAttribute) as? Bool == true else {
                    throw HandError("the address field did not take focus; run glue focus and try again", code: "focus_lost")
                }
                try key("return", target: target)
            }
            let arrival = try await arrival(at: url, before: pageBefore.url, target: target)
            if newTab {
                let tabs = try await HandWalk.perform { Self.tabStrip(window) }
                if tabs.count > tabsBefore.count, let opened = tabs.selected { openedTabs.append(opened) }
            }
            switch arrival {
            case .arrived(let shown):
                note(chat, "Opened \(shown)", reply: "opened \(shown) · verified", confirmed: true)
            case .unreadable:
                note(chat, "Requested navigation for \(url)", reply: "sent navigation for \(url); the window's address could not be read, so inspect the page to confirm")
            case .elsewhere(let shown):
                let reached = shown.map { "the window shows \($0)" } ?? "the window shows no address yet"
                throw HandError("asked for \(url), but \(reached). Do not read this page as \(url); a redirect you expected can be read as what it is", code: "address_mismatch")
            }
        case "close-tab":
            guard WebAccess.isChromiumFamily(target.pid) else {
                throw HandError("close-tab works on Chromium browser windows; no tab was closed", code: "unsupported")
            }
            guard try nativeSheet(target) == nil else {
                throw HandError("close the active dialog first; no tab was closed", code: "outside_dialog")
            }
            let window = target.element
            let tabs = try await HandWalk.perform { Self.tabStrip(window) }
            guard let front = tabs.selected else { throw HandError("could not read this window's tabs; no tab was closed", code: "tab_unavailable") }
            guard openedTabs.contains(where: { CFEqual($0, front) }) else {
                throw HandError("the tab in front is not one glue opened; no tab was closed. Tabs the person opened stay theirs", code: "foreign_tab")
            }
            guard tabs.count > 1 else { throw HandError("this is the window's last tab, and closing it would close the window; no tab was closed", code: "tab_unavailable") }
            let title = (TargetWindow.attribute(front, kAXDescriptionAttribute) as? String) ?? ""
            let relay = try BackgroundKeyRelay(target: target)
            try Self.toleratingLostRestore { try relay.run {
                // Holding the window as key is what makes the app revalidate its menus, and that takes a moment
                // (see pressMenuItemInRelay). The path is read here, and pressing looks the item up by this title.
                var path = Self.closeTabMenuPath(pid: target.pid)
                for _ in 0..<30 where path == nil {
                    Thread.sleep(forTimeInterval: 0.05)
                    path = Self.closeTabMenuPath(pid: target.pid)
                }
                guard let path else {
                    throw HandError("this window's menus do not offer closing one tab right now; no tab was closed", code: "unsupported")
                }
                let chosen = try Self.pressMenuItemInRelay(path, target: target)
                self.resultReadBackLater = true
                return chosen
            } }
            backgroundTextDestination = nil
            backgroundSetDestination = nil
            openedTabs.removeAll { CFEqual($0, front) }
            for _ in 0..<40 {
                let now = try await HandWalk.perform { Self.tabStrip(window) }
                if now.count < tabs.count {
                    note(chat, "Closed tab \(HandState.quote(title))", reply: "closed tab \(HandState.quote(title)) · verified", confirmed: true)
                    return
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw HandError("pressed Close Tab, but the tab is still listed; read state before retrying", code: "close_unverified")
        case "menu":
            let path = try Self.menuPath(args[0])
            // A background menu acts on the app's main window: with another Numbers document main, Table > Add Row Below
            // and Transpose refused 4 of 4. Numbers' own commands name this window by its id.
            if TableCommand.isNumbers(target.pid), let action = TableCommand.action(menu: path) {
                let shown = try await TableCommand.run(action, pid: target.pid, windowNumber: target.exactWindowNumber)
                note(chat, "Ran \(action.rawValue)", reply: TableCommand.reply(action, shown))
                break
            }
            // A menu command acts on the app's main window, and its items enable for that window, so the
            // attached window goes in front before the item is read. A floating panel can be the key window
            // while the document stays main: with Pages' Find & Replace in front, Edit > Undo read "Undo",
            // undid the panel's field and left the replaced text. AXRaise makes the window key.
            let app = AXUIElementCreateApplication(target.pid)
            let notOurs = { (attribute: String) in
                HandState.element(TargetWindow.attribute(app, attribute)).map { !CFEqual($0, target.element) } ?? false
            }
            let elsewhere = notOurs(kAXMainWindowAttribute) || notOurs(kAXFocusedWindowAttribute)
            if !configuration.foregroundControl(), !target.isFrontmost, !WebAccess.isChromiumFamily(target.pid) {
                // In the background, menus keep the enabled state from when the app was last active
                // (TextEdit's Edit > Undo read disabled while ⌘Z undid the insertion), and they
                // act on whichever window is main. When another window is main, the item's own shortcut, sent to
                // this exact window through the app-local relay, is the same native command without raising anything.
                if !elsewhere, Self.menuItemShortcut(path, pid: target.pid) == nil {
                    // Closed menu state may be stale. Do not open ancestors to refresh it:
                    // that activates TextEdit on macOS 27. Disabled items remain unavailable;
                    // enabled leaves still require readback to establish the intended result.
                    for _ in 0..<40 where Self.menuTakesInput(pid: target.pid) { try await Task.sleep(nanoseconds: 20_000_000) }
                    guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; no menu item was chosen", code: "menu_open") }
                    let relay = try BackgroundKeyRelay(target: target)
                    let chosen = try relay.run { try Self.pressMenuItemInRelay(path, target: target) }
                    note(chat, "Chose \(chosen.replacingOccurrences(of: " > ", with: " › "))", reply: "chose \(HandState.quote(chosen)) with the window held as the app's own key window; inspect its state to confirm the result")
                    break
                }
                guard let found = Self.menuItemShortcut(path, pid: target.pid) else {
                    let scripted = DocumentEdit.family(bundleID: NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier ?? "") != nil
                    throw HandError("another window of this app receives its menu commands, and this item has no keyboard shortcut; no menu item was chosen. \(scripted ? TableCommand.keyPathNote + ". " : "")\(Self.backgroundOnlyMessage)", code: "foreground_required")
                }
                // A dialog shortcut can order its document above other windows even though
                // the app-local relay preserves the foreground/key window. Check before
                // entering the relay; restoring afterwards can already disturb the person.
                if Self.menuOpensDialog(found.titles.last ?? ""), Self.raiseWouldCoverFront(target) {
                    throw Self.coverRefusal(target, "this menu item may open a dialog; no key was sent")
                }
                // Reading Undo opened and cancelled the Edit menu; its window fades out for a moment.
                for _ in 0..<40 where Self.menuTakesInput(pid: target.pid) { try await Task.sleep(nanoseconds: 20_000_000) }
                guard !Self.menuTakesInput(pid: target.pid) else { throw HandError("a menu is open; no key was sent", code: "menu_open") }
                let relay = try BackgroundKeyRelay(target: target)
                let sent = try relay.run {
                    if Self.requiresFieldDestination(found.shortcut.combo) { try self.verifySetDestination(target) }
                    return try key(found.shortcut.combo, target: target, background: relay)
                }
                let path = found.titles.joined(separator: " > ")
                note(chat, "Sent \(sent) for \(path)", reply: "sent \(sent), the shortcut of \(HandState.quote(path)), to the background window; background menus can read stale, so inspect its state to confirm the result")
                break
            }
            if elsewhere {
                try perform(kAXRaiseAction, on: target.element)
                try await Task.sleep(nanoseconds: 150_000_000)
            }
            let item: (element: AXUIElement, titles: [String])
            do { item = try await Self.menuItem(path, pid: target.pid, active: target.isFrontmost) }
            catch let error as HandError where !target.isFrontmost && error.message.contains("no menu item was chosen") {
                // Numbers fills File > Revert To only when it opens in the active app; in the background it
                // reads "No Document" however often it is pressed. Read once more in front.
                try await bringForward(target, app: app, failure: "no menu item was chosen")
                item = try await Self.menuItem(path, pid: target.pid, active: true)
            }
            try perform(kAXPressAction, on: item.element)
            note(chat, "Chose \(item.titles.joined(separator: " › "))", reply: "chose \(HandState.quote(item.titles.joined(separator: " > ")))")
        case "focus":
            try requireForegroundControl()
            let previous = PopupKeyRouter.frontPID()
            let app = AXUIElementCreateApplication(target.pid)
            try perform(kAXRaiseAction, on: target.element)
            if !target.isFrontmostWindow {
                try check(target)
                try requireForegroundControl()
                guard let owner = PopupKeyRouter.frontPID(), owner == previous || owner == target.pid else {
                    throw HandError("another app took focus", code: "foreground_changed")
                }
                // Raise selects the window within its app. Make only that app active.
                if let selected = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)),
                   CFEqual(selected, target.element) {
                    HandInput.set(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                } else {
                    throw HandError("the app selected another window", code: "activation_failed")
                }
            }
            let deadline = Date().addingTimeInterval(0.8)
            while !target.isFrontmostWindow && Date() < deadline {
                try check(target)
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            guard target.isFrontmostWindow else {
                throw HandError("the attached window did not become active", code: "activation_failed")
            }
            note(chat, "Focused \(HandState.quote(target.currentTitle))", confirmed: true)
        default: throw HandError("do only takes actions", code: "invalid_request")
        }
        if Self.mutatesState(request.command) { try checkForeground(target) }
    }

    /// Native numeric controls require CFNumber; a numeric-looking CFString is rejected by QuickTime.
    package static func accessibilityValue(_ text: String, role: String) throws -> CFTypeRef {
        if role == kAXSliderRole || role == kAXIncrementorRole {
            guard let value = Double(text), value.isFinite else {
                throw HandError("slider and stepper values must be finite numbers", code: "invalid_request")
            }
            return NSNumber(value: value)
        }
        return text as CFString
    }

    package struct NavigationResult {
        var note: String? = nil
        var quietSince: Date? = nil
    }

    package struct NavigationWatch {
        let before: WebAccess.Page
        let grace: TimeInterval
        let changes: Int
        /// Compare the page with preflight's read to notice a change in place. Off for links, which are expected to load.
        var watchesContent = false
    }

    /// How long after an action to look for a page load starting: a page that is about to load
    /// stays quiet and fully loaded until the server answers, so settling alone reports it unchanged.
    package static func navigationGrace(command: String, args: [String], flags: [String: Bool], link: Bool) -> TimeInterval? {
        switch command {
        case "open": return 3
        case "type": return flags["enter"] == true ? 1.5 : nil
        case "key":
            let combo = args.first?.lowercased() ?? ""
            if combo == "return" || combo == "enter" || combo == "cmd+r" { return 1.5 }
            if combo.hasPrefix("cmd+") || combo.hasPrefix("alt+") { return ["[", "]", "left", "right"].contains(where: combo.hasSuffix) ? 1.5 : nil }
            return nil
        case "click":
            if flags["right"] == true { return nil }
            return link ? 1.5 : 0.8
        case "select", "press", "menu": return 0.8
        default: return nil
        }
    }

    @MainActor private func navigationWatch(_ request: HandRequest, target: TargetWindow) async throws -> NavigationWatch? {
        guard WebAccess.isChromiumFamily(target.pid) else { return nil }
        var link = false
        pressedLinkURL = nil
        if request.command == "click", let word = request.args.first, !word.contains(","),
           let element = try? await element(word, target: target) {
            link = TargetWindow.attribute(element, kAXRoleAttribute) as? String == "AXLink"
            if link, request.flags["right"] != true {
                let url = TargetWindow.attribute(element, "AXURL")
                pressedLinkURL = (url as? URL)?.absoluteString ?? (url as? String)
            }
        }
        guard let grace = Self.navigationGrace(command: request.command, args: request.args, flags: request.flags, link: link) else { return nil }
        let window = target.element
        let before = try await HandWalk.perform { WebAccess.page(window) }
        guard before.ready else { return nil }
        return NavigationWatch(before: before, grace: grace, changes: observer?.changes ?? 0, watchesContent: !link)
    }

    /// Wait out a page load the action started, so the listing that follows is the new page and not
    /// the old one or an empty toolbar. Returns a line for the reply when a load happened.
    @MainActor private func followNavigation(_ watch: NavigationWatch?, target: TargetWindow) async throws -> NavigationResult {
        guard let watch else { return NavigationResult() }
        let window = target.element, pid = target.pid
        let start = Date()
        var navigated = false
        var lastLook = start
        while !navigated, Date().timeIntervalSince(start) < watch.grace {
            let now = try await HandWalk.perform { WebAccess.page(window) }
            if !now.ready || now.url != watch.before.url { navigated = true; break }
            // A checkbox that flipped changed in place. Chrome sent no notification for it, so the watch
            // used to wait out its whole grace (800 ms of a 1150 ms click).
            if let pending = pendingObservation, pending.requested == nil,
               pending.confirmed(after: try await HandWalk.perform { HandObservation.currentValue(pending.element) }) {
                HandTiming.mark("nav_toggle_exit"); break
            }
            // Chrome sends no notification when a script rewrites the page (a form that shows its result
            // without loading waited out the whole 800 ms grace). Look at the page itself now and
            // then: same address, not loading, and content other than focus changed means no load is coming.
            // A form posting to a server keeps its content until the answer arrives, so it still waits.
            if watch.watchesContent, let content = preflightRead, Date().timeIntervalSince(lastLook) >= 0.15 {
                lastLook = Date()
                let current = try await read(target, full: content.omitted == 0, offscreen: content.includesOffscreen, force: true)
                let page = try await HandWalk.perform { WebAccess.page(window) }
                if !page.ready || page.url != watch.before.url { navigated = true; break }
                if !current.sameContent(as: content) { HandTiming.mark("nav_content_exit"); break }
            }
            // The page changed in place and went quiet again: no load is coming.
            if let observer, observer.available, observer.changes > watch.changes,
               Date().timeIntervalSince(observer.lastChange) > 0.3 { HandTiming.mark("nav_quiet_exit"); break }
            try await Task.sleep(nanoseconds: 60_000_000)
            try check(target)
        }
        HandTiming.mark("nav_watch_finished_changes_\((observer?.changes ?? 0) - watch.changes)_last_\(Int(Date().timeIntervalSince(observer?.lastChange ?? start) * 1000))ms")
        // Only a non-navigation observation can carry quiet time into settling.
        guard navigated else { return NavigationResult(quietSince: observer?.available == true ? start : nil) }
        audit?.details.pageLoading = true
        let cap: TimeInterval = 10
        var page = try await HandWalk.perform { WebAccess.page(window) }
        var asked = Date()
        while !page.ready, Date().timeIntervalSince(start) < cap {
            try await Task.sleep(nanoseconds: 100_000_000)
            try check(target)
            // Chromium sometimes drops the web tree instead of loading; ask for it again now and then.
            let ask = !page.present && Date().timeIntervalSince(asked) > 1.5
            if ask { asked = Date() }
            page = try await HandWalk.perform {
                if ask { WebAccess.prepare(pid, window: window, wait: 0) }
                return WebAccess.page(window)
            }
        }
        audit?.details.pageLoading = !page.ready
        let seconds = String(format: "%.1f", Date().timeIntervalSince(start))
        return NavigationResult(note: page.ready ? "page loaded in \(seconds) s" : "the page was still loading after \(seconds) s — glue state again in a moment")
    }

    private func listing(_ next: HandState, full: Bool = false) -> String {
        state = next
        return store.render(reader: reader, full: full)
    }

    private func commonJSON(_ snapshot: WindowState, _ limits: (complete: Bool, limits: [String])) throws -> String {
        var object = try JSONSerialization.jsonObject(with: Data(snapshot.json().utf8)) as! [String: Any]
        object["collection"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(store.metrics))
        object["complete"] = limits.complete
        object["limits"] = limits.limits
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    package static func searchText(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private func commonFind(_ query: String, json limits: (complete: Bool, limits: [String])? = nil) throws -> String {
        guard let snapshot = windowState else { throw HandError("window state unavailable", code: "incomplete_state") }
        let byID = Dictionary(snapshot.elements.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var matches = Set(snapshot.elements.filter { entry in
            entry.presence == "present" && (entry.line.localizedCaseInsensitiveContains(query) ||
                entry.properties["value"]?.evidence.contains { $0.value.localizedCaseInsensitiveContains(query) } == true)
        }.map(\.id))
        // Keep exact hits first. Layout whitespace may split a visible phrase.
        if matches.isEmpty {
            let phrase = Self.searchText(query)
            if !phrase.isEmpty {
                for entry in snapshot.elements where entry.presence == "present" {
                    if Self.searchText(entry.line).localizedCaseInsensitiveContains(phrase) ||
                        entry.properties["value"]?.evidence.contains(where: {
                            Self.searchText($0.value).localizedCaseInsensitiveContains(phrase)
                        }) == true { matches.insert(entry.id) }
                }
            }
        }
        guard !matches.isEmpty else { throw HandError("no observed element matches \(HandState.quote(query)); coverage may be incomplete. Try glue text or a screenshot before acting", code: "not_found") }
        for id in Array(matches) {
            var parent = byID[id]?.parent
            var visited = Set<Int>()
            while let next = parent, visited.insert(next).inserted { matches.insert(next); parent = byID[next]?.parent }
        }
        // Record only the elements actually delivered by this search, plus modal context used by the guard.
        let dialogs = snapshot.elements.filter { element in
            element.presence == "present" && (element.properties["role"]?.evidence.contains { ["AXSheet", "AXDialog"].contains($0.value) } == true ||
                element.properties["subrole"]?.evidence.contains { ["AXApplicationDialog", "AXApplicationAlertDialog"].contains($0.value) } == true)
        }
        store.remember(reader, visibleIDs: matches.union(dialogs.map(\.id)))
        if let limits {
            var object = try JSONSerialization.jsonObject(with: Data(snapshot.json().utf8)) as! [String: Any]
            let ids = Set(matches)
            object["elements"] = (object["elements"] as? [[String: Any]])?.filter { ($0["id"] as? Int).map(ids.contains) ?? false }
            object["matches"] = matches.sorted()
            object["query"] = query
            object["complete"] = limits.complete
            object["limits"] = limits.limits
            return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
        return "state-token: \(snapshot.token)\n" + snapshot.elements.filter { matches.contains($0.id) }.map(\.line).joined(separator: "\n")
    }

    @MainActor private func picture(_ target: TargetWindow) async throws -> Capture.Shot {
        guard CGPreflightScreenCaptureAccess() else { throw HandError("Screen Recording permission is needed; turn it on in glue Settings", code: "permission_required") }
        // ScreenCaptureKit needs an AppKit display connection in standalone hosts.
        _ = NSApplication.shared
        let changes = observer?.changes
        let capturedAt = Date()
        let shot = try await Capture.screenshot(target, into: configuration.captureDirectory, maxDimension: configuration.screenshotSize())
        try check(target)
        windowState?.revision += 1
        windowState?.publishedAt = Date()
        windowState?.picture = .init(path: shot.url.path, observedAt: capturedAt, screenRect: [shot.area.minX, shot.area.minY, shot.area.width, shot.area.height], pixelsPerPoint: shot.pixelsPerPoint,
                                    needsRefresh: changes != observer?.changes || (WebAccess.pausesCoveredPage(target.pid) && !target.isFrontmost && target.isCovered))
        return shot
    }

    /// The picture's path and, on the next line, how to turn its pixels into a `click X,Y` point.
    /// The picture covers the whole window, title bar included (and a sheet or open menu that hangs past it), while X,Y starts at the content.
    /// Chrome builds a page's accessibility tree only while the window can be seen: Chrome 155 attached
    /// under a covering window listed no web area for 14 s and had it within 2 s of being uncovered.
    /// Reading does not bring the window forward, so the reply says why the page is missing.
    @MainActor private func pageMissingUnderCover(_ target: TargetWindow) async -> Bool {
        guard WebAccess.isChromiumFamily(target.pid), !target.isFrontmost, target.isCovered else { return false }
        let element = target.element
        return (try? await HandWalk.perform({ WebAccess.hasWebArea(element) })) == false
    }

    /// What a reading leaves out, as stable names, so a JSON reader does not take a partial tree for the whole window.
    /// `complete` is false when elements are known to be missing; a picture that may be old does not make the tree incomplete.
    static func limits(coverage: WindowState.Coverage? = nil, cutShort: Bool = false, more: Bool = false,
                       missing: Bool = false) -> [String] {
        var limits: [String] = []
        if missing { limits.append("page_missing_covered") }
        if cutShort || coverage?.cutShort == true { limits.append("cut_short") }
        if (coverage?.omitted ?? 0) > 0 { limits.append("elements_omitted") }
        if let coverage, coverage.partial || coverage.above > 0 || coverage.below > 0 { limits.append("partial_coverage") }
        if more { limits.append("text_truncated") }
        return limits
    }

    @MainActor private func readLimits(_ target: TargetWindow, coverage: WindowState.Coverage? = nil,
                                       cutShort: Bool = false, more: Bool = false) async -> (complete: Bool, limits: [String]) {
        var limits = Self.limits(coverage: coverage, cutShort: cutShort, more: more, missing: await pageMissingUnderCover(target))
        let complete = limits.isEmpty
        if !complete { audit?.details.complete = false }
        if WebAccess.pausesCoveredPage(target.pid), !target.isFrontmost, target.isCovered { limits.append("picture_may_be_stale") }
        return (complete, limits)
    }

    @MainActor private func unbuiltPageNote(_ target: TargetWindow) async -> String {
        guard await pageMissingUnderCover(target) else { return "" }
        return "\nOther windows cover all of this browser window, and the browser lists a page's contents only while the window can be seen, so the page is missing here. Foreground control is required to uncover it; do not take focus to refresh it while working in the background."
    }

    @MainActor private func pictureReply(_ target: TargetWindow, json: Bool = false) async throws -> String {
        let shot = try await picture(target)
        if json {
            let content = target.screenFrame.map { contentBounds(target, window: $0) }
            let stale = WebAccess.pausesCoveredPage(target.pid) && !target.isFrontmost && target.isCovered
            return try Self.jsonLine(["path": shot.url.path, "pixelsPerPoint": shot.pixelsPerPoint,
                                      "contentOffset": content.map { [$0.minX - shot.area.minX, $0.minY - shot.area.minY] } as Any,
                                      "mayBeStale": stale, "stateToken": windowState?.token as Any])
        }
        // Chrome stops drawing a covered page, so the picture keeps the page as it was when it was covered:
        // the tab title moved on while the page body still showed the old text.
        let stale = WebAccess.pausesCoveredPage(target.pid) && !target.isFrontmost && target.isCovered
            ? "\nOther windows cover all of this browser window and the browser stops drawing a covered page, so the page in this picture may be old. A fresh picture is not available through this path while it remains covered."
            : ""
        guard let window = target.screenFrame else { return shot.url.path + stale }
        let content = contentBounds(target, window: window)
        return shot.url.path + "\n" + Self.pictureMapping(scale: shot.pixelsPerPoint,
                                                          offset: CGPoint(x: content.minX - shot.area.minX, y: content.minY - shot.area.minY)) + stale
    }

    /// One JSON object per line with sorted keys; `nil` values drop out instead of printing as null.
    package static func jsonLine(_ object: [String: Any]) throws -> String {
        let clean = object.compactMapValues { value -> Any? in
            let mirror = Mirror(reflecting: value)
            return mirror.displayStyle == .optional ? mirror.children.first?.value : value
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    package static func pictureMapping(scale: CGFloat, offset: CGPoint) -> String {
        func axis(_ name: String, _ shift: CGFloat) -> String {
            let divided = abs(scale - 1) < 0.005 ? "picture \(name.lowercased())" : "picture \(name.lowercased()) ÷ \(String(format: "%.2f", scale))"
            let points = Int(shift.rounded())
            return points == 0 ? "\(name) = \(divided)" : "\(name) = \(divided) \(points > 0 ? "−" : "+") \(abs(points))"
        }
        return "To click a spot in this picture: \(axis("X", offset.x)), \(axis("Y", offset.y))."
    }

    /// Where `X,Y` points start: the window's content, or below the title bar when the window lists none.
    @MainActor private func contentBounds(_ target: TargetWindow, window: CGRect) -> CGRect {
        let value = TargetWindow.attribute(target.element, kAXContentsAttribute)
        let contents = (value as? [AXUIElement]) ?? HandState.element(value).map { [$0] } ?? []
        let content = contents.compactMap(HandState.frame).filter { !$0.isEmpty && window.contains($0) }
            .reduce(CGRect.null) { $0.union($1) }
        if !content.isNull { return content }
        guard TargetWindow.attribute(target.element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole else { return window }
        // The caller and the remote window may link different AppKit SDKs.
        // Prefer the remote title row when both controls identify its centre.
        let fallback = window.height - NSWindow.contentRect(forFrameRect: window, styleMask: [.titled]).height
        func frame(_ key: String) -> CGRect? {
            HandState.element(TargetWindow.attribute(target.element, key)).flatMap(HandState.frame)
        }
        var inset = fallback
        if TargetWindow.attribute(target.element, "AXToolbar") == nil,
           let close = frame(kAXCloseButtonAttribute), let title = frame(kAXTitleUIElementAttribute),
           window.contains(close), window.contains(title), !close.isEmpty, !title.isEmpty,
           abs(close.midY - title.midY) <= 1 {
            let measured = 2 * (close.midY - window.minY)
            if measured > 0 && measured < window.height && measured <= 2 * fallback { inset = measured }
        }
        return CGRect(x: window.minX, y: window.minY + inset, width: window.width, height: window.height - inset)
    }

    /// Both the panel model and CLI render the same published snapshot.
    @MainActor package func snapshot(_ target: TargetWindow, reader: String, full: Bool = true) async throws -> String {
        observe(target)
        #if GLUE_RUST
        if let rust { return try await rust.snapshot(target, configuration, reader: reader, full: full) }
        #endif
        state = try await read(target)
        return store.render(reader: reader, full: full)
    }

    @MainActor private func observe(_ target: TargetWindow) {
        guard observedTarget !== target else { return }
        observer?.invalidate()
        store = WindowStateStore()
        stateAttachmentID = UUID().uuidString
        retainedPopupOptions = nil
        observer = HandObserver(target)
        human?.flush()
        human = HumanEdits(pid: target.pid, panelID: attachment?.id.uuidString ?? "")
        observer?.onChange = { [weak self] element, name in
            guard let self else { return }
            if !self.store.collected(element), self.observer?.otherWindow(element, name) == true { return }
            self.human?.change(element, name, acting: self.reply != nil)
            switch name {
            case kAXValueChangedNotification, kAXTitleChangedNotification:
                self.store.invalidate(element, scope: .properties)
            case kAXLayoutChangedNotification, kAXRowCountChangedNotification, kAXSelectedChildrenChangedNotification:
                self.store.invalidate(element, scope: .subtree)
            case kAXUIElementDestroyedNotification:
                self.store.invalidate(element, scope: .subtree, destroyed: true)
            default:
                self.store.invalidate()
            }
        }
        observedTarget = target
    }

    @MainActor private func read(_ target: TargetWindow, full: Bool = false, offscreen: Bool = false,
                                allowCancelled: Bool = false, force: Bool = false, retries: Int = 1) async throws -> HandState {
        let registry = self.registry
        let activeStore = store
        let epoch = store.epoch
        let plan = store.plan(full: full, offscreen: offscreen, force: force, notifications: observer?.available == true)
        if case .reuse = plan, let reused = store.reuse() {
            audit?.read(reused, elapsed: 0)
            HandTiming.mark("read_reused")
            return reused
        }
        let readStart = Date()
        HandTiming.mark("read_begin")
        defer { HandTiming.mark("read_finished") }
        let cached = store.raw
        let next: HandState
        var partial = false
        do {
            let collected = try await HandWalk.perform { () -> (HandState, Bool) in
                if case .partial(let changes) = plan, let cached,
                   let updated = cached.refreshing(changes, full: full, registry: registry) { return (updated, true) }
                return (try HandState(target, full: full, registry: registry, offscreen: offscreen), false)
            }
            next = collected.0
            partial = collected.1
        } catch { activeStore.invalidate(); throw error }
        if !allowCancelled { try Task.checkCancellation() }
        guard self.registry === registry, self.store === activeStore else { throw HandError("the attached window changed while reading; run `glue state`", code: "stale_element") }
        audit?.read(next, elapsed: Date().timeIntervalSince(readStart))
        store.publish(next, attachmentID: stateAttachmentID, pid: target.pid, app: target.appName,
                      title: target.currentTitle, startedEpoch: epoch, partial: partial)
        // A transient AX event can arrive during collection (Word creates a separate window
        // while answering a read). Recollect once, retaining the store's invalidation. If the
        // second collection also changes, keep its evidence stale so preflight still refuses it.
        if activeStore.epoch != epoch, retries > 0 {
            return try await read(target, full: full, offscreen: offscreen,
                                  allowCancelled: allowCancelled, force: true, retries: retries - 1)
        }
        return next
    }

    package static func canRefresh(_ request: HandRequest, error: HandError, batching: Bool, batchStep: Int? = nil, alreadyRefreshed: Bool, inputSent: Bool) -> Bool {
        error.code == "stale_element" && request.stateToken == nil && request.command != "do"
            && (!batching || batchStep == 0) && !alreadyRefreshed && !inputSent
    }

    @MainActor package func preflight(_ request: HandRequest, target: TargetWindow, allowingFormulaAcquisition: Bool = false) async throws {
        preflightRead = nil
        HandTiming.mark("preflight_begin")
        defer { HandTiming.mark("preflight_finished") }
        let expected: WindowState?
        if let token = request.stateToken {
            guard let remembered = store.remembered(token, reader: reader) else { throw HandError("state token expired or belongs to another attachment; read state", code: "stale_element") }
            expected = remembered
        } else { expected = store.delivered(to: reader) }
        let targetWords: [String]
        switch request.command {
        case "click", "set", "press", "select", "hover", "scroll": targetWords = Array(request.args.prefix(1))
        case "type": targetWords = request.args.count == 2 ? Array(request.args.prefix(1)) : []
        case "drag": targetWords = Array(request.args.prefix(2))
        default: targetWords = []
        }
        let ids = targetWords.compactMap(Int.init)
        if let audit {
            audit.before = store.raw
            if let id = ids.first {
                audit.control = store.raw?.entries.first { $0.number == id }?.element
            }
        }
        if !ids.isEmpty, expected == nil { throw HandError("this reader has no observed target; run glue state or glue find first", code: "unknown_element") }
        if ids.count == targetWords.count, !ids.isEmpty {
            // Detect changed window geometry or new top-level modal children even if notifications were lost.
            store.invalidate(target.element, scope: .properties)
            for id in ids {
                guard let element = registry.element(id) else { throw HandError("element \(id) is unknown; read state", code: "stale_element", propertyStatus: "vanished") }
                store.invalidate(element, scope: .properties)
                if let source = store.raw?.entries.first(where: { $0.number == id })?.selectionSource {
                    store.invalidate(source, scope: .properties)
                }
            }
        } else { store.invalidate() }
        preflightRead = try await read(target, full: store.raw?.omitted == 0, offscreen: store.raw?.includesOffscreen ?? false, force: true)
        if let audit {
            audit.before = preflightRead
            audit.after = nil
            if let id = ids.first {
                audit.control = preflightRead?.entries.first { $0.number == id }?.element
            } else if ["key", "type"].contains(request.command) {
                let focused = preflightRead?.entries.lazy.filter { $0.properties["focused"]?.evidence.first?.value == "true" }.prefix(2)
                if focused?.count == 1 { audit.control = focused?.first?.element }
            }
        }
        guard let current = windowState else { throw HandError("window state unavailable", code: "incomplete_state") }
        func checkActiveSheet() throws {
            if let sheet = try nativeSheet(target) {
                for id in ids {
                    guard let element = registry.element(id), HandState.contains(element, inWindow: sheet) else {
                        throw HandError("element \(id) is outside the active dialog; no action was sent", code: "outside_dialog")
                    }
                }
            }
        }
        try checkActiveSheet()
        if let expected {
            func validate(_ baseline: WindowState, _ observation: WindowState) throws {
                try WindowStateStore.validate(expected: baseline, current: observation,
                    ids: WindowStateStore.dependencies(for: request, expected: baseline, current: observation),
                    ignoringPosition: try positionFreeDialogItems(request, ids: ids, target: target),
                    ignoringDialogs: WindowStateStore.browserChromeOnly(request.command),
                    allowingWindowTitleChange: WindowStateStore.allowsWindowTitleChange(request))
            }
            do { try validate(expected, current) }
            catch let original as HandError {
                guard Self.canRefresh(request, error: original, batching: batching, batchStep: batchStep, alreadyRefreshed: refreshedPreflight,
                                      inputSent: HandInput.sent != 0),
                      !WindowStateStore.retryTargets(request, in: expected).isEmpty else { throw original }
                store.invalidate()
                preflightRead = try await read(target, full: store.raw?.omitted == 0,
                                               offscreen: store.raw?.includesOffscreen ?? false, force: true, retries: 0)
                guard let fresh = windowState, WindowStateStore.sameRetryTargets(request, expected: expected, fresh: fresh),
                      HandInput.sent == 0 else { throw original }
                try checkActiveSheet()
                // Never replay steps. Before a batch starts, a transient stale
                // read may clear, but the original observations must still hold.
                // Two matching reads after a change do not authorize that change.
                try validate(expected, fresh)
                audit?.before = preflightRead
                audit?.after = nil
                refreshedPreflight = true
                try check(target)
                try checkForeground(target)
                try BackgroundKeyRelay.validateAccess(to: target)
            }
        }
        let mayAcquireFormula = allowingFormulaAcquisition && expected != nil
        if !ids.isEmpty { try requireFormulaInputFocus(target, ids: ids, allowingAcquisition: mayAcquireFormula) }
        else if ["type", "key", "menu"].contains(request.command) { try requireFormulaInputFocus(target, allowingAcquisition: mayAcquireFormula) }
        // Existing input-routing checks still verify focus/ownership immediately before sending.
    }

    /// Readable Numbers formula fields are not input targets until the exact
    /// document and editor currently own focus. Check before batch activation too.
    @MainActor private func requireFormulaInputFocus(_ target: TargetWindow, ids: [Int]? = nil, allowingAcquisition: Bool = false) throws {
        guard TableCommand.isNumbers(target.pid) else { return }
        let candidates = ids ?? windowState?.elements.filter { $0.presence == "present" }.map(\.id) ?? []
        for id in candidates {
            guard let field = registry.element(id),
                  TargetWindow.attribute(field, kAXSubroleAttribute) as? String == "AXFormulaTextArea" else { continue }
            let app = AXUIElementCreateApplication(target.pid)
            // Only a batch's first key/type may acquire its already observed exact
            // document editor. The post-activation state comparison and every later
            // action still require current input focus before delivering keys.
            if allowingAcquisition, !target.isFrontmost,
               HandState.documentFormulaEditors(inWindow: target.element).contains(where: {
                   BackgroundKeyRelay.lies(field, in: $0)
               }) { continue }
            guard let document = TargetWindow.attribute(target.element, kAXDocumentAttribute) as? String,
                  !document.isEmpty,
                  let overlay = BackgroundKeyRelay.focusedOverlay(on: target),
                  TargetWindow.attribute(overlay, kAXDocumentAttribute) as? String == document,
                  let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)),
                  CFEqual(focused, field), BackgroundKeyRelay.lies(field, in: overlay) else {
                throw HandError("the observed formula editor is not this document's current input target; no action was sent", code: "focus_lost")
            }
        }
    }

    /// File-dialog rows that `click` acts on through accessibility (list selection, or AXOpen for
    /// --double) do not use their position. The panel keeps laying out and scrolling its list for a
    /// moment after entering a folder, so the row a reader just observed can move before the click
    /// (seen as `changed (screenRect)` on a 35-file folder).
    @MainActor private func positionFreeDialogItems(_ request: HandRequest, ids: [Int], target: TargetWindow) throws -> Set<Int> {
        guard request.command == "click", ids.count == 1, request.flags["right"] != true, request.flags["pointer"] != true,
              let sheet = try nativeDialog(target), let item = registry.element(ids[0]),
              HandState.contains(item, inWindow: sheet) else { return [] }
        let free = request.flags["double"] == true
            ? actions(item).contains("AXOpen")
            : Self.isTextRole(item) && Self.selectableListItem(of: item) != nil
        return free ? [ids[0]] : []
    }

    /// Runs a relay whose command checks its own result afterwards, so a key window it could not put back does
    /// not make a tab that opened read as a failure.
    private nonisolated static func toleratingLostRestore(_ run: () throws -> String) throws {
        do { _ = try run() }
        catch let error as HandError where error.code == BackgroundKeyRelay.inputNotRestored {
            NSLog("hands: %@", error.message)
        }
    }

    /// Where `open` ended up, read from the page itself: `AXURL`, not the address field the request filled in.
    private enum Arrival { case arrived(String), elsewhere(String?), unreadable }

    /// Waits for the window to reach `url`. A different address counts once it stops changing, so a redirect
    /// chain finishes before anyone is told about it.
    @MainActor private func arrival(at url: String, before: String?, target: TargetWindow) async throws -> Arrival {
        let window = target.element
        let deadline = Date().addingTimeInterval(8)
        var last: String?
        var sawPage = false
        repeat {
            let page = try await HandWalk.perform { WebAccess.page(window) }
            sawPage = sawPage || page.url != nil
            if let shown = page.url, Self.sameAddress(requested: url, shown: shown) { return .arrived(shown) }
            if let shown = page.url, shown != before, page.ready, shown == last { return .elsewhere(shown) }
            last = page.url
            try await Task.sleep(nanoseconds: 300_000_000)
            try Task.checkCancellation()
            try checkAttachment(target)
        } while Date() < deadline
        return sawPage ? .elsewhere(last) : .unreadable
    }

    /// Whether a window showing `shown` reached what `requested` asked for. A browser may add `www.`, a
    /// trailing slash, https or tracking parameters the request did not name, and may spell é as %C3%A9.
    package nonisolated static func sameAddress(requested: String, shown: String) -> Bool {
        if requested == shown { return true }
        guard let want = addressParts(requested), let got = addressParts(shown) else { return false }
        return want.host == got.host && want.port == got.port && want.path == got.path
            && (want.query == nil || want.query == got.query)
    }

    package static func validAddress(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        if raw.hasPrefix("about:") { return true }
        let url = raw.contains("://") ? raw : "https://" + raw
        return (url.lowercased().hasPrefix("https://") || url.lowercased().hasPrefix("http://")) && addressParts(url) != nil
    }

    private nonisolated static func addressParts(_ address: String) -> (host: String, port: Int?, path: String, query: String?)? {
        let allowed = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "%#"))
        guard let encoded = address.addingPercentEncoding(withAllowedCharacters: allowed),
              let parts = URLComponents(string: encoded), let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        var path = (parts.path.removingPercentEncoding ?? parts.path).precomposedStringWithCanonicalMapping
        while path.hasSuffix("/") { path.removeLast() }
        let port = parts.port.flatMap { [80, 443].contains($0) ? nil : $0 }
        let query = parts.query.flatMap { $0.isEmpty ? nil : ($0.removingPercentEncoding ?? $0).precomposedStringWithCanonicalMapping }
        return (bareHost, port, path, query)
    }

    /// The tab strip of a Chromium window. The strip sits outside the page, and its tabs are `AXTabButton`s.
    private nonisolated static func tabStrip(_ root: AXUIElement) -> (count: Int, selected: AXUIElement?) {
        var count = 0
        var selected: AXUIElement?
        var budget = 400
        func search(_ element: AXUIElement, depth: Int) {
            guard depth < 14, budget > 0 else { return }
            budget -= 1
            let role = TargetWindow.attribute(element, kAXRoleAttribute) as? String
            if role == "AXWebArea" { return }
            if TargetWindow.attribute(element, kAXSubroleAttribute) as? String == "AXTabButton" {
                count += 1
                if (TargetWindow.attribute(element, kAXValueAttribute) as? NSNumber)?.boolValue == true { selected = element }
                return
            }
            for child in (TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                search(child, depth: depth + 1)
            }
        }
        search(root, depth: 0)
        return (count, selected)
    }

    /// The menu path of the item that closes one tab, found by shortcut so its title can be in any language.
    /// Plain ⌘W alone proves nothing: while a Chromium window is not key, the same ⌘W item reads "Close Window",
    /// and pressing it closed the whole window. Only a separate ⇧⌘W item shows that ⌘W
    /// is the smaller of the two, so without both this returns nil and nothing is pressed.
    @MainActor private static func closeTabMenuPath(pid: pid_t) -> [String]? {
        func children(_ element: AXUIElement) -> [AXUIElement] {
            TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        let app = AXUIElementCreateApplication(pid)
        guard let bar = HandState.element(TargetWindow.attribute(app, kAXMenuBarAttribute)) else { return nil }
        for top in children(bar) {
            guard let menu = children(top).first(where: { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXMenuRole }) else { continue }
            let closing = children(menu).filter { (TargetWindow.attribute($0, "AXMenuItemCmdChar") as? String)?.uppercased() == "W" }
            func item(modifiers: Int) -> AXUIElement? {
                closing.first { (TargetWindow.attribute($0, "AXMenuItemCmdModifiers") as? NSNumber)?.intValue == modifiers }
            }
            guard let plain = item(modifiers: 0), item(modifiers: 1) != nil,
                  let topTitle = TargetWindow.attribute(top, kAXTitleAttribute) as? String,
                  let itemTitle = TargetWindow.attribute(plain, kAXTitleAttribute) as? String else { continue }
            return [topTitle, itemTitle]
        }
        return nil
    }

    package static func mutatesState(_ command: String) -> Bool {
        ["click", "type", "set", "key", "scroll", "press", "focus", "hover", "drag", "select", "open", "close-tab", "menu", "do"].contains(command)
    }

    @MainActor private func quiet(_ target: TargetWindow, within seconds: TimeInterval, observedSince: Date? = nil) async throws {
        let start = Date()
        repeat {
            let now = Date()
            if HandObserver.quiet(start: start, lastChange: observer?.lastChange ?? start, now: now, cap: seconds, observedSince: observedSince) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
            try check(target, readFrame: false)
        } while true
    }

    /// The action's own change is already in this read: the observed control holds the requested value or
    /// flipped, or this step verified its own result.
    @MainActor private func ownChangeSeen(in state: HandState) -> Bool {
        if let pending = pendingObservation { return pending.confirmed(after: pending.observedAfter(in: state)) }
        if let edit = pendingTextEdit { return edit.matches(in: state) == true }
        return evidence.confirmed
    }

    @MainActor private func settled(_ target: TargetWindow, within seconds: TimeInterval = 1.5, changedFrom initial: HandState? = nil, observedSince: Date? = nil, confirmTargets: Bool = false) async throws -> HandState {
        HandTiming.mark("settle_begin")
        let start = Date()
        defer {
            audit?.details.settleMS = Int(Date().timeIntervalSince(start) * 1000)
            HandTiming.mark("settle_finished")
        }
        if let observer, observer.available {
            let before = observer.changes
            try await quiet(target, within: seconds, observedSince: observedSince)
            HandTiming.mark("quiet_finished")
            try check(target)
            var next = try await read(target, force: true)
            // An app that stayed silent may simply not have reported yet (a page mid-load says
            // nothing for a while); confirm with a second read before trusting the quiet.
            var walks = 1
            // Chromium tab-strip animation may continue without AX notifications. Before
            // publishing a new-tab result, confirm identity and geometry as well as text.
            // Native apps take a confirming read because a menu animation can report activity before its
            // content changes (docs/testing/native-controls.md). When the app reported changes, no menu is on
            // screen and the first read already shows the action's own change, that read is the result: the
            // 300 ms confirmation was half of a 580 ms TextEdit type.
            let nativeSettled = !WebAccess.isChromiumFamily(target.pid) && observer.changes != before
                && ownChangeSeen(in: next) && !Self.menuOnScreen(pid: target.pid)
            if confirmTargets || observer.changes == before || (!WebAccess.isChromiumFamily(target.pid) && !nativeSettled) {
                let deadline = Date().addingTimeInterval(seconds)
                while Date() < deadline {
                    HandTiming.mark("confirm_sleep_begin")
                    try await Task.sleep(nanoseconds: WebAccess.isChromiumFamily(target.pid) ? 150_000_000 : 300_000_000)
                    HandTiming.mark("confirm_sleep_finished")
                    try check(target)
                    let again = try await read(target, force: true)
                    walks += 1
                    if confirmTargets ? again.sameTargets(as: next) : again.matches(next) { break }
                    next = again
                }
            }
            NSLog("hands: settled with notifications · %d walks", walks)
            return next
        }
        let deadline = Date().addingTimeInterval(seconds)
        var previous: HandState?
        var walks = 0
        while true {
            let pause = min(initial == nil ? 0.3 : 0.03, max(0, deadline.timeIntervalSinceNow))
            try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
            try check(target)
            let next = try await read(target, force: true)
            walks += 1
            if let initial {
                if !initial.matches(next) || Date() >= deadline {
                    NSLog("hands: settled by polling · %d walks", walks)
                    return next
                }
            } else if (confirmTargets ? previous?.sameTargets(as: next) : previous?.matches(next)) == true || Date() >= deadline {
                NSLog("hands: settled by polling · %d walks", walks)
                return next
            }
            previous = next
        }
    }

    private func requireEnabled(_ element: AXUIElement, id: String, pointerHint: Bool = false, file: String = #fileID, line: Int = #line) throws {
        guard TargetWindow.attribute(element, kAXEnabledAttribute) as? Bool != false else {
            throw HandError("element \(id) is disabled; no action was sent. Run `glue state` and check what must change to enable it"
                + (pointerHint ? ". If the picture shows it active, `glue click \(id) --pointer` sends a real click anyway" : ""), code: "disabled", file: file, line: line)
        }
    }

    /// The element's help text, which AppKit shows as its tooltip. A parent's help belongs to the parent,
    /// and a text area's help is a VoiceOver hint nobody sees on hover (Pages body).
    package static func tooltip(of element: AXUIElement) -> String? {
        let controls: Set<String> = [kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole,
                                     kAXIncrementorRole, kAXSliderRole, kAXComboBoxRole, kAXDisclosureTriangleRole,
                                     kAXColorWellRole, kAXImageRole, "AXSegmentedControl"]
        guard let role = TargetWindow.attribute(element, kAXRoleAttribute) as? String, controls.contains(role) else { return nil }
        let help = (TargetWindow.attribute(element, kAXHelpAttribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return help.isEmpty ? nil : String(help.prefix(300))
    }

    @MainActor private func element(_ word: String, target: TargetWindow, file: String = #fileID, line: Int = #line) async throws -> AXUIElement {
        try await resolve(word, target: target, file: file, line: line)
    }

    @MainActor private func resolve(_ word: String, target: TargetWindow, file: String = #fileID, line: Int = #line) async throws -> AXUIElement {
        let registry = self.registry
        // An open menu or popover belongs to the app, not the window, so its items' parent chain never
        // reaches the window; they were listed under it, so a listed element still counts as ours.
        let listed = store.raw?.entries.map(\.element) ?? []
        let present = Set(windowState?.elements.filter { $0.presence == "present" }.map(\.id) ?? [])
        let numbered = windowState != nil
        return try await HandWalk.perform {
            // Right after attaching nothing has been numbered here; "gone" sent an agent hunting for a
            // window change after `attach` + `do 'click 11'` on Create ML's template window.
            var gone = HandError(Self.unknownElementMessage(word, numbered: numbered),
                                 code: numbered ? "stale_element" : "not_found", file: file, line: line)
            if numbered { gone.propertyStatus = "vanished" }
            guard let number = Int(word) else {
                // A word such as `click Tests.swift` is not a stale number, so don't say the element is gone.
                throw HandError("\"\(word)\" is not an element number; use the number glue state or glue find \"\(word)\" prints", code: "invalid_request")
            }
            guard present.contains(number), let element = registry.element(number) else { throw gone }
            var role: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            guard status == .success, role != nil else {
                if status != .success { gone.axError = Int(status.rawValue) }
                throw gone
            }
            guard HandState.contains(element, in: target) || listed.contains(where: { CFEqual($0, element) }) else { throw gone }
            return element
        }
    }

    package static func unknownElementMessage(_ word: String, numbered: Bool) -> String {
        numbered ? "element \(word) is gone — run `glue state`"
            : "nothing in this window has a number yet — run `glue state` (or `glue find`) first and use the numbers it prints"
    }

    package static func optionTitle(_ element: AXUIElement) -> String? {
        [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute]
            .compactMap { (TargetWindow.attribute(element, $0) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    // AX may expose both the page copy and the native menu item. Group by
    // title before considering pickability so it cannot break a tie between
    // different options. Never turn "1" into "10" via substring matching.
    package static func optionCandidates(_ titles: [String], wanted: String) -> [Int] {
        let query = searchText(wanted).lowercased()
        guard !query.isEmpty else { return [] }
        let names = titles.map { searchText($0).lowercased() }
        let exact = names.indices.filter { names[$0] == query }
        if !exact.isEmpty { return exact }
        if query.allSatisfy({ $0.isNumber }) {
            return names.indices.filter { i in
                names[i].allSatisfy { $0.isNumber } && !names[i].isEmpty &&
                    names[i].drop(while: { $0 == "0" }) == query.drop(while: { $0 == "0" })
            }
        }
        return names.indices.filter { names[$0].contains(query) }
    }

    package static func pickOption(_ options: [(title: String, pickable: Bool)], wanted: String, exact: Bool = false) -> Int? {
        let found = optionCandidates(options.map { $0.title }, wanted: wanted)
        guard Set(found.map { searchText(options[$0].title).lowercased() }).count == 1 else { return nil }
        if exact, !found.allSatisfy({ searchText(options[$0].title) == searchText(wanted) }) { return nil }
        // A page copy and a native item can describe one choice. Two native
        // choices with identical labels can have different underlying values.
        let native = found.filter { options[$0].pickable }
        let candidates = native.isEmpty ? found : native
        return candidates.count == 1 ? candidates.first : nil
    }

    package static func optionFailure(_ titles: [String], wanted: String, file: String = #fileID, line: Int = #line) -> HandError {
        let matches = optionCandidates(titles, wanted: wanted)
        let ambiguous = matches.count > 1
        var seen = Set<String>()
        let choices = (ambiguous ? matches.map { titles[$0] } : titles).filter {
            seen.insert(searchText($0).lowercased()).inserted
        }
        let names = choices.prefix(40).map { HandState.quote(String($0.prefix(96))) }.joined(separator: ", ")
        let tail = choices.count > 40 ? " (+\(choices.count - 40) more)" : ""
        let message = ambiguous && choices.count == 1 ? "multiple options have the same title; inspect the menu"
            : ambiguous ? "multiple options match; use one complete title"
            : choices.isEmpty ? "could not read menu options through accessibility; inspect the menu before retrying"
            : "no match among the options read; use a complete title"
        return HandError(message + (names.isEmpty ? "" : ": " + names + tail),
                         code: ambiguous ? "ambiguous_option" : choices.isEmpty ? "options_unavailable" : "option_not_found",
                         file: file, line: line)
    }

    /// A native menu item: AppKit menu items list AXPick, a page's copy of an option does not.
    package static func pickable(_ element: AXUIElement) -> Bool {
        var names: CFArray?
        return AXUIElementCopyActionNames(element, &names) == .success && (names as? [String] ?? []).contains("AXPick")
    }

    /// The one named button inside an unnamed row (row > cell > button), with its name.
    package static func rowButton(_ row: AXUIElement) -> (AXUIElement, String)? {
        var buttons: [(AXUIElement, String)] = []
        for cell in (TargetWindow.attribute(row, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
            for child in (TargetWindow.attribute(cell, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            where TargetWindow.attribute(child, kAXRoleAttribute) as? String == kAXButtonRole {
                if let title = optionTitle(child) { buttons.append((child, title)) }
            }
        }
        return buttons.count == 1 ? buttons[0] : nil
    }

    package static func selectionSettable(_ element: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, kAXSelectedAttribute as CFString, &settable) == .success && settable.boolValue
    }

    /// Named buttons inside a popover that holds no menu items or rows, in reading order.
    package static func popoverButtons(_ popover: AXUIElement) -> [(AXUIElement, String)] {
        var found: [(AXUIElement, String)] = []
        var budget = 500
        func walk(_ node: AXUIElement, depth: Int) {
            guard depth < 6, budget > 0 else { return }
            for child in (TargetWindow.attribute(node, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                budget -= 1
                if TargetWindow.attribute(child, kAXRoleAttribute) as? String == kAXButtonRole {
                    if let title = optionTitle(child) { found.append((child, title)) }
                } else { walk(child, depth: depth + 1) }
            }
        }
        walk(popover, depth: 0)
        return found
    }

    /// Pick an option of a popup or list by its text: open it if needed, then press the matching item.
    @MainActor private func choose(_ text: String, in element: AXUIElement, id: String, target: TargetWindow,
                                   exact: Bool) async throws -> (title: String, confirmed: Bool) {
        var inputRouter: PopupKeyRouter?
        let popupValueBefore = TargetWindow.attribute(element, kAXRoleAttribute) as? String == kAXPopUpButtonRole
            ? TargetWindow.attribute(element, kAXValueAttribute) as? String : nil
        // Options are read on the walk queue with a node budget, like every other bulk read.
        // Set by items(): a menu outside the page that has no items yet.
        var menuFilling = false
        var openedHere = false
        var openedMenus: [AXUIElement] = []
        var previousMenus: [AXUIElement] = []
        func items() async throws -> [(AXUIElement, String)] {
            let (found, filling, menus) = try await HandWalk.perform { () -> ([(AXUIElement, String)], Bool, [AXUIElement]) in
                var menus: [AXUIElement] = []
                var found: [(AXUIElement, String)] = []
                var filling = false
                var budget = 3_000
                func search(_ node: AXUIElement, depth: Int) {
                    guard depth < 6, found.count < 500, budget > 0 else { return }
                    for child in (TargetWindow.attribute(node, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                        budget -= 1
                        guard budget > 0 else { return }
                        let role = TargetWindow.attribute(child, kAXRoleAttribute) as? String ?? ""
                        // A popup's own text child is its current value, not an option.
                        if role == kAXMenuItemRole || role == "AXOption" || role == kAXRowRole || role == kAXRadioButtonRole {
                            if let title = Self.optionTitle(child) { found.append((child, title)) }
                            // Numbers' Conditional Highlighting style list is a popover table whose rows are
                            // unnamed; each row's cell holds a button whose value is the option.
                            else if role == kAXRowRole, let (button, title) = Self.rowButton(child) {
                                found.append((button, title)); continue
                            }
                        }
                        search(child, depth: depth + 1)
                    }
                }
                search(element, depth: 0)
                // Numbers' rule-type pop-up opens its popover beside itself (group > pop-up, popover), and
                // that popover's options are plain buttons in a SwiftUI hosting view.
                if found.isEmpty {
                    var popovers = ((TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [])
                        .filter { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXPopoverRole }
                    if popovers.isEmpty, let parent = TargetWindow.attribute(element, kAXParentAttribute),
                       CFGetTypeID(parent) == AXUIElementGetTypeID() {
                        popovers = ((TargetWindow.attribute(parent as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement]) ?? [])
                            .filter { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXPopoverRole }
                    }
                    for popover in popovers { search(popover, depth: 1) }
                    if found.isEmpty { for popover in popovers { found += Self.popoverButtons(popover) } }
                }
                // Safari opens a page's <select> as a menu beside the page (window > split group > tab
                // group > group > menu), not under the popup. Pages are skipped: menus are not in them.
                // Chrome started without automation flags does the same and also lists the options, unpickable,
                // under the popup in the page; look for the native menu then too.
                if found.isEmpty || !found.contains(where: { Self.pickable($0.0) }) {
                    Capture.walk(target.element, budget: 2_000, seconds: 0.5) { node, attributes, _ in
                        if attributes.role == kAXMenuRole { menus.append(node); return false }
                        return attributes.role != "AXWebArea"
                    }
                    for menu in menus { search(menu, depth: 1) }
                    filling = menus.contains { ((TargetWindow.attribute($0, kAXChildrenAttribute) as? [AXUIElement]) ?? []).isEmpty }
                }
                return (found, filling, menus)
            }
            if openedHere {
                openedMenus = menus.filter { menu in !previousMenus.contains { CFEqual(menu, $0) } }
            } else {
                previousMenus = menus
            }
            menuFilling = filling
            return found
        }
        func closeMenus() {
            let children = (TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            for child in children + openedMenus
            where TargetWindow.attribute(child, kAXRoleAttribute) as? String == kAXMenuRole && actions(child).contains(kAXCancelAction) {
                try? perform(kAXCancelAction, on: child)
            }
        }
        defer {
            // An error must not leave a tracking menu behind after its route is removed.
            if openedHere { closeMenus() }
            inputRouter?.finish()
        }
        func pick(_ options: [(AXUIElement, String)]) -> (AXUIElement, String)? {
            Self.pickOption(options.map { ($0.1, Self.pickable($0.0)) }, wanted: text, exact: exact).map { options[$0] }
        }
        var retained = retainedPopupOptions
        retainedPopupOptions = nil // Consume once; only a confirmed selection renews it.
        let retainedOptions = retained?.read(popup: element, window: target.element,
                                             changes: observer?.available == true ? observer?.changes : nil)
        var options: [(AXUIElement, String)]
        if let retainedOptions { options = retainedOptions }
        else { options = try await items() }
        var usingRetained = retainedOptions.flatMap(pick) != nil
        // A closed Chromium select exposes only its chosen item; open it unless the option is already there.
        if !usingRetained && (pick(options) == nil || options.allSatisfy({ HandState.frame($0.0).map { $0.height < 2 } ?? true })) {
            // An AppKit popup tracks its menu inside the press, so the call can time out while the menu is
            // open; whether options appear afterwards is what counts.
            // Never press an already-expanded popup: that would close it.
            if TargetWindow.attribute(element, "AXExpanded") as? Bool != true {
                // Opening a pop-up's menu orders its window to the front of the screen, as AXShowMenu does:
                // TextEdit and Numbers rose over Keynote when a line-spacing or Data Format option was chosen.
                // Chrome's native select popup raises its parent window too.
                if !configuration.foregroundControl(), Self.raiseWouldCoverFront(target) {
                    throw Self.coverRefusal(target, "Opening this pop-up menu raises the window over the front app's window.")
                }
                // A background app's open menu takes WindowServer's keyboard route even though the
                // person's app remains frontmost (Pages under TextEdit). Protect that route
                // before opening, including the first selection during typing. Keys only ever reach the
                // router when the menu really took them. Without a healthy router the resting-hands gate applies.
                if let front = PopupKeyRouter.frontPID(), front != target.pid {
                    inputRouter = PopupKeyRouter.start(target: target.pid, person: front)
                }
                if inputRouter == nil {
                    try await waitForRestingHands("Choosing this option opens a pop-up menu.")
                }

                let wasClosed = Self.closedMenu(element)
                try check(target)
                try checkForeground(target)
                try personKeyGuard?.checkForReclaim()
                if !configuration.foregroundControl(), Self.raiseWouldCoverFront(target) {
                    throw Self.coverRefusal(target, "Opening this pop-up menu raises the window over the front app's window.")
                }
                if actions(element).contains(kAXPressAction) {
                    openedHere = true
                    try? perform(kAXPressAction, on: element)
                }
                // A pop-up that already kept its items actionable after cancellation (learned below)
                // has them captured immediately, so the normal discovery delays do not keep swallowing keys.
                if retainingPopups.contains(HandRegistry.Key(element: element)) {
                    let opened = try await items()
                    if pick(opened) != nil,
                       RetainedPopupOptions.usable(value: TargetWindow.attribute(element, kAXValueAttribute) as? String,
                                                   titles: opened.map { $0.1 }),
                       let value = TargetWindow.attribute(element, kAXValueAttribute) as? String,
                       RetainedPopupOptions(popup: element, window: target.element, value: value,
                                            options: opened, changes: observer?.available == true ? observer?.changes : nil) != nil {
                        closeMenus()
                        let inputWhileClosing = Self.menuInputNote(since: menuSince)
                        // Let cancellation notifications arrive before recording the reference.
                        try await Task.sleep(nanoseconds: 20_000_000)
                        try check(target)
                        retained = RetainedPopupOptions(popup: element, window: target.element, value: value,
                                                        options: opened, changes: observer?.available == true ? observer?.changes : nil)
                        if let closed = retained?.read(popup: element, window: target.element,
                                                       changes: observer?.available == true ? observer?.changes : nil), pick(closed) != nil {
                            options = closed
                            usingRetained = true
                            closedMenuInputNote += inputWhileClosing
                            menuSince = nil
                        } else {
                            throw HandError("the pop-up changed while its menu was closing; inspect the result before retrying", code: "option_unverified")
                        }
                    }
                }
                // Safari opens a page's <select> but keeps reporting it collapsed; a click then would close
                // the menu again, so only click when no options showed up.
                if !usingRetained {
                    try await Task.sleep(nanoseconds: 200_000_000)
                    options = try await items()
                    if wasClosed, !exact, options.isEmpty, try await retryMenuOpen(element, id: id, target: target) {
                        observations.append("menu [\(id)] · accessibility open left it collapsed; tried one pointer click")
                    }
                }
            }
            if !usingRetained {
                try await Task.sleep(nanoseconds: 200_000_000)
                options = try await items()
            }
        }
        // Chrome fills its native menu a few hundred ms after the page copy of the options appears.
        var waited = 0
        while waited < 12, let match = pick(options), !Self.pickable(match.0), menuFilling {
            try await Task.sleep(nanoseconds: 80_000_000)
            try check(target)
            options = try await items()
            waited += 1
        }
        guard let match = pick(options) else {
            let failure = Self.optionFailure(options.map { $0.1 }, wanted: text)
            let image = (try? await verificationPicture(target)) ?? ""
            throw HandError(failure.message + (image.isEmpty ? "" : "\n" + image), code: failure.code, wrapping: failure)
        }
        if usingRetained {
            try check(target)
            try checkForeground(target)
            guard let live = retained?.read(popup: element, window: target.element,
                                            changes: observer?.available == true ? observer?.changes : nil),
                  live.contains(where: { CFEqual($0.0, match.0) && $0.1 == match.1 }) else {
                throw HandError("the pop-up changed before its retained option could be selected; inspect it again", code: "option_unverified")
            }
        }
        try check(target)
        try checkForeground(target)
        try personKeyGuard?.checkForReclaim()
        try requireEnabled(match.0, id: id)
        if exact {
            guard HandState.contains(element, in: target), Self.optionTitle(match.0) == match.1,
                  TargetWindow.attribute(element, kAXValueAttribute) as? String == popupValueBefore,
                  actions(match.0).contains(kAXPressAction) else {
                throw HandError("cannot confirm the exact option in this window; no option was pressed", code: "options_unavailable")
            }
        }
        if actions(match.0).contains(kAXPressAction) { try perform(kAXPressAction, on: match.0) }
        else if usingRetained {
            throw HandError("the retained option can no longer be pressed; nothing was chosen. Inspect the pop-up again", code: "options_unavailable")
        }
        else if !Self.selectionSettable(match.0)
                    || HandInput.set(match.0, kAXSelectedAttribute as CFString, kCFBooleanTrue) != .success {
            // The options in Numbers' rule popover are SwiftUI buttons with no actions and a read-only
            // AXSelected that still answers a write with success; a pointer click on the
            // option is the only way to choose it.
            guard let window = target.screenFrame else { throw Self.unavailable(target) }
            let spot = try await point(of: match.0, word: HandState.quote(match.1), target: target, window: window)
            try requirePostedPointer(target, at: spot.point)
            try await click(at: spot.point, target: target, right: false, double: false)
        }
        // Chromium commits the choice but leaves its native menu open; close it so the next action lands.
        try await Task.sleep(nanoseconds: 120_000_000)
        if usingRetained, Self.menuOnScreen(pid: target.pid) {
            // Pressing a retained item must not restart menu tracking: that menu would take the person's keys.
            retainingPopups.remove(HandRegistry.Key(element: element))
            closeMenus()
            throw HandError("pressing the retained option opened the pop-up's menu again; it was closed. Inspect the pop-up before retrying", code: "option_unverified")
        }
        closeMenus()
        openedHere = false
        // Return/Escape can close a tracking menu while its retained item still accepts AXPress.
        // Pages then reports success without changing Line spacing. When the popup
        // already represented its selection with an option title, require that same contract after
        // the press. Other controls may expose a different value representation or no value at all.
        let valueIsTitle = popupValueBefore.map { before in
            !before.isEmpty && options.contains(where: { $0.1 == before })
        } ?? false
        let checkValue = exact || usingRetained || valueIsTitle
        if checkValue {
            // A queued Return can restore the old value just after the requested value appears.
            // Require a short stable observation, not a single matching read during menu teardown.
            var matchingReads = 0
            for _ in 0..<25 {
                try check(target)
                matchingReads = TargetWindow.attribute(element, kAXValueAttribute) as? String == match.1
                    ? matchingReads + 1 : 0
                if matchingReads >= 11 { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let after = TargetWindow.attribute(element, kAXValueAttribute) as? String
            guard matchingReads >= 11, after == match.1 else {
                throw HandError("the pop-up did not confirm \(HandState.quote(match.1)) after the option press; "
                    + "its current value is \(after.map(HandState.quote) ?? "unavailable"). "
                    + "The menu may have been interrupted; inspect the result before retrying", code: "option_unverified")
            }
        }
        // A menu whose items are still live and actionable after it closed can be reused once, briefly.
        // Most native menus drop their items on close, so this stays empty for them.
        if TargetWindow.attribute(element, kAXValueAttribute) as? String == match.1,
           RetainedPopupOptions.usable(value: match.1, titles: options.map { $0.1 }) {
            retainedPopupOptions = RetainedPopupOptions(popup: element, window: target.element, value: match.1,
                                                       options: options,
                                                       changes: observer?.available == true ? observer?.changes : nil)
            if retainedPopupOptions != nil { retainingPopups.insert(HandRegistry.Key(element: element)) }
        }
        if let inputRouter, !inputRouter.healthy {
            throw HandError("the foreground input route changed during menu selection; inspect both windows before retrying", code: "foreground_changed")
        }
        return (match.1, checkValue)
    }

    /// A page's range input in Safari takes the accessibility write and keeps its value, while
    /// AXIncrement moves it one step and fires the page's input event. Step toward the
    /// requested value, reading it back each time, and stop when it is reached, passed or stuck.
    @MainActor private func stepIfIgnored(_ element: AXUIElement, id: String, from before: Double, to wanted: Double,
                                          target: TargetWindow) async throws {
        try await Task.sleep(nanoseconds: 100_000_000)
        guard let current = Self.number(TargetWindow.attribute(element, kAXValueAttribute)),
              current == before, !HandObservation.sameNumber(current, wanted) else { return }
        // One direction only: a value between two steps would otherwise swing back and forth.
        guard let action = Self.stepAction(current: current, wanted: wanted), actions(element).contains(action) else { return }
        if !(WebAccess.isChromiumFamily(target.pid)
             && TargetWindow.attribute(element, kAXRoleAttribute) as? String == kAXSliderRole && Self.isWebContent(element)) {
            try await uncoverWebWindow(target, failure: "the value was written but not stepped")
        }
        try await step(element, id: id, from: current, to: wanted, with: action, target: target, why: "kept its value after the write")
    }

    /// Perform `action` while it still moves the value toward `wanted`, reading it back each time; stop when
    /// it is reached, passed or stuck.
    @MainActor private func step(_ element: AXUIElement, id: String, from start: Double, to wanted: Double, with action: String,
                                 target: TargetWindow, why: String) async throws {
        var current = start
        var steps = 0
        while steps < Self.maxSteps, Self.stepAction(current: current, wanted: wanted) == action {
            try check(target)
            try perform(action, on: element)
            // Chromium reports the new value a few frames later; only a value that never moves is stuck.
            var next: Double?
            for _ in 0..<10 {
                try await Task.sleep(nanoseconds: 30_000_000)
                next = Self.number(TargetWindow.attribute(element, kAXValueAttribute))
                if next != current { break }
            }
            guard let next, next != current else { break }
            steps += 1
            let stepSize = abs(next - current)
            // Font Book's size slider sat at 5.037, the nearest step to 5; a second `set 5` took one step down to
            // 4.702. A step that lands farther away is undone, and the value it left was the nearest.
            if abs(wanted - next) > abs(wanted - current), let back = Self.stepAction(current: next, wanted: current) {
                try check(target)
                try perform(back, on: element)
                steps -= 1
                var restored: Double?
                for _ in 0..<10 {
                    try await Task.sleep(nanoseconds: 30_000_000)
                    restored = Self.number(TargetWindow.attribute(element, kAXValueAttribute))
                    if restored != next { break }
                }
                if let restored, HandObservation.sameNumber(restored, current) {
                    markNearest(element, step: stepSize)
                    if steps == 0 { observations.append("[\(id)] was already at the nearest step; one step with \(action) moved it away, so glue stepped back") }
                } else { steps += 1; current = restored ?? next }
                break
            }
            // Within half a step is as close as it gets; one more would overshoot.
            let closest = abs(wanted - next) < stepSize / 2
            if closest { markNearest(element, step: stepSize) }
            current = next
            if closest { break }
        }
        if steps > 0 {
            observations.append("[\(id)] \(why); stepped it \(steps) time\(steps == 1 ? "" : "s") with \(action) to \(Self.shownNumber(current))")
        }
    }

    package static let maxSteps = 100

    private func markNearest(_ element: AXUIElement, step: Double) {
        if pendingObservation.map({ CFEqual($0.element, element) }) == true { pendingObservation?.nearestStep = step }
    }

    /// GarageBand's tempo slider moves one unit toward a written value per write (110 → 109 for 95),
    /// while AXDecrement jumps by 10. Write again while each write moves it closer, and
    /// stop when it arrives, passes, or stops moving.
    @MainActor private func rewriteWhileApproaching(_ element: AXUIElement, id: String, value: CFTypeRef, from before: Double,
                                                    to wanted: Double, target: TargetWindow) async throws {
        guard !HandObservation.sameNumber(before, wanted) else { return }
        var current = before
        var writes = 0
        for attempt in 0...Self.maxSteps {
            var next: Double?
            for _ in 0..<10 {
                try await Task.sleep(nanoseconds: 30_000_000)
                next = Self.number(TargetWindow.attribute(element, kAXValueAttribute))
                if next != current { break }
            }
            guard let next, Self.approaches(from: current, to: next, wanted: wanted) else { break }
            current = next
            if attempt > 0 { writes += 1 }
            guard !HandObservation.sameNumber(current, wanted), attempt < Self.maxSteps else { break }
            try check(target)
            guard HandInput.set(element, kAXValueAttribute as CFString, value) == .success else { break }
        }
        rewroteSlider = writes > 0
        if writes > 0, let shown = Self.number(TargetWindow.attribute(element, kAXValueAttribute)) {
            observations.append("[\(id)] moved only part of the way per write; wrote it \(writes) more time\(writes == 1 ? "" : "s") to \(Self.shownNumber(shown))")
        }
    }

    /// A value that moved toward the wanted one without passing it.
    package static func approaches(from current: Double, to next: Double, wanted: Double) -> Bool {
        if HandObservation.sameNumber(next, wanted) { return !HandObservation.sameNumber(current, wanted) }
        return current < wanted ? next > current && next <= wanted : current > wanted ? next < current && next >= wanted : false
    }

    /// The action that moves a value toward the wanted one, or nil once it is there or past it.
    package static func stepAction(current: Double, wanted: Double) -> String? {
        if HandObservation.sameNumber(current, wanted) { return nil }
        return current < wanted ? "AXIncrement" : current > wanted ? "AXDecrement" : nil
    }

    package static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text) }
        return nil
    }

    private static func shownNumber(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
    }

    package static func mayRetryMenu(role: String?, expanded: Bool?) -> Bool {
        [kAXPopUpButtonRole, "AXComboBox"].contains(role ?? "") && expanded == false
    }

    private static func closedMenu(_ element: AXUIElement) -> Bool {
        mayRetryMenu(role: TargetWindow.attribute(element, kAXRoleAttribute) as? String,
                     expanded: TargetWindow.attribute(element, "AXExpanded") as? Bool)
    }

    @MainActor private func retryMenuOpen(_ element: AXUIElement, id: String, target: TargetWindow) async throws -> Bool {
        try await Task.sleep(nanoseconds: 200_000_000)
        try check(target)
        guard Self.closedMenu(element), HandState.contains(element, in: target) else { return false }
        let location = try await point(id, target: target).point
        // Resolving the point may scroll or wait; check again immediately before clicking.
        guard Self.closedMenu(element), !target.isFilePanel(at: location) else { return false }
        try await click(at: location, target: target, right: false, double: false)
        return true
    }

    /// Activity Monitor's column headers answer AXPress with success and leave the sort alone, while a
    /// real click sorts. Finder's headers sort on AXPress but report no direction, so only
    /// a header row that states its directions is checked.
    @MainActor private func retrySort(_ element: AXUIElement, before: [String], id: String, target: TargetWindow) async throws -> Bool {
        for _ in 0..<4 {
            try await Task.sleep(nanoseconds: 80_000_000)
            if Self.sortDirections(beside: element) != before { return false }
        }
        try check(target)
        if !target.isFrontmost {
            try await bringForward(target, app: AXUIElementCreateApplication(target.pid), failure: "the sort did not change and no click was sent")
        }
        try await click(at: await point(id, target: target).point, target: target, right: false, double: false)
        return true
    }

    /// The sort directions of a sort button and its sibling headers, or nil when none states one.
    package static func sortDirections(beside element: AXUIElement) -> [String]? {
        guard TargetWindow.attribute(element, kAXSubroleAttribute) as? String == "AXSortButton",
              let parent = TargetWindow.attribute(element, kAXParentAttribute) else { return nil }
        let headers = (TargetWindow.attribute(parent as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? [])
            .filter { TargetWindow.attribute($0, kAXSubroleAttribute) as? String == "AXSortButton" }
        return statedSortDirections(headers.map { TargetWindow.attribute($0, "AXSortDirection") as? String })
    }

    package static func statedSortDirections(_ directions: [String?]) -> [String]? {
        let all = directions.map { $0 ?? "AXUnknownSortDirection" }
        return all.contains { $0 != "AXUnknownSortDirection" } ? all : nil
    }

    @MainActor private func verificationPicture(_ target: TargetWindow) async throws -> String {
        do { return "screenshot: " + (try await pictureReply(target)) + "\nInspect this picture before choosing a coordinate or retrying." }
        catch {
            if error is CancellationError { throw error }
            return "screenshot unavailable: " + error.localizedDescription
        }
    }

    private func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        let status = AXUIElementCopyActionNames(element, &names)
        guard status == .success else {
            if let control = audit?.control, CFEqual(element, control) { audit?.details.axError = Int(status.rawValue) }
            return []
        }
        let result = names as? [String] ?? []
        if let control = audit?.control, CFEqual(element, control) {
            audit?.details.actions = Array(result.prefix(24))
        }
        return result
    }

    /// "File > Save As…" → ["File", "Save As…"]; the first name is a menu bar item.
    package static func menuPath(_ text: String) throws -> [String] {
        let names = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == ">" || $0 == "›" }).map { $0.trimmingCharacters(in: .whitespaces) }
        guard names.count >= 2, !names.contains(where: \.isEmpty) else {
            throw HandError("name a menu item by its path from the menu bar, like \"File > Save\"", code: "invalid_request")
        }
        return names
    }

    /// Case, a trailing ellipsis and curly quotes do not matter: "save as" finds "Save As…", and
    /// `Compress "alpha.txt"` finds Finder's “Compress “alpha.txt””. Undo and Redo carry the action they
    /// would undo ("Undo Move" in Pages), so plain "Undo" finds whichever is there now.
    package static func menuTitleMatches(_ title: String, _ wanted: String) -> Bool {
        func plain(_ text: String) -> String {
            var text = text.trimmingCharacters(in: .whitespaces).lowercased()
            text = straightQuotes(text)
            for suffix in ["…", "..."] where text.hasSuffix(suffix) { text = String(text.dropLast(suffix.count)) }
            return text.trimmingCharacters(in: .whitespaces)
        }
        let (title, wanted) = (plain(title), plain(wanted))
        return title == wanted || (["undo", "redo"].contains(wanted) && title.hasPrefix(wanted + " "))
    }

    /// Apps title things with curly quotes (“Compress “a.txt””, “What’s New”); people type straight ones.
    /// Times carry a narrow no-break space before AM/PM (Preview's “Last Saved — Today, 8:59 AM”);
    /// people type a plain space.
    package static func straightQuotes(_ text: String) -> String {
        var text = text
        for (curly, straight) in [("“", "\""), ("”", "\""), ("‘", "'"), ("’", "'"), ("\u{202F}", " "), ("\u{00A0}", " ")] {
            text = text.replacingOccurrences(of: curly, with: straight)
        }
        return text
    }

    /// A menu item's key equivalent as glyphs and as a `glue key` combo. Accessibility flags: 1 shift,
    /// 2 option, 4 control, 8 no command.
    package static func menuShortcut(char: String?, modifiers: Int?) -> (glyphs: String, combo: String)? {
        guard let char, char.count == 1 else { return nil }
        // Native menu key equivalents also contain control/function characters.
        // Numbers exposes Delete Row as U+0008 and Select Row as U+000D.
        let special: [String: (glyph: String, key: String)] = [
            "\u{8}": ("⌫", "backspace"), "\u{7f}": ("⌫", "backspace"),
            "\r": ("↩", "return"), "\t": ("⇥", "tab"), "\u{1b}": ("⎋", "escape"),
            "\u{f700}": ("↑", "up"), "\u{f701}": ("↓", "down"),
            "\u{f702}": ("←", "left"), "\u{f703}": ("→", "right")
        ]
        // AX reports the displayed character (e.g. Bigger is "+" with no shift
        // bit), while key() needs the physical base key and explicit shift.
        let shifted: [String: String] = [
            "+": "equal", "_": "minus", "{": "leftbracket", "}": "rightbracket",
            "|": "backslash", ":": "semicolon", "\"": "quote", "<": "comma",
            ">": "period", "?": "slash", "~": "grave",
            "!": "1", "@": "2", "#": "3", "$": "4", "%": "5",
            "^": "6", "&": "7", "*": "8", "(": "9", ")": "0"
        ]
        let equivalent: (glyph: String, key: String)
        if let named = special[char] { equivalent = named }
        else if let base = shifted[char] { equivalent = (char, base) }
        else {
            guard Self.keys[char.lowercased()] != nil else { return nil }
            equivalent = (char.uppercased(), char.lowercased())
        }
        let flags = (modifiers ?? 0) | (shifted[char] == nil ? 0 : 1)
        var glyphs = "", combo: [String] = []
        if flags & 4 != 0 { glyphs += "⌃"; combo.append("ctrl") }
        if flags & 2 != 0 { glyphs += "⌥"; combo.append("alt") }
        if flags & 1 != 0 { glyphs += "⇧"; combo.append("shift") }
        if flags & 8 == 0 { glyphs += "⌘"; combo.append("cmd") }
        guard !combo.isEmpty else { return nil }
        return (glyphs + equivalent.glyph, (combo + [equivalent.key]).joined(separator: "+"))
    }

    /// Whether two `glue key` combos name the same keys: modifier names and order vary, the key code decides.
    package static func sameCombo(_ a: String, _ b: String) -> Bool {
        func parse(_ combo: String) -> (Set<String>, Int)? {
            let parts = combo.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            guard let name = parts.last, let code = keys[name] else { return nil }
            let aliases = ["command": "cmd", "control": "ctrl", "opt": "alt", "option": "alt"]
            return (Set(parts.dropLast().map { aliases[$0] ?? $0 }), code)
        }
        guard let left = parse(a), let right = parse(b) else { return false }
        return left == right
    }

    /// The enabled menu bar item whose key equivalent is `combo`, read from closed menus (two levels deep).
    @MainActor package static func menuItem(shortcut combo: String, pid: pid_t) -> (element: AXUIElement, titles: [String], glyphs: String)? {
        let app = AXUIElementCreateApplication(pid)
        guard let bar = HandState.element(TargetWindow.attribute(app, kAXMenuBarAttribute)) else { return nil }
        func children(_ element: AXUIElement) -> [AXUIElement] { TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
        func menu(_ element: AXUIElement) -> AXUIElement? { children(element).first { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXMenuRole } }
        func title(_ element: AXUIElement) -> String { TargetWindow.attribute(element, kAXTitleAttribute) as? String ?? "" }
        func search(_ items: [AXUIElement], _ path: [String], depth: Int) -> (AXUIElement, [String], String)? {
            for item in items {
                if let shortcut = menuShortcut(char: TargetWindow.attribute(item, "AXMenuItemCmdChar") as? String,
                                               modifiers: (TargetWindow.attribute(item, "AXMenuItemCmdModifiers") as? NSNumber)?.intValue),
                   sameCombo(shortcut.combo, combo), TargetWindow.attribute(item, kAXEnabledAttribute) as? Bool != false {
                    return (item, path + [title(item)], shortcut.glyphs)
                }
                if depth > 0, let sub = menu(item), let found = search(children(sub), path + [title(item)], depth: depth - 1) { return found }
            }
            return nil
        }
        // The app menu (first item) holds Quit and Hide; never reach them through a page shortcut.
        for top in children(bar).dropFirst() {
            guard let sub = menu(top), let found = search(children(sub), [title(top)], depth: 1) else { continue }
            return (found.0, found.1, found.2)
        }
        return nil
    }

    /// Presses the menu item for a ⌘ shortcut when the attached Chromium window is the active main window.
    /// Nil leaves the shortcut to the key path (no such item, item disabled in the closed menu, window not main).
    @MainActor private func chooseChromiumMenuShortcut(_ combo: String, target: TargetWindow) throws -> (titles: [String], glyphs: String)? {
        guard combo.lowercased().split(separator: "+").contains(where: { ["cmd", "command"].contains(String($0)) }) else { return nil }
        let app = AXUIElementCreateApplication(target.pid)
        guard TargetWindow.attribute(app, kAXFrontmostAttribute) as? Bool == true,
              let main = HandState.element(TargetWindow.attribute(app, kAXMainWindowAttribute)), CFEqual(main, target.element),
              let item = Self.menuItem(shortcut: combo, pid: target.pid) else { return nil }
        try perform(kAXPressAction, on: item.element)
        return (item.titles, item.glyphs)
    }

    // A read-only capability check. Never open a menu to discover a command.
    package static func hasExactMenuItem(_ path: [String], pid: pid_t) async -> Bool {
        guard path.count == 2 else { return false }
        return await withCheckedContinuation { continuation in
            HandWalk.queue.async {
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.15)
                func children(_ item: AXUIElement) -> [AXUIElement] {
                    TargetWindow.attribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
                }
                func unique(_ parent: AXUIElement, _ title: String) -> AXUIElement? {
                    let items = children(parent)
                    let titles = items.map { TargetWindow.attribute($0, kAXTitleAttribute) as? String ?? "" }
                    return exactTitleIndex(in: titles, matching: title).map { items[$0] }
                }
                guard let bar = HandState.element(TargetWindow.attribute(app, kAXMenuBarAttribute)),
                      let parent = unique(bar, path[0]),
                      let menu = children(parent).first(where: {
                          TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXMenuRole
                      }) else { continuation.resume(returning: false); return }
                continuation.resume(returning: unique(menu, path[1]) != nil)
            }
        }
    }

    package static func exactTitleIndex(in titles: [String], matching name: String) -> Int? {
        guard !name.isEmpty, let index = titles.firstIndex(of: name),
              index == titles.lastIndex(of: name) else { return nil }
        return index
    }

    /// The titles and keyboard shortcut of a menu item, read without opening any menu or checking whether it is enabled.
    @MainActor package static func menuItemShortcut(_ path: [String], pid: pid_t) -> (titles: [String], shortcut: (glyphs: String, combo: String))? {
        let app = AXUIElementCreateApplication(pid)
        guard var element = HandState.element(TargetWindow.attribute(app, kAXMenuBarAttribute)) else { return nil }
        var titles: [String] = []
        for (index, name) in path.enumerated() {
            var items = TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            if index > 0 {
                guard let menu = items.first(where: { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXMenuRole }) else { return nil }
                items = TargetWindow.attribute(menu, kAXChildrenAttribute) as? [AXUIElement] ?? []
            }
            guard let match = items.first(where: { menuTitleMatches(TargetWindow.attribute($0, kAXTitleAttribute) as? String ?? "", name) }) else { return nil }
            titles.append(TargetWindow.attribute(match, kAXTitleAttribute) as? String ?? name)
            element = match
        }
        let hasSubmenu = (TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).contains {
            TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXMenuRole
        }
        guard path.count > 1, !hasSubmenu,
              let shortcut = menuShortcut(char: TargetWindow.attribute(element, "AXMenuItemCmdChar") as? String,
                                          modifiers: (TargetWindow.attribute(element, "AXMenuItemCmdModifiers") as? NSNumber)?.intValue) else { return nil }
        return (titles, shortcut)
    }

    /// An ellipsis on the actual menu title indicates that the command requests more input.
    /// Use the observed leaf title, not a requested path which may omit the ellipsis.
    package static func menuOpensDialog(_ title: String) -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.hasSuffix("…") || title.hasSuffix("...")
    }

    /// Undo and Redo name the action they would take, and apps rename them when the menu opens.
    package static func refreshesOnOpen(_ wanted: String) -> Bool {
        let word = wanted.trimmingCharacters(in: .whitespaces).lowercased()
        return ["undo", "redo"].contains { word == $0 || word.hasPrefix($0 + " ") }
    }

    /// Reads the menu bar without opening it (Undo and Redo excepted). Some apps fill a menu only when it opens (Chess's Game
    /// menu reads empty until then), so a name not found under a menu opens that menu and reads again;
    /// menus opened that way are closed again when nothing is chosen.
    @MainActor package static func menuItem(_ path: [String], pid: pid_t, active: Bool = true) async throws -> (element: AXUIElement, titles: [String]) {
        let app = AXUIElementCreateApplication(pid)
        guard let bar = HandState.element(TargetWindow.attribute(app, kAXMenuBarAttribute)) else {
            throw HandError("this app shows no menu bar to accessibility; no menu item was chosen", code: "menu_unavailable")
        }
        func children(_ element: AXUIElement) -> [AXUIElement] {
            TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        func submenu(_ element: AXUIElement) -> AXUIElement? {
            children(element).first { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXMenuRole }
        }
        var opened: [AXUIElement] = []
        func closeOpened() {
            for menu in opened.reversed() { HandInput.perform(menu, kAXCancelAction as CFString) }
        }
        // The menu bar item and each item whose submenu the path is in, outermost first.
        var chain: [AXUIElement] = []
        // Opens the path's menus from the menu bar down, as a user would; the menu the path is in comes last.
        // A submenu pressed open on its own fills, but its items then ignore a press: TextEdit's
        // File > Revert To > Last Saved replied "chose" and nothing was reverted.
        func openChain(_ elements: [AXUIElement]) async -> AXUIElement? {
            guard !elements.isEmpty else { return nil }
            closeOpened()
            opened = []
            for element in elements {
                guard HandInput.perform(element, kAXPressAction as CFString) == .success else { closeOpened(); return nil }
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let menu = submenu(element) else { closeOpened(); return nil }
                opened.append(menu)
            }
            return opened.last
        }
        var items = children(bar)
        var titles: [String] = []
        for (index, name) in path.enumerated() {
            // A closed menu can keep old Undo/Redo titles and enabled state (Numbers read "Undo Typing"
            // while the next undo removed a chart); opening it makes the app update them.
            var refreshed = false
            if index == path.count - 1, refreshesOnOpen(name), !chain.isEmpty, let menu = await openChain(chain) {
                items = children(menu); refreshed = true
            }
            var named = items.map { ($0, TargetWindow.attribute($0, kAXTitleAttribute) as? String ?? "") }
            if !named.contains(where: { menuTitleMatches($0.1, name) }), !refreshed, !chain.isEmpty, let menu = await openChain(chain) {
                items = children(menu)
                named = items.map { ($0, TargetWindow.attribute($0, kAXTitleAttribute) as? String ?? "") }
            }
            guard var (element, title) = named.first(where: { menuTitleMatches($0.1, name) }) else {
                closeOpened()
                let place = titles.isEmpty ? "in the menu bar" : "under \(titles.joined(separator: " > "))"
                var available = named.map(\.1).filter { !$0.isEmpty }.map(HandState.quote)
                // Preview's Tools > Adjust Color… has no title in accessibility, only its ⌥⌘C shortcut.
                let unnamed = named.filter { $0.1.isEmpty && TargetWindow.attribute($0.0, kAXEnabledAttribute) as? Bool != false }
                    .compactMap { menuShortcut(char: TargetWindow.attribute($0.0, "AXMenuItemCmdChar") as? String,
                                               modifiers: (TargetWindow.attribute($0.0, "AXMenuItemCmdModifiers") as? NSNumber)?.intValue) }
                available += unnamed.map { "an item with no readable name (\($0.glyphs), `glue key \($0.combo)` presses it)" }
                throw HandError("no menu item \(HandState.quote(name)) \(place); no menu item was chosen. Items there: \(available.isEmpty ? "none readable" : available.joined(separator: ", "))", code: "menu_item_not_found")
            }
            titles.append(title)
            if index == path.count - 1 {
                // A closed menu keeps the enabled state from before the app came forward: TextEdit's
                // Format > Text > Show Ruler still read disabled right after `menu` brought it to the front.
                // Opening the menu makes the app check its items again.
                if active, !refreshed, !chain.isEmpty, TargetWindow.attribute(element, kAXEnabledAttribute) as? Bool == false,
                   let menu = await openChain(chain),
                   let fresh = children(menu).first(where: { menuTitleMatches(TargetWindow.attribute($0, kAXTitleAttribute) as? String ?? "", name) }) {
                    element = fresh
                    title = TargetWindow.attribute(fresh, kAXTitleAttribute) as? String ?? title
                    titles[titles.count - 1] = title
                }
                guard TargetWindow.attribute(element, kAXEnabledAttribute) as? Bool != false else {
                    closeOpened()
                    // Items that act on a window (Window > Zoom) stay disabled while the app has no key window.
                    let hint = active ? "" : ". The app is not active, and items that act on a window stay disabled until it is; run `glue focus` and try again"
                    throw HandError("menu item \(HandState.quote(titles.joined(separator: " > "))) is disabled; no menu item was chosen\(hint)", code: "disabled")
                }
                // Pressing an item that holds a submenu does nothing, yet the press succeeds: Keynote's
                // `menu "Insert > Shape"` replied "chose" and no shape came.
                if var menu = submenu(element) {
                    // Numbers fills File > Revert To only when it opens in the active app; closed, it reads "No Document".
                    if active, let open = await openChain(chain + [element]) { menu = open }
                    let inside = children(menu).compactMap { TargetWindow.attribute($0, kAXTitleAttribute) as? String }.filter { !$0.isEmpty }
                    let path = titles.joined(separator: " > ")
                    let example = inside.first.map { " like \(HandState.quote(path + " > " + $0))" } ?? ""
                    closeOpened()
                    throw HandError("\(HandState.quote(path)) opens a submenu; name an item in it\(example); no menu item was chosen. Items there: \(inside.isEmpty ? "none readable" : inside.map(HandState.quote).joined(separator: ", "))", code: "submenu_required")
                }
                return (element, titles)
            }
            guard let menu = submenu(element) else {
                closeOpened()
                throw HandError("\(HandState.quote(titles.joined(separator: " > "))) has no submenu; no menu item was chosen", code: "menu_item_not_found")
            }
            chain.append(element)
            items = children(menu)
        }
        throw HandError("name a menu item by its path from the menu bar, like \"File > Save\"", code: "invalid_request")
    }

    /// Reads a closed menu path and presses only its leaf, inside a `BackgroundKeyRelay`
    /// scope. Never open an ancestor to refresh stale enabled state: that can activate the app.
    /// Synchronous so no other command interleaves before the relay restores the app's former key window.
    @MainActor package static func pressMenuItemInRelay(_ path: [String], target: TargetWindow) throws -> String {
        let app = AXUIElementCreateApplication(target.pid)
        guard let main = HandState.element(TargetWindow.attribute(app, kAXMainWindowAttribute)), CFEqual(main, target.element) else {
            throw HandError("another window of this app receives its menu commands; no menu item was chosen", code: "other_window_focused")
        }
        guard let bar = HandState.element(TargetWindow.attribute(app, kAXMenuBarAttribute)) else {
            throw HandError("this app shows no menu bar to accessibility; no menu item was chosen", code: "menu_unavailable")
        }
        func children(_ element: AXUIElement) -> [AXUIElement] {
            TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        func submenu(_ element: AXUIElement) -> AXUIElement? {
            children(element).first { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXMenuRole }
        }
        var items = children(bar)
        var titles: [String] = []
        for (index, name) in path.enumerated() {
            guard let element = items.first(where: { menuTitleMatches(TargetWindow.attribute($0, kAXTitleAttribute) as? String ?? "", name) }) else {
                // Read the names before closing: a person sees the open menu and picks the right one ("Add Columns
                // After", not "Add Column After", Numbers).
                let available = items.compactMap { TargetWindow.attribute($0, kAXTitleAttribute) as? String }.filter { !$0.isEmpty }.map(HandState.quote)
                let place = titles.isEmpty ? "in the menu bar" : "under \(titles.joined(separator: " > "))"
                throw HandError("no menu item \(HandState.quote(name)) \(place); no menu item was chosen. Items there: \(available.isEmpty ? "none readable" : available.joined(separator: ", "))", code: "menu_item_not_found")
            }
            titles.append(TargetWindow.attribute(element, kAXTitleAttribute) as? String ?? name)
            if index == path.count - 1 {
                guard submenu(element) == nil else {
                        let inside = submenu(element).map(children)?.compactMap { TargetWindow.attribute($0, kAXTitleAttribute) as? String }.filter { !$0.isEmpty }.map(HandState.quote) ?? []
                    throw HandError("\(HandState.quote(titles.joined(separator: " > "))) opens a submenu; name an item in it; no menu item was chosen. Items there: \(inside.isEmpty ? "none readable" : inside.joined(separator: ", "))", code: "submenu_required")
                }
                // The relay's activation records make the app revalidate its closed menus, but not at once: a
                // background Pages item read disabled at 0, 250 and 500 ms and enabled by 750 ms, and pressed then
                // it applied. Pressed at once it does nothing, so wait before judging.
                for _ in 0..<30 where TargetWindow.attribute(element, kAXEnabledAttribute) as? Bool == false {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                guard TargetWindow.attribute(element, kAXEnabledAttribute) as? Bool != false else {
                    throw HandError(backgroundDisabledMenuRefusal(titles.joined(separator: " > ")), code: "disabled")
                }
                let status = HandInput.perform(element, kAXPressAction as CFString)
                guard status == .success else { throw HandAXActionError(action: kAXPressAction, code: status.rawValue) }
                // The app performs the item after its menu closes; keep the window key until then.
                for _ in 0..<50 where menuOnScreen(pid: target.pid) { Thread.sleep(forTimeInterval: 0.02) }
                Thread.sleep(forTimeInterval: 0.25)
                return titles.joined(separator: " > ")
            }
            // Opening a menu bar ancestor activates TextEdit on macOS 27 even inside
            // an app-local relay. Traverse exposed children without opening any menu.
            guard let menu = submenu(element) else {
                throw HandError("\(HandState.quote(titles.joined(separator: " > "))) has no submenu; no menu item was chosen", code: "menu_item_not_found")
            }
            items = children(menu)
        }
        throw HandError("name a menu item by its path from the menu bar, like \"File > Save\"", code: "invalid_request")
    }

    /// Measured with TextEdit in the background on macOS 27: a closed menu read every Format item as
    /// disabled, Bold included, though ⌘B applied it. Pressing a disabled item without a shortcut (Format > Text >
    /// Justify, Format > Font > Outline) returned success 6 of 6 and changed nothing, so the refusal stands, but the
    /// item may be available once the app is active. The relay's activation records revalidate the menu within a
    /// second, so the refusal comes after that wait.
    package static func backgroundDisabledMenuRefusal(_ path: String) -> String {
        "menu item \(HandState.quote(path)) reads as disabled; no menu item was chosen. This app is in the background; glue held this window as the app's key window for 1.5 seconds so the app could revalidate its closed menus, and the item stayed disabled. It has no keyboard shortcut, and pressing a disabled item does nothing. \(backgroundOnlyMessage)"
    }

    /// With foreground control off, moving or resizing a shape is refused. The reply says that an object move needs
    /// the real pointer, and therefore the person's foreground control, as well as naming text selection.
    package static func backgroundDragRefusal(_ reason: String) -> String {
        "\(reason); nothing was dragged. In the background, drag only selects text inside one text field. Moving or resizing a shape, picture, or other object needs the real pointer, which needs foreground control (off; only the person can turn it on in Settings > Hands). In Keynote and Pages, list the objects with glue doc objects and use glue doc move or glue doc size instead; elsewhere report this limitation instead of retrying"
    }

    package static let backgroundDragOutsideRefusal = "the drag ends outside this window; nothing was dragged. In the background a drag cannot carry text or an object into another window: that needs the real pointer, which needs foreground control (off; only the person can turn it on in Settings > Hands). To move text between windows, read it here and write it in the other window through that window's own panel (glue type N \"text\" or glue doc append); report any other drag between windows as a limitation instead of retrying"

    package static let backgroundOnlyMessage = "Foreground control is off. This action needs to raise a window or use the real pointer, so it was stopped before that step. Do not retry with focus, AXRaise or --pointer. Continue with background actions or report this limitation. Only the person can enable foreground control in Settings > Hands."

    /// While a menu is open, macOS spends the next mouse-down anywhere on screen on closing it. A background Pages
    /// pop-up opened 0.3 s before the person started a drag in TextEdit: the drag selected nothing and the pop-up
    /// closed unchosen, 2 of 2. The open menu takes the keyboard too: with someone typing in
    /// TextEdit, their letters picked items in a background Pages pop-up, a Return chose one, and
    /// some keys landed in the Pages document (3 of 12 pop-ups). glue posts its
    /// own events to a process, so the HID state holds only the person's hands; a menu waits until both have rested.
    package static let pointerRestSeconds = 1.0
    package static let pointerWaitSeconds = 3.0

    package static func pointerResting(sinceLastEvent: Double, buttonDown: Bool) -> Bool {
        !buttonDown && sinceLastEvent >= pointerRestSeconds
    }

    package static let personPointerEvents: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown,
                                                     .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseDragged, .scrollWheel]
    package static let personKeyEvents: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]

    package static func secondsSincePerson(_ types: [CGEventType]) -> Double {
        types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
    }

    package static func personHandsResting() -> Bool {
        let down = [CGMouseButton.left, .right, .center].contains { CGEventSource.buttonState(.hidSystemState, button: $0) }
        return pointerResting(sinceLastEvent: secondsSincePerson(personPointerEvents + personKeyEvents), buttonDown: down)
    }

    package static func handsBusyRefusal(_ what: String) -> String {
        "the person is using the mouse or keyboard, so the menu was not opened and nothing was chosen. \(what) While a menu "
            + "is open it takes the person's input: their typed letters pick menu items, Return chooses one, and their next "
            + "click anywhere on screen only closes it, so none of it reaches their own app. glue waited up to "
            + "\(Int(pointerWaitSeconds)) s for their hands to rest. Try again in a moment, or report this if it keeps happening."
    }

    /// Wait for the person's hands to rest before a background menu opens; with foreground control on the person
    /// has handed over the pointer and keyboard, so there is nothing to wait for.
    package func waitForRestingHands(_ what: String) async throws {
        guard !configuration.foregroundControl() else { return }
        let deadline = Date().addingTimeInterval(Self.pointerWaitSeconds)
        while !Self.personHandsResting() {
            guard Date() < deadline else { throw HandError(Self.handsBusyRefusal(what), code: "busy") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        menuSince = Date()
    }

    /// The wait narrows the window but cannot close it: a key pressed in the half second the menu is open still
    /// goes to the menu. Say so when the person's hands moved after the menu was let open.
    package static func menuInputNote(since: Date?) -> String {
        guard let since else { return "" }
        return menuInputNote(open: Date().timeIntervalSince(since), sinceKey: secondsSincePerson([.keyDown]),
                             sinceClick: secondsSincePerson([.leftMouseDown, .rightMouseDown, .otherMouseDown]))
    }

    package static func menuInputNote(open: Double, sinceKey: Double, sinceClick: Double) -> String {
        let key = sinceKey < open, click = sinceClick < open
        guard key || click else { return "" }
        let what = key && click ? "typed and clicked" : key ? "typed" : "clicked"
        return "\nThe person \(what) while the menu was open. macOS gives that input to the open menu, so it may be missing "
            + "from their own app or may have picked a menu item — check the result and tell them"
    }

    /// Keep the permission beside the side effect so explicit commands and automatic retries obey it alike.
    package static func withForegroundControl<T>(allowed: Bool, file: String = #fileID, line: Int = #line, _ action: () throws -> T) throws -> T {
        guard allowed else { throw HandError(backgroundOnlyMessage, code: "foreground_required", file: file, line: line) }
        return try action()
    }

    private func requireForegroundControl(file: String = #fileID, line: Int = #line) throws {
        try Self.withForegroundControl(allowed: configuration.foregroundControl(), file: file, line: line) {}
    }

    @MainActor private func perform(_ action: String, on element: AXUIElement, file: String = #fileID, line: Int = #line) throws {
        if action == kAXRaiseAction { try requireForegroundControl(file: file, line: line) }
        try Self.withLinkKeyProtection(action: action,
            role: TargetWindow.attribute(element, kAXRoleAttribute) as? String,
            foregroundControl: configuration.foregroundControl(),
            anotherWindowHasKey: attachment?.target.flatMap { Self.personKeyWindow($0) } != nil) {
            let result = HandInput.perform(element, action as CFString)
            guard result == .success else { throw HandAXActionError(action: action, code: result.rawValue, file: file, line: line) }
        }
    }

    // Accessibility links do not disclose whether activation opens a new tab/window.
    // Returning the person's key window afterwards still leaves a real input-stealing interval.
    package static func withLinkKeyProtection<T>(action: String, role: String?, foregroundControl: Bool,
                                         anotherWindowHasKey: Bool, _ perform: () throws -> T) throws -> T {
        if action == kAXPressAction, role == "AXLink", !foregroundControl, anotherWindowHasKey {
            throw HandError("A link in this window may open a new tab or window and take keys from the person's other window. Accessibility does not disclose that before activation, so no link was pressed.", code: "foreground_required")
        }
        return try perform()
    }

    private static func isSecure(_ element: AXUIElement?) -> Bool {
        guard let element else { return false }
        return [kAXRoleAttribute, kAXSubroleAttribute].contains {
            TargetWindow.attribute(element, $0) as? String == "AXSecureTextField"
        }
    }

    private func markPrivacy(_ request: HandRequest, target: TargetWindow, element: AXUIElement? = nil) {
        let app = AXUIElementCreateApplication(target.pid)
        let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute))
        let windowFocused = HandState.element(TargetWindow.attribute(target.element, kAXFocusedUIElementAttribute))
        // Until a destination is known, retain the audit's conservative redaction.
        let known = focused != nil || windowFocused != nil
        if let field = element ?? focused ?? windowFocused { audit?.control = field }
        actionSecure = actionSecure || Self.isSecure(element) || Self.isSecure(focused) || Self.isSecure(windowFocused)
        let addressed = request.command == "set" || (request.command == "type" && request.args.count == 2)
        if actionSecure || (addressed ? element != nil : known) { audit?.privacy(request, secure: actionSecure) }
        if actionSecure { actionSecret = HandAudit.input(request) }
    }

    private func note(_ chat: any HandConversation, _ text: String, reply: String? = nil, confirmed: Bool = false) {
        evidence.directlyConfirmed = confirmed && !actionSecure
        let clean: (String) -> String = { value in
            HandLog.redact(value, secrets: self.actionSecret.map { [$0] } ?? [])
        }
        let own = HandActor.panel(chat.handActorName)
        let shown = actor == own ? text : (reply ?? text)
        chat.noteAction(HandActor.note(clean(shown), actor: actor, ownActor: own))
        acted.append(clean(reply ?? text.prefix(1).lowercased() + text.dropFirst()))
    }

    /// Lists, outlines and canvases take keys too (type-select, shortcuts), so typing there is not
    /// refused, but the reply says where the text went: an Xcode issue list kept focus after a
    /// click and swallowed a whole line meant for the editor.
    private func typeDestination(_ target: TargetWindow) -> String {
        let app = AXUIElementCreateApplication(target.pid)
        guard let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)) else { return "" }
        // An element that does not say what it is gives no ground for the warning: Calculator's keypad view
        // is AXUnknown and takes every digit.
        guard TargetWindow.attribute(focused, kAXRoleAttribute) as? String != kAXUnknownRole else { return "" }
        var names: CFArray?
        AXUIElementCopyAttributeNames(focused, &names)
        let takesText = Self.isTextRole(focused) || ((names as? [String]) ?? []).contains(kAXSelectedTextRangeAttribute)
            || Self.typesIntoSelectedCell(cells: (TargetWindow.attribute(focused, "AXSelectedCells") as? [AnyObject])?.count ?? 0,
                                          rows: (TargetWindow.attribute(focused, kAXSelectedRowsAttribute) as? [AnyObject])?.count ?? 0)
        let listed = state?.entries.contains { CFEqual($0.element, focused) } == true
        let role = (TargetWindow.attribute(focused, kAXRoleAttribute) as? String ?? "element")
            .replacingOccurrences(of: "AX", with: "").lowercased()
        return Self.typeDestinationNote(takesText: takesText, name: listed ? named(focused) : "\(role) \(label(focused))")
    }

    /// A spreadsheet types into its selected cell: Numbers reports the table as focused, with selected
    /// cells and no selected rows. A Finder list also has selected cells, but they come with a selected
    /// row, and typing there jumps to a file by name.
    package static func typesIntoSelectedCell(cells: Int, rows: Int) -> Bool { cells > 0 && rows == 0 }

    package static func valueText(_ element: AXUIElement) -> String? {
        TargetWindow.attribute(element, kAXValueAttribute).map { "\($0)" }
    }

    /// The index of the one value that differs, or nil when none or several changed.
    package static func onlyChanged(before: [String?], after: [String?]) -> Int? {
        guard before.count == after.count else { return nil }
        let changed = before.indices.filter { before[$0] != after[$0] }
        return changed.count == 1 ? changed[0] : nil
    }

    package static func focusMismatchNote(name: String, value: String) -> String {
        "; it went to \(name), now \(HandState.quote(value)) (the app names another element as focused, but only this one changed)"
    }

    package static func typeDestinationNote(takesText: Bool, name: String) -> String {
        takesText ? "" : " into \(name), which is not a text field; check where the text went, and click the field you meant before typing again"
    }

    /// `[12] link "Next"` when the element is in the last listing, else its label.
    private func named(_ element: AXUIElement) -> String {
        // A number taken from `find` before any `glue state` printed only the label: 'set "Adjust the text size"'.
        if let entry = (state?.entries ?? []).first(where: { CFEqual($0.element, element) })
            ?? found?.entries.first(where: { CFEqual($0.element, element) }) {
            let line = entry.line().trimmingCharacters(in: .whitespaces)
            return line.count > 100 ? String(line.prefix(99)) + "…" : line
        }
        return label(element)
    }

    @MainActor private func observeResult(_ next: HandState, target: TargetWindow) async throws {
        if let edit = pendingTextEdit {
            pendingTextEdit = nil
            let match = edit.matches(in: next)
            evidence.readback = match == true
            windowState?.lastAction?.requestedChangeObserved = evidence.confirmed
            if match == false {
                throw HandError("the original field contains different text after typing. Inspect it before retrying", code: "text_mismatch")
            }
            observations.append(match == true ? "text verified in the original field" : "original field unavailable; text unverified")
        }
        if let pending = pendingObservation {
            let after = pending.observedAfter(in: next)
            evidence.readback = pending.confirmed(after: after)
            windowState?.lastAction?.requestedChangeObserved = evidence.confirmed
            observations.append(pending.result(after: after))
            pendingObservation = nil
            // Font Book's slider set to the size it already showed got advice to step it to apply the value.
            if !rewroteSlider, !pending.alreadyHeld(after: after), state.map({ next.onlyChanged(pending.element, since: $0) }) == true,
               let note = Self.unfinishedEditNote(role: pending.role, observed: pending.observed(after: after),
                                                  focused: TargetWindow.attribute(pending.element, kAXFocusedAttribute) as? Bool,
                                                  web: Self.isWebContent(pending.element), id: pending.id) {
                observations.append(note)
            }
            if after != nil, pending.requested != nil, !evidence.confirmed,
               [kAXTextAreaRole, kAXTextFieldRole, "AXComboBox"].contains(pending.role) {
                throw HandError("the original field did not retain the requested text. Inspect it before retrying", code: "text_mismatch")
            }
            if pending.needsPicture(after: after) {
                observations.append(try await verificationPicture(target))
            }
        }
        if let note = pendingDragNote {
            pendingDragNote = nil
            observations.append(note)
            observations.append(try await verificationPicture(target))
        }
    }

    private func observationLines(since index: Int = 0) -> String {
        let lines = observations.dropFirst(index)
        return lines.isEmpty ? "" : "\n" + lines.joined(separator: "\n")
    }

    private func okLine() -> String {
        guard !acted.isEmpty else { return "ok" }
        let line = "ok · " + acted.joined(separator: "; ")
        return line.count > 400 ? String(line.prefix(399)) + "…" : line
    }

    private func label(_ element: AXUIElement) -> String {
        let title = TargetWindow.attribute(element, kAXTitleAttribute) as? String
        let description = TargetWindow.attribute(element, kAXDescriptionAttribute) as? String
        let role = TargetWindow.attribute(element, kAXRoleAttribute) as? String ?? "element"
        // A table cell's text is its value; without it the reply named the click "AXStaticText".
        // Pages' paragraph style rows are untitled buttons named only by their value.
        let text = role == kAXStaticTextRole || role == kAXButtonRole ? TargetWindow.attribute(element, kAXValueAttribute) as? String : nil
        // An untitled slider was reported as `set "AXSlider"` before the first listing (Numbers cell).
        if let name = [title, description, text].compactMap({ $0 }).first(where: { !$0.isEmpty }) { return HandState.quote(name) }
        // Pages' untitled "Text Color" pop-up was reported as "clicked popupbutton"; say it as state does.
        if role == kAXPopUpButtonRole, let value = TargetWindow.attribute(element, kAXValueAttribute) as? String, !value.isEmpty {
            return "popup value=" + HandState.quote(value)
        }
        return Self.plainRole(role)
    }

    /// `AXSlider` → `slider`, for replies about an element that has no name, in the words state uses.
    package static func plainRole(_ role: String) -> String {
        let words = [kAXPopUpButtonRole: "popup", kAXIncrementorRole: "stepper", kAXStaticTextRole: "text",
                     "AXDisclosureTriangle": "disclosure", kAXRadioButtonRole: "radio", kAXMenuButtonRole: "button",
                     "AXSecureTextField": "textfield", kAXProgressIndicatorRole: "progress"]
        if let word = words[role] { return word }
        return role.hasPrefix("AX") && role.count > 2 ? String(role.dropFirst(2)).lowercased() : role
    }

    package static func dialogField(matching field: AXUIElement, in sheet: AXUIElement) -> AXUIElement? {
        guard let frame = HandState.frame(field), let role = TargetWindow.attribute(field, kAXRoleAttribute) as? String,
              let value = TargetWindow.attribute(field, kAXValueAttribute) as? String else { return nil }
        var matches: [AXUIElement] = []
        let incomplete = Capture.walk(sheet, budget: 2_000, seconds: 1.5) { element, attributes, _ in
            if attributes["AXHidden"] as? Bool == true { return false }
            if attributes.role == role, attributes[kAXValueAttribute] as? String == value, attributes.frame == frame {
                matches.append(element)
            }
            return true
        }
        guard !incomplete, matches.count == 1 else { return nil }
        return matches[0]
    }

    /// AppKit file-dialog columns expose rows as groups selected through their AXList parent.
    package static func selectableListItem(of element: AXUIElement) -> (list: AXUIElement, item: AXUIElement)? {
        var current = element
        for _ in 0..<4 {
            guard let parent = HandState.element(TargetWindow.attribute(current, kAXParentAttribute)) else { return nil }
            if TargetWindow.attribute(parent, kAXRoleAttribute) as? String == kAXListRole {
                var writable = DarwinBoolean(false)
                guard AXUIElementIsAttributeSettable(parent, kAXSelectedChildrenAttribute as CFString, &writable) == .success,
                      writable.boolValue,
                      (TargetWindow.attribute(parent, kAXChildrenAttribute) as? [AXUIElement])?.contains(where: { CFEqual($0, current) }) == true else { return nil }
                return (parent, current)
            }
            current = parent
        }
        return nil
    }

    /// The table row `element` sits in (or is), when accessibility lets its selection be set.
    package static func selectableRow(of element: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<4 {
            guard let node = current else { return nil }
            if TargetWindow.attribute(node, kAXRoleAttribute) as? String == kAXRowRole {
                var settable = DarwinBoolean(false)
                let ok = AXUIElementIsAttributeSettable(node, kAXSelectedAttribute as CFString, &settable) == .success
                return ok && settable.boolValue ? node : nil
            }
            current = HandState.element(TargetWindow.attribute(node, kAXParentAttribute))
        }
        return nil
    }

    /// A column view item: a text field in a group whose parent list, inside a browser, takes a settable selection.
    package static func columnItem(of element: AXUIElement) -> (item: AXUIElement, list: AXUIElement)? {
        guard let item = HandState.element(TargetWindow.attribute(element, kAXParentAttribute)),
              TargetWindow.attribute(item, kAXRoleAttribute) as? String == kAXGroupRole,
              let list = HandState.element(TargetWindow.attribute(item, kAXParentAttribute)),
              TargetWindow.attribute(list, kAXRoleAttribute) as? String == kAXListRole else { return nil }
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(list, kAXSelectedChildrenAttribute as CFString, &settable) == .success, settable.boolValue else { return nil }
        var current = HandState.element(TargetWindow.attribute(list, kAXParentAttribute))
        for _ in 0..<4 {
            guard let node = current else { return nil }
            if TargetWindow.attribute(node, kAXRoleAttribute) as? String == kAXBrowserRole { return (item, list) }
            current = HandState.element(TargetWindow.attribute(node, kAXParentAttribute))
        }
        return nil
    }

    @MainActor private func nativeSheet(_ target: TargetWindow) throws -> AXUIElement? {
        let focused = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedWindowAttribute))
        let sheet = focused.flatMap { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXSheetRole ? $0 : nil }
            ?? store.raw?.sourceNodes.first(where: { $0.attributes.role == kAXSheetRole })?.element
        guard let sheet else { return nil }
        guard HandState.contains(sheet, in: target) else {
            throw HandError("another window has a modal dialog; no action was sent", code: "outside_dialog")
        }
        return sheet
    }

    /// The file dialog the item actions target: a sheet over the attached window, or the attached
    /// window itself when it is an open or save panel. TextEdit's File > Open is its own window on
    /// macOS 27, where glue refused click and click --double on its files.
    @MainActor private func nativeDialog(_ target: TargetWindow) throws -> AXUIElement? {
        if let sheet = try nativeSheet(target) { return sheet }
        let identifier = TargetWindow.attribute(target.element, kAXIdentifierAttribute) as? String
        return Self.isFilePanelWindow(identifier: identifier) ? target.element : nil
    }

    package static func isFilePanelWindow(identifier: String?) -> Bool {
        identifier.map(TargetWindow.filePanelIdentifiers.contains) ?? false
    }

    /// Opening an item from a panel window closes that window, which is the attached one. The panel
    /// can be gone before AX answers, so a failed reply with the window gone still means it opened.
    /// A sheet behaves the same way: Chrome's file chooser sheet answered AXOpen with -25205 in 10 of
    /// 12 opens while every file reached the page, so a failed reply with
    /// the sheet gone also means it opened.
    @MainActor private func performClosingDialog(_ action: String, on item: AXUIElement, dialog: AXUIElement, target: TargetWindow) throws {
        let ownWindow = CFEqual(dialog, target.element)
        if ownWindow { acted.append("sent the dialog item's open action; the panel window closed, inspect the resulting document") }
        do {
            try perform(action, on: item)
        } catch let error as HandAXActionError {
            let dialogGone = !ownWindow && (TargetWindow.attribute(dialog, kAXRoleAttribute) as? String != kAXSheetRole
                || !HandState.contains(dialog, in: target))
            guard Self.openedDespiteError(ownWindow: ownWindow, windowGone: target.screenFrame == nil, sheetGone: dialogGone) else {
                if ownWindow { acted.removeLast() }
                throw error
            }
        }
        if ownWindow { acted.removeLast() }
    }

    /// Whether an AX error from a dialog item's open action still means the item opened: the dialog it
    /// lived in closed, which is what opening does.
    package static func openedDespiteError(ownWindow: Bool, windowGone: Bool, sheetGone: Bool) -> Bool {
        ownWindow ? windowGone : sheetGone
    }

    /// Points start at the window's content; event locations use AX screen coordinates.
    @MainActor private func point(_ word: String, target: TargetWindow) async throws -> (point: CGPoint, height: CGFloat) {
        guard let window = target.screenFrame else { throw Self.unavailable(target) }
        if word.contains(",") {
            let parts = word.split(separator: ",", omittingEmptySubsequences: false)
            guard parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]), x.isFinite, y.isFinite else {
                throw HandError("a point must be X,Y in window content coordinates", code: "invalid_request")
            }
            let bounds = contentBounds(target, window: window)
            let point = CGPoint(x: bounds.minX + x, y: bounds.minY + y)
            // The picture also covers a sheet or open menu that hangs past the window.
            guard window.contains(point) || Capture.overhangFrames(target.element).contains(where: { $0.contains(point) }) else {
                throw HandError("the point is outside this window", code: "point_outside")
            }
            if let sheet = try nativeSheet(target), HandState.frame(sheet)?.contains(point) != true {
                throw HandError("the point is outside the active dialog; no action was sent", code: "outside_dialog")
            }
            return (point, bounds.height)
        }
        return try await point(of: try await element(word, target: target), word: word, target: target, window: window)
    }

    @MainActor private func point(of element: AXUIElement, word: String, target: TargetWindow,
                                  window: CGRect) async throws -> (point: CGPoint, height: CGFloat) {
        // A list that scrolls inside the page clips its items to its own frame, not the window's: an item
        // scrolled out of such a list still lies inside the window, and its middle is some other element
        // (a shopping site's filter list took the click meant for a hidden option).
        func clips() -> [CGRect] {
            var frames: [CGRect] = []
            var current = HandState.element(TargetWindow.attribute(element, kAXParentAttribute))
            for _ in 0..<40 {
                guard let node = current else { break }
                let role = TargetWindow.attribute(node, kAXRoleAttribute) as? String
                if role == kAXScrollAreaRole || role == "AXWebArea", let frame = HandState.frame(node), frame.width > 2, frame.height > 2 {
                    frames.append(frame)
                }
                if role == "AXWebArea" { break }
                current = HandState.element(TargetWindow.attribute(node, kAXParentAttribute))
            }
            return frames
        }
        // A sheet or popover that hangs past the window is on screen too.
        lazy var shownArea = Capture.overhangFrames(target.element).reduce(window) { $0.union($1) }
        // Accessibility Inspector's path pop-ups report 0×0; the listing placed them in their wrapper.
        let listed = state?.entries.first { CFEqual($0.element, element) }?.frame
        func frameOf() -> CGRect? {
            guard let frame = HandState.frame(element) else { return nil }
            return frame.width < 0.5 || frame.height < 0.5 ? listed ?? frame : frame
        }
        func onScreen() -> CGRect? {
            guard let frame = frameOf(), TargetWindow.attribute(element, "AXHidden") as? Bool != true else { return nil }
            let inWindow = frame.intersection(window)
            let area = !inWindow.isNull && inWindow.width >= 2 && inWindow.height >= 2 ? window : shownArea
            let visible = clips().reduce(frame.intersection(area)) { $0.intersection($1) }
            // Chromium clamps scrolled-away elements to the viewport edge, one point thick.
            return visible.isNull || visible.width < 2 || visible.height < 2 ? nil : visible
        }
        var visible = onScreen()
        // Mostly hidden but small enough to show whole: bring it in rather than click a sliver of it.
        let sliver = visible.map { shown in
            frameOf().map { shown.height < $0.height * 0.5 && $0.height < (clips().first?.height ?? window.height) * 0.5 } ?? false
        } ?? false
        if visible == nil || sliver, actions(element).contains("AXScrollToVisible") {
            try? perform("AXScrollToVisible", on: element)
            try await Task.sleep(nanoseconds: 250_000_000)
            visible = onScreen()
        }
        guard let visible, let frame = frameOf() else {
            throw HandError("element \(word) is out of view; glue scroll toward it, then try again", code: "out_of_view")
        }
        return (CGPoint(x: visible.midX, y: visible.midY), frame.height)
    }

    /// Mouse events reach a window that is not under the real pointer only when they look like the
    /// window server made them: built through NSEvent (which fills the fields AppKit reads back),
    /// subtype 3, the window number in fields 91/92 and the window-local point stamped with the
    /// private CGEventSetWindowLocation. Posting plain CGEvents to the pid delivers nothing, even to
    /// the active app (measured on macOS 26, TextEdit and a Chromium browser).
    private typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
    private static let setWindowLocation: SetWindowLocation? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CGEventSetWindowLocation") else { return nil }
        return unsafeBitCast(symbol, to: SetWindowLocation.self)
    }()

    private func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint, window: (number: Int, bounds: CGRect),
                            button: Int, clicks: Int, flags: NSEvent.ModifierFlags) throws -> CGEvent {
        let inWindow = CGPoint(x: point.x - window.bounds.minX, y: window.bounds.maxY - point.y)
        guard let built = NSEvent.mouseEvent(with: type, location: inWindow, modifierFlags: flags,
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.number,
                                             context: nil, eventNumber: Self.nextEventNumber(), clickCount: clicks,
                                             pressure: type == .leftMouseDown || type == .rightMouseDown ? 1 : 0),
              let event = built.cgEvent else { throw HandError("could not create a mouse event") }
        event.location = point
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        event.setIntegerValueField(.mouseEventSubtype, value: 3)
        try scope(event, window: window, at: point)
        return event
    }

    private static var eventNumber: Int = 0x4000
    private static func nextEventNumber() -> Int { eventNumber += 1; return eventNumber }

    private func scope(_ event: CGEvent, window: (number: Int, bounds: CGRect), at point: CGPoint) throws {
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.number))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.number))
        Self.setWindowLocation?(event, CGPoint(x: point.x - window.bounds.minX, y: point.y - window.bounds.minY))
    }

    /// Posted pointer events vanish in open and save panels, so say so before sending any.
    private func requirePostedPointer(_ target: TargetWindow, at point: CGPoint) throws {
        guard target.isFilePanel(at: point) else { return }
        throw HandError(Self.filePanelPointerMessage, code: "unsupported_target")
    }

    package static let filePanelPointerMessage = "open and save panels ignore pointer events sent by glue, so nothing was sent. Use `glue state` to find the panel's controls, `glue click N` to select a listed file or press a button, or `glue click N --double` to open a listed file when AXOpen is available. Background path entry with Cmd+Shift+G is not supported"

    /// With a point, a sheet over that point is the window that takes the event.
    private func windowRecord(_ target: TargetWindow, at point: CGPoint? = nil) throws -> (number: Int, bounds: CGRect) {
        let minimized = target.isMinimized
        audit?.details.minimized = minimized
        guard !minimized else { throw HandError("this window is minimized; `glue click N` still works, or run `glue focus`", code: "out_of_view") }
        guard !target.isAppHidden else { throw HandError("this app is hidden (⌘H), so pointer actions cannot reach it; `glue click N` still works, or run `glue focus`", code: "out_of_view") }
        guard let record = point.map({ target.pointerWindowRecord(at: $0) }) ?? target.windowRecord else { throw HandError("this window is not on screen", code: "out_of_view") }
        return record
    }

    /// The element under a point in the attached window, found by the app's own hit test — this
    /// works while the window is covered, which a real pointer could not reach. A hidden app
    /// answers no hit test, so the smallest listed element whose frame holds the point stands in.
    @MainActor private func elementUnder(_ point: CGPoint, target: TargetWindow) async throws -> AXUIElement? {
        let registry = self.registry
        let listed = state?.entries.map(\.element) ?? []
        return try await HandWalk.perform {
            var found: AXUIElement?
            if AXUIElementCopyElementAtPosition(registry.app(target.pid), Float(point.x), Float(point.y), &found) == .success,
               let found, HandState.contains(found, in: target) { return found }
            var best: (element: AXUIElement, area: CGFloat)?
            for element in listed {
                guard let frame = HandState.frame(element), frame.contains(point) else { continue }
                let area = frame.width * frame.height
                if best == nil || area < best!.area { best = (element, area) }
            }
            return best?.element
        }
    }

    /// A background window will not take a first click on views that refuse it (text views, most
    /// of AppKit outside buttons), so a pressable element under the point is pressed instead. The
    /// active app gets the real click; so do right and double clicks, which have no AX twin.
    @MainActor private func pressElement(at point: CGPoint, target: TargetWindow, right: Bool, double: Bool) async throws -> String? {
        guard !right, !double, let hit = try await elementUnder(point, target: target) else { return nil }
        // An open menu drops posted clicks, even real ones, and closes without choosing (Pages' Find &
        // Replace options); its item takes AXPress the same as `glue click N`.
        guard !target.isFrontmost || TargetWindow.attribute(hit, kAXRoleAttribute) as? String == kAXMenuItemRole else { return nil }
        try check(target)
        var candidate: AXUIElement? = hit
        for _ in 0..<6 {
            guard let element = candidate, HandState.contains(element, in: target) else { return nil }
            if actions(element).contains(kAXPressAction) {
                try perform(kAXPressAction, on: element)
                return label(element)
            }
            candidate = HandState.element(TargetWindow.attribute(element, kAXParentAttribute))
        }
        return nil
    }

    /// A checkbox or radio button whose value moved after a press that reported an error did act.
    package static func pressToggled(role: String?, before: Any?, after: Any?) -> Bool {
        guard [kAXCheckBoxRole, kAXRadioButtonRole, kAXDisclosureTriangleRole].contains(role ?? ""),
              let before = (before as? NSNumber)?.intValue, let after = (after as? NSNumber)?.intValue else { return false }
        return before != after
    }

    /// Whether a native app shows a menu that takes the next key or click. Browsers are left out: their
    /// suggestion lists open while typing.
    package static func menuTakesInput(pid: pid_t) -> Bool {
        return !WebAccess.isWebEngine(pid) && menuOnScreen(pid: pid)
    }

    /// Whether the element is a menu item or sits in a menu, menu bar or menu bar item.
    package static func inFloatingMenu(_ element: AXUIElement, target: TargetWindow) -> Bool {
        let menus = HandState.floatingMenus(in: target)
        guard !menus.isEmpty else { return false }
        var current: AXUIElement? = element
        for _ in 0..<8 {
            guard let node = current else { return false }
            if menus.contains(where: { CFEqual($0, node) }) { return true }
            current = HandState.element(TargetWindow.attribute(node, kAXParentAttribute))
        }
        return false
    }

    package static func insideMenu(_ element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<40 {
            guard let node = current else { return false }
            if isMenuRole(TargetWindow.attribute(node, kAXRoleAttribute) as? String) { return true }
            current = HandState.element(TargetWindow.attribute(node, kAXParentAttribute))
        }
        return false
    }

    package static func isMenuRole(_ role: String?) -> Bool {
        [kAXMenuRole, kAXMenuItemRole, kAXMenuBarRole, kAXMenuBarItemRole].contains(role ?? "")
    }

    /// Whether the app shows a menu (a pop-up, context or menu bar menu) on screen right now.
    /// Normal-layer windows on screen, front to back.
    package static func screenOrder() -> [(number: Int, pid: pid_t, bounds: CGRect)] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard info[kCGWindowLayer as String] as? Int == 0, let number = info[kCGWindowNumber as String] as? Int,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict) else { return nil }
            return (number, pid, bounds)
        }
    }

    /// Whether a window of the front app lies above the window and overlaps it, so raising it would cover the person's work.
    package static func frontWindowCovers(_ number: Int, frontPid: pid_t, order: [(number: Int, pid: pid_t, bounds: CGRect)]) -> Bool {
        guard let index = order.firstIndex(where: { $0.number == number }) else { return false }
        let bounds = order[index].bounds
        return order[..<index].contains { $0.pid == frontPid && $0.bounds.intersects(bounds) }
    }

    /// Whether opening a menu in the target window would lift it over the person's front window. When the front
    /// app shows no ordinary window (a permission alert's UserNotificationCenter), the owner of the
    /// topmost ordinary window stands in for it.
    @MainActor package static func raiseWouldCoverFront(_ target: TargetWindow) -> Bool {
        guard let number = target.windowNumber else { return false }
        let order = screenOrder()
        guard let front = frontWindowOwner(NSWorkspace.shared.frontmostApplication?.processIdentifier, order: order) else { return false }
        return frontWindowCovers(number, frontPid: front, order: order)
    }

    /// The refusal for a raise that would cover the front window, naming the overlap that causes it. The guard
    /// is right: a Pages pop-up rose over TextEdit's window with TextEdit still frontmost, and the same pop-up
    /// opened in the background once the two windows no longer overlapped. Without the overlap
    /// in the reply the refusal read as a blanket ban on pop-ups.
    @MainActor package static func coverRefusal(_ target: TargetWindow, _ what: String, file: String = #fileID, line: Int = #line) -> HandError {
        let order = screenOrder()
        guard let number = target.windowNumber, let index = order.firstIndex(where: { $0.number == number }),
              let front = frontWindowOwner(NSWorkspace.shared.frontmostApplication?.processIdentifier, order: order)
        else { return HandError(backgroundOnlyMessage + " (\(what))", code: "foreground_required", file: file, line: line) }
        let name = NSRunningApplication(processIdentifier: front)?.localizedName ?? "the front app"
        let covering = order[..<index].filter { $0.pid == front && $0.bounds.intersects(order[index].bounds) }.map(\.bounds)
        return HandError(backgroundOnlyMessage + " (\(what)) " + overlapNote(front: name, covering: covering, target: order[index].bounds), code: "foreground_required", file: file, line: line)
    }

    package static func overlapNote(front: String, covering: [CGRect], target: CGRect) -> String {
        func rect(_ r: CGRect) -> String { "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))" }
        let windows = covering.map(rect).joined(separator: ", ")
        return "Only the overlap blocks it: \(front)'s window at \(windows) lies over this window at \(rect(target)). "
            + "When this window does not overlap \(front)'s windows, the same command runs in the background without covering anything; "
            + "move this window clear only if it is yours to arrange, otherwise report the limitation."
    }

    /// Numbers opens its formula editor as a window of its own when "=" is typed into a cell, and ordering it in
    /// lifts the document window over the person's other windows; the front app stays the same and nothing in
    /// the accessibility tree says so (2/2 with "=", 0/2 with "41" or "SUM").
    /// It can go over the front app's own window too, hiding the text the person is typing
    /// (3 of 7 raises). glue cannot lower another app's window from the background, but
    /// the front app's windows are the person's to keep on top: raise those back, key window last so the
    /// person's keys stay where they were, and name whatever else is now covered.
    @MainActor package static func raisedNote(before: [(number: Int, pid: pid_t, bounds: CGRect)]?, target: TargetWindow) async -> String {
        guard let before else { return "" }
        let me = ProcessInfo.processInfo.processIdentifier
        var covered = raisedOver(before: before, after: screenOrder(), raised: target.pid, ignoring: me)
        guard !covered.isEmpty else { return "" }
        var restored: [CGRect] = []
        if let front = PopupKeyRouter.frontPID(), front != target.pid,
           covered.contains(where: { $0.pid == front }),
           ![CGMouseButton.left, .right, .center].contains(where: { CGEventSource.buttonState(.hidSystemState, button: $0) }) {
            let mine = covered.filter { $0.pid == front }.map(\.number)
            if !(await restoreFrontWindowsTogether(front, before: before, ignoring: me, raised: target.pid)) {
                raiseBack(front, numbers: frontRaiseOrder(covered: covered, before: before, front: front))
            }
            // The window server applies AXRaise a moment later; Finder's windows read back in the wrong order
            // straight after, so wait for the front app's windows to settle on top.
            var still = raisedOver(before: before, after: screenOrder(), raised: target.pid, ignoring: me)
            let settle = Date().addingTimeInterval(0.6)
            while Date() < settle, still.contains(where: { mine.contains($0.number) }) {
                try? await Task.sleep(nanoseconds: 30_000_000)
                still = raisedOver(before: before, after: screenOrder(), raised: target.pid, ignoring: me)
            }
            restored = covered.filter { was in was.pid == front && !still.contains { $0.number == was.number } }.map(\.bounds)
            covered = still
        }
        func name(_ pid: pid_t) -> String { NSRunningApplication(processIdentifier: pid)?.localizedName ?? "another app" }
        let frontName = NSWorkspace.shared.frontmostApplication.map { $0.localizedName ?? "the front app" } ?? "the front app"
        return restoredNote(app: target.appName, front: frontName, restored: restored)
            + raisedNote(app: target.appName, covered: covered.map { (name($0.pid), $0.bounds) })
    }

    /// The front app's already-active windows can be ordered together by activating it with all its
    /// windows, which keeps the key document and does not commit its marked text (TextEdit);
    /// raising a sibling window would. Other apps' windows immediately behind the whole group are raised
    /// before it; those below its key window are reinserted after it (AXRaise never goes above key).
    /// Minimized documents stay minimized. Deeper interleaving uses the existing repair. Every step
    /// re-reads the front app's key window and stops when it changed.
    @MainActor private static func restoreFrontWindowsTogether(_ pid: pid_t,
        before: [(number: Int, pid: pid_t, bounds: CGRect)], ignoring: pid_t, raised: pid_t) async -> Bool {
        guard let running = NSRunningApplication(processIdentifier: pid),
              PopupKeyRouter.frontPID() == pid else { return false }
        let app = AXUIElementCreateApplication(pid)
        guard let windows = TargetWindow.attribute(app, kAXWindowsAttribute) as? [AXUIElement],
              let key = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)),
              let keyNumber = BackgroundKeyRelay.exactNumber(key) else { return false }
        var ids: [Int] = []
        for window in windows {
            guard let minimized = TargetWindow.attribute(window, kAXMinimizedAttribute) as? Bool else { return false }
            if minimized { continue }
            guard let number = BackgroundKeyRelay.exactNumber(window) else { return false }
            ids.append(Int(number))
        }
        let old = before.map { ($0.number, $0.pid) }
        let now = screenOrder().map { ($0.number, $0.pid) }
        let grouped = canRestoreWindowGroup(before: old, current: now, front: pid,
                                             ignoring: ignoring, windows: ids, key: Int(keyNumber))
        let gap = interleavedRestoreOrder(before: old, current: now, front: pid,
                                          ignoring: ignoring, windows: ids, key: Int(keyNumber))
        guard grouped || gap != nil else { return false }
        // Another app's AXRaise stays below the front app's key window. Only repair this verified
        // gap shape; raising a sibling of the key window would commit the person's marked text.
        var between: [AXUIElement] = []
        for number in gap ?? [] {
            guard let owner = before.first(where: { $0.number == number })?.pid,
                  owner != pid, owner != ignoring,
                  let otherWindows = TargetWindow.attribute(AXUIElementCreateApplication(owner), kAXWindowsAttribute) as? [AXUIElement],
                  let window = otherWindows.first(where: { BackgroundKeyRelay.exactNumber($0).map(Int.init) == number })
            else { return false }
            between.append(window)
        }
        func sameKey() -> Bool {
            guard PopupKeyRouter.frontPID() == pid,
                  let stillKey = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)) else { return false }
            return CFEqual(stillKey, key)
        }
        // Windows behind the whole front group must be raised first. Raising them
        // after activation would insert them below the key but above the other documents.
        let trailing = grouped ? trailingRestoreOrder(before: old, current: now, front: pid,
            ignoring: ignoring, windows: ids, key: Int(keyNumber), raised: raised) : nil
        var behind: [AXUIElement] = []
        for number in trailing ?? [] {
            guard let owner = before.first(where: { $0.number == number })?.pid,
                  owner != pid, owner != ignoring,
                  let otherWindows = TargetWindow.attribute(AXUIElementCreateApplication(owner), kAXWindowsAttribute) as? [AXUIElement],
                  let window = otherWindows.first(where: { BackgroundKeyRelay.exactNumber($0).map(Int.init) == number })
            else { behind = []; break }
            behind.append(window)
        }
        var sentRaise = false
        for window in behind {
            guard !Task.isCancelled, sameKey() else { return true }
            sentRaise = true
            guard HandInput.perform(window, kAXRaiseAction as CFString) == .success else { return true }
        }
        if sentRaise {
            let wanted = Set(trailing ?? [])
            func trailingIsReady() -> Bool {
                let order = screenOrder()
                guard let targetIndex = order.firstIndex(where: { $0.pid == raised }) else { return false }
                return wanted.allSatisfy { id in order.firstIndex(where: { $0.number == id }).map { $0 < targetIndex } ?? false }
            }
            let settle = Date().addingTimeInterval(0.3)
            while !trailingIsReady(), Date() < settle {
                guard !Task.isCancelled, sameKey() else { return true }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            guard !Task.isCancelled, sameKey(), trailingIsReady() else { return true }
        }
        guard sameKey(), running.activate(options: [.activateAllWindows]) else { return sentRaise }
        if !between.isEmpty {
            // Wait for the group ordering before re-inserting the gap. Once activation
            // was sent, never fall through to the key-changing AXRaise fallback.
            let group = before.filter { $0.pid == pid }.map(\.number)
            func groupIsReady() -> Bool {
                Array(screenOrder().filter { $0.pid != ignoring }.prefix(group.count).map(\.number)) == group
            }
            let settle = Date().addingTimeInterval(0.3)
            while !groupIsReady(), Date() < settle {
                guard !Task.isCancelled, sameKey() else { return true }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            guard groupIsReady() else { return true }
            for window in between {
                guard !Task.isCancelled, sameKey() else { return true }
                if HandInput.perform(window, kAXRaiseAction as CFString) != .success { break }
            }
        }
        return true
    }

    /// A gap immediately below the key window can be put back after group activation.
    /// Deeper interleaving needs a different operation: AXRaise always inserts below key.
    package static func interleavedRestoreOrder(before: [(number: Int, pid: pid_t)],
                                        current: [(number: Int, pid: pid_t)], front: pid_t,
                                        ignoring: pid_t, windows: [Int], key: Int) -> [Int]? {
        let old = before.filter { $0.pid != ignoring }
        let group = old.filter { $0.pid == front }.map(\.number)
        guard group.count >= 2, old.first?.number == key, group.first == key,
              Set(group).count == group.count, windows.count == group.count,
              Set(windows) == Set(group), current.filter({ $0.pid == front }).map(\.number) == group,
              let second = old.firstIndex(where: { $0.number == group[1] }), second > 1,
              Array(old[second...].prefix(group.count - 1).map(\.number)) == Array(group.dropFirst())
        else { return nil }
        let gap = Array(old[1..<second])
        guard gap.allSatisfy({ item in current.contains { $0.number == item.number && $0.pid == item.pid } }),
              current.filter({ item in gap.contains { $0.number == item.number } }).map(\.number) == gap.map(\.number)
        else { return nil }
        return gap.reversed().map(\.number)
    }

    /// A contiguous group followed by a background block can be restored by raising
    /// that block before the group. Reject reordered, missing, or newly visible documents.
    package static func trailingRestoreOrder(before: [(number: Int, pid: pid_t)],
                                     current: [(number: Int, pid: pid_t)], front: pid_t,
                                     ignoring: pid_t, windows: [Int], key: Int, raised: pid_t) -> [Int]? {
        guard canRestoreWindowGroup(before: before, current: current, front: front,
                                    ignoring: ignoring, windows: windows, key: key) else { return nil }
        let old = before.filter { $0.pid != ignoring }
        guard let targetIndex = old.firstIndex(where: { $0.pid == raised }),
              targetIndex > windows.count else { return nil }
        let trailing = Array(old[windows.count..<targetIndex])
        guard trailing.allSatisfy({ item in current.contains { $0.number == item.number && $0.pid == item.pid } }),
              current.filter({ item in trailing.contains { $0.number == item.number } }).map(\.number) == trailing.map(\.number)
        else { return nil }
        return trailing.reversed().map(\.number)
    }

    package static func canRestoreWindowGroup(before: [(number: Int, pid: pid_t)],
                                      current: [(number: Int, pid: pid_t)], front: pid_t,
                                      ignoring: pid_t, windows: [Int], key: Int) -> Bool {
        let old = before.filter { $0.pid != ignoring }
        let group = old.filter { $0.pid == front }.map(\.number)
        guard !group.isEmpty, group.first == key, Set(group).count == group.count,
              windows.count == group.count, Set(windows) == Set(group),
              Array(old.prefix(group.count).map(\.number)) == group,
              current.filter({ $0.pid == front }).map(\.number) == group else { return false }
        return true
    }

    /// Covered windows of the front app, back to front as they were before, so raising them in turn keeps their order.
    package static func frontRaiseOrder(covered: [(number: Int, pid: pid_t, bounds: CGRect)], before: [(number: Int, pid: pid_t, bounds: CGRect)],
                                front: pid_t) -> [Int] {
        func at(_ number: Int) -> Int { before.firstIndex { $0.number == number } ?? 0 }
        return covered.filter { $0.pid == front }.map(\.number).sorted { at($0) > at($1) }
    }

    /// AXRaise the front app's windows with these numbers, then its focused window again: raising a window of the
    /// active app makes it the key window, and the person's keys must stay in the window they were typing in.
    @MainActor package static func raiseBack(_ pid: pid_t, numbers: [Int]) {
        let app = AXUIElementCreateApplication(pid)
        let windows = TargetWindow.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let key = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute))
        func window(_ number: Int) -> AXUIElement? { windows.first { BackgroundKeyRelay.exactNumber($0).map(Int.init) == number } }
        var raisedKey = false
        for number in numbers {
            guard let w = window(number) else { continue }
            if let key, CFEqual(key, w) { raisedKey = true; continue }
            _ = HandInput.perform(w, kAXRaiseAction as CFString)
        }
        if let key, raisedKey || !numbers.isEmpty { _ = HandInput.perform(key, kAXRaiseAction as CFString) }
    }

    package static func restoredNote(app: String, front: String, restored: [CGRect]) -> String {
        guard !restored.isEmpty else { return "" }
        func rect(_ r: CGRect) -> String { "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))" }
        let windows = restored.prefix(3).map { "\(front)'s window at \(rect($0))" }.joined(separator: ", ")
        return "\n\(app) brought its window forward over \(windows), the front app's; glue raised it back on top, so the person "
            + "may have seen it flicker. Their keys stay in the same window"
    }

    /// Windows of other apps that a window of `raised` overlapped from below (or did not exist) before the
    /// action and now lies above. A new window must add coverage beyond this app's old footprint.
    /// Windows of `ignoring` (glue's own panels) do not count.
    package static func raisedOver(before: [(number: Int, pid: pid_t, bounds: CGRect)], after: [(number: Int, pid: pid_t, bounds: CGRect)],
                           raised: pid_t, ignoring: pid_t) -> [(number: Int, pid: pid_t, bounds: CGRect)] {
        func index(_ order: [(number: Int, pid: pid_t, bounds: CGRect)], _ number: Int) -> Int? { order.firstIndex { $0.number == number } }
        var covered: [(number: Int, pid: pid_t, bounds: CGRect)] = []
        for (i, other) in after.enumerated() where other.pid != raised && other.pid != ignoring {
            let lifted = after[..<i].contains { mine in
                guard mine.pid == raised, mine.bounds.intersects(other.bounds) else { return false }
                guard let otherWas = index(before, other.number) else { return false }
                if let was = index(before, mine.number) { return otherWas < was }
                // A new sheet inside an already covering document adds no occlusion.
                // Subtract the union of this app's previous coverage, not each window separately.
                var added = [mine.bounds.intersection(other.bounds)].filter { !$0.isEmpty }
                for previous in before[..<otherWas] where previous.pid == raised {
                    let covered = previous.bounds.intersection(before[otherWas].bounds)
                    added = added.flatMap { rect -> [CGRect] in
                        let cut = rect.intersection(covered)
                        guard !cut.isNull, !cut.isEmpty else { return [rect] }
                        return [
                            CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut.minY - rect.minY),
                            CGRect(x: rect.minX, y: cut.maxY, width: rect.width, height: rect.maxY - cut.maxY),
                            CGRect(x: rect.minX, y: cut.minY, width: cut.minX - rect.minX, height: cut.height),
                            CGRect(x: cut.maxX, y: cut.minY, width: rect.maxX - cut.maxX, height: cut.height)
                        ].filter { !$0.isEmpty }
                    }
                    if added.isEmpty { return false }
                }
                return !added.isEmpty
            }
            if lifted { covered.append((other.number, other.pid, other.bounds)) }
        }
        return covered
    }

    package static func raisedNote(app: String, covered: [(name: String, bounds: CGRect)]) -> String {
        guard !covered.isEmpty else { return "" }
        func rect(_ r: CGRect) -> String { "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))" }
        let windows = covered.prefix(3).map { "\($0.name)'s window at \(rect($0.bounds))" }.joined(separator: ", ")
        return "\n\(app) brought its window forward over \(windows). "
            + "glue cannot send it back from the background, so it may now cover what the person was looking at — tell them"
    }

    /// The person's key window when they are working in another window of the attached window's own app.
    @MainActor package static func personKeyWindow(_ target: TargetWindow) -> AXUIElement? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid,
              let key = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedWindowAttribute)),
              !CFEqual(key, target.element) else { return nil }
        return key
    }

    /// Chrome makes the attached background window its key window when a click there opens a new tab
    /// (target=_blank), and the person's next keys in their own window of the same Chrome go to the attached
    /// window instead; the front app stays the same (3/3, and 2/2 with no
    /// typing). When the attached window, or a window the action opened, took key from the person's window,
    /// glue raises the person's window again — it was the app's key window a moment ago — and says so.
    /// It watches while the action runs, because the page load after the click kept the person's keys in the
    /// attached window for 0.4 s when glue only looked afterwards.
    @MainActor package final class PersonKeyGuard {
        private var person: AXUIElement
        let target: TargetWindow, existing: [AXUIElement]
        private(set) var took = 0
        private var watcher: Task<Void, Never>?
        private var clickMonitor: PersonWindowClickMonitor?
        private var lastReturnedPerson: AXUIElement?
        private var personChoseAfterReturn = false
        private var reclaimedTarget = false

        init?(person: AXUIElement?, target: TargetWindow, existing: [AXUIElement]?) {
            guard let person else { return nil }
            self.person = person; self.target = target; self.existing = existing ?? []
            // A click on an owned window is an explicit choice, including the attached window.
            // Only keep its window identity briefly; never retain keys, text, or pointer history.
            clickMonitor = PersonWindowClickMonitor.start()
            watcher = Task { @MainActor [weak self] in
                while !Task.isCancelled, let self {
                    self.giveBack()
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
        }

        private var app: AXUIElement { AXUIElementCreateApplication(target.pid) }
        private func key() -> AXUIElement? { HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)) }
        private func giveBack() {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid, let now = key() else { return }
            observeChoice(now)
            guard Hands.tookPersonKey(person: person, now: now, attached: target.element, existing: existing,
                                      appStillFront: true, same: { CFEqual($0, $1) }) else { return }
            took += 1
            lastReturnedPerson = person
            personChoseAfterReturn = false
            _ = HandInput.perform(person, kAXRaiseAction as CFString)
        }

        private func observeChoice(_ now: AXUIElement) {
            if clickMonitor?.accepts(window: BackgroundKeyRelay.exactNumber(now), at: ProcessInfo.processInfo.systemUptime) == true {
                person = now
                if CFEqual(now, target.element) { reclaimedTarget = true }
                personChoseAfterReturn = lastReturnedPerson.map { !CFEqual($0, now) } ?? false
            }
        }

        func checkForReclaim(returningKey: Bool = true) throws {
            if returningKey { giveBack() }
            else if PopupKeyRouter.frontPID() == target.pid, let now = key() { observeChoice(now) }
            guard !reclaimedTarget else {
                throw HandError("the person selected the attached window during this request; later actions were not sent. Earlier actions may have taken effect. Inspect the result before starting a new request", code: "busy")
            }
        }

        func finish() async -> String {
            defer { clickMonitor?.finish(); clickMonitor = nil }
            watcher?.cancel(); watcher = nil
            // The new tab can take key a moment after the click returns.
            let settle = Date().addingTimeInterval(0.25)
            while Date() < settle {
                giveBack()
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            guard took > 0 else { return "" }
            let deadline = Date().addingTimeInterval(0.5)
            while Date() < deadline, key().map({ !CFEqual($0, person) }) ?? true { try? await Task.sleep(nanoseconds: 20_000_000) }
            let returnedPerson = lastReturnedPerson ?? person
            let title = TargetWindow.attribute(returnedPerson, kAXTitleAttribute) as? String ?? ""
            if personChoseAfterReturn {
                return "\n\(target.appName) changed its key window during this action; glue tried to return it to \(HandState.quote(title)). "
                    + "The person then chose another window, which glue left selected. Earlier keys may have gone to the attached window — tell them"
            }
            return Hands.keyWindowNote(app: target.appName, personTitle: title, returned: key().map { CFEqual($0, returnedPerson) } ?? false)
        }
    }

    /// Capture the window chosen by a click before the event reaches its app. NSEvent's global
    /// monitor arrives after dispatch and can lose a race with the 20 ms key-window watcher.
    /// The tap returns every event unchanged and retains only a window number and expiry time.
    package final class PersonWindowClickMonitor: @unchecked Sendable {
        private let lock = NSLock()
        private var intent = PersonWindowIntent()
        private var ended = false
        private var failed = false
        private var port: CFMachPort?
        private let ready = DispatchSemaphore(value: 0)
        private let done = DispatchSemaphore(value: 0)

        static func start() -> PersonWindowClickMonitor? {
            let monitor = PersonWindowClickMonitor()
            Thread.detachNewThread { monitor.watch() }
            guard monitor.ready.wait(timeout: .now() + 1) == .success, monitor.healthy else {
                monitor.finish(); return nil
            }
            return monitor
        }

        private var healthy: Bool {
            lock.lock(); defer { lock.unlock() }
            return !ended && !failed && port.map { CGEvent.tapIsEnabled(tap: $0) } == true
        }

        func click(source: pid_t, own: pid_t, command: Bool, window: UInt32?, at: TimeInterval) {
            guard source != own else { return }
            lock.lock(); defer { lock.unlock() }
            intent.click(window: command ? nil : window, at: at)
        }

        func accepts(window: UInt32?, at: TimeInterval) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !ended && !failed else { return false }
            return intent.accepts(window: window, at: at)
        }

        func failedTap() {
            lock.lock(); failed = true; lock.unlock()
        }

        func finish() {
            lock.lock(); ended = true; lock.unlock()
            _ = done.wait(timeout: .now() + 1)
        }

        private func watch() {
            let callback: CGEventTapCallBack = { _, type, event, context in
                let monitor = Unmanaged<PersonWindowClickMonitor>.fromOpaque(context!).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    monitor.failedTap()
                    return Unmanaged.passUnretained(event)
                }
                let number = event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent)
                monitor.click(source: pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID)),
                              own: getpid(), command: event.flags.contains(.maskCommand),
                              window: number > 0 ? UInt32(exactly: number) : nil,
                              at: ProcessInfo.processInfo.systemUptime)
                return Unmanaged.passUnretained(event)
            }
            let mask = CGEventMask(1) << CGEventType.leftMouseDown.rawValue
            guard let tap = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .headInsertEventTap,
                                              options: .defaultTap, eventsOfInterest: mask, callback: callback,
                                              userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
                lock.lock(); failed = true; lock.unlock(); ready.signal(); done.signal(); return
            }
            let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            lock.lock(); port = tap; lock.unlock(); ready.signal()
            while true {
                lock.lock(); let stop = ended || failed; lock.unlock()
                if stop { break }
                CFRunLoopRunInMode(.defaultMode, 0.01, false)
            }
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
            CFMachPortInvalidate(tap)
            lock.lock(); port = nil; lock.unlock(); done.signal()
        }
    }

    /// A click must be followed by that exact window becoming key. Unrelated input, a click on the
    /// old person window, or an expired click cannot excuse the attached window taking focus.
    package struct PersonWindowIntent {
        private var window: UInt32?
        private var until: TimeInterval = 0

        mutating func click(window: UInt32?, at: TimeInterval) {
            self.window = window
            until = at + 0.5
        }

        mutating func accepts(window: UInt32?, at: TimeInterval) -> Bool {
            guard at <= until else { self.window = nil; return false }
            guard let window, self.window == window else { return false }
            self.window = nil
            return true
        }
    }

    /// Key moved off the person's window to the attached window or to a window this action opened, while the
    /// app is still in front. Key moving to some other existing window is the person's own doing and is left alone.
    package static func tookPersonKey<W>(person: W, now: W?, attached: W, existing: [W], appStillFront: Bool, same: (W, W) -> Bool) -> Bool {
        guard appStillFront, let now, !same(now, person) else { return false }
        return same(now, attached) || !existing.contains { same($0, now) }
    }

    package static func keyWindowNote(app: String, personTitle: String, returned: Bool) -> String {
        let window = personTitle.isEmpty ? "the person's \(app) window" : "the person's window \(HandState.quote(personTitle))"
        if returned {
            return "\n\(app) made the attached window its key window, taking keys from \(window); glue raised that window again. "
                + "Keys the person typed in that moment may have gone to the attached window — tell them"
        }
        return "\n\(app) made the attached window its key window, taking keys from \(window), and glue could not give it back; "
            + "the person's next keys go to the attached window — tell them now"
    }

    package static func frontWindowOwner(_ frontmost: pid_t?, order: [(number: Int, pid: pid_t, bounds: CGRect)]) -> pid_t? {
        if let frontmost, order.contains(where: { $0.pid == frontmost }) { return frontmost }
        return order.first?.pid
    }

    /// While a context menu is open Chrome runs no page script: `glue js` timed out after 15 s and the script
    /// could still land once the menu closed.
    package static func contextMenuOpenedReply(_ shown: String) -> String {
        "opened the context menu of \(shown); choose an item with glue click N, or close it with glue key escape. "
            + "The page runs no script while the menu is open"
    }

    package static func refuseScriptWhileMenuOpen(_ target: TargetWindow) throws {
        guard menuOnScreen(pid: target.pid) else { return }
        throw HandError("a menu is open in the browser, and the page runs no script until it closes, so nothing was sent. "
            + "Choose an item with `glue click N`, or close the menu with `glue key escape`, then try again", code: "menu_open")
    }

    package static func menuOnScreen(pid: pid_t) -> Bool {
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { info in
            info[kCGWindowOwnerPID as String] as? pid_t == pid && info[kCGWindowLayer as String] as? Int == menuLevel
                && (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05
        }
    }

    /// The window the real pointer would hit at a point (window-server order, front to back).
    package static func topWindow(at point: CGPoint) -> Int? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in list {
            // Normal and floating windows (layers 0–19) take the pointer; the Dock's full-screen window
            // (20), the menu bar and other system layers, and anything below the desktop do not.
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard (0..<20).contains(layer), (info[kCGWindowAlpha as String] as? Double) ?? 1 > 0.05,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict), bounds.contains(point) else { continue }
            return info[kCGWindowNumber as String] as? Int
        }
        return nil
    }

    private static let textRoles: Set<String> = [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole]

    /// An AppKit text field hands its value to the app when editing ends, not when AX writes it: a Pages
    /// position field showed "4.5 in" while the shape stayed put until Return or Tab. Tab, not
    /// Return, because Return in a web form submits it.
    /// An AppKit combobox applies its value only on Return inside it: TextEdit's font size box and the
    /// Fonts panel showed "24"/"36" while the text kept its size, and AXConfirm did nothing.
    /// Unfocused, Return or Tab would land in the document, so the way in is a click and typing.
    /// The listing's summary line says nothing changed. An "out of view" line can come first: a Finder
    /// drag behind another app moved nothing and the background hint stayed silent.
    package static func listingUnchanged(_ listing: String) -> Bool {
        listing.split(separator: "\n").contains { $0.hasPrefix("unchanged · ") }
    }

    package static func unfinishedEditNote(role: String, observed: Bool, focused: Bool?, web: Bool, id: String = "N") -> String? {
        guard observed, !web else { return nil }
        if role == kAXSliderRole {
            // A Numbers cell slider takes the written value and the cell keeps its old one; only a step applies it.
            return "Nothing else changed yet. Some apps move a slider on a written value without applying it; if the app still shows the old value, run `glue press \(id) AXIncrement` and then `glue press \(id) AXDecrement`."
        }
        if role == kAXComboBoxRole {
            return focused == true
                ? "Nothing else changed yet. A combobox usually applies its value only when Return is pressed in it; run `glue key return`."
                : "Nothing else changed yet. A combobox usually applies its value only when Return is pressed in it, and this one does not have keyboard focus; click it, press ⌘A, then `glue type` the value with --enter."
        }
        guard role == kAXTextFieldRole else { return nil }
        // TextEdit's Table panel never takes keyboard focus from its document: Columns showed "4" while the
        // table kept 3 columns, and Tab would have gone into a table cell.
        guard focused == true else {
            return "Nothing else changed yet, and this field does not have keyboard focus, so the app may not have taken the value. If it still acts on the old value, click the field, press ⌘A, then `glue type` the value with --enter."
        }
        return "Nothing else changed yet, and the field still has keyboard focus. Many apps apply a typed value only when editing ends; run `glue key tab` to finish the edit."
    }

    /// One page of `glue scroll N`: what the scrolling container around N shows. SwiftUI scroll views
    /// may expose no scroll area at all (Weather); a heading's own height then scrolled a few
    /// points, so the window's content stands in for the missing container.
    package static func scrollPageHeight(container: CGRect?, window: CGRect, element: CGFloat, content: CGFloat) -> CGFloat {
        guard let container else { return max(element, content) }
        let visible = container.intersection(window)
        return !visible.isNull && visible.height > 20 ? visible.height : element
    }

    package static func focusesBeforeSet(role: String?, focused: Bool?) -> Bool {
        guard let role, textRoles.contains(role) else { return false }
        return focused != true
    }

    package static func isTextRole(_ element: AXUIElement) -> Bool {
        guard let role = TargetWindow.attribute(element, kAXRoleAttribute) as? String else { return false }
        return textRoles.contains(role)
    }

    /// Inside a web view: those fields take a plain click even in a background window, and ⌘ would
    /// change what the click means to the page.
    private static func isWebContent(_ element: AXUIElement) -> Bool {
        var candidate: AXUIElement? = element
        for _ in 0..<40 {
            guard let current = candidate else { return false }
            if TargetWindow.attribute(current, kAXRoleAttribute) as? String == "AXWebArea" { return true }
            candidate = HandState.element(TargetWindow.attribute(current, kAXParentAttribute))
        }
        return false
    }

    /// A wheel event that both AppKit and Chromium act on: built as a pointer event through NSEvent so
    /// it carries the window number, then retyped to a scroll with precise pixel deltas. A wheel event
    /// created directly with pixel units is ignored by both (measured on macOS 26).
    private func scrollEvent(at point: CGPoint, window: (number: Int, bounds: CGRect),
                             vertical: Double, horizontal: Double) throws -> CGEvent {
        let inWindow = CGPoint(x: point.x - window.bounds.minX, y: window.bounds.maxY - point.y)
        guard let built = NSEvent.mouseEvent(with: .mouseMoved, location: inWindow, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.number,
                                             context: nil, eventNumber: Self.nextEventNumber(), clickCount: 0, pressure: 0),
              let event = built.cgEvent else { throw HandError("could not create a scroll event") }
        event.type = .scrollWheel
        event.location = point
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        for (axis, delta) in [(1, vertical), (2, horizontal)] {
            let lines = Int64((delta / 30).rounded(.towardZero))
            let pixels = Int64(delta.rounded())
            switch axis {
            case 1:
                event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: lines)
                event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: pixels)
                event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: delta)
            default:
                event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: lines)
                event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: pixels)
                event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: delta)
            }
        }
        try scope(event, window: window, at: point)
        return event
    }

    @MainActor private func click(at point: CGPoint, target: TargetWindow, right: Bool, double: Bool) async throws {
        if !target.isFrontmost { try requireForegroundControl() }
        try requirePostedPointer(target, at: point)
        let window = try windowRecord(target, at: point)
        // An inactive app's text views only take a click-through with ⌘ held, as a user would do it;
        // buttons and web content take it plain, and ⌘ would change what the click means there.
        var flags: NSEvent.ModifierFlags = []
        if !target.isFrontmost, let hit = try await elementUnder(point, target: target),
           Self.isTextRole(hit), !Self.isWebContent(hit) {
            flags = .command
        }
        let button = right ? 1 : 0
        for count in 1...(double ? 2 : 1) {
            try check(target)
            let down = try mouseEvent(right ? .rightMouseDown : .leftMouseDown, at: point, window: window, button: button, clicks: count, flags: flags)
            let up = try mouseEvent(right ? .rightMouseUp : .leftMouseUp, at: point, window: window, button: button, clicks: count, flags: flags)
            down.send(toPid: target.pid)
            try await Task.sleep(nanoseconds: 30_000_000)
            up.send(toPid: target.pid)
            if double, count == 1 { try await Task.sleep(nanoseconds: 80_000_000) }
        }
    }

    /// A find panel may change its main document while its own controls stay unchanged.
    @MainActor private func relatedWindowState(_ target: TargetWindow) async throws -> String {
        guard TargetWindow.attribute(target.element, kAXSubroleAttribute) as? String != kAXStandardWindowSubrole else { return "" }
        let app = AXUIElementCreateApplication(target.pid)
        guard let main = HandState.element(TargetWindow.attribute(app, kAXMainWindowAttribute)),
              !CFEqual(main, target.element) else { return "" }
        let title = TargetWindow.attribute(main, kAXTitleAttribute) as? String ?? "Untitled"
        let context = await Capture.readText(main)
        let text = context.isEmpty ? "no readable text" : context
        try check(target)
        return "\nRelated main window \(HandState.quote(title)) (read-only; not proof of success):\n" + String(text.prefix(4000))
    }

    /// A covered Chrome window pauses its page, so a click there is delivered and then not acted on;
    /// bring the window forward first. A posted click would raise it too, but Chrome spends that click on the raise.
    /// Keys and scrolls too: `type` into YouTube's search box under a covered window showed neither the text nor suggestions.
    /// Safari pauses a covered page the same way; its keys already bring it forward like any native app.
    @discardableResult
    @MainActor private func uncoverWebWindow(_ target: TargetWindow, press: Bool = false, shortcut: Bool = false, failure: String = "nothing was clicked") async throws -> Bool {
        guard WebAccess.pausesCoveredPage(target.pid), !target.isFrontmost else { return false }
        let reason: String
        if target.isCovered { reason = "other windows covered all of it, and the browser pauses a covered page" }
        else if WebAccess.isChromiumFamily(target.pid), press { reason = "Chrome ignores clicks in a window that is not in front" }
        else if WebAccess.isChromiumFamily(target.pid), shortcut { reason = "Chrome only takes ⌘ shortcuts in its active window" }
        else { return false }
        try await bringForward(target, app: AXUIElementCreateApplication(target.pid), failure: failure)
        try await Task.sleep(nanoseconds: 120_000_000)
        try check(target)
        observations.append("brought the window forward first: \(reason)")
        return true
    }

    @MainActor private func bringForward(_ target: TargetWindow, app: AXUIElement, activeWindow: () -> Bool = { true }, failure: String) async throws {
        try requireForegroundControl()
        try perform(kAXRaiseAction, on: target.element)
        guard NSRunningApplication(processIdentifier: target.pid)?.activate(options: []) == true else {
            throw HandError("could not activate the attached app; \(failure)", code: "activation_failed")
        }
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            try check(target)
            if TargetWindow.attribute(app, kAXFrontmostAttribute) as? Bool == true, activeWindow() { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard TargetWindow.attribute(app, kAXFrontmostAttribute) as? Bool == true, activeWindow() else {
            throw HandError("the attached window could not become active; \(failure)", code: "activation_failed")
        }
    }

    /// AXRaise makes the attached window key again when one of the app's floating panels holds key focus
    /// (Pages' Find & Replace). Modal dialogs are not floating panels and are left alone.
    @MainActor private func raiseOverFloatingPanel(_ target: TargetWindow, app: AXUIElement) async throws {
        guard let key = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)), !CFEqual(key, target.element),
              [kAXFloatingWindowSubrole, kAXSystemFloatingWindowSubrole].contains(TargetWindow.attribute(key, kAXSubroleAttribute) as? String)
        else { return }
        try perform(kAXRaiseAction, on: target.element)
        let deadline = Date().addingTimeInterval(0.5)
        while Date() < deadline, HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)).map({ !CFEqual($0, target.element) }) ?? true {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// `windowSuffices`: a key combo may go to an active window with nothing focused in it (FileMerge after
    /// its save sheet closes); AppKit hands it to the window and the menu bar. Typing still needs a field.
    @MainActor private func keyboardFocus(_ target: TargetWindow, windowSuffices: Bool = false) async throws {
        let registry = self.registry
        let app = try await HandWalk.perform { registry.app(target.pid) }
        try check(target)
        // Native AppKit key equivalents require the app and the attached window to be active.
        // Do this before sending, never retry a potentially consequential shortcut afterwards.
        var windowActive = false
        try await uncoverWebWindow(target, failure: "no keys were sent")
        if !WebAccess.isChromiumFamily(target.pid) {
            func activeWindow() -> Bool {
                let attribute = TargetWindow.attribute(target.element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole
                    ? kAXMainWindowAttribute : kAXFocusedWindowAttribute
                return HandState.element(TargetWindow.attribute(app, attribute)).map { CFEqual($0, target.element) } ?? false
            }
            if TargetWindow.attribute(app, kAXFrontmostAttribute) as? Bool != true || !activeWindow() {
                try await bringForward(target, app: app, activeWindow: activeWindow, failure: "no keys were sent")
            }
            // A floating panel can hold the keys while the document stays main: with Pages' Find & Replace
            // open, `key cmd+g` on the document was refused as focus elsewhere. A modal dialog
            // is left alone and still refused below.
            try await raiseOverFloatingPanel(target, app: app)
            windowActive = true
        }
        func focused() -> AXUIElement? { HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)) }
        // A dialog the page opened (alert, prompt) is listed under the window but hangs off the app.
        let listed = state?.entries.map(\.element) ?? []
        func ours(_ element: AXUIElement) -> Bool { HandState.contains(element, in: target) || listed.contains { CFEqual($0, element) } }
        if let field = focused(), ours(field) { return }
        var candidate = HandState.element(TargetWindow.attribute(target.element, kAXFocusedUIElementAttribute))
        if candidate == nil {
            candidate = try await HandWalk.perform {
                var found: AXUIElement?
                Capture.walk(target.element) { element, attributes, _ in
                    if attributes[kAXFocusedAttribute] as? Bool == true { found = element }
                    return found == nil
                }
                return found
            }
            try check(target)
        }
        if let field = candidate, ours(field) {
            // Focus recovery must not activate a control: AXPress toggles a checkbox and can
            // submit a button before the requested key is even sent (Chrome).
            _ = HandInput.set(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        guard let field = focused() else {
            if windowSuffices, windowActive { return }
            throw HandError("nothing in this window has focus; click a field first", code: "no_focus")
        }
        guard ours(field) else {
            throw HandError("keyboard focus is in another window. Read state and check the intended editor or dialog before repeating input", code: "other_window_focused")
        }
    }

    package static func requiresFieldDestination(_ combo: String) -> Bool {
        let parts = Set(combo.lowercased().split(separator: "+").map(String.init))
        return parts.isDisjoint(with: ["cmd", "command", "ctrl", "control"])
    }

    @MainActor private func verifySetDestination(_ target: TargetWindow, directWebValue: Bool = false) throws {
        guard let expected = backgroundSetDestination else { return }
        let app = AXUIElementCreateApplication(target.pid)
        let actual = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute))
        // WebKit can report DOM focus on the exact field while the embedding app has no
        // AXFocusedUIElement. That is enough for an addressed AXValue write, never for keys.
        let addressedWebValue = directWebValue && actual == nil && Self.isWebContent(expected)
        guard HandState.contains(expected, in: target),
              Self.acceptsSetFocus(expected, actual: actual,
                                   focused: TargetWindow.attribute(expected, kAXFocusedAttribute) as? Bool,
                                   addressedWebValue: addressedWebValue) else {
            throw HandError("the field selected by set does not have keyboard focus; no value or key was sent to another field. Select the intended field before continuing", code: "focus_lost")
        }
    }

    /// The one existing local file a focused editor's window names for it: the editor's description
    /// is the file name, exactly one selected tab carries it, and one path group resolves to it.
    @MainActor package static func localEditorDocument(field: AXUIElement, target: TargetWindow) throws -> String {
        guard TargetWindow.attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole,
              TargetWindow.attribute(field, kAXFocusedAttribute) as? Bool == true,
              HandState.contains(field, in: target),
              let name = TargetWindow.attribute(field, kAXDescriptionAttribute) as? String,
              !name.isEmpty else { throw HandError("the local file editor is not focused; no save key was sent", code: "focus_lost") }
        var paths = Set<String>()
        var selectedTabs = 0
        Capture.walk(target.element, budget: 2_000, seconds: 0.5) { node, attributes, _ in
            let label = (TargetWindow.attribute(node, kAXDescriptionAttribute) as? String)
                ?? (TargetWindow.attribute(node, kAXTitleAttribute) as? String) ?? ""
            if attributes.role == "AXRadioButton" || attributes.role == "AXTab" {
                if label == name, TargetWindow.attribute(node, kAXSelectedAttribute) as? Bool == true { selectedTabs += 1 }
            }
            if attributes.role == kAXGroupRole, label.hasPrefix("/") || label.hasPrefix("~/") {
                let path = (label as NSString).expandingTildeInPath
                var isDirectory: ObjCBool = false
                if URL(fileURLWithPath: path).lastPathComponent == name,
                   FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue { paths.insert(path) }
            }
            return true
        }
        guard paths.count == 1, selectedTabs == 1, let path = paths.first else {
            throw HandError("the selected editor does not identify one existing local file; no save key was sent", code: "save_source_changed")
        }
        return path
    }

    /// The same proof as `verifySetDestination`, as an answer instead of a refusal.
    @MainActor private func setDestinationConfirmed(_ target: TargetWindow, directWebValue: Bool = false) -> Bool {
        (try? verifySetDestination(target, directWebValue: directWebValue)) != nil
    }

    /// Whether a field still shows `old` a short while after a write the app accepted. Only an unchanged
    /// field is safe to hand to another input path; anything else may be a partial edit.
    package static func valueStayed(_ field: AXUIElement, at old: String) async -> Bool {
        await valueStayed(at: old) { TargetWindow.attribute(field, kAXValueAttribute) as? String }
    }

    package static func valueStayed(at old: String, checks: Int = 6, interval: UInt64 = 50_000_000, read: () -> String?) async -> Bool {
        for attempt in 0..<checks {
            guard read() == old else { return false }
            if attempt < checks - 1 { try? await Task.sleep(nanoseconds: interval) }
        }
        return true
    }

    /// The window's own keys, for a field whose accessibility value write was declined. A grid that
    /// exposes its cells as coordinate-named text fields directly in the table (LibreOffice Calc) is
    /// written through the grid's cell editor; any other field is replaced whole. Returns whether a cell was written.
    @MainActor private func setThroughWindowKeys(_ text: String, field: AXUIElement, target: TargetWindow) async throws -> Bool {
        if TargetWindow.attribute(field, kAXRoleAttribute) as? String == kAXTextFieldRole,
           let table = HandState.element(TargetWindow.attribute(field, kAXParentAttribute)),
           TargetWindow.attribute(table, kAXRoleAttribute) as? String == kAXTableRole,
           Self.gridCoordinate(field) != nil {
            try setGridCellThroughKeyRelay(text, cell: field, table: table, target: target)
            return true
        }
        try await typeThroughKeyRelay(text, into: field, target: target, replacingWholeField: true)
        return false
    }

    /// The A1-style coordinate a grid cell exposes as its title, if it has one.
    package static func gridCoordinate(_ cell: AXUIElement) -> String? {
        guard let title = TargetWindow.attribute(cell, kAXTitleAttribute) as? String, isGridCoordinate(title) else { return nil }
        return title
    }

    package static func isGridCoordinate(_ title: String) -> Bool {
        title.range(of: "^[A-Z]+[1-9][0-9]*$", options: .regularExpression) != nil
    }

    package static func acceptsSetFocus(_ expected: AXUIElement, actual: AXUIElement?, focused: Bool?, addressedWebValue: Bool) -> Bool {
        guard focused == true else { return false }
        if let actual { return CFEqual(expected, actual) }
        return addressedWebValue
    }

    package static func calcEditor(_ field: AXUIElement, belongsTo table: AXUIElement, coordinate: String) -> Bool {
        guard TargetWindow.attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole,
              let group = HandState.element(TargetWindow.attribute(field, kAXParentAttribute)),
              TargetWindow.attribute(group, kAXRoleAttribute) as? String == kAXGroupRole,
              TargetWindow.attribute(group, kAXTitleAttribute) as? String == "Cell " + coordinate,
              let documentGroup = HandState.element(TargetWindow.attribute(group, kAXParentAttribute)),
              let tableParent = HandState.element(TargetWindow.attribute(table, kAXParentAttribute)) else { return false }
        return CFEqual(documentGroup, tableParent)
    }

    @MainActor private func setGridCellThroughKeyRelay(_ text: String, cell: AXUIElement, table: AXUIElement, target: TargetWindow) throws {
        guard !text.isEmpty, !text.hasPrefix("="), !text.contains(where: { $0.isNewline || $0 == "\t" }),
              let coordinate = Self.gridCoordinate(cell),
              HandState.contains(cell, in: target), HandState.contains(table, in: target),
              !Self.menuTakesInput(pid: target.pid) else {
            throw HandError("the grid needs one owned text cell and a nonempty single-line literal; nothing was written", code: "invalid_request")
        }
        var boxes = [AXUIElement]()
        var inputs = [AXUIElement]()
        Capture.walk(target.element) { element, attributes, _ in
            if attributes[kAXRoleAttribute] as? String == kAXTableRole { return false }
            if TargetWindow.attribute(element, kAXIdentifierAttribute) as? String == "pos_window" { boxes.append(element) }
            if attributes[kAXRoleAttribute] as? String == kAXTextAreaRole,
               attributes[kAXTitleAttribute] as? String == "" { inputs.append(element) }
            return true
        }
        guard boxes.count == 1, inputs.count == 1 else {
            throw HandError("the grid's coordinate and input controls are not unique; nothing was written", code: "ambiguous_target")
        }
        let app = AXUIElementCreateApplication(target.pid)
        let relay = try BackgroundKeyRelay(target: target, validateOwnership: { try self.checkKeyRelayOwnership(target) },
            validateRestoration: { try self.checkKeyRelayContext(target) })
        _ = try relay.run {
            @MainActor func verify(_ editing: Bool) throws {
                try self.checkKeyRelayOwnership(target)
                guard HandState.contains(cell, in: target), HandState.contains(table, in: target),
                      TargetWindow.attribute(boxes[0], kAXValueAttribute) as? String == coordinate,
                      let actual = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)),
                      HandState.contains(actual, in: target),
                      CFEqual(actual, cell) || (CFEqual(actual, table) && TargetWindow.attribute(cell, kAXFocusedAttribute) as? Bool == true)
                        || (editing && Self.calcEditor(actual, belongsTo: table, coordinate: coordinate)) else {
                    throw HandError("the grid cell or its editor lost focus; input stopped", code: "focus_lost")
                }
            }
            if TargetWindow.attribute(boxes[0], kAXValueAttribute) as? String != coordinate {
                // Return can advance the grid to the next cell. Address the requested cell
                // again only from this table's idle grid, never from an open editor.
                try self.checkKeyRelayOwnership(target)
                guard let actual = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)),
                      HandState.contains(actual, in: target),
                      CFEqual(actual, table) || HandState.element(TargetWindow.attribute(actual, kAXParentAttribute)).map({ CFEqual($0, table) }) == true,
                      let before = TargetWindow.attribute(cell, kAXValueAttribute) as? String else {
                    throw HandError("the grid has an active editor or another input destination; nothing was written", code: "busy")
                }
                guard HandInput.set(cell, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
                    throw HandError("the requested grid cell could not be focused; nothing was written", code: "focus_lost")
                }
                Thread.sleep(forTimeInterval: 0.06)
                try self.checkKeyRelayOwnership(target)
                guard TargetWindow.attribute(cell, kAXValueAttribute) as? String == before else {
                    throw HandError("the grid cell content changed while focusing it; input stopped", code: "stale_element")
                }
            }
            try verify(false)
            var inserted = ""
            for units in try Self.unicodeChunks(text) {
                try verify(!inserted.isEmpty)
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { throw HandError("could not create a keyboard event") }
                units.withUnsafeBufferPointer {
                    down.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                    up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                }
                try relay.post(down)
                try relay.post(up)
                inserted += String(decoding: units, as: UTF16.self)
                var confirmed = false
                for _ in 0..<25 {
                    try self.checkKeyRelayOwnership(target)
                    if TargetWindow.attribute(inputs[0], kAXValueAttribute) as? String == inserted,
                       let editor = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)),
                       HandState.contains(editor, in: target), Self.calcEditor(editor, belongsTo: table, coordinate: coordinate),
                       TargetWindow.attribute(editor, kAXValueAttribute) as? String == inserted,
                       let selection = try? BackgroundTextRelay(field: editor, window: target.element).selection(),
                       selection == NSRange(location: (inserted as NSString).length, length: 0) { confirmed = true; break }
                    Thread.sleep(forTimeInterval: 0.02)
                }
                guard confirmed else { throw HandError("the grid input line did not acknowledge the typed prefix; input stopped", code: "text_unverified") }
            }
            try verify(true)
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: false) else { throw HandError("could not create a keyboard event") }
            try relay.post(down)
            try relay.post(up)
            for _ in 0..<25 {
                try self.checkKeyRelayOwnership(target)
                if TargetWindow.attribute(cell, kAXValueAttribute) as? String == text { return "" }
                Thread.sleep(forTimeInterval: 0.02)
            }
            throw HandError("the committed cell differs from the requested text; inspect it before retrying", code: "text_mismatch")
        }
    }

    /// The app names this document editor as its focused element while the editor's own AXFocused
    /// flag stays false (BBEdit). Its AXParent can be AXUnknown, so verify the window's
    /// direct child list instead, and require the exact key window and a local document.
    package static func focusFlagLagsDestination(_ field: AXUIElement, actual: AXUIElement?, target: TargetWindow) -> Bool {
        let app = AXUIElementCreateApplication(target.pid)
        return actual.map { CFEqual($0, field) } == true
            && TargetWindow.attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole
            && HandState.contains(field, in: target)
            && (TargetWindow.attribute(target.element, kAXChildrenAttribute) as? [AXUIElement] ?? []).filter { CFEqual($0, field) }.count == 1
            && HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)).map { CFEqual($0, target.element) } == true
            && (try? DocumentSave.identity(document: TargetWindow.attribute(target.element, kAXDocumentAttribute) as? String)) != nil
    }

    /// A local document whose app reports keyboard focus on the document group around a single
    /// paragraph, or reports none while the paragraph itself is focused (LibreOffice VCL).
    /// Such an app also queues Unicode input, so the key route confirms each character before the next.
    package static func documentParagraphDestination(_ field: AXUIElement, actual: AXUIElement?, target: TargetWindow) -> Bool {
        guard TargetWindow.attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole,
              TargetWindow.attribute(field, kAXTitleAttribute) as? String == "",
              !isWebContent(field),
              HandState.contains(field, in: target),
              let document = TargetWindow.attribute(target.element, kAXDocumentAttribute) as? String,
              URL(string: document)?.isFileURL == true,
              let parent = HandState.element(TargetWindow.attribute(field, kAXParentAttribute)),
              TargetWindow.attribute(parent, kAXRoleAttribute) as? String == kAXGroupRole,
              HandState.contains(parent, in: target),
              let text = TargetWindow.attribute(field, kAXValueAttribute) as? String,
              let range = try? BackgroundTextRelay(field: field, window: target.element).selection(),
              range.location >= 0, range.location <= (text as NSString).length,
              range.length >= 0, range.length <= (text as NSString).length - range.location,
              TargetWindow.attribute(field, kAXSelectedTextAttribute) as? String == (text as NSString).substring(with: range)
        else { return false }
        if let actual {
            guard !CFEqual(actual, field), TargetWindow.attribute(actual, kAXRoleAttribute) as? String == kAXGroupRole,
                  HandState.contains(actual, in: target), BackgroundTextRelay.belongs(field, to: actual) else { return false }
        } else {
            // VCL can expose paragraph focus without app-level focused-element metadata.
            // Accept only an explicitly focused paragraph in this exact key window;
            // a conflicting app-level focus above is never replaced by this evidence.
            let app = AXUIElementCreateApplication(target.pid)
            guard TargetWindow.attribute(field, kAXFocusedAttribute) as? Bool == true,
                  HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)).map({ CFEqual($0, target.element) }) == true else { return false }
        }
        // A single paragraph has an unambiguous selection. Multiple paragraphs
        // need a separate document selection contract before extending this path.
        var paragraphs = [AXUIElement]()
        Capture.walk(parent) { element, attributes, _ in
            if attributes[kAXRoleAttribute] as? String == kAXTextAreaRole { paragraphs.append(element) }
            return paragraphs.count <= 1
        }
        return paragraphs.count == 1 && CFEqual(paragraphs[0], field)
    }

    /// Replace a paragraph range through the local document's single text area. Nil, with nothing changed,
    /// when that route does not apply (no local file, no unique fully observed editor, an existing
    /// selection) or the app ignores the edit, so the caller can use the app's own commands instead.
    @MainActor private func replaceParagraphThroughAccessibility(_ args: [String], target: TargetWindow) throws -> String? {
        let wholeText = args.first?.lowercased() == "text"
        let append = args.first?.lowercased() == "append"
        if wholeText || append {
            guard args.count == 2 else { return nil }
        } else {
            guard args.count == 3, let number = Int(args[1]), number > 0 else {
                throw HandError("use glue doc paragraph <positive number> <text>", code: "invalid_request")
            }
        }
        let document = TargetWindow.attribute(target.element, kAXDocumentAttribute) as? String
        guard document == target.documentAtAttachment else { throw HandError("the attached document path changed; nothing was edited", code: "document_changed") }
        guard (try? DocumentSave.identity(document: document)) != nil else { return nil }
        var fields = [AXUIElement]()
        let truncated = Capture.walk(target.element) { element, attributes, _ in
            if attributes.role == kAXTextAreaRole { fields.append(element) }
            return fields.count <= 1
        }
        guard !truncated, fields.count == 1 else { return nil }
        let field = fields[0], relay = BackgroundTextRelay(field: fields[0], window: target.element)
        guard let before = try? relay.text(), let selection = try? relay.selection(), selection.length == 0 else { return nil }
        let range: NSRange, replacement: String
        if append {
            let change = TextEditParagraph.append(to: before, text: args[1])
            range = change.range; replacement = change.text
        } else if wholeText {
            if let change = TextEditParagraph.singleChange(from: before, to: args[1]) {
                range = try TextEditParagraph.range(in: before, number: change.number)
                replacement = change.text
            } else if let change = TextEditParagraph.adjacentPairChange(from: before, to: args[1]) {
                range = change.range; replacement = change.text
            } else { return nil }
        } else {
            range = try TextEditParagraph.range(in: before, number: Int(args[1])!)
            replacement = args[2]
        }
        let expected = (before as NSString).replacingCharacters(in: range, with: replacement)
        // Never reinterpret a whole-text request unless this exact range reconstructs all requested bytes.
        if wholeText, !expected.utf8.elementsEqual(args[1].utf8) { return nil }
        func validate() throws {
            try check(target)
            try checkForeground(target)
            try personKeyGuard?.checkForReclaim(returningKey: false)
            try BackgroundKeyRelay.validateAccess(to: target)
            guard HandState.contains(field, in: target),
                  TargetWindow.attribute(target.element, kAXDocumentAttribute) as? String == document,
                  (TargetWindow.attribute(target.element, "AXSheets") as? [AXUIElement] ?? []).isEmpty,
                  TargetWindow.attribute(target.element, kAXModalAttribute) as? Bool != true,
                  !Self.menuTakesInput(pid: target.pid) else { throw HandError("the document editor changed; input stopped", code: "document_changed") }
            let app = AXUIElementCreateApplication(target.pid)
            if !configuration.foregroundControl(), PopupKeyRouter.frontPID() != foregroundAtRequestStart {
                throw Self.foregroundChanged()
            }
            if target.isFrontmost {
                guard let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)),
                      !CFEqual(focused, target.element) else {
                    throw HandError("the person is using the attached document or its focus is unavailable; nothing was edited", code: "document_unverified")
                }
            }
        }
        try validate()
        if Array(before.utf8) == Array(expected.utf8) { return before }
        do {
            try relay.select(range) {
                try validate()
                guard Array(try relay.text().utf8) == Array(before.utf8), try relay.selection() == selection else {
                    throw BackgroundTextRelay.Failure(.verificationFailed)
                }
            }
        } catch let failure as BackgroundTextRelay.Failure where failure.kind == .verificationFailed && (try? relay.text()).map({ Array($0.utf8) == Array(before.utf8) }) == true {
            return nil
        }
        do {
            try relay.insert(replacement) {
                try validate()
                guard Array(try relay.text().utf8) == Array(before.utf8), try relay.selection() == range else {
                    throw BackgroundTextRelay.Failure(.verificationFailed)
                }
            }
        } catch let failure as BackgroundTextRelay.Failure where failure.kind == .ignored {
            return nil
        }
        let after = try relay.text()
        guard Array(after.utf8) == Array(expected.utf8) else { throw BackgroundTextRelay.Failure(.verificationFailed) }
        return after
    }

    /// An explicit, unique paragraph in an existing local document can take an
    /// AXSelectedText write without becoming the app's keyboard destination.
    /// Once selection changes, failure is surfaced without a key fallback.
    @MainActor private func replaceWholeTextThroughAccessibility(_ text: String, field: AXUIElement, target: TargetWindow) throws -> Bool {
        guard TargetWindow.attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole,
              TargetWindow.attribute(field, kAXTitleAttribute) as? String == "",
              !Self.isWebContent(field),
              let parent = HandState.element(TargetWindow.attribute(field, kAXParentAttribute)),
              TargetWindow.attribute(parent, kAXRoleAttribute) as? String == kAXGroupRole,
              HandState.contains(parent, in: target),
              let document = TargetWindow.attribute(target.element, kAXDocumentAttribute) as? String,
              document == target.documentAtAttachment,
              (try? DocumentSave.identity(document: document)) != nil else { return false }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &settable) == .success,
              settable.boolValue else { return false }
        var fields = [AXUIElement]()
        let truncated = Capture.walk(parent) { node, attributes, _ in
            if attributes.role == kAXTextAreaRole { fields.append(node) }
            return fields.count <= 1
        }
        guard !truncated, fields.count == 1, CFEqual(fields[0], field) else { return false }
        let relay = BackgroundTextRelay(field: field, window: target.element)
        guard let before = try? relay.text(), let selection = try? relay.selection(),
              selection.location >= 0, selection.length >= 0,
              selection.location <= (before as NSString).length,
              selection.length <= (before as NSString).length - selection.location else { return false }
        func validate() throws {
            try checkKeyRelayOwnership(target)
            guard HandState.contains(field, in: target), BackgroundTextRelay.belongs(field, to: parent),
                  TargetWindow.attribute(target.element, kAXDocumentAttribute) as? String == document,
                  (TargetWindow.attribute(target.element, "AXSheets") as? [AXUIElement] ?? []).isEmpty,
                  TargetWindow.attribute(target.element, kAXModalAttribute) as? Bool != true,
                  !Self.menuTakesInput(pid: target.pid) else { throw BackgroundTextRelay.Failure(.wrongWindow) }
        }
        try validate()
        if Array(before.utf8) == Array(text.utf8) { return true }
        let all = NSRange(location: 0, length: (before as NSString).length)
        try relay.select(all) {
            try validate()
            guard Array(try relay.text().utf8) == Array(before.utf8), try relay.selection() == selection else {
                throw BackgroundTextRelay.Failure(.verificationFailed)
            }
        }
        try relay.insert(text) {
            try validate()
            guard Array(try relay.text().utf8) == Array(before.utf8), try relay.selection() == all else {
                throw BackgroundTextRelay.Failure(.verificationFailed)
            }
        }
        return true
    }

    @MainActor private func checkKeyRelayOwnership(_ target: TargetWindow, file: String = #fileID, line: Int = #line) throws {
        try Task.checkCancellation()
        try checkKeyRelayContext(target, file: file, line: line)
    }

    // Cleanup may outlive Stop; attachment, foreground and direct reclaim may not.
    @MainActor private func checkKeyRelayContext(_ target: TargetWindow, file: String = #fileID, line: Int = #line) throws {
        try checkAttachment(target, file: file, line: line)
        try checkForeground(target, file: file, line: line)
        if !configuration.foregroundControl(), PopupKeyRouter.frontPID() != foregroundAtRequestStart {
            throw Self.foregroundChanged(file: file, line: line)
        }
        // App-local focus is intentional here; observe a click without raising the old key window.
        try personKeyGuard?.checkForReclaim(returningKey: false)
        try BackgroundKeyRelay.validateAccess(to: target)
    }

    /// For an editor that ignores accessibility text writes (Pages' body): give the
    /// window app-local key focus, confirm the exact field holds keyboard focus with the selection
    /// it had, type the text as Unicode key events (empty text deletes the selection), and require
    /// the field to end with the expected text.
    @discardableResult @MainActor private func typeThroughKeyRelay(_ text: String, into field: AXUIElement, target: TargetWindow, replacingWholeField: Bool = false) async throws -> AXUIElement {
        // AX verification may block the main actor before this fallback starts. Recheck
        // ownership and the live front process before any app-local activation or key.
        try check(target)
        try checkForeground(target)
        if !configuration.foregroundControl(), PopupKeyRouter.frontPID() != foregroundAtRequestStart {
            throw Self.foregroundChanged()
        }
        try personKeyGuard?.checkForReclaim()
        try BackgroundKeyRelay.validateAccess(to: target)
        var field = field
        var textRelay = BackgroundTextRelay(field: field, window: target.element)
        let originalRole = TargetWindow.attribute(field, kAXRoleAttribute) as? String
        let originalParent = HandState.element(TargetWindow.attribute(field, kAXParentAttribute))
        let originalDocument = TargetWindow.attribute(target.element, kAXDocumentAttribute) as? String
        let originalTitle = TargetWindow.attribute(target.element, kAXTitleAttribute) as? String
        let web = WebAccess.isChromiumFamily(target.pid)
        // Chromium ignores a Unicode-only LF key. Only multiline text areas may
        // receive a Return key; a single-line input could submit its form.
        if web, text.contains("\n"), TargetWindow.attribute(field, kAXRoleAttribute) as? String != kAXTextAreaRole {
            throw HandError("this field is not a multiline text area; no text was inserted", code: "not_a_field")
        }
        let beforeText = try textRelay.text()
        let initial = (web || replacingWholeField) ? nil : try textRelay.expectedInsertion(text)
        if let initial, text.isEmpty && initial.range.length == 0 { return field }
        var expected: String?
        let chunks = text.isEmpty ? [[]] : try Self.unicodeChunks(text)
        HandTiming.mark("type_relay_begin")
        defer { HandTiming.mark("type_relay_finished") }
        let app = AXUIElementCreateApplication(target.pid)
        let relay = try BackgroundKeyRelay(target: target, validateOwnership: { try self.checkKeyRelayOwnership(target) },
            validateRestoration: { try self.checkKeyRelayContext(target) })
        _ = try await relay.runAsync {
            var focused = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute))
            // The relay has already verified the exact app-local key window. In inactive Chrome,
            // the focused DOM field can be known while the app-level focused element is absent.
            func proven(_ focused: AXUIElement?) -> Bool {
                let sameField = focused.map { CFEqual($0, field) } ?? (web && Self.isWebContent(field))
                return (sameField && (TargetWindow.attribute(field, kAXFocusedAttribute) as? Bool == true
                                      || Self.focusFlagLagsDestination(field, actual: focused, target: target)))
                    || Self.documentParagraphDestination(field, actual: focused, target: target)
            }
            // A field that a freshly opened document has not focused yet (LibreOffice reports no focus at all
            // in a new Writer window) gets one focus request. An accepted AX request is insufficient:
            // require the full destination proof before any key.
            if !web, HandState.contains(field, in: target), Self.isTextRole(field), !proven(focused) {
                try self.checkKeyRelayOwnership(target)
                guard relay.targetFocused() else { throw HandError("the key window changed; no keys were sent", code: "focus_lost") }
                let focusStatus = HandInput.set(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                NSLog("hands: requested text focus status %d (initial role %@)", focusStatus.rawValue, focused.flatMap { TargetWindow.attribute($0, kAXRoleAttribute) as? String } ?? "absent")
                for attempt in 1...25 {
                    try self.checkKeyRelayOwnership(target)
                    guard relay.targetFocused() else { throw HandError("the key window changed; no keys were sent", code: "focus_lost") }
                    try await Task.sleep(nanoseconds: 20000000)
                    focused = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute))
                    if proven(focused) {
                        NSLog("hands: text focus confirmed after %d checks", attempt)
                        break
                    }
                }
            }
            // Some text areas accept AXFocused without moving the actual destination. Their
            // advertised press action can establish focus; it is never evidence on its own.
            if !web, !proven(focused),
               TargetWindow.attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole,
               self.actions(field).contains(kAXPressAction) {
                try self.checkKeyRelayOwnership(target)
                guard relay.targetFocused(), HandState.contains(field, in: target),
                      try textRelay.text() == beforeText else {
                    throw HandError("the text destination changed before focus; no keys were sent", code: "stale_element")
                }
                let status = HandInput.perform(field, kAXPressAction as CFString)
                NSLog("hands: requested text press focus status %d", status.rawValue)
                for _ in 0..<25 where status == .success {
                    try self.checkKeyRelayOwnership(target)
                    guard relay.targetFocused(), HandState.contains(field, in: target),
                          try textRelay.text() == beforeText else {
                        throw HandError("the text destination changed while focusing; no keys were sent", code: "stale_element")
                    }
                    try await Task.sleep(nanoseconds: 20000000)
                    focused = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute))
                    if proven(focused) { break }
                }
            }
            let paragraph = Self.documentParagraphDestination(field, actual: focused, target: target)
            let lagging = !paragraph && Self.focusFlagLagsDestination(field, actual: focused, target: target)
            guard proven(focused), HandState.contains(field, in: target) else {
                throw HandError("the field does not have keyboard focus in its window; no keys were sent", code: "focus_lost")
            }
            let replacementRange = NSRange(location: 0, length: (beforeText as NSString).length)
            // VS Code resets its textarea selection when its window acquires app-local
            // key focus. Establish a whole-field replacement after that transition.
            if replacingWholeField {
                guard try textRelay.text() == beforeText else { throw BackgroundTextRelay.Failure(.verificationFailed) }
                let all = NSRange(location: 0, length: (beforeText as NSString).length)
                do {
                    try textRelay.select(all) {
                        try self.checkKeyRelayOwnership(target)
                    }
                } catch let failure as BackgroundTextRelay.Failure where failure.kind == .verificationFailed && (try? textRelay.text()) == beforeText {
                    // An editor can ignore AXSelectedTextRange while still reporting focus (a retained
                    // Keynote slide editor). Its Select All key must then confirm the range.
                    try self.checkKeyRelayOwnership(target)
                    _ = try self.key("cmd+a", target: target, background: relay)
                    for _ in 0..<10 where (try? textRelay.selection()) != all { try await Task.sleep(nanoseconds: 20000000) }
                    guard try textRelay.text() == beforeText, try textRelay.selection() == all else {
                        throw BackgroundTextRelay.Failure(.verificationFailed)
                    }
                }
            }
            // Chrome's selection is read while its exact window has app-local key focus.
            let planned: (before: String, expected: String, range: NSRange)
            if replacingWholeField {
                planned = (beforeText, text, replacementRange)
            } else {
                planned = try initial ?? textRelay.expectedInsertion(text)
            }
            guard BackgroundTextRelay.exactText(planned.before, beforeText), try textRelay.selection() == planned.range,
                  BackgroundTextRelay.exactText(try textRelay.text(), planned.before) else {
                throw HandError("the field changed before input; no keys were sent", code: "stale_element")
            }
            expected = planned.expected
            if !replacingWholeField, let originalRole, !self.actionSecure {
                self.pendingTextEdit = HandTextEdit(element: field, role: originalRole, expected: planned.expected)
            }
            if text.isEmpty && planned.range.length == 0 { return "" }
            var inserted = ""
            var editorReplaced = false
            for units in chunks {
                let newline = web && units == [10]
                let code: CGKeyCode = units.isEmpty ? 51 : newline ? CGKeyCode(kVK_Return) : 0
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
                    throw HandError("could not create a keyboard event")
                }
                if !units.isEmpty && !newline {
                    units.withUnsafeBufferPointer {
                        down.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                        up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                    }
                }
                if lagging {
                    guard Self.focusFlagLagsDestination(field, actual: HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)), target: target) else {
                        throw HandError("the editor lost its document focus; input stopped", code: "focus_lost")
                    }
                }
                if paragraph {
                    guard Self.documentParagraphDestination(field, actual: HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)), target: target) else {
                        throw HandError("the paragraph lost its document focus; input stopped", code: "focus_lost")
                    }
                }
                try relay.post(down) {
                    guard proven(HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute))) else {
                        throw HandError("the field lost focus during input. No further keys were sent", code: "focus_lost")
                    }
                    if replacingWholeField || web {
                        let previous = HandTextEdit.progress(before: planned.before, range: planned.range, inserted: inserted)
                        guard BackgroundTextRelay.exactText(try textRelay.text(), previous.text),
                              try textRelay.selection() == previous.selection else {
                            throw HandError("the text or selection changed before the next input chunk; input stopped", code: "stale_element")
                        }
                        HandTiming.mark("replacement_chunk_verified")
                    }
                }
                try relay.post(up)
                if paragraph || replacingWholeField || web {
                    // VCL queues Unicode input. Wait for each character and its caret
                    // before the next event so delayed composition cannot reorder text.
                    inserted += String(decoding: units, as: UTF16.self)
                    let partial = (planned.before as NSString).replacingCharacters(in: planned.range, with: inserted)
                    let caret = NSRange(location: planned.range.location + (inserted as NSString).length, length: 0)
                    var confirmed = false
                    for _ in 0..<25 {
                        try self.checkKeyRelayOwnership(target)
                        do {
                        // A first keystroke can replace an empty editor with a new AX element.
                        // Continue only in the retained parent/document, with exactly that first
                        // chunk and caret already observed. Never resend it to the old element.
                        if replacingWholeField, originalRole == kAXTextAreaRole, beforeText.isEmpty, !editorReplaced,
                           inserted == String(decoding: chunks[0], as: UTF16.self),
                           !BackgroundTextRelay.belongs(field, to: target.element),
                           let parent = originalParent {
                            guard relay.targetFocused(),
                                  TargetWindow.attribute(target.element, kAXDocumentAttribute) as? String == originalDocument,
                                  TargetWindow.attribute(target.element, kAXTitleAttribute) as? String == originalTitle else {
                                throw BackgroundTextRelay.Failure(.wrongWindow)
                            }
                            let replacement = try textRelay.replacementAfterFirstInput(parent: parent,
                                expected: partial, selection: caret,
                                focused: HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)))
                            if let pending = self.pendingObservation, CFEqual(pending.element, field) {
                                self.pendingObservation = HandObservation(element: replacement, id: pending.id,
                                    role: pending.role, before: pending.before, requested: pending.requested)
                            }
                            field = replacement
                            textRelay = BackgroundTextRelay(field: replacement, window: target.element)
                            editorReplaced = true
                            HandTiming.mark("empty_editor_replacement_verified")
                        }
                        // AXValue and AXSelectedTextRange settle in separate callbacks.
                        // No next key is sent until both and the document focus agree.
                        if replacingWholeField, try textRelay.text() == partial {
                            let observed = try textRelay.selection()
                            if BackgroundTextRelay.needsSingleNewlineCaretCorrection(text: partial, actual: observed, expected: caret) {
                                try textRelay.select(caret) {
                                    try self.checkKeyRelayOwnership(target)
                                    guard relay.targetFocused(),
                                          proven(HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute))),
                                          try textRelay.text() == partial, try textRelay.selection() == observed else {
                                        throw HandError("the text or selection changed before correcting the newline caret; input stopped", code: "stale_element")
                                    }
                                }
                            }
                        }
                        if BackgroundTextRelay.exactText(try textRelay.text(), partial), try textRelay.selection() == caret {
                            guard proven(HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute))) else {
                                throw HandError("the text destination lost focus. Input stopped", code: "focus_lost")
                            }
                            confirmed = true
                            break
                        }
                        } catch let failure as BackgroundTextRelay.Failure {
                            // During this one transition AX can remove the role/value before
                            // unlinking the old parent. Only observe again; never send a key.
                            guard replacingWholeField, originalRole == kAXTextAreaRole, beforeText.isEmpty,
                                  !editorReplaced, inserted == String(decoding: chunks[0], as: UTF16.self) else { throw failure }
                            switch failure.kind {
                            case .wrongWindow, .unsupported, .unavailable: break
                            default: throw failure
                            }
                        }
                        try await Task.sleep(nanoseconds: 20000000)
                    }
                    guard confirmed else { throw BackgroundTextRelay.Failure(.verificationFailed) }
                } else {
                    try await Task.sleep(nanoseconds: 4000000)
                }
            }
            for _ in 0..<15 where try textRelay.text() != planned.expected { try await Task.sleep(nanoseconds: 40000000) }
            return ""
        }
        guard let expected, BackgroundTextRelay.exactText(try textRelay.text(), expected) else {
            throw BackgroundTextRelay.Failure(.verificationFailed)
        }
        return field
    }

    /// Type into the app's own editing overlay (Numbers' formula editor) through app-local keys, then confirm
    /// the editor now reads as before with exactly the typed text inserted once.
    @MainActor private func typeIntoOverlay(_ text: String, overlay: AXUIElement, target: TargetWindow) throws -> AXUIElement {
        let app = AXUIElementCreateApplication(target.pid)
        guard let field = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)),
              Self.isTextRole(field), BackgroundKeyRelay.lies(field, in: overlay) else {
            throw HandError("the app's open editor has no focused text field; nothing was typed", code: "no_focus")
        }
        guard let before = Self.formulaEditorText(field) else { throw HandError("the open editor's text could not be read; nothing was typed", code: "text_unverified") }
        let chunks = try Self.unicodeChunks(text)
        let relay = try BackgroundKeyRelay(target: target)
        _ = try relay.run {
            guard let open = relay.overlay, CFEqual(open, overlay) else {
                throw HandError("the app's editor over the target window lost keyboard focus; no keys were sent", code: "focus_lost")
            }
            for units in chunks {
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                    throw HandError("could not create a keyboard event")
                }
                // Literal insertion must not inherit Control/Command held in the person's front app.
                down.flags = []
                up.flags = []
                units.withUnsafeBufferPointer {
                    down.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                    up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                }
                try relay.post(down, into: overlay)
                try relay.post(up, into: overlay)
                Thread.sleep(forTimeInterval: 0.004)
            }
            for _ in 0..<15 where !Self.insertedOnce(text, before: before, after: Self.formulaEditorText(field)) {
                Thread.sleep(forTimeInterval: 0.04)
            }
            return ""
        }
        let after = Self.formulaEditorText(field)
        guard Self.insertedOnce(text, before: before, after: after) else {
            throw HandError("the editor reads \(HandState.quote(after ?? "?")) after typing, not the earlier text with \(HandState.quote(text)) added; inspect it before continuing", code: "text_mismatch")
        }
        return field
    }

    /// `after` is `before` with `typed` inserted at one place, compared as Numbers reads formulas.
    package static func insertedOnce(_ typed: String, before: String, after: String?) -> Bool {
        guard let after, !typed.isEmpty else { return false }
        let actual = formulaComparable(after)
        guard actual != formulaComparable(before) else { return false }
        // Normalize the complete candidate so inserted text inherits its surrounding quote context.
        // Normalizing `typed` alone would fold case and erase spaces inserted inside a literal.
        for index in before.indices + [before.endIndex] {
            var candidate = before
            candidate.insert(contentsOf: typed, at: index)
            if formulaComparable(candidate) == actual { return true }
        }
        return false
    }

    /// The table that owns a cell and lets accessibility choose its selected cells.
    package static func cellSelectingTable(_ cell: AXUIElement) -> AXUIElement? {
        var node = HandState.element(TargetWindow.attribute(cell, kAXParentAttribute))
        for _ in 0..<4 {
            guard let current = node else { return nil }
            if TargetWindow.attribute(current, kAXRoleAttribute) as? String == kAXTableRole {
                var settable = DarwinBoolean(false)
                return AXUIElementIsAttributeSettable(current, "AXSelectedCells" as CFString, &settable) == .success && settable.boolValue ? current : nil
            }
            node = HandState.element(TargetWindow.attribute(current, kAXParentAttribute))
        }
        return nil
    }

    /// Numbers names a cell "<shown value>, <table>, Row: n, Column: m…"; keep the shown value.
    package static func cellShownValue(title: String, table: String?) -> String {
        guard let row = title.range(of: ", Row: ", options: .backwards) else { return title }
        var head = String(title[..<row.lowerBound])
        if head == table { return "" }
        if let table, !table.isEmpty, head.hasSuffix(", " + table) { head.removeLast(table.count + 2) }
        else if let comma = head.range(of: ", ", options: .backwards) { head = String(head[..<comma.lowerBound]) }
        else { return "" }  // only the table name: the cell is empty
        return head
    }

    /// Numbers appends the table dimensions to its English AX title. Require the actual
    /// row/column counts, so commas or dimension-like words inside a name stay intact.
    package static func numbersTableName(title: String?, rows: Int?, columns: Int?) -> String? {
        guard let title, let rows, let columns, rows > 0, columns > 0 else { return nil }
        let suffix = ", \(rows) rows, \(columns) columns"
        guard title.hasSuffix(suffix), title.count > suffix.count else { return nil }
        return String(title.dropLast(suffix.count))
    }

    /// An AX cell is on the attached document's visible sheet. Name its table explicitly,
    /// and refuse merged ranges or names that the document command cannot represent exactly.
    package static func numbersCellAddress(table: String?, row: NSRange, column: NSRange) -> String? {
        guard let table, !table.isEmpty, table == table.trimmingCharacters(in: .whitespaces),
              !table.contains("::"), row.length == 1, column.length == 1,
              (0..<999_999).contains(row.location), (0..<18_278).contains(column.location) else { return nil }
        return table + "::" + columnLetters(column.location) + String(row.location + 1)
    }

    private static func cellPosition(_ cell: AXUIElement) -> (row: NSRange, column: NSRange)? {
        func range(_ name: String) -> NSRange? {
            guard let value = TargetWindow.attribute(cell, name), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
            var range = CFRange()
            return AXValueGetValue(value as! AXValue, .cfRange, &range) ? NSRange(location: range.location, length: range.length) : nil
        }
        guard let row = range("AXRowIndexRange"), let column = range("AXColumnIndexRange") else { return nil }
        return (row, column)
    }

    /// Focus the table, choose exactly this cell, and confirm both, as a person's click on a cell does.
    private static func selectOnlyCell(_ cell: AXUIElement, table: AXUIElement, app: AXUIElement, failure: String) throws {
        guard let position = cellPosition(cell) else { throw HandError("that cell has no row and column; \(failure)", code: "unsupported_target") }
        func onlySelected() -> Bool {
            let selected = TargetWindow.attribute(table, "AXSelectedCells") as? [AXUIElement] ?? []
            // Numbers hands out a new element for the same cell, so compare positions.
            guard selected.count == 1, let chosen = cellPosition(selected[0]) else { return false }
            return chosen.row == position.row && chosen.column == position.column
        }
        // Focusing the table after choosing the cell dropped the selection; focus first.
        _ = HandInput.set(table, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard HandInput.set(table, "AXSelectedCells" as CFString, [cell] as CFArray) == .success else {
            throw HandError("the table did not accept the cell selection; \(failure)", code: "selection_unverified")
        }
        for _ in 0..<10 where !onlySelected() { Thread.sleep(forTimeInterval: 0.04) }
        guard let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)),
              CFEqual(focused, table) else {
            throw HandError("the table did not take keyboard focus in its window; \(failure)", code: "focus_lost")
        }
        guard onlySelected() else {
            throw HandError("the table did not confirm that only this cell is selected; \(failure)", code: "selection_unverified")
        }
    }

    /// A person's click on a Numbers cell selects it; typing then replaces its value. AXPress instead opened the
    /// cell's editor with the caret after the old value, so typing "4" over "2" made "24".
    @MainActor private func selectCellThroughKeyRelay(_ cell: AXUIElement, table: AXUIElement, target: TargetWindow) throws {
        guard HandState.contains(cell, in: target) else { throw HandError("that cell is not in the attached window; nothing was selected", code: "stale_element") }
        let relay = try BackgroundKeyRelay(target: target)
        let app = AXUIElementCreateApplication(target.pid)
        _ = try relay.run {
            guard relay.overlay == nil else {
                throw HandError("an editor is already open over the table; finish it with glue key return or escape first. Nothing was selected", code: "busy")
            }
            try Self.selectOnlyCell(cell, table: table, app: app, failure: "nothing else was changed")
            return ""
        }
    }

    /// The window's focused spreadsheet table and its one selected cell, when typing would replace that cell.
    @MainActor package static func selectedSpreadsheetCell(_ target: TargetWindow) -> (table: AXUIElement, cell: AXUIElement)? {
        guard let focused = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedUIElementAttribute)),
              TargetWindow.attribute(focused, kAXRoleAttribute) as? String == kAXTableRole,
              HandState.contains(focused, in: target),
              let cells = TargetWindow.attribute(focused, "AXSelectedCells") as? [AXUIElement], cells.count == 1,
              typesIntoSelectedCell(cells: 1, rows: (TargetWindow.attribute(focused, kAXSelectedRowsAttribute) as? [AnyObject])?.count ?? 0),
              let table = cellSelectingTable(cells[0]), CFEqual(table, focused) else { return nil }
        return (table, cells[0])
    }

    /// Typing on a selected cell replaces its value in the cell's editor, as for a person; the editor stays open
    /// until Return or Escape. Verified by the editor holding exactly the typed text.
    @MainActor private func typeIntoSelectedCell(_ text: String, cell: AXUIElement, table: AXUIElement, target: TargetWindow) throws -> AXUIElement {
        guard !text.contains(where: { $0.isNewline || $0 == "\t" }) else {
            throw HandError("Tab or a line break would move to another cell; type one cell at a time. Nothing was typed", code: "invalid_request")
        }
        let chunks = try Self.unicodeChunks(text)
        let relay = try BackgroundKeyRelay(target: target)
        let app = AXUIElementCreateApplication(target.pid)
        var editor: AXUIElement?
        _ = try relay.run {
            guard relay.overlay == nil else {
                throw HandError("an editor is already open over the table; finish it with glue key return or escape first. Nothing was typed", code: "busy")
            }
            try Self.selectOnlyCell(cell, table: table, app: app, failure: "nothing was typed")
            if text.hasPrefix("=") {
                let name = TargetWindow.attribute(table, kAXTitleAttribute) as? String
                    ?? TargetWindow.attribute(table, kAXDescriptionAttribute) as? String
                editor = try typeFormula(chunks, relay: relay,
                                         aliases: Self.headerReferences(table: table, name: name), commit: false)
                return ""
            }
            for units in chunks {
                let (down, up) = try Self.keyPair(units)
                try relay.post(down)
                try relay.post(up)
                Thread.sleep(forTimeInterval: 0.004)
            }
            func holds() -> AXUIElement? {
                guard let field = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)),
                      Self.isTextRole(field), HandState.contains(field, in: target),
                      TargetWindow.attribute(field, kAXValueAttribute) as? String == text else { return nil }
                return field
            }
            for _ in 0..<15 where holds() == nil { Thread.sleep(forTimeInterval: 0.04) }
            editor = holds()
            return ""
        }
        guard let editor else {
            throw HandError("the selected cell's editor does not show exactly the typed text; key escape cancels the edit. Inspect the cell before retrying", code: "text_mismatch")
        }
        return editor
    }

    /// A named Numbers cell write preserves the selection and avoids inheriting the person's held modifiers.
    /// Both explicit values and clearing the selected cell use this path; an open editor is never overwritten.
    @MainActor private func setNumbersCellThroughDocument(_ text: String, cell: AXUIElement, table: AXUIElement, target: TargetWindow) async throws -> String {
        guard HandState.contains(table, in: target), let position = Self.cellPosition(cell),
              let tableName = Self.numbersTableName(
                title: TargetWindow.attribute(table, kAXTitleAttribute) as? String,
                rows: TargetWindow.attribute(table, "AXRowCount") as? Int,
                columns: TargetWindow.attribute(table, "AXColumnCount") as? Int),
              let address = Self.numbersCellAddress(table: tableName, row: position.row, column: position.column) else {
            throw HandError("the cell's table and address could not be identified; nothing was written", code: "unknown_element")
        }
        guard BackgroundKeyRelay.focusedOverlay(on: target) == nil else {
            throw HandError("an editor is already open over the table; finish it with glue key return or escape first. Nothing was written", code: "busy")
        }
        _ = try await DocumentEdit.run(["cell", address, text], pid: target.pid,
                                      windowNumber: target.exactWindowNumber, windowTitle: target.title)
        try check(target)
        guard let title = TargetWindow.attribute(cell, kAXTitleAttribute) as? String else {
            throw HandError("the cell was written but could not be read back; inspect it before retrying", code: "text_unverified")
        }
        if text.hasPrefix("="), !title.contains(", Formula result") {
            throw HandError("the cell was written but shows no formula result; inspect it before retrying", code: "formula_unverified")
        }
        return Self.cellShownValue(title: title, table: tableName)
    }

    /// Select one cell, confirm the table holds keyboard focus with exactly that cell selected, then type the
    /// value and Return (an empty value presses Delete, which clears the cell). Returns what the cell shows.
    @MainActor private func setCellThroughKeyRelay(_ text: String, cell: AXUIElement, table: AXUIElement, target: TargetWindow) throws -> String {
        guard !text.contains(where: { $0.isNewline || $0 == "\t" }) else {
            throw HandError("a cell value cannot contain Tab or a line break here; set one cell at a time. Nothing was written", code: "invalid_request")
        }
        // "=" opens Numbers' formula editor in its own overlay window, which ignores accessibility writes.
        // Keys still reach it through the same app-local focus once it is the app's focused window.
        let formula = text.hasPrefix("=")
        guard HandState.contains(cell, in: target), let position = Self.cellPosition(cell) else {
            throw HandError("that cell is not in the attached window; nothing was written", code: "stale_element")
        }
        let tableName = TargetWindow.attribute(table, kAXTitleAttribute) as? String
            ?? TargetWindow.attribute(table, kAXDescriptionAttribute) as? String
        func current() -> AXUIElement? {
            if TargetWindow.attribute(cell, kAXRoleAttribute) as? String == "AXCell" { return cell }
            func find(_ element: AXUIElement, depth: Int) -> AXUIElement? {
                if TargetWindow.attribute(element, kAXRoleAttribute) as? String == "AXCell",
                   let p = Self.cellPosition(element), p.row == position.row, p.column == position.column { return element }
                guard depth < 3 else { return nil }
                for child in TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    if let hit = find(child, depth: depth + 1) { return hit }
                }
                return nil
            }
            return find(table, depth: 0)
        }
        func shown() -> String? {
            (current().flatMap { TargetWindow.attribute($0, kAXTitleAttribute) as? String }).map { Self.cellShownValue(title: $0, table: tableName) }
        }
        let before = shown()
        let chunks = try Self.unicodeChunks(text)
        let relay = try BackgroundKeyRelay(target: target)
        let app = AXUIElementCreateApplication(target.pid)
        _ = try relay.run {
            guard relay.overlay == nil else {
                throw HandError("an editor is already open over the table; finish it with glue key return or escape first. Nothing was written", code: "busy")
            }
            try Self.selectOnlyCell(cell, table: table, app: app, failure: "no keys were sent")
            if formula { try typeFormula(chunks, relay: relay, aliases: Self.headerReferences(table: table, name: tableName)); for _ in 0..<15 where shown() == before { Thread.sleep(forTimeInterval: 0.04) }; return "" }
            for units in chunks.isEmpty ? [[]] : chunks {
                let code: CGKeyCode = units.isEmpty ? 51 : 0
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
                    throw HandError("could not create a keyboard event")
                }
                if !units.isEmpty {
                    units.withUnsafeBufferPointer {
                        down.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                        up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                    }
                }
                try relay.post(down)
                try relay.post(up)
                Thread.sleep(forTimeInterval: 0.004)
            }
            if !chunks.isEmpty {
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: false) else {
                    throw HandError("could not create a keyboard event")
                }
                Thread.sleep(forTimeInterval: 0.05)
                try relay.post(down)
                try relay.post(up)
            }
            for _ in 0..<15 where shown() == before { Thread.sleep(forTimeInterval: 0.04) }
            return ""
        }
        guard let after = shown() else { throw HandError("the cell could not be read after input; inspect the table before retrying", code: "text_unverified") }
        if formula {
            // Numbers keeps a broken formula and says so only below the table ("The formula contains a syntax
            // error."); the cell's own label just loses "Formula result".
            let title = current().flatMap { TargetWindow.attribute($0, kAXTitleAttribute) as? String } ?? ""
            guard title.contains(", Formula result") else {
                let reason = Self.formulaProblem(in: target.element).map { " Numbers says: \(HandState.quote($0))." } ?? ""
                throw HandError("the formula was entered but the cell shows no formula result.\(reason) Edit > Undo restores the previous value", code: "formula_unverified")
            }
            return after
        }
        if after == before, Self.cellShownValue(title: text, table: nil) != after, !(text.isEmpty && after.isEmpty) {
            throw HandError("the cell still shows \(HandState.quote(after)); the app did not confirm the value. Inspect the table before retrying", code: "text_unverified")
        }
        return after
    }

    private static func keyPair(_ units: [UInt16], code: CGKeyCode = 0) throws -> (CGEvent, CGEvent) {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
            throw HandError("could not create a keyboard event")
        }
        // Cell text and formula editor keys are literal input, independent of modifiers
        // held in the person's front app (including the initial "=" and cancellation).
        down.flags = []
        up.flags = []
        if !units.isEmpty {
            units.withUnsafeBufferPointer {
                down.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
            }
        }
        return (down, up)
    }

    /// Numbers' formula editor turns references, ranges and functions into tokens (U+FFFC attachments whose
    /// accessible title is "B4", "B2:B4", "SUM(" or "right paren, closing function SUM") and shows operators
    /// as × ÷ −. Spell the editor's contents out as typed text.
    package static func formulaEditorText(_ field: AXUIElement, aliases: [String: String] = [:]) -> String? {
        guard let value = TargetWindow.attribute(field, kAXValueAttribute) as? String else { return nil }
        var range = CFRange(location: 0, length: (value as NSString).length)
        guard let boxed = AXValueCreate(.cfRange, &range) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(field, kAXAttributedStringForRangeParameterizedAttribute as CFString, boxed, &out) == .success,
              let attributed = out as? NSAttributedString else { return value.contains("\u{FFFC}") ? nil : value }
        var tokens: [(NSRange, String?)] = []
        attributed.enumerateAttribute(NSAttributedString.Key("AXAttachment"), in: NSRange(location: 0, length: attributed.length)) { item, at, _ in
            guard let item, CFGetTypeID(item as CFTypeRef) == AXUIElementGetTypeID() else { return }
            tokens.append((at, TargetWindow.attribute(item as! AXUIElement, kAXTitleAttribute) as? String))
        }
        let text = NSMutableString(string: attributed.string)
        for (at, title) in tokens.reversed() {
            guard let title, !title.isEmpty else { return nil }
            text.replaceCharacters(in: at, with: Self.formulaTokenText(title, aliases: aliases))
        }
        let spelled = text as String
        return spelled.contains("\u{FFFC}") ? nil : spelled
    }

    /// The status text Numbers shows for the selected cell's broken formula, if any.
    package static func formulaProblem(in window: AXUIElement) -> String? {
        var budget = 3000
        func walk(_ element: AXUIElement, depth: Int) -> String? {
            budget -= 1
            guard budget > 0, depth < 12 else { return nil }
            if TargetWindow.attribute(element, kAXRoleAttribute) as? String == kAXStaticTextRole,
               let text = TargetWindow.attribute(element, kAXValueAttribute) as? String,
               text.localizedCaseInsensitiveContains("formula"), text.localizedCaseInsensitiveContains("error") { return text }
            for child in TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                if let hit = walk(child, depth: depth + 1) { return hit }
            }
            return nil
        }
        return walk(window, depth: 0)
    }

    package static func formulaTokenText(_ title: String, aliases: [String: String] = [:]) -> String {
        if title.hasPrefix("right paren") { return ")" }
        if title.hasPrefix("left paren") { return "(" }
        return title.split(separator: ":", omittingEmptySubsequences: false)
            .map { aliases[String($0).uppercased()] ?? String($0) }.joined(separator: ":")
    }

    /// Normalize Numbers' formula spelling outside string literals; literal contents must match exactly.
    package static func formulaComparable(_ text: String) -> String {
        // Numbers shows a one-cell range as the cell: "SUM(B2:B2)" reads back "SUM(B2)".
        let sameCell = try! NSRegularExpression(pattern: #"(?<![A-Z0-9$])(\$?[A-Z]{1,3}\$?[0-9]+):\1(?![A-Z0-9])"#)
        // Doubled quotes leave an empty outside segment and preserve the surrounding literal verbatim.
        // An unfinished literal also stays exact while the formula editor is open.
        return text.components(separatedBy: "\"").enumerated().map { index, part in
            guard index.isMultiple(of: 2) else { return part }
            var s = part.uppercased()
            for (glyph, ascii) in [("×", "*"), ("÷", "/"), ("−", "-"), ("≠", "<>"), ("≤", "<="), ("≥", ">=")] {
                s = s.replacingOccurrences(of: glyph, with: ascii)
            }
            s = s.filter { !$0.isWhitespace }
            return sameCell.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1")
        }.joined(separator: "\"")
    }

    /// Inside a relay with one cell selected: "=" opens the formula editor overlay; the rest goes only to that
    /// overlay, its text must read back exactly as requested before Return commits it. Otherwise Escape
    /// cancels the edit, which leaves the cell as it was.
    /// Numbers writes a reference to a table with header rows as "<column header> <row header>" ("Qty Plum"
    /// for B4). Map those names, upper-cased, back to A1 addresses so a typed formula can be compared.
    package static func headerReferences(table: AXUIElement, name: String?) -> [String: String] {
        var columns: [Int: String] = [:], rows: [Int: String] = [:]
        func walk(_ element: AXUIElement, depth: Int) {
            for child in TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                if TargetWindow.attribute(child, kAXRoleAttribute) as? String == "AXCell" {
                    guard let p = cellPosition(child), let title = TargetWindow.attribute(child, kAXTitleAttribute) as? String else { continue }
                    let shown = cellShownValue(title: title, table: name)
                    if p.row.location == 0, !shown.isEmpty { columns[p.column.location] = shown }
                    if p.column.location == 0, !shown.isEmpty { rows[p.row.location] = shown }
                } else if depth < 3 { walk(child, depth: depth + 1) }
            }
        }
        walk(table, depth: 0)
        var map: [String: String] = [:]
        for (column, columnName) in columns where column > 0 {
            for (row, rowName) in rows where row > 0 {
                map["\(columnName) \(rowName)".uppercased()] = columnLetters(column) + String(row + 1)
            }
        }
        return map
    }

    package static func columnLetters(_ index: Int) -> String {
        var n = index + 1, letters = ""
        while n > 0 { n -= 1; letters = String(UnicodeScalar(UInt8(65 + n % 26))) + letters; n /= 26 }
        return letters
    }

    @MainActor @discardableResult private func typeFormula(_ chunks: [[UInt16]], relay: BackgroundKeyRelay, aliases: [String: String], commit: Bool = true) throws -> AXUIElement {
        let (eqDown, eqUp) = try Self.keyPair(chunks[0])
        try relay.post(eqDown)
        try relay.post(eqUp)
        var overlay: AXUIElement?
        for _ in 0..<25 {
            overlay = relay.openedOverlay()
            if overlay != nil { break }
            Thread.sleep(forTimeInterval: 0.04)
        }
        func cancel(_ reason: String, cause: Error? = nil, file: String = #fileID, line: Int = #line) throws -> Never {
            // The first Escape can only close the function suggestion list; repeat until the editor closes.
            for _ in 0..<3 where !relay.targetFocused() {
                if let (down, up) = try? Self.keyPair([], code: CGKeyCode(kVK_Escape)) {
                    down.send(toPid: relay.pid); up.send(toPid: relay.pid)
                }
                for _ in 0..<10 where !relay.targetFocused() { Thread.sleep(forTimeInterval: 0.04) }
            }
            guard relay.targetFocused() else {
                throw HandError(reason + "; the formula editor did not close after Escape. Inspect the cell before retrying",
                                code: "formula_unverified", wrapping: cause, file: file, line: line)
            }
            throw HandError(reason + "; Escape cancelled the edit. Inspect the cell before retrying",
                            code: "formula_unverified", wrapping: cause, file: file, line: line)
        }
        guard let overlay else { try cancel("the formula editor did not open over the attached window") }
        func editorText() -> String? {
            guard let field = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(relay.pid), kAXFocusedUIElementAttribute)),
                  HandState.contains(field, inWindow: overlay) else { return nil }
            return Self.formulaEditorText(field, aliases: aliases)
        }
        // The editor holds what follows the "=" that opened it.
        let expected = Self.formulaComparable(chunks.dropFirst().map { String(utf16CodeUnits: $0, count: $0.count) }.joined())
        do {
            for units in chunks.dropFirst() {
                let (down, up) = try Self.keyPair(units)
                try relay.post(down, into: overlay)
                try relay.post(up, into: overlay)
                Thread.sleep(forTimeInterval: 0.004)
            }
        } catch { try cancel("\(error)", cause: error) }
        for _ in 0..<25 where editorText().map(Self.formulaComparable) != expected { Thread.sleep(forTimeInterval: 0.04) }
        guard let typed = editorText(), Self.formulaComparable(typed) == expected else {
            try cancel("the formula editor shows \(HandState.quote(editorText() ?? "nothing")) instead of the formula; nothing was committed")
        }
        guard let field = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(relay.pid), kAXFocusedUIElementAttribute)),
              HandState.contains(field, inWindow: overlay) else {
            try cancel("the formula editor lost its input field; nothing was committed")
        }
        // `type` leaves the verified editor open, just like ordinary cell typing.
        if !commit { return field }
        // A reference typed last is still being picked; the first Return only settles it into a token
        // ("=SUM(B2:B4)+B4"). Press again only while the editor still holds the same formula.
        for attempt in 0..<3 where !relay.targetFocused() {
            if attempt > 0 {
                guard let shown = editorText(), Self.formulaComparable(shown) == expected else {
                    try cancel("the formula editor changed to \(HandState.quote(editorText() ?? "nothing")) after Return; nothing was committed")
                }
            }
            let (down, up) = try Self.keyPair([], code: CGKeyCode(kVK_Return))
            try relay.post(down, into: overlay)
            try relay.post(up, into: overlay)
            for _ in 0..<15 where !relay.targetFocused() { Thread.sleep(forTimeInterval: 0.04) }
        }
        guard relay.targetFocused() else {
            throw HandError("the formula editor stayed open after Return; inspect the cell before retrying", code: "formula_unverified")
        }
        return field
    }

    private func isTextObject(_ field: AXUIElement) -> Bool {
        TargetWindow.attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole
            && actions(field).contains("TSAccessibilityAddCommentAction") && actions(field).contains(kAXPressAction)
    }

    /// iWork's text shape and its live editor are separate accessibility elements. A placeholder
    /// disappears on editing; bind its replacement to the same layout item, never another field.
    @MainActor private func doubleClickTextObject(_ field: AXUIElement, at point: CGPoint, target: TargetWindow, selecting wanted: String? = nil) throws -> (field: AXUIElement, selection: NSRange) {
        try check(target)
        let text = BackgroundTextRelay(field: field, window: target.element)
        let before = try text.text()
        let owner = HandState.element(TargetWindow.attribute(field, kAXParentAttribute))
        let app = AXUIElementCreateApplication(target.pid)
        if let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)),
           TargetWindow.attribute(focused, kAXRoleAttribute) as? String == kAXSheetRole {
            throw HandError("a document has a modal dialog; no text object was clicked", code: "outside_dialog")
        }
        guard ((TargetWindow.attribute(target.element, "AXSheets") as? [AXUIElement]) ?? []).isEmpty,
              let bounds = target.screenFrame, bounds.contains(point), !target.isFilePanel(at: point),
              let number = BackgroundKeyRelay.exactNumber(target.element) else {
            throw HandError("the text object's visible editor could not be located; no click was sent", code: "editor_unavailable")
        }
        let relay = try BackgroundKeyRelay(target: target)
        var editor: AXUIElement?
        var selection: NSRange?
        _ = try relay.run {
            guard try text.text() == before, target.screenFrame == bounds else {
                throw HandError("the text object changed before editing; no click was sent", code: "stale_element")
            }
            for count in 1...2 {
                try check(target)
                let record = (number: Int(number), bounds: bounds)
                let down = try mouseEvent(.leftMouseDown, at: point, window: record, button: 0, clicks: count, flags: [])
                let up = try mouseEvent(.leftMouseUp, at: point, window: record, button: 0, clicks: count, flags: [])
                do {
                    try relay.post(down)
                    Thread.sleep(forTimeInterval: 0.06)
                    try relay.post(up)
                } catch {
                    up.send(toPid: target.pid)
                    throw error
                }
                Thread.sleep(forTimeInterval: 0.06)
            }
            Thread.sleep(forTimeInterval: 0.10)
            guard let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)),
                  Self.isTextRole(focused), HandState.contains(focused, in: target),
                  HandState.frame(focused)?.contains(point) == true else {
                throw HandError("the double-click did not expose a text editor at that point; inspect its state", code: "editor_unavailable")
            }
            let sameObject = CFEqual(focused, field) || owner.map {
                TargetWindow.attribute($0, kAXRoleAttribute) as? String == "AXLayoutItem"
                    && BackgroundTextRelay.belongs(focused, to: $0)
            } == true
            guard sameObject else { throw HandError("another text object received the click; no text was inserted", code: "ambiguous_target") }
            let editing = BackgroundTextRelay(field: focused, window: target.element)
            if let wanted {
                guard try editing.text() == before else {
                    throw HandError("the text changed while entering its editor; inspect it before retrying", code: "stale_element")
                }
                selection = try editing.select(text: wanted)
            } else { selection = try editing.selection() }
            editor = focused
            return ""
        }
        guard let editor, let selection else { throw BackgroundTextRelay.Failure(.verificationFailed) }
        return (editor, selection)
    }

    @MainActor private func selectBackgroundText(_ wanted: String, in field: AXUIElement, target: TargetWindow) throws -> (range: NSRange, field: AXUIElement) {
        let text = BackgroundTextRelay(field: field, window: target.element)
        do { return (try text.select(text: wanted), field) }
        catch let failure as BackgroundTextRelay.Failure {
            guard failure.kind == .unavailable || failure.kind == .verificationFailed,
                  !configuration.foregroundControl(), !target.isFrontmost, !WebAccess.isChromiumFamily(target.pid),
                  isTextObject(field) else { throw failure }
        }
        let before = try text.text()
        let wantedRange = try BackgroundTextRelay.matchRange(of: wanted, in: before)
        let entered = try doubleClickTextObject(field, at: text.point(atUTF16: wantedRange.location), target: target, selecting: wanted)
        return (entered.selection, entered.field)
    }

    @MainActor private func backgroundTextAt(_ point: CGPoint, target: TargetWindow) async throws -> AXUIElement? {
        if let hit = try await elementUnder(point, target: target), Self.isTextRole(hit) { return hit }
        // Scroll areas can have the same bounds as their editor. Use the live text bounds,
        // not the generic smallest-node hit test, which may return that wrapper.
        let fields = (state?.entries ?? []).map(\.element).filter {
            Self.isTextRole($0) && HandState.contains($0, in: target) && HandState.frame($0)?.contains(point) == true
        }
        return fields.count == 1 ? fields[0] : nil
    }

    @MainActor private func backgroundTextField(_ target: TargetWindow, id: String? = nil) async throws -> AXUIElement {
        try check(target)
        let app = AXUIElementCreateApplication(target.pid)
        var context = target.element
        if let sheet = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)),
           TargetWindow.attribute(sheet, kAXRoleAttribute) as? String == kAXSheetRole {
            guard HandState.contains(sheet, in: target) else { throw HandError("another window has a modal dialog; no text was changed", code: "outside_dialog") }
            context = sheet
        }
        if let id {
            let field = try await element(id, target: target)
            try requireEnabled(field, id: id)
            guard HandState.contains(field, in: target), BackgroundTextRelay.belongs(field, to: context) else { throw HandError("that field is outside the active dialog or attached window; no text was changed", code: "outside_dialog") }
            return field
        }
        if let field = backgroundSetDestination {
            guard HandState.contains(field, in: target), BackgroundTextRelay.belongs(field, to: context) else {
                throw HandError("the field selected by set is no longer available; select the intended field before continuing", code: "stale_element")
            }
            try requireEnabled(field, id: "set target")
            return field
        }
        if let field = backgroundTextDestination, HandState.contains(field, in: target), BackgroundTextRelay.belongs(field, to: context), Self.isTextRole(field) {
            try requireEnabled(field, id: "text target")
            return field
        }
        for owner in [target.element, app] {
            if let field = HandState.element(TargetWindow.attribute(owner, kAXFocusedUIElementAttribute)),
               HandState.contains(field, in: target), BackgroundTextRelay.belongs(field, to: context), Self.isTextRole(field) { return field }
        }
        if WebAccess.isChromiumFamily(target.pid) {
            let fields = (state?.entries ?? []).map(\.element).filter {
                Self.isTextRole($0) && TargetWindow.attribute($0, kAXFocusedAttribute) as? Bool == true &&
                HandState.contains($0, in: target) && BackgroundTextRelay.belongs($0, to: context)
            }
            if fields.count == 1 { return fields[0] }
        }
        throw HandError("this window has no confirmed text input target; use glue state, then glue type <element number> \"text\". No keys were sent to another window", code: "focus_lost")
    }

    /// ⌘A as a key equivalent never reaches a web page's field in a background Chromium window
    /// (measured, three event recipes); selecting the field's text through accessibility
    /// does the same job wherever the focused element is a field.
    @MainActor private func selectAllInFocusedField(_ target: TargetWindow) async throws -> Bool {
        let registry = self.registry
        let app = try await HandWalk.perform { registry.app(target.pid) }
        guard let field = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)),
              HandState.contains(field, in: target), Self.isTextRole(field),
              let value = TargetWindow.attribute(field, kAXValueAttribute) as? String else { return false }
        var range = CFRange(location: 0, length: (value as NSString).length)
        guard let boxed = AXValueCreate(.cfRange, &range) else { return false }
        guard HandInput.set(field, kAXSelectedTextRangeAttribute as CFString, boxed) == .success else { return false }
        // Keynote presenter notes answer success and keep the caret where it was; the real key then has to go.
        guard let raw = TargetWindow.attribute(field, kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return false }
        var selected = CFRange()
        return AXValueGetValue(raw as! AXValue, .cfRange, &selected) && selected.location == 0 && selected.length == range.length
    }

    private func postKeyboard(_ event: CGEvent, target: TargetWindow) throws {
        if WebAccess.isChromiumFamily(target.pid) { event.send(toPid: target.pid); return }
        // Always release keys already pressed, even if that key opened a new window.
        if event.type == .keyUp { event.send(tap: .cghidEventTap); return }
        let app = AXUIElementCreateApplication(target.pid)
        // With nothing focused, the app's key window must be the attached one (see keyboardFocus).
        let owned: Bool
        if let focused = HandState.element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)) {
            owned = HandState.contains(focused, in: target)
        } else {
            owned = HandState.element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)).map { CFEqual($0, target.element) } ?? false
        }
        guard target.receivesKeys, owned else {
            throw HandError("keyboard focus moved away from the attached window; input stopped", code: "focus_lost")
        }
        // AppKit save sheets ignore process-directed Unicode events even when AX says focused.
        // Native windows have already been activated and ownership is checked for every event.
        event.send(tap: .cghidEventTap)
    }

    package static func keyCombination(_ combo: String) throws -> (String, Int, CGEventFlags, String) {
        let parts = combo.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let name = parts.last, let code = Self.keys[name] else { throw HandError("unknown key combo \(combo)", code: "invalid_request") }
        var flags: CGEventFlags = []
        var title = ""
        for modifier in parts.dropLast() {
            switch modifier {
            // Mac menus and docs say "option"; accept the names people type as well as the short ones.
            case "cmd", "command": flags.insert(.maskCommand); title += "⌘"
            case "ctrl", "control": flags.insert(.maskControl); title += "⌃"
            case "alt", "opt", "option": flags.insert(.maskAlternate); title += "⌥"
            case "shift": flags.insert(.maskShift); title += "⇧"
            default: throw HandError("unknown modifier \(modifier); use cmd, ctrl, alt or shift", code: "invalid_request")
            }
        }
        return (name, code, flags, title)
    }

    @MainActor @discardableResult private func key(_ combo: String, target: TargetWindow, background: BackgroundKeyRelay? = nil) throws -> String {
        func deliver(_ event: CGEvent) throws {
            if let background { try background.post(event) }
            else { try postKeyboard(event, target: target) }
        }
        let (name, code, flags, title) = try Self.keyCombination(combo)
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false) else {
            throw HandError("could not create a keyboard event")
        }
        // Named printable keys must keep their requested character under a non-Latin input
        // source (e.g. `key b` must type-select Blue, not deliver the Korean ㅠ key).
        // Command/option chords retain native layout and shortcut interpretation.
        // Control-letter bindings need the named Latin key rather than the active IME character.
        if flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty,
           name.count == 1, let scalar = name.unicodeScalars.first,
           (97...122).contains(scalar.value) {
            let units = Array((flags.contains(.maskShift) ? name.uppercased() : name).utf16)
            units.withUnsafeBufferPointer {
                down.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
            }
        }
        if flags == .maskControl, name.count == 1,
           let scalar = name.unicodeScalars.first, (97...122).contains(scalar.value) {
            var control = UniChar(scalar.value)
            down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &control)
            up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &control)
        }
        // Modifier keys go down before the key and up after it, as on a keyboard; a bare flagged key
        // leaves some apps believing the modifier is still held and swallowing what is typed next.
        let modifiers: [(CGEventFlags, Int)] = [(.maskCommand, kVK_Command), (.maskControl, kVK_Control),
                                                (.maskAlternate, kVK_Option), (.maskShift, kVK_Shift)]
        var held: CGEventFlags = []
        var releases: [CGEvent] = []
        // Release held modifiers even if focus changes and input is stopped.
        defer {
            for (index, release) in releases.reversed().enumerated() {
                let remaining = modifiers.filter { flags.contains($0.0) }.dropLast(index + 1).map(\.0)
                release.flags = remaining.reduce(CGEventFlags()) { $0.union($1) }
                try? deliver(release)
            }
        }
        for (flag, keyCode) in modifiers where flags.contains(flag) {
            held.insert(flag)
            if let press = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: true) {
                press.flags = held
                try deliver(press)
            }
            if let release = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: false) {
                releases.append(release)
            }
        }
        for event in [down, up] { event.flags = flags; try deliver(event) }
        return title + name.uppercased()
    }

    /// One key event per character, as a keyboard sends them. Chromium takes up to 20 UTF-16 units in
    /// one event, but after a synthetic modifier combo it has been seen to drop every event carrying
    /// more than one character while single ones still land, so characters go alone.
    package static func unicodeChunks(_ text: String) throws -> [[UInt16]] {
        try text.map { character in
            let units = Array(String(character).utf16)
            guard units.count <= 20 else { throw HandError("a character exceeds the 20 UTF-16 unit typing limit; use glue set", code: "unsupported") }
            return units
        }
    }

    package static let keys: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
        "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
        "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
        "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "escape": kVK_Escape, "esc": kVK_Escape,
        "space": kVK_Space, "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
        "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
        "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
        // Punctuation by symbol or name, at its US key position: cmd+, opens Settings, cmd+= zooms.
        "-": kVK_ANSI_Minus, "minus": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "equal": kVK_ANSI_Equal,
        "[": kVK_ANSI_LeftBracket, "leftbracket": kVK_ANSI_LeftBracket,
        "]": kVK_ANSI_RightBracket, "rightbracket": kVK_ANSI_RightBracket,
        ";": kVK_ANSI_Semicolon, "semicolon": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "quote": kVK_ANSI_Quote,
        ",": kVK_ANSI_Comma, "comma": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "period": kVK_ANSI_Period,
        "/": kVK_ANSI_Slash, "slash": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash, "backslash": kVK_ANSI_Backslash,
        "`": kVK_ANSI_Grave, "grave": kVK_ANSI_Grave,
    ]
}

/// An AX transport error is not proof that the app did nothing. Never repeat automatically.
package struct HandAXActionError: LocalizedError, HandFailure {
    package let origin: String
    package init(action: String, code: Int32, file: String = #fileID, line: Int = #line) {
        self.action = action
        self.code = code
        origin = handOrigin(file, line)
    }
    package let action: String
    package let code: Int32
    package var axError: Int? { Int(code) }
    package var reason: String? { "Accessibility returned an error. Check whether the action took effect." }
    package var errorDescription: String? {
        "Accessibility reported error \(code) for \(action); completion is unconfirmed. The app may already have acted — inspect the resulting state before repeating."
    }
}
