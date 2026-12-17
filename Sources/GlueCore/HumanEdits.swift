import AppKit

/// The person's own keyboard and mouse input, seen through a listen-only event tap.
/// Needs Input Monitoring; without it `permitted` is false and nothing is collected.
public enum GlueInputMonitoring {
    public static var permitted: Bool { CGPreflightListenEventAccess() }

    /// Shows the system prompt (first time) and lists the host in Privacy > Input Monitoring.
    @discardableResult public static func request() -> Bool {
        let granted = CGRequestListenEventAccess()
        if granted { HumanInput.start() }
        return granted
    }
}

/// Last time the person pressed a key, clicked or scrolled, per target process.
package enum HumanInput {
    private static var tap: CFMachPort?
    private static var lastInput: [pid_t: Date] = [:]

    package static func start() {
        guard tap == nil, CGPreflightListenEventAccess() else { return }
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                           eventsOfInterest: mask, callback: { _, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = HumanInput.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            let target = pid_t(event.getIntegerValueField(.eventTargetUnixProcessID))
            let pid = target > 0 ? target : NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            HumanInput.note(pid: pid)
            return Unmanaged.passUnretained(event)
        }, userInfo: nil) else { return }
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    package static func note(pid: pid_t, at date: Date = Date()) { lastInput[pid] = date }
    package static func last(pid: pid_t) -> Date? { lastInput[pid] }
    /// nil when the tap is not running, so "no input" and "cannot tell" stay apart.
    package static var watching: Bool { tap != nil }
}

/// Changes in an attached window that glue did not make, written to the action log as
/// `command: "human"` so the person's corrections sit next to the agent requests they follow.
/// Lives on the main thread with the engine's AX observer, like the rest of the engine state.
package final class HumanEdits {
    package enum Evidence: String { case input, unknown }

    /// The agent request a change follows.
    package struct AgentMark {
        package var host: String?
        package var wireID: String?
        package var requestID: String
        package var ended: Date
        package init(host: String?, wireID: String?, requestID: String, ended: Date) {
            self.host = host; self.wireID = wireID; self.requestID = requestID; self.ended = ended
        }
    }

    /// Only these say something the person did; layout, focus and creation are mostly noise.
    package static let kinds: [String: String] = [
        kAXValueChangedNotification: "value", kAXTitleChangedNotification: "title",
        kAXSelectedChildrenChangedNotification: "selection",
    ]
    /// Changes inside this many seconds after a request are its own aftermath, unless input proves otherwise.
    package static let grace: TimeInterval = 1.5
    /// A change counts as the person's when their input reached the app this recently.
    package static let inputWindow: TimeInterval = 3
    /// Repeated changes to one element within this quiet period become one record (typing a word).
    package static let quiet: TimeInterval = 1.5

    /// Who made a change, or nil when it is not worth a record.
    package static func evidence(changedAt: Date, acting: Bool, agentEnded: Date?, inputAt: Date?,
                                 watching: Bool) -> Evidence? {
        if acting { return nil }
        if watching {
            guard let inputAt, changedAt.timeIntervalSince(inputAt) <= inputWindow,
                  changedAt.timeIntervalSince(inputAt) >= -0.5 else { return nil }
            if let agentEnded, inputAt < agentEnded { return nil }
            return .input
        }
        if let agentEnded, changedAt.timeIntervalSince(agentEnded) < grace { return nil }
        return .unknown
    }

    private struct Pending {
        let element: AXUIElement
        let kind: String
        let first: Date
        var last: Date
        var count: Int
        let evidence: Evidence
    }

    package var lastAgent: AgentMark?
    private let pid: pid_t
    private let panelID: String
    private var pending: [Pending] = []
    private var flushTimer: Timer?

    package init(pid: pid_t, panelID: String) {
        self.pid = pid
        self.panelID = panelID
        HumanInput.start()
    }

    deinit { flushTimer?.invalidate() }

    package func change(_ element: AXUIElement, _ notification: String, acting: Bool, at date: Date = Date()) {
        guard let kind = Self.kinds[notification], lastAgent != nil,
              let evidence = Self.evidence(changedAt: date, acting: acting, agentEnded: lastAgent?.ended,
                                           inputAt: HumanInput.last(pid: pid), watching: HumanInput.watching) else { return }
        if let index = pending.firstIndex(where: { $0.kind == kind && CFEqual($0.element, element) }) {
            pending[index].last = date
            pending[index].count += 1
        } else {
            pending.append(Pending(element: element, kind: kind, first: date, last: date, count: 1, evidence: evidence))
        }
        flushTimer?.invalidate()
        flushTimer = Timer.scheduledTimer(withTimeInterval: Self.quiet, repeats: false) { [weak self] _ in
            self?.flush()
        }
    }

    /// An agent request is starting: what is waiting belongs before it.
    package func flush() {
        flushTimer?.invalidate()
        flushTimer = nil
        let done = pending
        pending = []
        guard let mark = lastAgent else { return }
        for change in done {
            let info = Self.describe(change.element)
            Self.write(kind: change.kind, role: info.role, label: info.label, length: info.length,
                       count: change.count, evidence: change.evidence, mark: mark, panelID: panelID,
                       first: change.first, last: change.last)
        }
    }

    package static func describe(_ element: AXUIElement) -> (role: String, label: String?, length: Int?) {
        AXUIElementSetMessagingTimeout(element, 0.1)
        func string(_ name: String) -> String? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value as? String
        }
        let role = string(kAXRoleAttribute) ?? "unknown"
        let secure = string(kAXSubroleAttribute) == kAXSecureTextFieldSubrole
        let label = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
            .lazy.compactMap { string($0) }.first { !$0.isEmpty }.map { String($0.prefix(80)) }
        // Never the text itself: only how long it is now, and not even that for a password field.
        let length = secure ? nil : string(kAXValueAttribute)?.count
        return (role, label, length)
    }

    package static func write(kind: String, role: String, label: String?, length: Int?, count: Int,
                              evidence: Evidence, mark: AgentMark, panelID: String, first: Date, last: Date) {
        let request = HandRequest(panel: panelID, command: "human", args: [kind, role] + (label.map { [$0] } ?? []),
                                  actor: "person")
        var text = "\(kind) changed · \(role)" + (label.map { " \"\($0)\"" } ?? "")
        if let length { text += " · \(length) chars" }
        if count > 1 { text += " · \(count) changes" }
        let reply = HandReply(text: text)
        HandLog.append {
            var record = HandLogRecord(request: request, reply: reply, started: first, ended: last)
            record.host = mark.host
            record.machine = HandLog.machine
            record.evidence = evidence.rawValue
            record.afterRequestID = mark.requestID
            record.afterWireID = mark.wireID
            record.afterMS = max(0, first.timeIntervalSince(mark.ended) * 1000)
            return record
        }
    }
}
