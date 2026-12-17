import AppKit

/// Both the standalone panel and an embedding host choose once, before the first request.
public enum GlueEngine: String, Sendable {
    case swift, rust

    #if GLUE_RUST
    public static let rustAvailable = true
    #else
    public static let rustAvailable = false
    #endif

    // Keep the version argument for existing hosts. Engine choice no longer depends on it.
    public static func preferred(rust: Bool? = nil,
                                 macOSMajorVersion _: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> Self {
        rustAvailable && (rust ?? true) ? .rust : .swift
    }
}

/// One host conversation's binding to one local window. The host supplies its own UI and storage.
@MainActor public final class GlueSession {
    public struct Result: Sendable {
        public let ok: Bool
        public let text: String?
        public let error: String?
        /// For commands that act: `not_delivered`, `delivered_unverified` or `delivered_verified`.
        public var delivery: String? = nil
        /// `safe` only when nothing reached the app or the command only reads; otherwise read state first.
        public var retry: String? = nil
        /// The kind of failure, for branching without parsing `error`.
        public var code: String? = nil
    }

    public enum Event: Sendable { case moved, hidden, shown, closed, focusChanged, detached }

    public var id: UUID { binding.id }
    public var onEvent: (Event) -> Void = { _ in }
    public var onAction: (String) -> Void = { _ in }
    public var onActingChanged: (Bool) -> Void = { _ in }
    /// Disabled until the host explicitly grants actions for this binding.
    public var actionsEnabled = false {
        didSet { if !actionsEnabled { engine.stop() } }
    }
    public var actorName = "Host"
    /// Names this host in glue's action log (`host`), e.g. its app name. Every host writes the same
    /// records to the same files as the glue app, so real use and test runs read alike.
    public var hostName = "host"
    public var frame: CGRect? { target?.frame }
    public var title: String? { target?.currentTitle }
    public var isAttached: Bool { target != nil }
    /// The attached window is the focused window of the frontmost app and not minimized: a panel
    /// floats beside it then, and drops back into the ordinary stack otherwise (as glue's own panels).
    public var isTargetFrontmost: Bool { target.map { $0.isFrontmostWindow && !$0.isMinimized } ?? false }
    /// The attached window's app is hidden (⌘H); its panel hides with it.
    public var isTargetAppHidden: Bool { target?.isAppHidden ?? false }
    /// The attached window's WindowServer number, to order a panel right above it.
    public var targetWindowNumber: Int? { target?.windowNumber }
    public var targetProcessID: Int32? { target?.pid }

    package private(set) var target: TargetWindow?
    private var bindingRevision = 0
    private var activeCallID: UUID?
    private let engine: Hands
    /// The implementation in this session, including fallback in Swift-only builds.
    public var panelEngine: GlueEngine { engine.usesRust ? .rust : .swift }
    /// Where captures land; the wire format sends back the files a reply names from here.
    package let captureDirectory: URL
    /// The wire `id` of the request running now, so a stop can name it.
    package var runningWireID: String?
    private let binding = SessionBinding()
    private var closedWindowTimer: Timer?
    private var workspaceTokens: [NSObjectProtocol] = []

