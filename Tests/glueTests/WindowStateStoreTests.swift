@testable import GlueCore
import XCTest
import ApplicationServices
@testable import glue

final class WindowStateStoreTests: XCTestCase {
    let area = CGRect(x: 0, y: 0, width: 200, height: 200)
    func node(_ id: Int32, _ depth: Int, _ role: String, _ label: String, _ value: String = "") -> HandState.Node {
        var origin = CGPoint.zero, size = CGSize(width: 100, height: 100)
        return .init(element: AXUIElementCreateApplication(id), attributes: HandAttributes(values: [
            kAXRoleAttribute: role, kAXTitleAttribute: label, kAXValueAttribute: value,
            kAXPositionAttribute: AXValueCreate(.cgPoint, &origin)!, kAXSizeAttribute: AXValueCreate(.cgSize, &size)!
        ]), depth: depth)
    }
    func fixture(_ registry: HandRegistry, value: String = "42") -> HandState {
        HandState(nodes: [node(51000, 0, kAXWindowRole, "Fixture"), node(51001, 1, kAXTextFieldRole, "Amount", value),
                          node(51002, 1, kAXButtonRole, "Save")], window: area, full: true, registry: registry)
    }
    func publish(_ store: WindowStateStore, _ state: HandState, epoch: Int? = nil, partial: Bool = false, now: Date = Date()) {
        store.publish(state, attachmentID: "fixture", pid: 51000, app: "Fixture", title: "Fixture", startedEpoch: epoch ?? store.epoch, partial: partial, now: now)
    }
    func testStaleDetailsKeepOnlyThePropertyAndStatus() throws {
        let store = WindowStateStore()
        publish(store, fixture(HandRegistry()))
        let before = try XCTUnwrap(store.current)
        let index = try XCTUnwrap(before.elements.firstIndex { $0.line.contains("Amount") })
        let id = before.elements[index].id
        for status in ["changed", "needsRefresh", "vanished"] {
            var after = before
            switch status {
            case "changed": after.elements[index].properties["value"] = .observed("CANARY", at: Date())
            case "needsRefresh": after.elements[index].properties["value"]?.status = .needsRefresh
            default: after.elements.remove(at: index)
            }
            do {
                try WindowStateStore.validate(expected: before, current: after, ids: [id])
                XCTFail("Expected stale element")
            } catch {
                let wrapped = HandError("batch", code: Hands.failureCode(error), wrapping: error)
                let reply = HandReply(error: "CANARY", code: wrapped.code, cause: wrapped)
                var record = HandLogRecord(request: HandRequest(command: "set"), reply: reply, started: Date())
                let step = HandReport.Step(record, relativeMS: 0)
                XCTAssertEqual(step.propertyStatus, status)
                XCTAssertEqual(step.changedProperty, status == "vanished" ? nil : "value")
                XCTAssertFalse(String(decoding: try JSONEncoder().encode(step), as: UTF8.self).contains("CANARY"))
                record.diagnostics?.changedProperty = "CANARY"
                XCTAssertNil(HandReport.Step(record, relativeMS: nil).changedProperty)
                record.diagnostics?.propertyStatus = "CANARY"
                XCTAssertNil(HandReport.Step(record, relativeMS: nil).propertyStatus)
            }
        }
    }

