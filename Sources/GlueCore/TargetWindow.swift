import AppKit
import ApplicationServices

/// Another app's window, watched through the accessibility API.
package final class TargetWindow {
    package enum Event { case moved, hidden, shown, closed, focusChanged }

    package let pid: pid_t
    package let appName: String
    package let icon: NSImage
    package let title: String
    package let element: AXUIElement
    package let documentAtAttachment: String?
    private var observer: AXObserver?
    private var terminationToken: NSObjectProtocol?
    package var onEvent: (Event) -> Void = { _ in }

    private static let watched = [
        kAXMovedNotification,
        kAXResizedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXUIElementDestroyedNotification,
    ]

    /// The focused window of the frontmost app, unless that app is us.
    package static func frontmostElement() -> (AXUIElement, NSRunningApplication)? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid() else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let value = attribute(appElement, kAXFocusedWindowAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement, app)
    }

    /// The topmost ordinary window of another app under a screen point (AppKit coordinates).
    package static func element(under point: NSPoint) -> (AXUIElement, NSRunningApplication, CGRect)? {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return element(atScreenPoint: CGPoint(x: point.x, y: primaryHeight - point.y), in: visibleWindows())
    }

    package static func visibleWindows() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
    }

    /// Match the window at a point in window-server coordinates against a front-to-back snapshot.
    package static func element(atScreenPoint probe: CGPoint, in list: [[String: Any]]) -> (AXUIElement, NSRunningApplication, CGRect)? {
        for info in list {
            guard let (pid, bounds) = hitCandidate(info, at: probe, excluding: getpid()),
                  let app = NSRunningApplication(processIdentifier: pid) else { continue }
            // The topmost window here belongs to this app; find its accessibility twin by frame.
            let windows = attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
            // Reading a frame means two cross-process calls. Read each candidate at most once.
            var closest: AXUIElement?
            var best: CGFloat = 8
            for window in windows {
                let delta = distance(frameOf(window), bounds)
                if delta < best {
                    closest = window
                    best = delta
                    if delta == 0 { break }
                }
            }
            guard let match = closest else { return nil }
            guard attribute(match, kAXRoleAttribute) as? String == kAXWindowRole,
                  isHitTestSubrole(attribute(match, kAXSubroleAttribute) as? String) else { continue }
            return (match, app, bounds)
        }
        return nil
    }

    static func hitCandidate(_ info: [String: Any], at point: CGPoint, excluding ownPID: pid_t) -> (pid_t, CGRect)? {
        guard info[kCGWindowLayer as String] as? Int == 0,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
              let dict = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: dict), bounds.contains(point) else { return nil }
        return (pid, bounds)
    }

    static func isHitTestSubrole(_ subrole: String?) -> Bool {
        // Floating palettes can be attached explicitly, but a drag targets the window beneath them.
        isAttachableSubrole(subrole) && subrole != kAXFloatingWindowSubrole && subrole != kAXSystemFloatingWindowSubrole
    }

    /// Standard windows on the current screens. Like hit testing, pair AX windows with the
    /// window server by owner and frame; AX supplies titles without Screen Recording permission.
    /// `busy` names apps with windows on screen that could not answer for them, so a listing
    /// can say why they are missing instead of leaving them out without a word.
    package static func attachableElements(hiddenAppName: String? = nil) -> (windows: [(AXUIElement, NSRunningApplication)], busy: [String]) {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        // Hidden documents are discoverable only for an explicit app/window attach.
        // Listing and pointer hit testing retain their on-screen behavior.
        let all = hiddenAppName == nil ? list : CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var result: [(AXUIElement, NSRunningApplication)] = []
        var busy: [String] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy != .prohibited &&
            app.processIdentifier != getpid() {
            // LibreOffice can report processIdentifier == -1 even after launch. Resolve
            // only a unique window-server owner whose live executable matches the app.
            let pid: pid_t
            if app.processIdentifier > 0 { pid = app.processIdentifier }
            else {
                guard let executable = app.executableURL?.standardizedFileURL.path else { continue }
                let owners = Set(all.compactMap { $0[kCGWindowOwnerPID as String] as? pid_t })
                let matches = owners.filter { candidate in
                    guard candidate > 0, candidate != getpid() else { return false }
                    var path = [CChar](repeating: 0, count: 4096)
                    return proc_pidpath(candidate, &path, UInt32(path.count)) > 0 &&
                        URL(fileURLWithPath: String(cString: path)).standardizedFileURL.path == executable
                }
                guard matches.count == 1, let match = matches.first else { continue }
                pid = match
            }
            let includeHidden = app.isHidden && hiddenAppName.map { (app.localizedName ?? "").localizedCaseInsensitiveContains($0) } == true
            guard !app.isHidden || includeHidden else { continue }
            // A UI-element app counts only for a popover window: the Emoji & Symbols palette (Edit >
            // Emoji & Symbols) belongs to CharacterPalette and types into the app that opened it.
            // Its other windows (Notification Center, permission prompts) stay out.
            let regular = app.activationPolicy == .regular
            let bounds = (includeHidden ? all : list).compactMap { info -> CGRect? in
                guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                      (info[kCGWindowLayer as String] as? Int ?? -1) >= 0,
                      let dict = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
                return CGRect(dictionaryRepresentation: dict)
            }
            guard !bounds.isEmpty else { continue }
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                                                      kAXWindowsAttribute as CFString, &value)
            if regular, unresponsive(error, running: !app.isTerminated) { busy.append(app.localizedName ?? "App") }
            let windows = error == .success ? value as? [AXUIElement] ?? [] : []
            for window in windows {
                guard attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
                      Self.isAttachableSubrole(attribute(window, kAXSubroleAttribute) as? String),
                      attribute(window, kAXMinimizedAttribute) as? Bool != true else { continue }
                if !regular, !(attribute(window, kAXChildrenAttribute) as? [AXUIElement] ?? []).contains(where: {
                    attribute($0, kAXRoleAttribute) as? String == kAXPopoverRole }) { continue }
                let frame = frameOf(window)
                guard frame.width > 0, frame.height > 0,
                      bounds.contains(where: { distance(frame, $0) < 8 }) else { continue }
                result.append((window, app))
            }
        }
        return (result, busy)
    }

    package static func busyNote(_ apps: [String]) -> String {
        guard !apps.isEmpty else { return "" }
        let names = apps.map(HandState.quote).joined(separator: ", ")
        let verb = apps.count == 1 ? "has windows on screen but is" : "have windows on screen but are"
        return "\(names) \(verb) not responding to accessibility, so \(apps.count == 1 ? "its windows are" : "their windows are") not listed. Wait and run `glue windows` again."
    }

    package static func isAttachableSubrole(_ role: String?) -> Bool {
        // Numbers formula editors use AXUnknown; they still must match a visible server window.
        // Audio MIDI Setup's device properties panel is an AXSystemFloatingWindow. Finder's Quick Look
        // panel names its subrole "Quick Look" and holds the previewed text and an Open with button; glue
        // reported it as a new window that `glue windows` then did not list.
        [kAXStandardWindowSubrole, kAXDialogSubrole, kAXSystemDialogSubrole, kAXFloatingWindowSubrole,
         kAXSystemFloatingWindowSubrole, "AXUnknown", "Quick Look"].contains(role ?? "")
    }

    private static func frameOf(_ element: AXUIElement) -> CGRect {
        var origin = CGPoint.zero, size = CGSize.zero
        if let p = attribute(element, kAXPositionAttribute) { AXValueGetValue(p as! AXValue, .cgPoint, &origin) }
        if let s = attribute(element, kAXSizeAttribute) { AXValueGetValue(s as! AXValue, .cgSize, &size) }
        return CGRect(origin: origin, size: size)
    }

    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height)
    }

    package func isSame(as element: AXUIElement) -> Bool {
        CFEqual(self.element, element)
    }

    package init(element: AXUIElement, app: NSRunningApplication) {
        self.element = element
        documentAtAttachment = Self.attribute(element, kAXDocumentAttribute) as? String
        var ownerPID: pid_t = -1
        AXUIElementGetPid(element, &ownerPID)
        self.pid = app.processIdentifier > 0 ? app.processIdentifier : ownerPID
        self.appName = app.localizedName ?? "App"
        self.icon = app.icon ?? NSWorkspace.shared.icon(for: .application)
        self.title = (Self.attribute(element, kAXTitleAttribute) as? String) ?? ""
        observe()
    }

    deinit {
        if let terminationToken { NSWorkspace.shared.notificationCenter.removeObserver(terminationToken) }
        guard let observer else { return }
        // Removing each remote registration can block on an app whose window just closed.
        // Stop local delivery before releasing the observer; AX releases its registrations with it.
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    /// Window frame in AppKit coordinates (bottom-left origin), or nil once the window is gone.
    package var frame: NSRect? {
        guard let r = screenFrame else { return nil }
        // Accessibility measures from the top-left of the primary screen.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// Why the last frame read failed. A busy or hung app answers kAXErrorCannotComplete for a
    /// window that is still open; a closed window answers kAXErrorInvalidUIElement.
    private(set) var frameError: AXError = .success

    /// Frame as accessibility reports it: top-left origin, the same space ScreenCaptureKit uses.
    package var screenFrame: CGRect? {
        var posValue: CFTypeRef?, sizeValue: CFTypeRef?
        frameError = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue)
        if frameError == .success { frameError = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) }
        guard frameError == .success, let posValue, let sizeValue else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(posValue as! AXValue, .cgPoint, &origin)
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    /// The last frame read failed because the app did not answer, not because the window closed.
    package var isUnresponsive: Bool {
        Self.unresponsive(frameError, running: NSRunningApplication(processIdentifier: pid)?.isTerminated == false)
    }

    package static func unresponsive(_ error: AXError, running: Bool) -> Bool { error == .cannotComplete && running }

    package var currentTitle: String {
        (Self.attribute(element, kAXTitleAttribute) as? String) ?? title
    }

    /// The window server's number and bounds for this window, matched by owner and frame. Windows
    /// hidden with their app, minimized, or on another Space are not "on screen" but keep a number,
    /// so the full list is consulted when the visible one has no match.
    package var windowRecord: (number: Int, bounds: CGRect)? {
        guard let frame = screenFrame else { return nil }
        for options in [[.optionOnScreenOnly, .excludeDesktopElements], [.optionAll, .excludeDesktopElements]] as [CGWindowListOption] {
            let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
            for info in list {
                guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                      (info[kCGWindowLayer as String] as? Int ?? -1) >= 0,
                      let dict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: dict),
                      Self.distance(bounds, frame) < 8,
                      let number = info[kCGWindowNumber as String] as? Int else { continue }
                return (number, bounds)
            }
        }
        return nil
    }

    package var windowNumber: Int? { windowRecord?.number }

    /// The window's own number from the window server, for app commands that name a window by id. The frame match in
    /// `windowRecord` picks the wrong one when two documents sit at the same place: Numbers opens a copy exactly over
    /// the original, and glue doc and the table commands then wrote to the other document.
    package var exactWindowNumber: Int? { BackgroundKeyRelay.exactNumber(element).map(Int.init) ?? windowNumber }

    /// The window has been destroyed. Chrome does not always send AXUIElementDestroyed when one of
    /// its windows closes, so this is asked directly instead of waiting for the notice.
    package var isGone: Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .invalidUIElement
    }

    /// Whether this process still shows a window with that number. The window server alone is not
    /// enough: Chrome keeps closed windows' numbers alive off screen, so the app's own accessibility
    /// list has to have a window at the same place too.
    package static func windowExists(pid: pid_t, number: Int) -> Bool {
        windowExists(pid: pid, number: number, element: nil)
    }

    package static func windowExists(pid: pid_t, number: Int, element: AXUIElement?) -> Bool {
        var list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(number)) as? [[String: Any]] ?? []
        // macOS can omit a hidden app's window from optionIncludingWindow while
        // retaining its exact number in optionAll. Keep the owner/frame checks,
        // and require the same live AX window before consulting that full list.
        if !list.contains(where: { $0[kCGWindowNumber as String] as? Int == number }),
           let element, NSRunningApplication(processIdentifier: pid)?.isHidden == true,
           let windows = attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement],
           windows.contains(where: { CFEqual($0, element) }) {
            list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
        }
        guard let info = list.first(where: { $0[kCGWindowNumber as String] as? Int == number }),
              info[kCGWindowOwnerPID as String] as? pid_t == pid,
              let dict = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: dict) else { return false }
        if let element {
            var owner: pid_t = 0
            return AXUIElementGetPid(element, &owner) == .success && owner == pid &&
                attribute(element, kAXRoleAttribute) as? String == kAXWindowRole &&
                BackgroundKeyRelay.exactNumber(element) == UInt32(exactly: number) &&
                distance(frameOf(element), bounds) < 8
        }
        let windows = attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.contains { distance(frameOf($0), bounds) < 8 }
    }

    /// The window a pointer event at this point belongs to. A sheet is an AXSheet child of the window
    /// in accessibility but its own window to the window server; an event scoped to the parent goes to
    /// the parent, which the sheet blocks (Xcode Edit Scheme).
    /// A popover (Keynote Add Slide) is the same: nested under a button in accessibility, its own window
    /// to the window server, and a click scoped to the parent closes it without choosing anything.
    package func pointerWindowRecord(at point: CGPoint) -> (number: Int, bounds: CGRect)? {
        // Sheets and open menus are windows of their own; a point in one goes to that window.
        var sheets = Capture.overhangFrames(element)
        if let popover = popoverFrame(at: point) { sheets.append(popover) }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let owned: [(number: Int, bounds: CGRect)] = list.compactMap { info in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict),
                  let number = info[kCGWindowNumber as String] as? Int else { return nil }
            return (number, bounds)
        }
        if !sheets.isEmpty, let sheet = Self.sheetWindow(at: point, sheets: sheets, windows: owned) { return sheet }
        return companionWindow(at: point, owned: owned) ?? windowRecord
    }

    /// Safari's address-bar suggestions are a window of their own in front of the browser window, yet
    /// accessibility lists them inside it. A click sent to the browser window there only closed the list;
    /// sent to the suggestion window it opened the suggestion. So when one of the app's own
    /// windows lies in front at the point and the app's hit test there answers with an element of the
    /// attached window, that front window takes the event. Safari's hit test ignores window order (it
    /// answered with the attached window's link under another Safari window), so another standard window
    /// of the app in front is passed over by its role, and a click still reaches a covered attached window.
    private func companionWindow(at point: CGPoint, owned: [(number: Int, bounds: CGRect)]) -> (number: Int, bounds: CGRect)? {
        guard let record = windowRecord, let index = owned.firstIndex(where: { $0.number == record.number }),
              let front = owned[..<index].first(where: { $0.bounds.contains(point) }) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        let standard = ((Self.attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []).contains { window in
            guard Self.attribute(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                  let frame = HandState.frame(window) else { return false }
            return abs(frame.minX - front.bounds.minX) + abs(frame.minY - front.bounds.minY)
                + abs(frame.width - front.bounds.width) + abs(frame.height - front.bounds.height) < 8
        }
        guard !standard else { return nil }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let hit,
              HandState.contains(hit, in: self) else { return nil }
        return front
    }

    /// The frame of the popover in this window that holds the point, found from the element there.
    private func popoverFrame(at point: CGPoint) -> CGRect? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return nil }
        var chain: [(role: String?, frame: CGRect?, isTarget: Bool)] = []
        var current = hit
        while let node = current, chain.count < 16 {
            let role = Self.attribute(node, kAXRoleAttribute) as? String
            chain.append((role, role == "AXPopover" ? HandState.frame(node) : nil, CFEqual(node, element)))
            if role == kAXWindowRole { break }
            current = HandState.element(Self.attribute(node, kAXParentAttribute))
        }
        return Self.popoverFrame(in: chain)
    }

    /// The innermost popover on a hit chain (element first, up to its window), if the window is ours.
    package static func popoverFrame(in chain: [(role: String?, frame: CGRect?, isTarget: Bool)]) -> CGRect? {
        guard chain.last?.isTarget == true else { return nil }
        return chain.first { $0.role == "AXPopover" }?.frame
    }

    /// Open and save panels are drawn by a separate system process (openAndSavePanelService). It
    /// takes the real pointer but drops mouse and wheel events posted to the app, as a window or as
    /// a sheet (TextEdit). AppKit tags them with these identifiers.
    package func isFilePanel(at point: CGPoint) -> Bool {
        let sheets = ((Self.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []).compactMap { child -> (identifier: String?, frame: CGRect)? in
            guard Self.attribute(child, kAXRoleAttribute) as? String == "AXSheet", let frame = HandState.frame(child) else { return nil }
            return (Self.attribute(child, kAXIdentifierAttribute) as? String, frame)
        }
        return Self.filePanel(at: point, window: Self.attribute(element, kAXIdentifierAttribute) as? String, sheets: sheets)
    }

    package static let filePanelIdentifiers: Set<String> = ["open-panel", "save-panel"]

    package static func filePanel(at point: CGPoint, window: String?, sheets: [(identifier: String?, frame: CGRect)]) -> Bool {
        if let window, filePanelIdentifiers.contains(window) { return true }
        return sheets.contains { $0.frame.contains(point) && filePanelIdentifiers.contains($0.identifier ?? "") }
    }

    /// The window-server window matching the sheet frame that holds the point, if any.
    package static func sheetWindow(at point: CGPoint, sheets: [CGRect], windows: [(number: Int, bounds: CGRect)]) -> (number: Int, bounds: CGRect)? {
        for sheet in sheets where sheet.contains(point) {
            if let match = windows.first(where: { distance($0.bounds, sheet) < 8 }) { return match }
        }
        return nil
    }

    package var isFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    /// The focused document, not merely a window belonging to the active app.
    package var isFrontmostWindow: Bool {
        guard isFrontmost,
              let focused = Self.attribute(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        return CFEqual(focused, element)
    }

    /// Other windows on screen hide all of this one. Chrome stops drawing a page whose window is fully
    /// covered (visibilityState "hidden", no animation frames), so a click reaches the page but a page
    /// that acts on the next frame never does, even though every click route
    /// replies ok. glue's own panels don't count.
    package var isCovered: Bool {
        guard let record = windowRecord else { return false }
        let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements],
                                               CGWindowID(record.number)) as? [[String: Any]] ?? []
        // The Dock and Notification Center lay clear screen-sized windows on top (layers 20 and 21).
        let own = ProcessInfo.processInfo.processIdentifier, dock = Int(CGWindowLevelForKey(.dockWindow))
        let covers: [CGRect] = above.compactMap { info in
            guard info[kCGWindowOwnerPID as String] as? pid_t != own,
                  (0..<dock).contains(info[kCGWindowLayer as String] as? Int ?? -1),
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict) else { return nil }
            return bounds
        }
        return Self.fullyCovered(record.bounds, by: covers)
    }

    /// Every point of a grid over the rect (about 8 pt apart, edges included) lies in some cover.
    package static func fullyCovered(_ rect: CGRect, by covers: [CGRect]) -> Bool {
        guard rect.width > 0, rect.height > 0, !covers.isEmpty else { return false }
        let columns = max(1, Int((rect.width / 8).rounded(.up))), rows = max(1, Int((rect.height / 8).rounded(.up)))
        for row in 0...rows {
            for column in 0...columns {
                let point = CGPoint(x: min(rect.minX + CGFloat(column) * rect.width / CGFloat(columns), rect.maxX - 0.5),
                                    y: min(rect.minY + CGFloat(row) * rect.height / CGFloat(rows), rect.maxY - 0.5))
                if !covers.contains(where: { $0.contains(point) }) { return false }
            }
        }
        return true
    }

    /// Keys typed now reach this app. A UI-element app's panel takes keys while another app stays in
    /// front: the Emoji & Symbols search field gets typing as TextEdit stays frontmost, and only
    /// accessibility says the palette is frontmost.
    package var receivesKeys: Bool {
        if isFrontmost { return true }
        guard NSRunningApplication(processIdentifier: pid)?.activationPolicy != .regular else { return false }
        return Self.attribute(AXUIElementCreateApplication(pid), kAXFrontmostAttribute) as? Bool == true
    }

    /// Hidden with ⌘H. AppKit's isHidden misses a hide done through accessibility, so ask both.
    package var isAppHidden: Bool {
        if NSRunningApplication(processIdentifier: pid)?.isHidden == true { return true }
        return (Self.attribute(AXUIElementCreateApplication(pid), "AXHidden") as? Bool) == true
    }

    package var isMinimized: Bool {
        (Self.attribute(element, kAXMinimizedAttribute) as? Bool) ?? false
    }

    private func observe() {
        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, name, refcon in
            guard let refcon else { return }
            let target = Unmanaged<TargetWindow>.fromOpaque(refcon).takeUnretainedValue()
            switch name as String {
            case kAXFocusedWindowChangedNotification: target.onEvent(.focusChanged)
            case kAXWindowMiniaturizedNotification: target.onEvent(.hidden)
            case kAXWindowDeminiaturizedNotification: target.onEvent(.shown)
            case kAXUIElementDestroyedNotification: target.onEvent(.closed)
            default: target.onEvent(.moved)
            }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        for name in Self.watched {
            AXObserverAddNotification(created, element, name as CFString, me)
        }
        AXObserverAddNotification(created, AXUIElementCreateApplication(pid), kAXFocusedWindowChangedNotification as CFString, me)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
        observer = created
        // A process that dies sends no AXUIElementDestroyed; the workspace notice stands in.
        terminationToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier == self.pid else { return }
            self.onEvent(.closed)
        }
    }

    package static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        // Use the same stable Swing tab children for auxiliary tree walks.
        var pid: pid_t = 0
        if name == kAXChildrenAttribute,
           attribute(element, kAXRoleAttribute) as? String == kAXTabGroupRole,
           AXUIElementGetPid(element, &pid) == .success,
           AppTraits.uses(.java, pid: pid),
           let contents = attribute(element, "AXContents") as? [AXUIElement],
           let visible = attribute(element, kAXVisibleChildrenAttribute) as? [AXUIElement] {
            var seen = Set<HandRegistry.Key>()
            return (contents + visible).filter { seen.insert(HandRegistry.Key(element: $0)).inserted } as CFArray
        }
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}
