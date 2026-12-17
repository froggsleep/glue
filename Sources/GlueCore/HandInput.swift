import AppKit

/// Counts what glue sends to other apps, so a reply can say whether anything left glue before it failed.
/// Every accessibility write and action, posted event and Apple Events script goes through here.
/// Focus writes, key-window handoffs and app activation are not counted: they move where input would go,
/// not what the window holds, and repeating them lands in the same place. Also outside it: WebAccess turning
/// on a browser's accessibility tree, and PopupKeyRouter passing the person's own keys back to them.
/// A request owns its counter, even when two panels are awaiting results
/// concurrently. Forward it explicitly to work queues and detached scripts.
package enum HandInput {
    package final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var path: [String] = []
        private var lastError: Int?
        var axError: Int? { lock.withLock { lastError } }
        func result(_ status: AXError) -> AXError {
            if status != .success { lock.withLock { lastError = Int(status.rawValue) } }
            return status
        }
        var routes: [String]? { lock.withLock { path.isEmpty ? nil : path } }
        func resetRoutes() {
            lock.withLock {
                path.removeAll(keepingCapacity: true)
                lastError = nil
            }
        }
        func route(_ route: HandDiagnostics.Route) {
            lock.withLock {
                if path.last != route.rawValue, path.count < 16 { path.append(route.rawValue) }
            }
        }
        var sent: Int { lock.withLock { value } }
        func mark() { lock.withLock { value += 1 } }
    }
    @TaskLocal package static var counter = Counter()

    package static var sent: Int { counter.sent }

    package static func mark(_ owner: Counter = counter) {
        HandTiming.mark("input_sent")
        owner.mark()
    }

    /// Marked before the call: an app can act and still return an error (TextEdit Replace All).
    @discardableResult
    package static func perform(_ element: AXUIElement, _ action: CFString) -> AXError {
        switch action as String {
        case "AXPress": counter.route(.axPress)
        case "AXRaise": counter.route(.axRaise)
        default: counter.route(.axAction)
        }
        mark()
        defer { HandTiming.mark("input_returned") }
        return counter.result(AXUIElementPerformAction(element, action))
    }

    /// Moving focus changes no content and repeating it lands in the same place, so it does not count.
    @discardableResult
    package static func set(_ element: AXUIElement, _ attribute: CFString, _ value: CFTypeRef) -> AXError {
        switch attribute as String {
        case "AXFocused", "AXFrontmost": counter.route(.axFocus)
        case "AXValue": counter.route(.axValue)
        case "AXSelectedText": counter.route(.axText)
        case "AXSelected", "AXSelectedRows", "AXSelectedChildren", "AXSelectedCells",
             "AXSelectedTextRange", "AXSelectedTextRanges": counter.route(.axSelection)
        default: counter.route(.axWrite)
        }
        if !CFEqual(attribute, kAXFocusedAttribute as CFString) { mark() }
        defer { HandTiming.mark("input_returned") }
        return counter.result(AXUIElementSetAttributeValue(element, attribute, value))
    }
}

extension CGEvent {
    private var route: HandDiagnostics.Route {
        switch type {
        case .keyUp, .keyDown, .flagsChanged: return .keyEvent
        case .scrollWheel: return .scroll
        case .mouseMoved: return .pointerMove
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: return .pointerDrag
        default: return .pointerClick
        }
    }

    package func send(toPid pid: pid_t) {
        HandInput.counter.route(route)
        HandInput.mark()
        postToPid(pid)
    }

    package func send(tap: CGEventTapLocation) {
        HandInput.counter.route(route)
        HandInput.mark()
        post(tap: tap)
    }
}