    func testKeyboardDependenciesIgnoreUnrelatedLabelButRejectReceiverChange() throws {
        let store = WindowStateStore(), raw = fixture(HandRegistry())
        publish(store, raw)
        var before = try XCTUnwrap(store.current)
        let field = try XCTUnwrap(before.elements.firstIndex { $0.line.contains("Amount") })
        let other = try XCTUnwrap(before.elements.firstIndex { $0.line.contains("Save") })
        before.elements[field].properties["focused"] = .observed("true", at: Date())
        var after = before
        after.elements[other].properties["name"] = .observed("Updated label", at: Date())
        let key = HandRequest(command: "key", args: ["return"])
        let ids = WindowStateStore.dependencies(for: key, expected: before, current: after)
        XCTAssertFalse(ids.contains(before.elements[other].id))
        XCTAssertNoThrow(try WindowStateStore.validate(expected: before, current: after, ids: ids))
        after.elements[field].properties["focused"] = .observed("false", at: Date())
        after.elements[other].properties["focused"] = .observed("true", at: Date())
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: after,
            ids: WindowStateStore.dependencies(for: key, expected: before, current: after))) { error in
            XCTAssertEqual((error as? HandError)?.code, "stale_element")
        }
    }

    func testNavigationExemptsOnlyTheWindowName() throws {
        let store = WindowStateStore()
        publish(store, fixture(HandRegistry()))
        let before = try XCTUnwrap(store.current)
        func validate(_ request: HandRequest, _ after: WindowState) throws {
            try WindowStateStore.validate(expected: before, current: after,
                ids: WindowStateStore.dependencies(for: request, expected: before, current: after),
                allowingWindowTitleChange: WindowStateStore.allowsWindowTitleChange(request))
        }
        var renamed = before
        renamed.elements[0].properties["name"] = .observed("New title", at: Date())
        XCTAssertThrowsError(try validate(HandRequest(command: "key", args: ["escape"]), renamed))
        let open = HandRequest(command: "open", args: ["example.com"])
        func validateOpen(_ after: WindowState) throws {
            try WindowStateStore.validate(expected: before, current: after,
                ids: WindowStateStore.dependencies(for: open, expected: before, current: after),
                ignoringDialogs: WindowStateStore.browserChromeOnly(open.command))
        }
        try validateOpen(renamed)
        var openModal = renamed
        openModal.elements[1].properties["role"] = .observed("AXSheet", at: Date())
        try validateOpen(openModal)
        var openDetached = renamed
        openDetached.attachmentID += "-new"
        XCTAssertThrowsError(try validateOpen(openDetached))
        for request in [HandRequest(command: "key", args: ["cmd+t"])] {
            try validate(request, renamed)
            var replaced = renamed
            replaced.elements[0].generation += "-new"
            XCTAssertThrowsError(try validate(request, replaced))
            var modal = renamed
            modal.elements[1].properties["role"] = .observed("AXSheet", at: Date())
            XCTAssertThrowsError(try validate(request, modal))
            var detached = renamed
            detached.attachmentID += "-new"
            XCTAssertThrowsError(try validate(request, detached))
        }
    }

    func testRefreshRequiresUnsentSingleActionAndSameObservedTarget() throws {
        let store = WindowStateStore()
        publish(store, fixture(HandRegistry()))
        var before = try XCTUnwrap(store.current)
        let click = HandRequest(command: "click", args: [String(before.elements[1].id)])
        let stale = HandError("changed", code: "stale_element")
        func allowed(_ req: HandRequest, error: HandError = HandError("changed", code: "stale_element"),
                     batch: Bool = false, refreshed: Bool = false, sent: Bool = false) -> Bool {
            Hands.canRefresh(req, error: error, batching: batch, alreadyRefreshed: refreshed, inputSent: sent)
        }
        XCTAssertTrue(allowed(click, error: stale))
        XCTAssertFalse(allowed(click, batch: true))
        XCTAssertFalse(allowed(click, refreshed: true))
        XCTAssertFalse(allowed(click, sent: true))
        var pinned = click
        pinned.stateToken = before.token
        XCTAssertFalse(allowed(pinned))
        for code in ["hands_off", "foreground_required", "address_mismatch", "foreign_tab"] {
            XCTAssertFalse(allowed(click, error: HandError("refused", code: code)))
        }
        before.elements[1].properties["focused"] = .observed("true", at: Date())
        var after = before
        after.elements[1].properties["expanded"] = .observed("false", at: Date())
        XCTAssertTrue(WindowStateStore.sameRetryTargets(click, expected: before, fresh: after))
        let key = HandRequest(command: "key", args: ["escape"])
        XCTAssertTrue(WindowStateStore.sameRetryTargets(key, expected: before, fresh: after))
        after.elements[1].properties["focused"] = .observed("false", at: Date())
        XCTAssertFalse(WindowStateStore.sameRetryTargets(key, expected: before, fresh: after))
        for property in ["name", "role"] {
            var changed = before
            changed.elements[1].properties[property] = .observed("different", at: Date())
            XCTAssertFalse(WindowStateStore.sameRetryTargets(click, expected: before, fresh: changed))
        }
        after.elements.remove(at: 1)
        XCTAssertFalse(WindowStateStore.sameRetryTargets(click, expected: before, fresh: after))
    }

    func testBatchRefreshOnlyBeforeFirstInput() throws {
        let store = WindowStateStore()
        publish(store, fixture(HandRegistry()))
        let expected = try XCTUnwrap(store.current)
        let id = expected.elements[1].id
        let request = HandRequest(command: "select", args: [String(id), "42"])
        func allowed(_ index: Int, sent: Bool = false, refreshed: Bool = false) -> Bool {
            Hands.canRefresh(request, error: HandError("changed", code: "stale_element"),
                             batching: true, batchStep: index, alreadyRefreshed: refreshed, inputSent: sent)
        }
        XCTAssertTrue(allowed(0))
        XCTAssertFalse(allowed(1))
        XCTAssertFalse(allowed(0, sent: true))
        XCTAssertFalse(allowed(0, refreshed: true))
        var stale = expected
        stale.elements[1].properties["role"]?.status = .needsRefresh
        XCTAssertThrowsError(try WindowStateStore.validate(expected: expected, current: stale, ids: [id]))
        try WindowStateStore.validate(expected: expected, current: expected, ids: [id])
        var changed = expected
        changed.elements[1].properties["value"] = .observed("43", at: Date())
        XCTAssertThrowsError(try WindowStateStore.validate(expected: expected, current: changed, ids: [id]))
    }

    func testMenuFollowsKeyboardReceiverRule() throws {
        // A replaced status line elsewhere in the page must not reject Edit > Select All from the menu,
        // because key cmd+a passes under the same change.
        let store = WindowStateStore(), raw = fixture(HandRegistry())
        publish(store, raw)
        var before = try XCTUnwrap(store.current)
        let field = try XCTUnwrap(before.elements.firstIndex { $0.line.contains("Amount") })
        let other = try XCTUnwrap(before.elements.firstIndex { $0.line.contains("Save") })
        before.elements[field].properties["focused"] = .observed("true", at: Date())
        var after = before
        after.elements[other].generation += "-replaced"
        let menu = HandRequest(command: "menu", args: ["Edit > Select All"])
        let ids = WindowStateStore.dependencies(for: menu, expected: before, current: after)
        XCTAssertFalse(ids.contains(before.elements[other].id))
        XCTAssertNoThrow(try WindowStateStore.validate(expected: before, current: after, ids: ids))
        after.elements[field].properties["value"] = .observed("changed", at: Date())
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: after, ids: ids))
    }

    func testKeyboardDependenciesRetainSelectionAncestorsAndStaleGuards() throws {
        let store = WindowStateStore(), raw = fixture(HandRegistry())
        publish(store, raw)
        var before = try XCTUnwrap(store.current)
        before.elements[1].properties["selected"] = .observed("true", at: Date())
        let key = HandRequest(command: "key", args: ["return"])
        var after = before
        let ids = WindowStateStore.dependencies(for: key, expected: before, current: after)
        XCTAssertTrue(ids.contains(before.elements[0].id), "window geometry remains a dependency")
        after.elements[1].properties["selected"] = .observed("false", at: Date())
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: after,
            ids: WindowStateStore.dependencies(for: key, expected: before, current: after)))
        after = before
        after.elements[0].properties["role"]?.status = .needsRefresh
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: after, ids: ids))
        after = before
        after.elements[2].properties["role"] = .observed("AXSheet", at: Date())
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: after, ids: ids))
    }

    func testUnknownKeyboardReceiverAndCoordinatesStillCheckWholeObservation() throws {
        let store = WindowStateStore(), raw = fixture(HandRegistry())
        publish(store, raw)
        let state = try XCTUnwrap(store.current)
        for request in [HandRequest(command: "key", args: ["return"]), HandRequest(command: "click", args: ["10,20"])] {
            XCTAssertEqual(Set(WindowStateStore.dependencies(for: request, expected: state, current: state)),
                           Set(state.elements.map(\.id)))
        }
    }

    func testRepeatedReadReusesWithoutCollectingAndSilenceExpires() throws {
        let store = WindowStateStore(), registry = HandRegistry(), now = Date()
        let raw = fixture(registry)
        publish(store, raw, now: now)
        guard case .reuse = store.plan(now: now.addingTimeInterval(0.1), full: true, offscreen: false, force: false, notifications: true) else { return XCTFail("unnecessary collection") }
        XCTAssertEqual(store.reuse()?.entries.count, raw.entries.count)
        XCTAssertEqual(store.metrics.fullReads, 1)
        XCTAssertEqual(store.metrics.reusedReads, 1)
        guard case .full = store.plan(now: now.addingTimeInterval(3), full: true, offscreen: false, force: false, notifications: true) else { return XCTFail("silent app held forever") }
        guard case .full = store.plan(now: now, full: true, offscreen: false, force: true, notifications: true) else { return XCTFail("action verification reused a cache") }
        guard case .full = store.plan(now: now, full: true, offscreen: false, force: false, notifications: false) else { return XCTFail("missing observer reused cache") }
    }
    func testValueEventReadsOneElementAndPreservesOtherEvidence() throws {
        let store = WindowStateStore(), registry = HandRegistry()
        let raw = fixture(registry)
        publish(store, raw)
        let target = AXUIElementCreateApplication(51001)
        store.invalidate(target, scope: .properties)
        guard case .partial(let updates) = store.plan(full: true, offscreen: false, force: false, notifications: true) else { return XCTFail("value change triggered full walk") }
        var reads = 0
        let changed = try XCTUnwrap(raw.refreshing(updates, full: true, registry: registry, attributes: { element in
            XCTAssertTrue(CFEqual(element, target)); reads += 1
            return self.node(51001, 1, kAXTextFieldRole, "Amount", "24").attributes
        }, subtree: { _ in XCTFail("value change traversed tree"); return nil }))
        let saved = try XCTUnwrap(raw.entries.first { $0.label == "Save" })
        let savedAfter = try XCTUnwrap(changed.entries.first { $0.label == "Save" })
        XCTAssertEqual(saved.properties, savedAfter.properties)
        publish(store, changed, partial: true)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(store.metrics.fullReads, 1)
        XCTAssertEqual(store.metrics.partialReads, 1)
        XCTAssertEqual(store.metrics.reusedElements, changed.entries.count - 1)
        XCTAssertTrue(store.render(reader: "agent", full: true).contains("24"))
    }
    func testSkippedWebContainersAllowPropertyRefreshButNotSubtreeRefresh() throws {
        // Chrome pages report clamped containers the visible read skips (coverage.partial).
        let store = WindowStateStore(), registry = HandRegistry()
        var raw = fixture(registry)
        raw.partial = true
        raw.above = 1
        publish(store, raw)
        let target = AXUIElementCreateApplication(51001)
        store.invalidate(target, scope: .properties)
        guard case .partial(let updates) = store.plan(full: true, offscreen: false, force: false, notifications: true) else { return XCTFail("web value change forced a whole-window read") }
        let changed = try XCTUnwrap(raw.refreshing(updates, full: true, registry: registry, attributes: { _ in
            self.node(51001, 1, kAXTextFieldRole, "Amount", "24").attributes
        }, subtree: { _ in XCTFail("value change traversed tree"); return nil }))
        XCTAssertTrue(changed.partial, "refresh dropped the skipped-container coverage")
        XCTAssertGreaterThanOrEqual(changed.above, 1)
        publish(store, changed, partial: true)
        store.invalidate(target, scope: .subtree)
        guard case .full = store.plan(full: true, offscreen: false, force: false, notifications: true) else { return XCTFail("subtree refresh trusted a tree with skipped containers") }
        XCTAssertNil(changed.refreshing([(target, .subtree)], full: true, registry: registry, subtree: { _ in XCTFail("walked"); return nil }))
    }
    func testPropertyRefreshDetectsReorderedChildren() throws {
        let registry = HandRegistry()
        let a = node(51001, 1, kAXTextFieldRole, "First")
        let b = node(51002, 1, kAXTextFieldRole, "Second")
        let window = AXUIElementCreateApplication(51000)
        func attrs(_ children: [AXUIElement]) -> HandAttributes {
            HandAttributes(values: [kAXRoleAttribute: kAXWindowRole, kAXChildrenAttribute: children])
        }
        let raw = HandState(nodes: [.init(element: window, attributes: attrs([a.element, b.element]), depth: 0), a, b],
                            window: area, full: true, registry: registry)
        XCTAssertNil(raw.refreshing([(window, .properties)], full: true, registry: registry,
                                    attributes: { _ in attrs([b.element, a.element]) }),
                     "a reordered child list must be collected again, not kept in the old order")
    }

    func testIncrementalReadsCannotExtendFullCollectionDeadline() {
        let store = WindowStateStore(), registry = HandRegistry(), now = Date()
        let raw = fixture(registry)
        publish(store, raw, now: now)
        for second in 1...9 {
            store.invalidate(raw.entries[1].element, scope: .properties)
            publish(store, raw, partial: true, now: now.addingTimeInterval(Double(second)))
        }
        store.invalidate(raw.entries[1].element, scope: .properties)
        guard case .full = store.plan(now: now.addingTimeInterval(10.1), full: true, offscreen: false,
                                     force: false, notifications: true) else {
            return XCTFail("continuous notifications prevented the periodic full collection")
        }
    }

    func testWebValueFocusDoesNotAuthorizeKeysOrAnotherField() {
        let field = AXUIElementCreateApplication(55001), other = AXUIElementCreateApplication(55002)
        XCTAssertTrue(Hands.acceptsSetFocus(field, actual: nil, focused: true, addressedWebValue: true))
        XCTAssertFalse(Hands.acceptsSetFocus(field, actual: nil, focused: true, addressedWebValue: false), "keys still need the app's exact focused element")
        XCTAssertFalse(Hands.acceptsSetFocus(field, actual: other, focused: true, addressedWebValue: true))
        XCTAssertFalse(Hands.acceptsSetFocus(field, actual: nil, focused: false, addressedWebValue: true))
        XCTAssertFalse(Hands.acceptsSetFocus(field, actual: nil, focused: nil, addressedWebValue: true))
        XCTAssertTrue(Hands.acceptsSetFocus(field, actual: field, focused: true, addressedWebValue: false))
    }

    func testDirtyEvidenceIsNotReportedAsAChangedValue() throws {
        let store = WindowStateStore(), raw = fixture(HandRegistry())
        publish(store, raw)
        let expected = try XCTUnwrap(store.current)
        let target = try XCTUnwrap(raw.entries.first { $0.label == "Amount" })
        store.invalidate(target.element, scope: .properties)
        XCTAssertThrowsError(try WindowStateStore.validate(expected: expected, current: store.current!, ids: [target.number])) {
            XCTAssertTrue($0.localizedDescription.contains("needs refresh"))
            XCTAssertFalse($0.localizedDescription.contains("changed ("))
        }
    }

    func testIndependentReadersReceiveTheirOwnDiff() throws {
        let store = WindowStateStore(), registry = HandRegistry()
        publish(store, fixture(registry))
        XCTAssertTrue(store.render(reader: "panel", full: false).contains("full ·"))
        XCTAssertTrue(store.render(reader: "cli", full: false).contains("full ·"))
        publish(store, fixture(registry, value: "24"))
        XCTAssertTrue(store.render(reader: "panel", full: false).contains("~ "))
        XCTAssertTrue(store.render(reader: "panel", full: false).contains("unchanged ·"))
        XCTAssertTrue(store.render(reader: "cli", full: false).contains("~ "))
    }
    func testRowSelectionStaysStableAcrossHighlightingAndTracksItsSource() throws {
        let registry = HandRegistry()
        func list(rowSelected: Bool, highlighted: Bool) -> HandState {
            var row = node(57001, 1, kAXRowRole, "")
            var values = row.attributes.values
            values[kAXSelectedAttribute] = rowSelected
            row = .init(element: row.element, attributes: HandAttributes(values: values), depth: row.depth)
            var name = node(57003, 3, kAXTextFieldRole, "", "alpha.txt")
            values = name.attributes.values; values[kAXSelectedAttribute] = highlighted
            name = .init(element: name.element, attributes: HandAttributes(values: values), depth: name.depth)
            return HandState(nodes: [node(57000, 0, kAXWindowRole, "Files"), row,
                                     node(57002, 2, "AXCell", ""), name], window: area, full: true, registry: registry)
        }
        let inactive = list(rowSelected: true, highlighted: false)
        let active = list(rowSelected: true, highlighted: true)
        let name = try XCTUnwrap(inactive.entries.first { $0.value == "alpha.txt" })
        XCTAssertEqual(name.properties["selected"]?.evidence.first?.value, "true")
        XCTAssertEqual(active.entries.first { $0.value == "alpha.txt" }?.properties["selected"]?.evidence.first?.value, "true")
        let source = try XCTUnwrap(name.selectionSource)
        XCTAssertTrue(inactive.affectedNumbers(source, subtree: false).contains(name.number))
        let store = WindowStateStore(); publish(store, inactive)
        let before = try XCTUnwrap(store.current)
        store.invalidate(source, scope: .properties)
        XCTAssertEqual(store.current?.elements.first { $0.id == name.number }?.properties["selected"]?.status, .needsRefresh)
        let deselected = list(rowSelected: false, highlighted: true)
        XCTAssertEqual(deselected.entries.first { $0.value == "alpha.txt" }?.properties["selected"]?.evidence.first?.value, "true")
        XCTAssertEqual(deselected.entries.first { $0.value == "alpha.txt" }?.properties["rowSelected"]?.evidence.first?.value, "false")
        publish(store, deselected)
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: store.current!, ids: [name.number], allowingOwnFocusChange: true))
    }

    func testOwnActivationMayChangeFocusButNotSelectionValueOrFreshness() throws {
        let store = WindowStateStore(), raw = fixture(HandRegistry())
        publish(store, raw)
        var before = try XCTUnwrap(store.current)
        let index = try XCTUnwrap(before.elements.firstIndex { $0.line.contains("Amount") })
        let id = before.elements[index].id
        before.elements[index].properties["focused"] = .observed("false", at: Date())
        var current = before
        current.elements[index].properties["focused"] = .observed("true", at: Date())
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: current, ids: [id]))
        XCTAssertNoThrow(try WindowStateStore.validate(expected: before, current: current, ids: [id], allowingOwnFocusChange: true))
        current.elements[index].properties["value"] = .observed("unrequested edit", at: Date())
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: current, ids: [id], allowingOwnFocusChange: true))
        current = before
        current.elements[index].properties["selected"] = .observed("true", at: Date())
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: current, ids: [id], allowingOwnFocusChange: true))
        current = before
        current.elements[index].properties["focused"]?.status = .needsRefresh
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: current, ids: [id], allowingOwnFocusChange: true))
    }

    func testOwnActivationRequiresPreviouslyObservedEditor() throws {
        let store = WindowStateStore(), raw = fixture(HandRegistry())
        publish(store, raw)
        let observed = try XCTUnwrap(store.current)
        let index = try XCTUnwrap(observed.elements.firstIndex { $0.line.contains("Amount") })
        let id = observed.elements[index].id
        var before = observed
        before.elements.remove(at: index)
        before.elements[0].properties["focused"] = .observed("true", at: Date())
        var current = observed
        current.elements[index].properties["focused"] = .observed("true", at: Date())
        let request = HandRequest(command: "type", args: ["+3"])
        let dependencies = WindowStateStore.dependencies(for: request, expected: before, current: current)
        XCTAssertTrue(dependencies.contains(id))
        // Discovering a receiver only after activation must never authorize the first write.
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: current,
            ids: dependencies, allowingOwnFocusChange: true))
        before = observed
        before.elements[index].properties["focused"] = .observed("false", at: Date())
        let knownDependencies = WindowStateStore.dependencies(for: request, expected: before, current: current)
        XCTAssertNoThrow(try WindowStateStore.validate(expected: before, current: current,
            ids: knownDependencies, allowingOwnFocusChange: true))
        for change in ["generation", "parent", "value", "presence"] {
            var changed = current
            switch change {
            case "generation": changed.elements[index].generation += "-replacement"
            case "parent": changed.elements[index].parent = 999
            case "value": changed.elements[index].properties["value"] = .observed("person edit", at: Date())
            default: changed.elements[index].presence = "unobserved"
            }
            XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: changed,
                ids: knownDependencies, allowingOwnFocusChange: true), change)
        }
    }

    func testPositionFreeItemMayMoveButNotChangeIdentityOrValue() throws {
        // A file-panel row moved while the folder's list settled and
        // `click` (AX selection, no pointer) was refused as `changed (screenRect)`.
        let store = WindowStateStore(), raw = fixture(HandRegistry())
        publish(store, raw)
        let before = try XCTUnwrap(store.current)
        let index = try XCTUnwrap(before.elements.firstIndex { $0.line.contains("Amount") })
        let id = before.elements[index].id
        var current = before
        current.elements[index].properties["screenRect"] = .observed("0,40,100,100", at: Date())
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: current, ids: [id]))
        XCTAssertNoThrow(try WindowStateStore.validate(expected: before, current: current, ids: [id], ignoringPosition: [id]))
        current.elements[index].properties["name"] = .observed("Other file", at: Date())
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: current, ids: [id], ignoringPosition: [id]))
        current = before
        current.elements[index].generation += "-replaced"
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: current, ids: [id], ignoringPosition: [id]))
    }

    func testEventDuringCollectionRemainsDirtyAndCannotAuthorizeAction() throws {
        let store = WindowStateStore(), registry = HandRegistry()
        let raw = fixture(registry)
        publish(store, raw)
        let expected = try XCTUnwrap(store.current)
        let epoch = store.epoch
        store.invalidate(AXUIElementCreateApplication(51001), scope: .properties)
        publish(store, raw, epoch: epoch)
        XCTAssertTrue(store.current!.elements.contains { $0.properties.values.contains { $0.status == .needsRefresh } })
        let id = try XCTUnwrap(raw.entries.first { $0.label == "Amount" }).number
        XCTAssertThrowsError(try WindowStateStore.validate(expected: expected, current: store.current!, ids: [id]))
        guard case .partial = store.plan(full: true, offscreen: false, force: false, notifications: true) else { return XCTFail("new invalidation was lost") }
    }
    func testKnownEventDuringCollectionDoesNotInvalidateUnrelatedControl() throws {
        let store = WindowStateStore(), registry = HandRegistry(), raw = fixture(HandRegistry())
        publish(store, raw)
        let before = try XCTUnwrap(store.current), epoch = store.epoch
        store.invalidate(AXUIElementCreateApplication(51001), scope: .properties)
        publish(store, raw, epoch: epoch)
        let save = try XCTUnwrap(raw.entries.first { $0.label == "Save" }).number
        XCTAssertNoThrow(try WindowStateStore.validate(expected: before, current: store.current!, ids: [save]))
        // A later complete read consumes this event; it cannot poison subsequent reads.
        publish(store, fixture(registry))
        guard case .reuse = store.plan(full: true, offscreen: false, force: false, notifications: true) else {
            return XCTFail("an already observed event remained pending")
        }
    }
    func testUnknownEventDuringCollectionInvalidatesEveryControl() throws {
        let store = WindowStateStore(), raw = fixture(HandRegistry())
        publish(store, raw)
        let before = try XCTUnwrap(store.current), epoch = store.epoch
        store.invalidate(AXUIElementCreateApplication(59999), scope: .properties)
        publish(store, raw, epoch: epoch)
        let save = try XCTUnwrap(raw.entries.first { $0.label == "Save" }).number
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: store.current!, ids: [save]))
        guard case .full = store.plan(full: true, offscreen: false, force: false, notifications: true) else {
            return XCTFail("unknown activity must force full collection")
        }
    }
    func testNativeSheetSurvivesNormalizationAndChangesModalContext() throws {
        let store = WindowStateStore(), registry = HandRegistry()
        let raw = fixture(registry)
        publish(store, raw)
        let before = try XCTUnwrap(store.current)
        let nodes = [node(51000, 0, kAXWindowRole, "Fixture"),
                     node(51001, 1, kAXTextFieldRole, "Amount", "42"),
                     node(51003, 1, kAXSheetRole, ""), node(51004, 2, kAXButtonRole, "Cancel")]
        let next = HandState(nodes: nodes, window: area, full: true, registry: registry)
        let sheet = try XCTUnwrap(next.entries.first { $0.properties["role"]?.evidence.first?.value == kAXSheetRole })
        let cancel = try XCTUnwrap(next.entries.first { $0.label == "Cancel" })
        XCTAssertEqual(cancel.parentNumber, sheet.number)
        publish(store, next)
        let amount = try XCTUnwrap(raw.entries.first { $0.label == "Amount" }).number
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: store.current!, ids: [amount]),
                             "opening a sheet must reject a command based on the prior document state")
    }
    func testListGroupSelectionIsNormalizedAndInvalidatedThroughItsList() throws {
        let registry = HandRegistry(), store = WindowStateStore()
        let list = node(51001, 1, kAXListRole, "")
        let item = node(51002, 2, kAXGroupRole, "")
        var attrs = list.attributes.values
        attrs[kAXSelectedChildrenAttribute] = [item.element]
        let selectedList = HandState.Node(element: list.element, attributes: HandAttributes(values: attrs), depth: 1)
        let raw = HandState(nodes: [node(51000, 0, kAXWindowRole, "Fixture"), selectedList, item,
                                   node(51003, 3, kAXTextFieldRole, "", "chosen.txt")],
                            window: area, full: true, registry: registry)
        let field = try XCTUnwrap(raw.entries.first { $0.properties["value"]?.evidence.first?.value == "chosen.txt" })
        XCTAssertTrue(field.line().contains("selected"))
        XCTAssertEqual(field.properties["selected"]?.evidence.first?.value, "true")
        publish(store, raw)
        let before = try XCTUnwrap(store.current)
        store.invalidate(list.element, scope: .properties)
        XCTAssertThrowsError(try WindowStateStore.validate(expected: before, current: store.current!, ids: [field.number]))
    }
    func testSubtreeRefreshDoesNotReadSibling() throws {
        let registry = HandRegistry()
        let nodes = [node(52000, 0, kAXWindowRole, "Window"), node(52001, 1, kAXGroupRole, "Group"),
                     node(52002, 2, kAXButtonRole, "Old"), node(52003, 1, kAXButtonRole, "Sibling")]
        let raw = HandState(nodes: nodes, window: area, full: true, registry: registry)
        var walks = 0
        let next = try XCTUnwrap(raw.refreshing([(nodes[1].element, .subtree)], full: true, registry: registry,
                                               attributes: { _ in XCTFail("unexpected attribute read"); return nodes[0].attributes }, subtree: { element in
            XCTAssertTrue(CFEqual(element, nodes[1].element)); walks += 1
            return [self.node(52001, 0, kAXGroupRole, "Group"), self.node(52004, 1, kAXButtonRole, "New")]
        }))
        XCTAssertEqual(walks, 1)
        XCTAssertTrue(next.entries.contains { $0.label == "New" })
        XCTAssertFalse(next.entries.contains { $0.label == "Old" })
        XCTAssertEqual(raw.entries.first { $0.label == "Sibling" }?.properties, next.entries.first { $0.label == "Sibling" }?.properties)
    }
    func testUnobservedIsNotDeletedAndReplacedIdentityCannotInheritVerification() throws {
        let store = WindowStateStore(), registry = HandRegistry()
        let raw = fixture(registry)
        publish(store, raw)
        let original = try XCTUnwrap(store.current)
        let amount = try XCTUnwrap(raw.entries.first { $0.label == "Amount" })
        publish(store, HandState(entries: raw.entries.filter { $0.number != amount.number }, cutShort: true))
        XCTAssertEqual(store.current?.elements.first { $0.id == amount.number }?.presence, "unobserved")
        var replacement = HandState.Entry(element: AXUIElementCreateApplication(51999), text: amount.text, role: amount.role, parent: amount.parent,
                                          number: amount.number, parentNumber: amount.parentNumber, label: amount.label, value: amount.value, frame: amount.frame)
        replacement.properties = amount.properties
        publish(store, HandState(entries: [replacement]))
        XCTAssertThrowsError(try WindowStateStore.validate(expected: original, current: store.current!, ids: [amount.number]))
    }
    func testUnrelatedRevisionDoesNotRejectTargetAndChangedValueDoes() throws {
        let store = WindowStateStore(), registry = HandRegistry()
        let raw = fixture(registry)
        publish(store, raw)
        let expected = try XCTUnwrap(store.current)
        let amount = try XCTUnwrap(raw.entries.first { $0.label == "Amount" }).number
        let save = try XCTUnwrap(raw.entries.first { $0.label == "Save" }).number
        publish(store, fixture(registry, value: "24"))
        XCTAssertNoThrow(try WindowStateStore.validate(expected: expected, current: store.current!, ids: [save]))
        XCTAssertThrowsError(try WindowStateStore.validate(expected: expected, current: store.current!, ids: [amount]))
    }
    func testUnknownEventAndCoverageChangesRequireFullCollection() {
        let store = WindowStateStore(), registry = HandRegistry()
        publish(store, fixture(registry))
        guard case .full = store.plan(full: true, offscreen: true, force: false, notifications: true) else { return XCTFail("offscreen scope reused visible tree") }
        store.invalidate(AXUIElementCreateApplication(59999), scope: .properties)
        guard case .full = store.plan(full: true, offscreen: false, force: false, notifications: true) else { return XCTFail("unknown event not recovered") }
    }
    func testOnlyEventsResolvedToAnotherWindowAreIgnored() {
        let window = AXUIElementCreateApplication(52000), other = AXUIElementCreateApplication(52001)
        let element = AXUIElementCreateApplication(52002), sheet = AXUIElementCreateApplication(52003)
        func ignored(_ name: String, _ element: AXUIElement, _ elementWindow: AXUIElement?, _ parent: AXUIElement?) -> Bool {
            HandObserver.otherWindow(name, element: element, window: window, elementWindow: elementWindow, elementWindowParent: parent)
        }
        let value = kAXValueChangedNotification
        XCTAssertTrue(ignored(value, element, other, nil))
        XCTAssertTrue(ignored(kAXUIElementDestroyedNotification, element, other, nil))
        XCTAssertFalse(ignored(value, element, window, nil), "an uncollected element of this window")
        XCTAssertFalse(ignored(value, element, nil, nil), "unresolved window")
        XCTAssertFalse(ignored(value, element, sheet, window), "sheet of this window")
        XCTAssertFalse(ignored(kAXCreatedNotification, other, other, nil), "a new window can change modal context")
        XCTAssertFalse(ignored(kAXFocusedUIElementChangedNotification, element, other, nil), "focus left this window")
    }
    func testModalChangeRejectsOtherwiseUnchangedTarget() throws {
        let store = WindowStateStore(), registry = HandRegistry()
        let raw = fixture(registry)
        publish(store, raw)
        let expected = try XCTUnwrap(store.current)
        var changed = expected
        changed.elements.append(.init(id: 999, parent: nil, properties: ["role": .observed("AXSheet", at: Date())], generation: "new-dialog"))
        let id = try XCTUnwrap(raw.entries.first { $0.label == "Save" }).number
        XCTAssertThrowsError(try WindowStateStore.validate(expected: expected, current: changed, ids: [id]))
    }
    func testDestroyedIdentityRemainsDestroyedAndHistoryIsBounded() throws {
        let store = WindowStateStore(), registry = HandRegistry()
        let raw = fixture(registry)
        publish(store, raw)
        let id = try XCTUnwrap(raw.entries.first { $0.label == "Amount" }).number
        let oldToken = try XCTUnwrap(store.current).token
        store.remember("reader")
        XCTAssertNotNil(store.remembered(oldToken, reader: "reader"))
        store.invalidate(AXUIElementCreateApplication(51001), scope: .subtree, destroyed: true)
        publish(store, HandState(entries: raw.entries.filter { $0.number != id }))
        XCTAssertEqual(store.current?.elements.first { $0.id == id }?.presence, "destroyed")
        for _ in 0..<40 { publish(store, raw); store.remember("reader") }
        XCTAssertNil(store.remembered(oldToken, reader: "reader"))
    }
    func testSearchCursorOnlyAuthorizesReturnedElements() throws {
        let store = WindowStateStore(), registry = HandRegistry()
        let raw = fixture(registry)
        publish(store, raw)
        let amount = try XCTUnwrap(raw.entries.first { $0.label == "Amount" }).number
        let save = try XCTUnwrap(raw.entries.first { $0.label == "Save" }).number
        store.remember("search", visibleIDs: [amount])
        store.remember("other-reader")
        let token = try XCTUnwrap(store.current).token
        XCTAssertEqual(store.remembered(token, reader: "search")?.elements.count, 1)
        XCTAssertGreaterThan(store.remembered(token, reader: "other-reader")!.elements.count, 1)
        XCTAssertThrowsError(try WindowStateStore.validate(expected: XCTUnwrap(store.delivered(to: "search")), current: XCTUnwrap(store.current), ids: [save]))
        store.invalidate(AXUIElementCreateApplication(51001), scope: .properties)
        guard case .full = store.plan(full: true, offscreen: false, force: false, notifications: false) else { return XCTFail("partial read trusted missing notifications") }
    }
    func testReaderFlagSurvivesWire() throws {
        let request = try HandRequest.parse(["state", "--reader", "session-a", "--json"])
        XCTAssertEqual(try JSONDecoder().decode(HandRequest.self, from: JSONEncoder().encode(request)).reader, "session-a")
    }
}

