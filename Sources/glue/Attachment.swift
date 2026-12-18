import GlueCore
import AppKit
import Combine

/// One panel, its conversation, and the window it is attached to — or no window, when it has been
/// dropped on empty space and asks about the whole screen instead.
final class Attachment: HandAttachment {
    var handConversation: any HandConversation { chat }
    private(set) var target: TargetWindow?
    let id = UUID()
    let chat = ChatModel()
    let hands = Hands(configuration: HandConfiguration(
        foregroundControl: { Settings.shared.foregroundControl },
        screenshotSize: { Settings.shared.screenshotSize }, captureDirectory: Runner.captures),
        useRust: Settings.shared.rustPanels)
    #if GLUE_RUST
    private var controlWatcher: AnyCancellable?
    #endif
    private var panel: AttachedPanel!
    private var dragOffset: NSPoint?
    private var dragHover: DragHover?
    private var motion = PanelMotion()
    private var tracker: WindowFollow?
    private var lastHome: CGRect?
    private var pinWatcher: AnyCancellable?
    private var resizeWatcher: NSObjectProtocol?
    weak var owner: Attachments?

    init(element: AXUIElement, app: NSRunningApplication, owner: Attachments) {
        self.owner = owner
        chat.panelID = id.uuidString
        chat.windowHands = hands
        #if GLUE_RUST
        if hands.usesRust {
            controlWatcher = Settings.shared.$foregroundControl.removeDuplicates().dropFirst()
                .sink { [weak self] allowed in
                    if !allowed { self?.hands.stop() }
                }
        }
        #endif
        chat.stopHands = { [weak self] in self?.hands.stop() }
        panel = AttachedPanel(
            chat: chat,
            onDetach: { [weak self] in self.map { owner.detach($0) } },
            onDrag: { [weak self] phase in self?.drag(phase) }
        )
        chat.panelFrame = { [weak self] in self?.panel.frame ?? .zero }
        // A nonactivating panel can still own the keyboard. Yield only our
        // own key panel, at submission, if its document is still in front.
        chat.yieldComposer = { [weak self] window in
            guard let self, panel.isKeyWindow, NSApp.keyWindow === panel,
                  target === window, !window.isGone, !window.isMinimized, !window.isAppHidden,
                  NSRunningApplication(processIdentifier: window.pid)?.isActive == true,
                  let focused = TargetWindow.attribute(AXUIElementCreateApplication(window.pid), kAXFocusedWindowAttribute),
                  CFEqual(focused, window.element) else { return }
            panel.resignKey()
            HandTiming.mark("composer_yielded")
        }
        resizeWatcher = NotificationCenter.default.addObserver(forName: NSWindow.didEndLiveResizeNotification,
                                                               object: panel, queue: .main) { [weak self] _ in
            guard let self else { return }
            // The width the reader dragged to becomes every panel's width.
            Placement.width = panel.frame.width
            self.owner?.relayout()
        }
        let window = TargetWindow(element: element, app: app)
        bind(window)
        if window.isFrontmostWindow, !window.isAppHidden, let frame = home() {
            let side: CGFloat = frame.midX >= (window.frame?.midX ?? 0) ? 1 : -1
            panel.present(at: frame, from: side)
        } else {
            // Apply the background policy before the first order request, not after
            // the next app switch: present() floats above every application's windows.
            reposition()
            frontmostChanged(to: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        }
        // Unpinning while another app is in front hides the panel right away, as a switch would have.
        pinWatcher = chat.$pinned.dropFirst().sink { [weak self] pinned in
            guard let self, let target, !target.isFrontmostWindow else { return }
            if pinned && !target.isAppHidden { panel.stack(above: target.windowNumber) } else { panel.orderOut(nil) }
        }
    }

    var isDragging: Bool { dragOffset != nil }
    var isFree: Bool { target == nil }

    func close(windowGone: Bool = false) {
        endDrag()
        tracker = nil
        owner = nil
        if let resizeWatcher { NotificationCenter.default.removeObserver(resizeWatcher) }
        hands.reset(windowGone: windowGone)
        panel.dismiss()
        chat.stop()
    }

    /// Move to another window and keep the conversation.
    func retarget(element: AXUIElement, app: NSRunningApplication) {
        bind(TargetWindow(element: element, app: app))
        chat.noteMoved()
        settle()
    }

    /// Let go of the window: stay where dropped and look at the whole screen from now on.
    func release() {
        hands.reset()
        if let target {
            let pid = target.pid
            HandWalk.queue.async { WebAccess.letGo(pid) }
            target.onEvent = { _ in }
            tracker = nil
            self.target = nil
            chat.window = nil
            if let key = chat.storeKey { ChatStore.remove(key) }
            chat.storeKey = nil
            chat.free = true
            chat.targetApp = "Screen"
            chat.targetIcon = nil
            chat.noteReleased()
            panel.setAttached(false)
            panel.float()
        }
        // The spring may still be catching up, including across a display boundary.
        var frame = panel.frame
        if let destination = motion.spring?.goal { frame.origin = destination }
        let screen = Placement.screen(containing: frame)
        chat.targetTitle = screen?.localizedName ?? ""
        if let visible = screen?.visibleFrame {
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
            head(to: frame.origin)
        }
    }

    /// Follows the app switch: floats with its own window in front; behind other apps it is hidden,
    /// or, when pinned, dropped into the ordinary stack right above its window so it is covered as that is.
    func frontmostChanged(to pid: pid_t?) {
        guard pid != getpid(), let target else { return }
        if target.isAppHidden {
            panel.orderOut(nil)
        } else if pid == target.pid, target.isFrontmostWindow, !target.isMinimized {
            reposition()
            panel.float()
        } else if chat.pinned {
            panel.stack(above: target.windowNumber)
        } else {
            panel.orderOut(nil)
        }
    }

    /// Head for the slot beside the window. A free panel has no slot and stays put.
    func reposition() {
        guard !isDragging, !panel.inLiveResize, target != nil else { return }
        tracker?.invalidate()
        guard let frame = home() else {
            if target?.isUnresponsive != true { owner?.detach(self, windowGone: true) }
            return
        }
        motion = PanelMotion()
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    func sampleWindow() {
        guard panel.isVisible, !isDragging, !panel.inLiveResize else { return }
        tracker?.sample { [weak self] bounds in
            guard let self, owner != nil, panel.isVisible, !isDragging, !panel.inLiveResize,
                  let frame = Placement.home(beside: Placement.appKitRect(bounds)), frame != lastHome else { return }
            lastHome = frame
            settle(beside: frame)
        }
    }

    private func move(to origin: CGPoint) {
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }

    private func settle() {
        guard let frame = home() else { return }
        settle(beside: frame)
    }

    private func settle(beside frame: CGRect) {
        if panel.frame.size != frame.size {
            panel.setFrame(CGRect(origin: panel.frame.origin, size: frame.size), display: true)
        }
        head(to: frame.origin)
    }

    private func head(to goal: NSPoint) {
        motion.settle(from: panel.frame.origin, to: goal)
        if motion.spring != nil { owner?.wake() }
    }

    func step(dt: CGFloat) -> Bool {
        if let point = motion.step(dt: dt) { move(to: point) }
        return motion.spring == nil
    }

    private func home() -> NSRect? {
        guard let window = target?.frame else { return nil }
        lastHome = Placement.home(beside: window)
        return lastHome
    }

    private func bind(_ window: TargetWindow) {
        hands.reset()
        if let previous = target?.pid { HandWalk.queue.async { WebAccess.letGo(previous) } }
        WebAccess.hold(window.pid)
        HandWalk.queue.async { WebAccess.prepare(window.pid, window: window.element, wait: 0) }
        window.onEvent = { [weak self] in self?.handle($0) }
        tracker = WindowFollow(window)
        lastHome = nil
        target = window
        panel.setAttached(true)
        chat.window = window
        chat.free = false
        let key = ChatStore.key(pid: window.pid, windowNumber: window.windowNumber)
        if let old = chat.storeKey, old != key { ChatStore.remove(old) }
        if let key { chat.restore(from: key) }
        chat.storeKey = key
        chat.target = "\(window.appName)\(window.title.isEmpty ? "" : " — \(window.title)")"
        chat.targetApp = window.appName
        chat.targetTitle = window.title
        chat.targetIcon = window.icon
        chat.preparePanel()
    }

    private func handle(_ event: TargetWindow.Event) {
        switch event {
        case .focusChanged:
            frontmostChanged(to: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        case .moved:
            sampleWindow()
            owner?.windowMoved()
        case .hidden: panel.orderOut(nil)
        case .shown:
            guard target?.isAppHidden != true else { panel.orderOut(nil); return }
            reposition()
            frontmostChanged(to: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        case .closed: owner?.detach(self, windowGone: true)
        }
    }

    // MARK: - Dragging the panel: onto another window, or onto nothing

    private func endDrag() {
        dragOffset = nil
        dragHover?.cancel()
        dragHover = nil
    }

    private func follow(_ mouse: NSPoint) {
        guard let offset = dragOffset else { return }
        head(to: NSPoint(x: mouse.x - offset.x, y: mouse.y - offset.y))
    }

    private func drag(_ phase: AttachedPanel.DragPhase) {
        guard owner != nil else { return }
        let mouse = NSEvent.mouseLocation
        switch phase {
        case .changed(let start):
            if dragOffset == nil {
                tracker?.invalidate()
                motion = PanelMotion()
                dragOffset = NSPoint(x: start.x - panel.frame.minX, y: start.y - panel.frame.minY)
                panel.alphaValue = 0.92
                dragHover = DragHover(lookup: DragHover.windowLookup()) { [weak self] hit in
                    // Hover only highlights. Retarget the spring to a new window on release.
                    guard let self else { return }
                    owner?.hover(hit, from: self)
                }
            }
            follow(mouse)
            dragHover?.move(to: mouse)
        case .ended:
            // A preview is never authority to attach. Drop probes the release point afresh.
            follow(mouse)
            endDrag()
            panel.alphaValue = 1
            switch owner?.drop(at: mouse, from: self) ?? .stay {
            case .moved: break
            case .stay: settle()
            case .released: release()
            }
        }
    }
}

/// Every attachment, plus what they share: the shortcut, app switches, live drags and the drop highlight.
final class Attachments {
    private var all: [Attachment] = [] {
        didSet {
            if all.isEmpty {
                displayLink?.isPaused = true
                if let dragMonitor { NSEvent.removeMonitor(dragMonitor); self.dragMonitor = nil }
            } else if dragMonitor == nil {
                // Some apps only send AXMoved at mouse-up. Wake on drag without reading its contents.
                dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
                    self?.windowMoved()
                }
            }
        }
    }
    /// Panels let go while their window stayed open, so a stale selector hears that and not "gone".
    private var detachedIDs: Set<String> = []
    private let highlight = GlueDropHighlight()
    private var activationObserver: NSObjectProtocol?
    private var displayLink: CADisplayLink?
    private var goneCheck: Timer?
    private var dragMonitor: Any?
    private var followUntil: CFTimeInterval = 0

    init() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.all.forEach { $0.frontmostChanged(to: app?.processIdentifier) }
        }
        // Sample at most once per refresh, even during a burst of move and resize events.
        displayLink = NSScreen.main?.displayLink(target: self, selector: #selector(tick(_:)))
        displayLink?.add(to: .main, forMode: .common)
        displayLink?.isPaused = true
        // The close notice does not always come (Chrome), so look for vanished windows once a second.
        goneCheck = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, displayLink?.isPaused != false, !all.contains(where: { $0.isDragging }) else { return }
            for attachment in all where attachment.target?.isGone == true {
                detach(attachment, windowGone: true)
            }
        }
    }

    deinit {
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        goneCheck?.invalidate()
        displayLink?.invalidate()
    }

    /// Every panel beside a window takes the shared width again.
    func relayout() {
        for attachment in all { attachment.reposition() }
    }

    /// `detach` may also pick a panel whose window is gone: a closed TextEdit document and its hidden
    /// Fonts panel kept their panels, which then made every later command without --window ambiguous
    /// and could not be detached by title or id.
    func resolve(_ request: HandRequest, includingGone: Bool = false) throws -> Attachment {
        if !request.panel.isEmpty {
            if detachedIDs.contains(request.panel) {
                throw HandError("panel \(request.panel) was detached; its window may still be open — run `glue windows` and attach again", code: "no_window")
            }
            guard let attachment = all.first(where: { $0.id.uuidString == request.panel }) else {
                throw HandError(Hands.windowUnavailableMessage, code: "window_gone")
            }
            if let title = request.window {
                try Self.checkTitle(attachment.target?.currentTitle, requested: title)
            }
            if !includingGone, let target = attachment.target, target.screenFrame == nil { throw Hands.unavailable(target) }
            return attachment
        }
        let named = request.window.map { title in
            all.filter { $0.target.map { Self.titleContains($0.currentTitle, title) } == true }
        } ?? all
        // Some apps omit the destroyed notification. A closed Open panel must not make a new
        // Open panel ambiguous, but keep explicit panel IDs strict rather than silently retargeting.
        // A busy app keeps its window; selecting it lets the action report that the app is not answering.
        var candidates = Self.candidates(named, includingGone: includingGone) {
            $0.target == nil || $0.target?.screenFrame != nil || $0.target?.isUnresponsive == true
        }
        // A whole title picks its window even when another title contains it
        // (Preview's "resize-test.png" beside "Adjust Color - resize-test.png").
        if candidates.count > 1, let title = request.window {
            let exact = candidates.filter { Self.sameTitle($0.target?.currentTitle ?? "", title) }
            if exact.count == 1 { candidates = exact }
        }
        guard candidates.count == 1, let attachment = candidates.first else {
            let windows = all.map { "\($0.id.uuidString) · \($0.target?.appName ?? "Screen") · \($0.target?.currentTitle ?? "free panel")" }
            throw HandError("choose an attached window with --window \"<title substring>\":\n" +
                            (windows.isEmpty ? "no windows are attached" : windows.joined(separator: "\n")), code: windows.isEmpty ? "no_window" : "ambiguous_window")
        }
        return attachment
    }

    static func checkTitle(_ title: String?, requested: String) throws {
        guard let title, titleContains(title, requested) else {
            throw HandError("GLUE_PANEL targets \(title ?? "a free panel"). It does not match --window \(requested). Unset GLUE_PANEL or drop --window.",
                            code: "panel_window_mismatch")
        }
    }

    static func sameTitle(_ title: String, _ asked: String) -> Bool {
        Hands.straightQuotes(title).trimmingCharacters(in: .whitespaces)
            .caseInsensitiveCompare(Hands.straightQuotes(asked).trimmingCharacters(in: .whitespaces)) == .orderedSame
    }

    /// `--window "What's New"` finds Instruments' “What’s New in Instruments”.
    static func titleContains(_ title: String, _ asked: String) -> Bool {
        Hands.straightQuotes(title).localizedCaseInsensitiveContains(Hands.straightQuotes(asked))
    }

    /// Panels whose window is on screen; when none is and gone ones may be chosen, every named panel.
    static func candidates<T>(_ named: [T], includingGone: Bool, live: (T) -> Bool) -> [T] {
        let shown = named.filter(live)
        return includingGone && shown.isEmpty ? named : shown
    }

    // Accessed on the main thread by the socket handler, just like the hotkey. Keep AX identities
    // even while off screen so an id survives moves, title changes and Space switches. Never reuse ids.
    private var windowIDs: [(element: AXUIElement, id: String)] = []

    private struct Candidate {
        let id: String
        let element: AXUIElement
        let app: NSRunningApplication
        let title: String
    }

    /// Apps the last listing skipped because they could not answer.
    private var busyApps: [String] = []

    private func candidates(hiddenAppName: String? = nil) throws -> [Candidate] {
        guard Accessibility.isTrusted else { throw HandError("enable Accessibility for glue before listing or attaching windows", code: "permission_required") }
        let found = TargetWindow.attachableElements(hiddenAppName: hiddenAppName)
        busyApps = found.busy
        var remembered = windowIDs.map(\.element)
        // Main/focused references can name an off-Space window even when this same app also
        // has a visible window. Collect both sources, then validate/deduplicate exact identities.
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular &&
            !app.isHidden && !app.isTerminated && app.processIdentifier != getpid() {
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, 0.3)
            for key in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
                if let window = HandState.element(TargetWindow.attribute(element, key)) {
                    remembered.append(window)
                }
            }
        }
        let available = Self.retainingKnownWindows(remembered, discovered: found.windows)
        return available.map { element, app in
            let id: String
            if let known = windowIDs.first(where: { CFEqual($0.element, element) }) {
                id = known.id
            } else {
                id = "w\(windowIDs.count + 1)"
                windowIDs.append((element, id))
            }
            return Candidate(id: id, element: element, app: app,
                             title: TargetWindow.attribute(element, kAXTitleAttribute) as? String ?? "")
        }
    }

    static func retainingKnownWindows(_ known: [AXUIElement], discovered: [(AXUIElement, NSRunningApplication)]) -> [(AXUIElement, NSRunningApplication)] {
        var available = discovered
        // AXWindows can become empty after a Space switch, even though previously observed
        // windows still answer AX queries. Keep those exact identities discoverable while
        // the window server confirms they still belong to the same running application.
        let serverWindows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        for element in known where !available.contains(where: { CFEqual($0.0, element) }) {
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success,
                  let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated, !app.isHidden,
                  TargetWindow.attribute(element, kAXRoleAttribute) as? String == kAXWindowRole,
                  TargetWindow.isAttachableSubrole(TargetWindow.attribute(element, kAXSubroleAttribute) as? String),
                  TargetWindow.attribute(element, kAXMinimizedAttribute) as? Bool != true,
                  let number = BackgroundKeyRelay.exactNumber(element),
                  serverWindows.contains(where: {
                      ($0[kCGWindowNumber as String] as? UInt32) == number &&
                      ($0[kCGWindowOwnerPID as String] as? pid_t) == pid
                  }) else { continue }
            available.append((element, app))
        }
        return available
    }

    private func listing(_ windows: [Candidate]) -> String {
        windows.map { window in
            // A title may contain newlines; keep each record on one line.
            let app = (window.app.localizedName ?? "App").components(separatedBy: .newlines).joined(separator: " ")
            let title = window.title.components(separatedBy: .newlines).joined(separator: " ")
            let status = attachment(for: window.element).map { "attached \($0.id.uuidString)" } ?? "unattached"
            return "\(window.id) · \(app) · \(title) · \(status)"
        }.joined(separator: "\n")
    }

    /// Why `--app` found nothing when that app is running: it is hidden or has no window on this screen.
    static func windowlessNote(_ name: String, _ title: String?, running: [(name: String, hidden: Bool)]) -> String? {
        guard title == nil, let app = running.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) else { return nil }
        let quoted = HandState.quote(app.name)
        let why = app.hidden ? "is hidden" : "has no window on screen (closed, minimized, or on another Space)"
        return "\(quoted) is running but \(why), so there is nothing to attach to. Bring a window back, for example "
            + "with `open -a \(quoted)`, which asks the app to show one, then attach again."
    }

    func windows(title: String? = nil, json: Bool = false) throws -> String {
        let windows = try candidates().filter { candidate in
            title.map { Self.titleContains(candidate.title, $0) } ?? true
        }
        // A title-scoped listing names only matching windows, so it must not name every busy app either.
        let note = title == nil ? TargetWindow.busyNote(busyApps) : ""
        if json {
            let rows: [[String: Any]] = windows.map { window in
                var row: [String: Any] = ["id": window.id, "app": window.app.localizedName ?? "App", "title": window.title]
                if let panel = attachment(for: window.element) {
                    row["attachment"] = panel.id.uuidString
                    #if GLUE_RUST
                    row["engine"] = panel.hands.usesRust ? "rust" : "swift"
                    #else
                    row["engine"] = "swift"
                    #endif
                }
                return row
            }
            return try Hands.jsonLine(["windows": rows, "busyApps": title == nil ? busyApps.sorted() : []])
        }
        return [listing(windows), note].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func attach(_ request: HandRequest) throws -> String {
        let windows = try candidates(hiddenAppName: request.window == nil ? nil : request.app)
        var matches = windows.filter { candidate in
            if let id = request.args.first { return candidate.id == id }
            return request.app.map { (candidate.app.localizedName ?? "App").localizedCaseInsensitiveContains($0) } == true &&
                (request.window.map { Self.titleContains(candidate.title, $0) } ?? true)
        }
        if matches.count > 1, request.args.isEmpty, let title = request.window {
            let exact = matches.filter { Self.sameTitle($0.title, title) }
            if exact.count == 1 { matches = exact }
        }
        guard matches.count == 1, let window = matches.first else {
            let asked = request.args.first ?? [request.app.map { "--app \"\($0)\"" }, request.window.map { "--window \"\($0)\"" }]
                .compactMap { $0 }.joined(separator: " ")
            if matches.count > 1 {
                // Show only the windows that tied, so the agent sees what to tell apart.
                throw HandError("\(matches.count) windows match \(asked); add --window \"<title substring>\" or attach by id:\n" + listing(matches), code: "ambiguous_window")
            }
            let busy = TargetWindow.busyNote(busyApps.filter { app in request.app.map { app.localizedCaseInsensitiveContains($0) } ?? false })
            if !busy.isEmpty { throw HandError("no window matches \(asked). " + busy, code: "no_window") }
            // Closing an app's last window (Bluetooth File Exchange's Cancel) left only the
            // full listing, which never said the app was still running.
            if matches.isEmpty, request.args.isEmpty, let name = request.app,
               let note = Self.windowlessNote(name, request.window, running: NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }.map { ($0.localizedName ?? "", $0.isHidden) }) {
                throw HandError(note, code: "no_window")
            }
            // A failed scoped request must not disclose unrelated windows in replies or audit logs.
            throw HandError("no window matches \(asked); check the app and window selector, or list windows with glue windows", code: "no_window")
        }
        let panel = attach(element: window.element, app: window.app)
        request.audit?.target(panel)
        panel.chat.noteOutsideAction("Attached panel", actor: request.actor ?? "unknown")
        return "\(panel.id.uuidString)\nTarget later commands with --window \"<title substring>\" or GLUE_PANEL=\(panel.id.uuidString)"
    }

    @discardableResult
    private func attach(element: AXUIElement, app: NSRunningApplication) -> Attachment {
        if let existing = attachment(for: element) { return existing }
        let attachment = Attachment(element: element, app: app, owner: self)
        all.append(attachment)
        return attachment
    }

    func shutdown() {
        for attachment in all {
            attachment.chat.stop()
            attachment.chat.saveNow()
        }
    }

    func wake() {
        displayLink?.isPaused = false
    }

    func windowMoved() {
        guard !all.isEmpty else { return }
        followUntil = CACurrentMediaTime() + 0.15
        wake()
    }

    @objc private func tick(_ link: CADisplayLink) {
        let following = CACurrentMediaTime() < followUntil
        if following, !all.contains(where: { $0.isDragging }) { all.forEach { $0.sampleWindow() } }
        let dt = CGFloat(min(max(link.targetTimestamp - link.timestamp, 1.0 / 240), 1.0 / 30))
        var settled = true
        for attachment in all where !attachment.step(dt: dt) { settled = false }
        if settled, !following { displayLink?.isPaused = true }
    }

    /// Attach to the front window, or detach if it already has a panel.
    func toggle() {
        guard let (element, app) = TargetWindow.frontmostElement() else {
            NSSound.beep()
            return
        }
        if let existing = attachment(for: element) {
            detach(existing)
        } else {
            attach(element: element, app: app)
        }
    }

    func detach(_ attachment: Attachment, windowGone: Bool = false) {
        if !windowGone { detachedIDs.insert(attachment.id.uuidString) }
        let pid = attachment.target?.pid
        attachment.close(windowGone: windowGone)
        if let key = attachment.chat.storeKey {
            // A closed window's conversation has nowhere to come back to; a detached one may be reattached.
            if windowGone { attachment.chat.storeKey = nil; ChatStore.remove(key) } else { attachment.chat.saveNow() }
        }
        all.removeAll { $0 === attachment }
        if let pid { HandWalk.queue.async { WebAccess.letGo(pid) } }
    }

    /// Highlight the candidate without moving the panel away from the pointer.
    func hover(_ hit: DragHover.Hit?, from source: Attachment) {
        guard let hit, source.target?.isSame(as: hit.element) != true else {
            highlight.hide()
            return
        }
        let taken = attachment(for: hit.element) != nil
        // A light tick on the trackpad each time a new window lights up.
        if highlight.show(over: hit.bounds, taken: taken), !taken {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    enum DropResult { case moved, stay, released }

    func drop(at point: NSPoint, from source: Attachment) -> DropResult {
        highlight.hide()
        guard let (element, app, _) = TargetWindow.element(under: point) else {
            // Nothing under the cursor: the panel lets go of its window and stays where it was dropped.
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            return .released
        }
        guard source.target?.isSame(as: element) != true else { return .stay }
        guard attachment(for: element) == nil else {
            NSSound.beep()  // that window already has its own panel
            return .stay
        }
        source.retarget(element: element, app: app)
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        return .moved
    }

    private func attachment(for element: AXUIElement) -> Attachment? {
        all.first { $0.target?.isSame(as: element) == true }
    }
}
