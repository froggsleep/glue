import AppKit
import ApplicationServices

/// Chromium and Electron build the accessibility tree of their web content only once an assistive
/// client asks for it; until then a window lists its toolbar and nothing of the page.
/// Electron answers `AXManualAccessibility`. Chrome 151 refuses that attribute and returns
/// kAXErrorNotImplemented for `AXEnhancedUserInterface`, yet builds the tree about 2 s after the
/// latter is set, and only while the client that set it keeps running (measured with
/// fresh Chrome for Testing instances: a short-lived process that sets it and exits never sees a
/// web area; a long-lived one sees it after 2.0 s). glue is that long-lived client.
package enum WebAccess {
    private static let lock = NSLock()
    private static var asked: [pid_t: Date] = [:]
    private static var enhanced: Set<pid_t> = []
    private static var barren: [CFHashCode: Date] = [:]
    private static var browsing: Set<CFHashCode> = []
    /// Panels attached to each process; the setting is only asked for, and handed back, through these.
    private static var holders: [pid_t: Int] = [:]

    package static func hold(_ pid: pid_t) { lock.lock(); holders[pid, default: 0] += 1; lock.unlock() }

    /// One panel stopped watching this process; the last one hands the setting back.
    package static func letGo(_ pid: pid_t) {
        lock.lock()
        let left = max(0, (holders[pid] ?? 0) - 1)
        holders[pid] = left == 0 ? nil : left
        lock.unlock()
        if left == 0 { release(pid) }
    }

    /// Ask the process for its web tree whenever a window shows none, and wait briefly for it.
    /// Chrome also drops the tree again on its own while glue is attached (seen after a
    /// few minutes and several page loads); asking again brings it back in about 0.2 s.
    package static func prepare(_ pid: pid_t, window: AXUIElement, wait: TimeInterval) {
        lock.lock(); let held = holders[pid] != nil; lock.unlock()
        // Only for a process a panel is attached to, so nothing is left switched on behind glue's back.
        guard held else { return }
        // A browser engine builds its page tree only for a client that asks (Chromium and Electron;
        // Firefox too). Any app that handles web URLs is asked the same way.
        guard isWebEngine(pid) else { nudge(pid, window: window, wait: wait); return }
        // Chrome can omit an open-panel from AXChildren while exposing it as AXFocusedWindow.
        // Rebuilding web accessibility in that state churns the native panel on every read.
        // Accept only a sheet whose parent chain leads to this exact attached window.
        if let focused = HandState.element(TargetWindow.attribute(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute)),
           TargetWindow.attribute(focused, kAXRoleAttribute) as? String == kAXSheetRole,
           HandState.contains(focused, inWindow: window) { return }
        let key = CFHash(window)
        if hasWebArea(window) { lock.lock(); browsing.insert(key); lock.unlock(); return }
        lock.lock()
        // A window that has shown web content is a browser window and is always asked again; one that
        // never has (a bubble, a native dialog) is left alone for a minute after a wait that found nothing.
        let known = browsing.contains(key)
        if !known, let gaveUp = barren[key], Date().timeIntervalSince(gaveUp) < 60 { lock.unlock(); return }
        let last = asked[pid]
        let due = last.map { Date().timeIntervalSince($0) > (known ? 1 : 3) } ?? true
        if due { asked[pid] = Date() }
        lock.unlock()
        // A request that is not due is still on its way (attach asks without waiting, and Chrome 155 took
        // 2.6 s to answer it, measured), so the caller waits for it instead of reading an empty page.
        if due {
            let app = AXUIElementCreateApplication(pid)
            let manual = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            if manual != .success {
                // Setting it to true again when glue already did is a no-op for Chrome, so a repeat request
                // switches it off and on (repeats without the toggle left the page empty).
                if last != nil {
                    _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
                    Thread.sleep(forTimeInterval: 0.05)
                }
                _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                lock.lock(); enhanced.insert(pid); lock.unlock()
            }
            NSLog("hands: asked pid %d for web accessibility (manual %d)", pid, manual.rawValue)
        }
        guard wait > 0 else { return }
        let deadline = Date().addingTimeInterval(wait)
        while !hasWebArea(window), Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        let found = hasWebArea(window)
        lock.lock()
        if found { browsing.insert(key) } else if !known { barren[key] = Date() }
        lock.unlock()
    }

    /// Pages, Numbers and Keynote list only scroll bars inside the document's scroll area until an
    /// assistive client sets `AXEnhancedUserInterface`. Then they build the canvas tree (page and body
    /// text, table cells, slide text) and keep it after the setting goes back off: a freshly launched
    /// Keynote had it on for 0.3 s and still listed its slide text 2 s later (measured).
    /// So a native window whose scroll area holds nothing but scroll bars gets the setting switched on
    /// and straight back off, at most once a minute per window.
    private static func nudge(_ pid: pid_t, window: AXUIElement, wait: TimeInterval) {
        guard hasBareScrollArea(window) else { return }
        let key = CFHash(window)
        lock.lock()
        if let tried = barren[key], Date().timeIntervalSince(tried) < 60 { lock.unlock(); return }
        barren[key] = Date()
        lock.unlock()
        let app = AXUIElementCreateApplication(pid)
        // VoiceOver or another client may already have it on; that is theirs to switch off.
        if TargetWindow.attribute(app, "AXEnhancedUserInterface") as? Bool == true { return }
        _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        let deadline = Date().addingTimeInterval(max(wait, 0.3))
        repeat { Thread.sleep(forTimeInterval: 0.1) } while hasBareScrollArea(window) && Date() < deadline
        _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        NSLog("hands: asked pid %d for its document tree (%@)", pid, hasBareScrollArea(window) ? "still bare" : "built")
    }

    /// A scroll area whose only children are scroll bars draws its content without describing it.
    package static func onlyScrollBars(_ roles: [String]) -> Bool {
        !roles.isEmpty && roles.allSatisfy { $0 == kAXScrollBarRole as String }
    }

    package static func hasBareScrollArea(_ root: AXUIElement) -> Bool {
        var budget = 150
        func search(_ element: AXUIElement, depth: Int) -> Bool {
            guard depth < 6, budget > 0 else { return false }
            budget -= 1
            let children = (TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            if TargetWindow.attribute(element, kAXRoleAttribute) as? String == kAXScrollAreaRole as String {
                return onlyScrollBars(children.map { TargetWindow.attribute($0, kAXRoleAttribute) as? String ?? "" })
            }
            return children.contains { search($0, depth: depth + 1) }
        }
        return search(root, depth: 0)
    }

    /// Hand the setting back when glue no longer watches any window of this process.
    package static func release(_ pid: pid_t) {
        lock.lock()
        let wasEnhanced = enhanced.remove(pid) != nil
        asked[pid] = nil
        lock.unlock()
        if wasEnhanced {
            _ = AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }
    }

    /// What a browser window's page is doing. While Chromium loads the next page it drops the web area
    /// for 2–3 s, then shows it with AXLoaded false and AXElementBusy true until the load ends
    /// (measured on Chrome for Testing 151 during real-site tasks).
    package struct Page: Equatable {
        var present: Bool
        var loading: Bool
        var url: String?
        var title: String? = nil
        var ready: Bool { present && !loading }
    }

    package static func page(_ root: AXUIElement) -> Page {
        var budget = 400
        func search(_ element: AXUIElement, depth: Int) -> AXUIElement? {
            guard depth < 14, budget > 0 else { return nil }
            budget -= 1
            if TargetWindow.attribute(element, kAXRoleAttribute) as? String == "AXWebArea" { return element }
            for child in (TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                if let found = search(child, depth: depth + 1) { return found }
            }
            return nil
        }
        guard let web = search(root, depth: 0) else { return Page(present: false, loading: true, url: nil) }
        let loaded = TargetWindow.attribute(web, "AXLoaded") as? Bool ?? true
        let busy = TargetWindow.attribute(web, "AXElementBusy") as? Bool ?? false
        let url = (TargetWindow.attribute(web, "AXURL") as? URL)?.absoluteString
        return Page(present: true, loading: !loaded || busy, url: url, title: TargetWindow.attribute(web, kAXTitleAttribute) as? String)
    }

    package static func hasWebArea(_ root: AXUIElement) -> Bool {
        var budget = 400
        func search(_ element: AXUIElement, depth: Int) -> Bool {
            guard depth < 14, budget > 0 else { return false }
            budget -= 1
            if TargetWindow.attribute(element, kAXRoleAttribute) as? String == "AXWebArea" { return true }
            for child in (TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                if search(child, depth: depth + 1) { return true }
            }
            return false
        }
        return search(root, depth: 0)
    }

    private static var family: [pid_t: Bool] = [:]

    /// Every Chromium-based browser and Electron app ships a "Helper (Renderer)" app inside its frameworks.
    /// Chrome and Safari stop drawing a page whose window is fully covered (visibilityState "hidden", no
    /// animation frames): a click lands and a page that acts on the next frame waits.
    package static func pausesCoveredPage(_ pid: pid_t) -> Bool { isWebEngine(pid) }

    /// A Chromium-family app (browsers and Electron apps) or any app that declares itself a web browser.
    package static func isWebEngine(_ pid: pid_t) -> Bool { isChromiumFamily(pid) || AppTraits.handlesWebURLs(pid) }

    package static func isChromiumFamily(_ pid: pid_t) -> Bool {
        lock.lock()
        if let known = family[pid] { lock.unlock(); return known }
        lock.unlock()
        var found = false
        if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL {
            let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
            if let walker = FileManager.default.enumerator(at: frameworks, includingPropertiesForKeys: nil,
                                                           options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                for case let url as URL in walker {
                    if url.lastPathComponent.hasSuffix("Helper (Renderer).app") { found = true; break }
                    if walker.level > 4 { walker.skipDescendants() }
                }
            }
        }
        lock.lock(); family[pid] = found; lock.unlock()
        return found
    }
}