extension WindowStateStoreTests {
    func testExactInsertionAndLayoutSearch() throws {
        let decomposed = "부산".decomposedStringWithCanonicalMapping
        XCTAssertEqual(decomposed, "부산")
        XCTAssertFalse(BackgroundTextRelay.exactText(decomposed, "부산"))
        XCTAssertTrue(BackgroundTextRelay.exactText(decomposed, decomposed))
        XCTAssertFalse(BackgroundTextRelay.exactText("서울", "서울\n"))
        XCTAssertEqual(Hands.searchText("  서울\n\t부산  18 "), "서울 부산 18")
        for alias in ["see", "list"] {
            XCTAssertEqual(try HandRequest.parse([alias]).command, "state")
        }
        XCTAssertEqual(try HandRequest.parse(["state", "--all"]).flags["full"], true)
        XCTAssertThrowsError(try HandRequest.parse(["click", "--all"]))
        XCTAssertThrowsError(try HandRequest.parse(["scroll", "down"]).validate())
    }

    // One fixture per observed command/reason pair. Counts weight the sample,
    // not independent UI runs. No window contents or original arguments retained.
    func testHistoricalPreflightShapes() throws {
        let shapes: [(String, String, Int)] = [
            ("open","name",29), ("open","refresh",3), ("open","value",1),
            ("click","missing",26), ("click","refresh",7), ("click","screenRect",3),
            ("click","modal",3), ("click","value",1), ("key","focused",12),
            ("key","refresh",3), ("key","missing",3), ("key","expanded",3),
            ("key","screenRect",2), ("key","name",2), ("key","modal",1),
            ("type","refresh",6), ("type","value",1), ("type","name",1),
            ("scroll","missing",3), ("scroll","name",1), ("select","focused",1),
            ("select","missing",1), ("set","missing",1), ("set","screenRect",1), ("hover","name",1)
        ]
        let store = WindowStateStore()
        publish(store, fixture(HandRegistry()))
        var before = try XCTUnwrap(store.current)
        before.elements[1].properties["focused"] = .observed("true", at: Date())
        let id = String(before.elements[1].id)
        var totals: [String: Int] = [:]
        for (command, reason, count) in shapes {
            let args = ["open":["example.com"], "key":["escape"], "scroll":[id,"down"],
                        "select":[id,"8"], "set":[id,"18"], "type":[id,"18"]][command] ?? [id]
            let request = HandRequest(command: command, args: args)
            try request.validate()
            var now = before
            switch reason {
            case "missing": now.elements.remove(at: 1)
            case "modal": now.elements[2].properties["role"] = .observed("AXSheet", at: Date())
            case "refresh": now.elements[1].properties["role"]?.status = .needsRefresh
            default: now.elements[1].properties[reason] = .observed("changed", at: Date())
            }
            func check(_ state: WindowState) throws {
                try WindowStateStore.validate(expected: before, current: state,
                    ids: WindowStateStore.dependencies(for: request, expected: before, current: state),
                    ignoringDialogs: WindowStateStore.browserChromeOnly(command))
            }
            if command == "open" {
                try check(now)
                totals["chrome", default: 0] += count
            } else {
                XCTAssertThrowsError(try check(now), command + reason)
                if reason == "refresh" {
                    XCTAssertTrue(WindowStateStore.sameRetryTargets(request, expected: before, fresh: before))
                    try check(before)
                }
                totals[reason == "refresh" ? "transient" : "blocked", default: 0] += count
            }
        }
        XCTAssertEqual(totals, ["chrome":33, "transient":16, "blocked":67])
    }
}