    public init(captureDirectory: URL, panelEngine: GlueEngine = .preferred(),
                foregroundControl: @escaping () -> Bool = { false },
                screenshotSize: @escaping () -> Int = { 1600 }) {
        self.captureDirectory = captureDirectory
        engine = Hands(configuration: HandConfiguration(foregroundControl: foregroundControl,
                       screenshotSize: screenshotSize, captureDirectory: captureDirectory),
                       useRust: panelEngine == .rust)
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification] {
            workspaceTokens.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.onEvent(.focusChanged) }
                })
        }
    }

    /// Resolves a WindowServer number inside the specified process, never by title or app name.
    public func attach(processID: Int32, windowID: UInt32) async throws {
        guard let app = NSRunningApplication(processIdentifier: processID), !app.isTerminated,
              processID != getpid(),
              let windows = TargetWindow.attribute(AXUIElementCreateApplication(processID), kAXWindowsAttribute) as? [AXUIElement],
              let element = windows.first(where: { BackgroundKeyRelay.exactNumber($0) == windowID }) else {
            throw HandError("the requested window is not available through Accessibility")
        }
        revoke(windowGone: false)
        let revision = bindingRevision
        await engine.waitUntilFinished()
        guard !Task.isCancelled, revision == bindingRevision else { throw CancellationError() }
        let window = TargetWindow(element: element, app: app)
        target = window
        binding.target = window
        WebAccess.hold(window.pid)
        HandWalk.queue.async { WebAccess.prepare(window.pid, window: window.element, wait: 0) }
        window.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .closed: self.revoke(windowGone: true)
            case .moved: self.onEvent(.moved)
            case .hidden: self.onEvent(.hidden)
            case .shown: self.onEvent(.shown)
            case .focusChanged: self.onEvent(.focusChanged)
            }
        }
        closedWindowTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.target?.isGone == true { self?.revoke(windowGone: true) }
            }
        }
        onEvent(.moved)
    }

    /// Returns after the old request has released keys and finished relay cleanup.
    public func detach() async {
        revoke(windowGone: false)
        await engine.waitUntilFinished()
    }

    private func revoke(windowGone: Bool) {
        bindingRevision += 1
        engine.reset(windowGone: windowGone)
        closedWindowTimer?.invalidate()
        closedWindowTimer = nil
        actionsEnabled = false
        guard let previous = target else { return }
        previous.onEvent = { _ in }
        target = nil
        binding.target = nil
        binding.acting = false
        let pid = previous.pid
        HandWalk.queue.async { WebAccess.letGo(pid) }
        onEvent(windowGone ? .closed : .detached)
    }

    /// Revoke in-flight work synchronously when a host withdraws foreground control.
    /// Use stop() when the caller also needs to wait for cleanup.
    public func cancelCurrentRequest() {
        engine.stop()
    }

    public func stop() async {
        cancelCurrentRequest()
        await engine.waitUntilFinished()
    }

    /// Uses the same numbered state, ownership checks and cancellation path as the glue app.
    public func perform(_ arguments: [String], actor: String? = nil) async -> Result {
        await perform(arguments, actor: actor, wireID: nil)
    }

    package func perform(_ arguments: [String], actor: String?, wireID: String?) async -> Result {
        let started = Date()
        do {
            guard !Task.isCancelled else {
                return log(Result(ok: false, text: nil, error: "stopped", retry: "safe", code: "stopped"),
                           arguments: arguments, actor: actor, wireID: wireID, started: started)
            }
            guard activeCallID == nil else {
                return log(Result(ok: false, text: nil, error: "a hands request is already running; wait or press Stop", retry: "safe", code: "busy"),
                           arguments: arguments, actor: actor, wireID: wireID, started: started)
            }
            let callID = UUID()
            activeCallID = callID
            defer { activeCallID = nil }
            var request = try HandRequest.parse(arguments)
            request.actor = actor ?? actorName
            let audit = HandAudit(request, started: started, host: hostName, wireID: wireID)
            request.audit = audit
            audit.target(binding)
            binding.enabled = actionsEnabled
            binding.actorName = actorName
            binding.onAction = onAction
            binding.onActingChanged = onActingChanged
            let reply: HandReply = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    engine.run(request, on: binding) { continuation.resume(returning: $0) }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, self.activeCallID == callID else { return }
                    self.engine.stop()
                }
            }
            let settled = reply.settled(acting: Hands.reportsDelivery(request.command))
            audit.finish(settled)
            return Result(ok: settled.ok, text: settled.text, error: settled.error, delivery: settled.delivery?.rawValue,
                          retry: settled.retry?.rawValue, code: settled.code)
        } catch {
            return log(Result(ok: false, text: nil, error: error.localizedDescription, retry: "safe",
                              code: (error as? HandError)?.code ?? "invalid_request"),
                       arguments: arguments, actor: actor, wireID: wireID, started: started, cause: error)
        }
    }

    /// Records an answer the engine never produced (refusals, stops, bad requests) in the same
    /// action log. Only a known command name is kept, never the other words: they may hold typed text.
    package func log(_ result: Result, arguments: [String], actor: String?, wireID: String?, started: Date,
                     cause: Error? = nil, file: String = #fileID, line: Int = #line) -> Result {
        let first = arguments.first ?? ""
        let command = HandRequest.flagsByCommand[first] != nil || first == "stop" ? first : "invalid"
        var reply = result.ok ? HandReply(text: result.text ?? "") : HandReply(error: result.error ?? "", code: result.code, cause: cause, file: file, line: line)
        reply.delivery = result.delivery.flatMap(HandReply.Delivery.init(rawValue:))
        reply.retry = result.retry.flatMap(HandReply.Retry.init(rawValue:))
        // A malformed request belongs to the panel but never targeted its attached window.
        let request = HandRequest(panel: binding.id.uuidString, command: command, actor: actor ?? actorName)
        let audit = HandAudit(request, started: started, host: hostName, wireID: wireID)
        if result.code != "invalid_request" { audit.target(binding) }
        audit.finish(reply)
        return result
    }

    deinit {
        closedWindowTimer?.invalidate()
        for token in workspaceTokens { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        if let pid = target?.pid { HandWalk.queue.async { WebAccess.letGo(pid) } }
    }
}

private final class SessionBinding: HandAttachment, HandConversation {
    let id = UUID()
    var target: TargetWindow?
    var enabled = false
    var actorName = "Host"
    var onAction: (String) -> Void = { _ in }
    var onActingChanged: (Bool) -> Void = { _ in }
    var handConversation: any HandConversation { self }
    var hands: Bool { enabled }
    var handActorName: String { actorName }
    var acting = false { didSet { if acting != oldValue { onActingChanged(acting) } } }
    func noteAction(_ text: String) { onAction(text) }
}
