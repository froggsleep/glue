import Foundation
import ApplicationServices

/// Owned by one attachment; all access is on the main run loop. AX collection runs on HandWalk.
package final class WindowStateStore {
    package enum Scope { case properties, subtree }
    package enum Plan { case reuse, full, partial([(AXUIElement, Scope)]) }
    package struct Metrics: Codable {
        var fullReads = 0
        var partialReads = 0
        var reusedReads = 0
        var reusedElements = 0
    }
    package var current: WindowState?
    private(set) var raw: HandState?
    package var comparisonBaseline: HandState?
    private(set) var metrics = Metrics()
    private(set) var epoch = 0
    private var fullRequired = true
    private var dirty: [HandRegistry.Key: Scope] = [:]
    private var dirtyEpochs: [HandRegistry.Key: Int] = [:]
    private var fullInvalidatedAt = 0
    private var lastFull = Date.distantPast
    private var lastRead = Date.distantPast
    private var readers: [String: WindowState] = [:]
    private struct HistoryKey: Hashable { let reader: String; let token: String }
    private var history: [HistoryKey: WindowState] = [:]
    private var historyOrder: [HistoryKey] = []
    private var identities: [Int: HandRegistry.Key] = [:]
    // A bounded silence window, not a guarantee that notifications are complete.
    package static let reuseSeconds: TimeInterval = 2
    package static let fullReadSeconds: TimeInterval = 10

    package func collected(_ element: AXUIElement) -> Bool {
        raw?.sourceNodes.contains(where: { CFEqual($0.element, element) }) == true
    }

    package func invalidate(_ element: AXUIElement? = nil, scope: Scope = .subtree, destroyed: Bool = false) {
        epoch += 1
        guard let element, let raw, raw.sourceNodes.contains(where: { CFEqual($0.element, element) }) else {
            fullRequired = true
            fullInvalidatedAt = epoch
            current?.invalidate()
            return
        }
        let key = HandRegistry.Key(element: element)
        if dirty[key] == nil || scope == .subtree { dirty[key] = scope }
        dirtyEpochs[key] = epoch
        current?.revision += 1
        current?.publishedAt = Date()
        current?.picture?.needsRefresh = true
        current?.documentText?.status = .needsRefresh
        let affected = raw.affectedNumbers(element, subtree: scope == .subtree)
        if var snapshot = current {
            for i in snapshot.elements.indices where affected.contains(snapshot.elements[i].id) {
                snapshot.elements[i].invalidate()
                if destroyed, identities[snapshot.elements[i].id] == key { snapshot.elements[i].presence = "destroyed" }
            }
            current = snapshot
        }
    }

    package func plan(now: Date = Date(), full: Bool, offscreen: Bool, force: Bool, notifications: Bool) -> Plan {
        guard let raw, current != nil, !fullRequired,
              raw.includesOffscreen == offscreen, !(full && raw.omitted > 0),
              now.timeIntervalSince(lastFull) < Self.fullReadSeconds else { return .full }
        if !notifications { return .full }
        if !dirty.isEmpty {
            // A partial tree cannot tell whether an unlisted child moved into this branch. A property
            // refresh still checks the element's own children, so skipped Chromium containers elsewhere
            // do not force every web value change into a whole-window read (Chrome).
            if raw.cutShort || raw.partial && dirty.values.contains(where: { $0 == .subtree }) { return .full }
            return .partial(dirty.map { ($0.key.element, $0.value) })
        }
        if force || !notifications || now.timeIntervalSince(lastRead) >= Self.reuseSeconds { return .full }
        return .reuse
    }

    package func reuse() -> HandState? {
        metrics.reusedReads += 1
        metrics.reusedElements += raw?.entries.count ?? 0
        return raw
    }

    package func publish(_ next: HandState, attachmentID: String, pid: Int32, app: String, title: String,
                 startedEpoch: Int, partial: Bool, now: Date = Date()) {
        let refreshedNumbers = Set(dirty.flatMap { key, scope in raw?.affectedNumbers(key.element, subtree: scope == .subtree) ?? [] })
        let old = current
        let oldElements = Dictionary((old?.elements ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var elements = next.entries.map { entry -> WindowState.Element in
            let identity = HandRegistry.Key(element: entry.element)
            let previous = identities[entry.number] == identity && oldElements[entry.number]?.presence != "destroyed" ? oldElements[entry.number] : nil
            identities[entry.number] = identity
            var properties = entry.properties
            if var actions = previous?.properties["actions"], !actions.evidence.isEmpty {
                actions.status = .needsRefresh
                properties["actions"] = actions
            }
            return .init(id: entry.number, parent: entry.parentNumber, properties: properties,
                         generation: previous?.generation ?? UUID().uuidString, line: entry.line(), presence: "present")
        }
        let present = Set(elements.map(\.id))
        // Absence from a bounded/visible read is not proof of deletion. Bound retained history.
        for var missing in (old?.elements ?? []).filter({ !present.contains($0.id) }).suffix(512) {
            missing.invalidate()
            if missing.presence != "destroyed" { missing.presence = "unobserved" }
            elements.append(missing)
        }
        var snapshot = WindowState(attachmentID: attachmentID, revision: (old?.revision ?? 0) + 1,
                                   publishedAt: now, pid: pid, app: app, title: .observed(title, at: now), elements: elements,
                                   coverage: .init(offscreenRequested: next.includesOffscreen, cutShort: next.cutShort,
                                                   omitted: next.omitted, above: next.above, below: next.below, partial: next.partial),
                                   picture: old?.picture, lastAction: old?.lastAction)
        snapshot.documentText = old?.documentText
        snapshot.documentText?.status = .needsRefresh
        snapshot.picture?.needsRefresh = true
        // Keep events received during collection, but do not make unrelated controls stale.
        // Unknown elements, window-wide events, and unscoped changes still invalidate everything.
        dirty = dirty.filter { (dirtyEpochs[$0.key] ?? 0) > startedEpoch }
        dirtyEpochs = dirtyEpochs.filter { $0.value > startedEpoch }
        fullRequired = fullInvalidatedAt > startedEpoch
        if fullRequired {
            snapshot.invalidate()
        } else {
            let affected = Set(dirty.flatMap { key, scope in
                next.affectedNumbers(key.element, subtree: scope == .subtree)
                    .union(raw?.affectedNumbers(key.element, subtree: scope == .subtree) ?? [])
            })
            for i in snapshot.elements.indices where affected.contains(snapshot.elements[i].id) {
                snapshot.elements[i].invalidate()
            }
        }
        if partial {
            metrics.partialReads += 1
            metrics.reusedElements += next.entries.filter { !refreshedNumbers.contains($0.number) }.count
        } else { metrics.fullReads += 1; lastFull = now }
        raw = next
        current = snapshot
        lastRead = now
        let ids = Set(elements.map(\.id))
        identities = identities.filter { ids.contains($0.key) }
    }

    package func recordText(_ text: String, source: String = "AX text query") -> String {
        current?.documentText = .observed(text, at: Date(), source: source)
        current?.revision += 1
        current?.publishedAt = Date()
        return current?.documentText?.evidence.first?.value ?? text
    }

    package func recordActions(_ names: [String], id: Int) -> String {
        if let i = current?.elements.firstIndex(where: { $0.id == id && $0.presence == "present" }) {
            current?.elements[i].properties["actions"] = .observed(names.joined(separator: "\n"), at: Date())
            current?.revision += 1
            current?.publishedAt = Date()
            return current?.elements[i].properties["actions"]?.evidence.first?.value ?? ""
        }
        return names.joined(separator: "\n")
    }

    package func delivered(to reader: String) -> WindowState? { readers[reader] }
    package func remembered(_ token: String, reader: String) -> WindowState? { history[HistoryKey(reader: reader, token: token)] }

    package func render(reader: String, full: Bool) -> String {
        guard let current else { return "Window state unavailable" }
        let text = current.render(since: full ? nil : readers[reader])
        remember(reader)
        return text
    }

    package func remember(_ reader: String, visibleIDs: Set<Int>? = nil) {
        guard var current else { return }
        if let visibleIDs { current.elements = current.elements.filter { visibleIDs.contains($0.id) } }
        if readers.count >= 32, readers[reader] == nil { readers.removeAll() }
        readers[reader] = current
        let key = HistoryKey(reader: reader, token: current.token)
        if history[key] == nil { historyOrder.append(key) }
        history[key] = current
        while historyOrder.count > 32 { history.removeValue(forKey: historyOrder.removeFirst()) }
    }

    /// Keyboard commands depend on the receiver and selection, not every label in the window.
    /// Include both observations so a newly focused/selected target cannot silently take input.
    /// A menu bar item acts on the same receiver, so `menu` follows the keyboard rule — a ticking
    /// status line elsewhere in the page no longer rejects Edit > Copy.
    package static func dependencies(for request: HandRequest, expected: WindowState, current: WindowState) -> [Int] {
        if browserChromeOnly(request.command) { return [] }
        let words: [String]
        switch request.command {
        case "click", "set", "press", "select", "hover", "scroll": words = Array(request.args.prefix(1))
        case "type": words = request.args.count == 2 ? Array(request.args.prefix(1)) : []
        case "drag": words = Array(request.args.prefix(2))
        default: words = []
        }
        let ids = words.compactMap(Int.init)
        if !ids.isEmpty && ids.count == words.count { return ids }
        let all = expected.elements.filter { $0.presence == "present" }.map(\.id)
        guard ["key", "type", "menu"].contains(request.command), words.isEmpty else { return all }
        var dependencies = Set<Int>()
        for state in [expected, current] {
            let elements = state.elements.filter { $0.presence == "present" }
            let byID = Dictionary(elements.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let receivers = elements.filter { element in
                ["focused", "selected", "rowSelected"].contains { key in
                    element.properties[key]?.evidence.contains { $0.value == "true" } == true
                }
            }
            guard !receivers.isEmpty else { return all }
            for receiver in receivers {
                var next: Int? = receiver.id
                var visited = Set<Int>()
                while let id = next, visited.insert(id).inserted {
                    dependencies.insert(id)
                    next = byID[id]?.parent
                }
            }
        }
        return dependencies.sorted()
    }

    /// `open` and `close-tab` find their controls in the browser's own toolbar and menus when they run, and
    /// nothing in the page or an earlier observation bears on them. Their own earlier work retitles the window,
    /// which renames element 0 and would refuse the next open. A page dialog or a browser bubble does the same.
    /// A native sheet still refuses them where they run.
    package static func browserChromeOnly(_ command: String) -> Bool { ["open", "close-tab"].contains(command) }

    /// `key cmd+t` opens a tab whose title replaces the window name; only that name may differ.
    package static func allowsWindowTitleChange(_ request: HandRequest) -> Bool {
        request.command == "key" && request.args.first?.lowercased() == "cmd+t"
    }

    /// A refreshed observation can authorize a numbered target or a known keyboard receiver.
    /// Coordinates and actions with no identifiable receiver cannot prove where input would land.
    package static func retryTargets(_ request: HandRequest, in state: WindowState) -> Set<Int> {
        switch request.command {
        case "click", "set", "press", "select", "hover", "scroll":
            return Set(request.args.prefix(1).compactMap(Int.init))
        case "drag":
            let ids = request.args.compactMap(Int.init)
            return ids.count == 2 ? Set(ids) : []
        case "type" where request.args.count == 2:
            return Set(request.args.prefix(1).compactMap(Int.init))
        case "type", "key", "menu":
            return Set(state.elements.filter { element in
                element.presence == "present" && element.properties["focused"]?.evidence.first?.value == "true"
            }.map(\.id))
        default: return []
        }
    }

    package static func sameRetryTargets(_ request: HandRequest, expected: WindowState, fresh: WindowState) -> Bool {
        let ids = retryTargets(request, in: expected)
        guard expected.attachmentID == fresh.attachmentID, !ids.isEmpty, ids == retryTargets(request, in: fresh) else { return false }
        return ids.allSatisfy { id in
            guard let old = expected.elements.first(where: { $0.id == id && $0.presence == "present" }),
                  let new = fresh.elements.first(where: { $0.id == id && $0.presence == "present" }),
                  old.generation == new.generation, old.parent == new.parent else { return false }
            return ["role", "name"].allSatisfy { key in
                old.properties[key]?.evidence.map(\.value) == new.properties[key]?.evidence.map(\.value)
            }
        }
    }

    /// Checks only the elements an action depends on. Unrelated revisions do not reject it.
    /// `ignoringPosition` names elements the action reaches without their position (a file-dialog row
    /// selected through accessibility); a moved rect alone does not reject those.
    package static func validate(expected: WindowState, current: WindowState, ids: [Int], allowingOwnFocusChange: Bool = false,
                         ignoringPosition: Set<Int> = [], ignoringDialogs: Bool = false, allowingWindowTitleChange: Bool = false) throws {
        guard expected.attachmentID == current.attachmentID else { throw HandError("attachment changed; read state before acting", code: "stale_element") }
        func dialogs(_ state: WindowState) -> Set<String> {
            Set(state.elements.filter { element in
                element.presence == "present" &&
                (element.properties["role"]?.evidence.contains { ["AXSheet", "AXDialog"].contains($0.value) } == true ||
                 element.properties["subrole"]?.evidence.contains { ["AXApplicationDialog", "AXApplicationAlertDialog"].contains($0.value) } == true)
            }.map(\.generation))
        }
        guard ignoringDialogs || dialogs(expected) == dialogs(current) else { throw HandError("modal context changed; read state before acting", code: "stale_element") }
        let oldByID = Dictionary(expected.elements.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let newByID = Dictionary(current.elements.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in ids {
            guard let before = oldByID[id], before.presence == "present",
                  let now = newByID[id], now.presence == "present",
                  before.generation == now.generation, before.parent == now.parent else {
                throw HandError("element \(id) was replaced or is not currently observed; read state before acting", code: "stale_element",
                                propertyStatus: "vanished")
            }
            for key in ["role", "name", "value", "selected", "rowSelected", "focused", "enabled", "expanded", "screenRect"] {
                if key == "screenRect" && ignoringPosition.contains(id) { continue }
                guard now.properties[key]?.status != .needsRefresh, now.properties[key]?.status != .conflict else {
                    throw HandError("element \(id) needs refresh (\(key)); read state before acting", code: "stale_element",
                                    changedProperty: key, propertyStatus: "needsRefresh")
                }
                if allowingOwnFocusChange && key == "focused" { continue }
                if allowingWindowTitleChange && id == 0 && key == "name" { continue }
                guard before.properties[key]?.evidence.map(\.value) == now.properties[key]?.evidence.map(\.value) else {
                    throw HandError("element \(id) changed (\(key)); read state before acting", code: "stale_element",
                                    changedProperty: key, propertyStatus: "changed")
                }
            }
        }
    }
}
