import AppKit
import ApplicationServices

/// A numbered listing keeps the AX objects alongside their printed lines.
package struct HandState {
    package struct Entry {
        let element: AXUIElement
        let text: String
        let role: String
        let parent: AXUIElement?
        var number: Int = -1
        var parentNumber: Int?
        var label: String = ""
        var value: String = ""
        var observedValue: String? = nil
        var frame: CGRect? = nil
        var properties: [String: WindowState.Property] = [:]
        var selectionSource: AXUIElement? = nil
        var content: String { String(text.drop(while: { $0 == " " })) }
        func line() -> String {
            let indent = text.prefix { $0 == " " }
            return "\(indent)[\(number)] \(text.dropFirst(indent.count))"
        }
    }
    package var documentModification: DocumentModification.Evidence?
    package var sourceNodes: [Node] = []
    package var sourceWindow: CGRect?
    package var includesOffscreen = false
    package let entries: [Entry]
    package let omitted: Int
    package let cutShort: Bool
    /// Elements that exist but sit outside the visible area (scrolled away), counted, not listed.
    package var above = 0
    package var below = 0
    /// Some of the out-of-view count are whole sections, so it is a lower bound.
    package var partial = false

    package init(entries: [Entry], omitted: Int = 0, cutShort: Bool = false) {
        self.entries = entries
        self.omitted = omitted
        self.cutShort = cutShort
    }

    package struct Node {
        let element: AXUIElement
        let attributes: HandAttributes
        let depth: Int
    }

    package init(_ target: TargetWindow, full: Bool, registry: HandRegistry, offscreen: Bool = false) throws {
        registry.prepare(target.pid)
        WebAccess.prepare(target.pid, window: target.element, wait: 3)
        var nodes: [Node] = []
        var viewport: CGRect?
        var skippedAbove = 0, skippedBelow = 0
        var dialogDepth: Int?
        var rowsAbove = 0, rowsBelow = 0
        var cutShort = Capture.walk(target.element, budget: offscreen ? 40_000 : 5_000, seconds: offscreen ? 8 : 2.5, prioritizeWindowControls: true,
                                    skippingRows: offscreen ? nil : { rowsAbove += $0; rowsBelow += $1 }) { element, attributes, depth in
            if attributes["AXHidden"] as? Bool == true { return false }
            nodes.append(Node(element: element, attributes: attributes, depth: depth))
            if let level = dialogDepth, depth <= level { dialogDepth = nil }
            if dialogDepth == nil, Self.isDialog(attributes) { dialogDepth = depth }
            // Inside a web dialog every frame may be stale (see below); walk all of it.
            if dialogDepth != nil { return true }
            guard let frame = attributes.frame else { return true }
            if attributes.role == "AXWebArea", viewport == nil { viewport = frame; return true }
            // A container Chromium has clamped to the top or bottom edge of the page is scrolled away
            // with everything inside it; skipping it keeps long pages inside the walk's budget.
            if !offscreen, let viewport, frame.height <= 1.5,
               abs(frame.minY - viewport.maxY) <= 1.5 || abs(frame.maxY - viewport.minY) <= 1.5 || abs(frame.minY - viewport.minY) <= 1.5 {
                // A zero-height wrapper of fixed-position content, such as a consent dialog, sits on the
                // top edge too, but what it holds has real frames on screen.
                if Self.holdsShownContent(attributes.children, in: viewport) { return true }
                // A dialog that slid in keeps the clamped frame it had before the animation (Chrome 151 does
                // not move the accessibility bounds after a CSS transform), yet it is on screen.
                if Self.isDialog(attributes) || Self.holdsDialog(attributes.children) { return true }
                if abs(frame.minY - viewport.maxY) <= 1.5 { skippedBelow += 1 } else { skippedAbove += 1 }
                return false
            }
            return true
        }
        // Finder's search suggestions are a menu listed among the app's windows, not under the field;
        // list such a menu when it sits against the attached window.
        for menu in Self.floatingMenus(in: target) where !nodes.contains(where: { CFEqual($0.element, menu) }) {
            cutShort = Capture.walk(menu, budget: 200, seconds: 0.5) { element, attributes, depth in
                if attributes["AXHidden"] as? Bool == true { return false }
                nodes.append(Node(element: element, attributes: attributes, depth: depth + 1))
                return true
            } || cutShort
        }
        guard var window = nodes.first?.attributes.frame else {
            // The same message as a failed check, so the request names what already ran: Create ML's
            // Create replaced its window before the read after the click, and the click read as failed.
            throw HandError(Hands.windowUnavailableMessage, code: "window_gone")
        }
        window = Self.shownArea(window, nodes: nodes)
        // AppKit field editors (Finder rename) can be app children, absent from the window tree.
        if let editor = Self.detachedEditor(inWindow: target.element, includingInactiveOverlay: true), !nodes.contains(where: { CFEqual($0.element, editor) }) {
            cutShort = Capture.walk(editor, budget: 20, seconds: 0.2) { element, attributes, depth in
                nodes.append(Node(element: element, attributes: attributes, depth: depth + 1))
                return true
            } || cutShort
        }
        // Numbers keeps an editor alive when a sibling document becomes main/key. Its
        // AXDocument identifies what may be observed; it does not grant input ownership.
        for overlay in Self.documentFormulaEditors(inWindow: target.element) {
            cutShort = Capture.walk(overlay, budget: 40, seconds: 0.2) { element, attributes, depth in
                if attributes[kAXRoleAttribute] as? String == kAXTextAreaRole,
                   attributes[kAXSubroleAttribute] as? String == "AXFormulaTextArea",
                   !nodes.contains(where: { CFEqual($0.element, element) }) {
                    nodes.append(Node(element: element, attributes: attributes, depth: 1))
                }
                return true
            } || cutShort
        }
        // Numbers' cell comment popover names the table as its parent, but the table does not list it
        // among its children, so the walk never reaches the field that has keyboard focus.
        // Preview's new text box is unlisted twice over (text area ⊄ layout item ⊄ page);
        // walking only the topmost break missed the text area, so each lower break is walked as well.
        let links = Self.orphanedFocus(in: target, listed: nodes.map(\.element))
        if let (_, parent) = links.first {
            let at = nodes.firstIndex { CFEqual($0.element, parent) }
            let base = at.map { nodes[$0].depth + 1 } ?? 1
            var orphan: [Node] = []
            for (root, parent) in links where !orphan.contains(where: { CFEqual($0.element, root) }) {
                let under = orphan.firstIndex { CFEqual($0.element, parent) }
                let depth = under.map { orphan[$0].depth + 1 } ?? base
                var part: [Node] = []
                cutShort = Capture.walk(root, budget: 200, seconds: 0.5) { element, attributes, level in
                    if attributes["AXHidden"] as? Bool == true { return false }
                    part.append(Node(element: element, attributes: attributes, depth: depth + level))
                    return true
                } || cutShort
                orphan.insert(contentsOf: part, at: under.map { $0 + 1 } ?? orphan.count)
            }
            nodes.insert(contentsOf: orphan, at: at.map { $0 + 1 } ?? nodes.count)
        }
        // The extra walks can meet what the main walk listed: Numbers' AXParent hands back a row object the
        // table does not list, and its cells are the listed ones. A cell editor that opened
        // during the read made that row an orphan, and the repeated cells crashed glue on duplicate keys.
        nodes = Self.firstSeen(nodes) { HandRegistry.Key(element: $0.element) }
        self.init(nodes: nodes, window: window, full: full, registry: registry, cutShort: cutShort, offscreen: offscreen)
        if let document = TargetWindow.attribute(target.element, kAXDocumentAttribute) as? String,
           let url = URL(string: document), url.isFileURL {
            documentModification = DocumentModificationAX.observe(window: target.element, pid: target.pid, path: url.path)
        }
        // Skipped containers hold an unknown number of elements; the count only says there is more.
        self.above += skippedAbove + rowsAbove
        self.below += skippedBelow + rowsBelow
        self.partial = skippedAbove + skippedBelow > 0
    }

    package func affectedNumbers(_ element: AXUIElement, subtree: Bool) -> Set<Int> {
        guard let index = sourceNodes.firstIndex(where: { CFEqual($0.element, element) }) else { return [] }
        var affected = [sourceNodes[index].element]
        if subtree {
            for node in sourceNodes.dropFirst(index + 1) {
                if node.depth <= sourceNodes[index].depth { break }
                affected.append(node.element)
            }
        }
        let keys = Set(affected.map { HandRegistry.Key(element: $0) })
        return Set(entries.filter {
            keys.contains(HandRegistry.Key(element: $0.element)) ||
                $0.selectionSource.map { keys.contains(HandRegistry.Key(element: $0)) } == true
        }.map(\.number))
    }

    /// Rebuilds the normalized presentation from cached nodes; only requested nodes cross AX IPC.
    /// A structural ambiguity falls back to the regular whole-window collector.
    package func refreshing(_ changes: [(AXUIElement, WindowStateStore.Scope)], full: Bool, registry: HandRegistry,
                    attributes: (AXUIElement) -> HandAttributes = { HandAttributes($0) },
                    subtree: (AXUIElement) -> [Node]? = { element in
                        var nodes: [Node] = []
                        let cut = Capture.walk(element, budget: 5_000, seconds: 2.5) { child, attributes, depth in
                            if attributes["AXHidden"] as? Bool == true { return false }
                            nodes.append(.init(element: child, attributes: attributes, depth: depth))
                            return true
                        }
                        return cut ? nil : nodes
                    }) -> HandState? {
        guard let window = sourceWindow, !cutShort, !partial || changes.allSatisfy({ $0.1 == .properties }) else { return nil }
        var nodes = sourceNodes
        for (element, scope) in changes {
            guard let index = nodes.firstIndex(where: { CFEqual($0.element, element) }) else { return nil }
            let old = nodes[index]
            if scope == .properties {
                let fresh = attributes(element)
                guard fresh.role == old.attributes.role, fresh["AXHidden"] as? Bool != true,
                      fresh.frame == old.attributes.frame,
                      fresh.children.map({ HandRegistry.Key(element: $0) }) == old.attributes.children.map({ HandRegistry.Key(element: $0) }) else { return nil }
                nodes[index] = .init(element: element, attributes: fresh, depth: old.depth)
            } else {
                // The window and floating roots need the full collector's menu/focus discovery.
                guard index > 0, old.depth > 0, let branch = subtree(element), !branch.isEmpty,
                      CFEqual(branch[0].element, element) else { return nil }
                var end = index + 1
                while end < nodes.count && nodes[end].depth > old.depth { end += 1 }
                nodes.replaceSubrange(index..<end, with: branch.map { .init(element: $0.element, attributes: $0.attributes, depth: $0.depth + old.depth) })
            }
        }
        nodes = Self.firstSeen(nodes) { HandRegistry.Key(element: $0.element) }
        var next = HandState(nodes: nodes, window: window, full: full, registry: registry, offscreen: includesOffscreen)
        // Partial scans can reveal new offscreen nodes but cannot certify global coverage.
        next.above = max(above, next.above)
        next.below = max(below, next.below)
        next.partial = partial || next.partial
        return next
    }

    /// The window's frame, grown by what hangs past it yet is on screen. A sheet can be larger than its
    /// window (TextEdit's print sheet hangs below a small document window), and an open menu can hang
    /// below a small one (Pages' Find & Replace options). A web page's menus are content
    /// and keep their clipping.
    package static func shownArea(_ window: CGRect, nodes: [Node]) -> CGRect {
        var area = window
        var webDepth: Int?
        for node in nodes {
            if let depth = webDepth, node.depth <= depth { webDepth = nil }
            if node.attributes.role == "AXWebArea", webDepth == nil { webDepth = node.depth }
            // The Emoji & Symbols palette is a 2×14 anchor window whose content is one popover child.
            let overhangs = node.depth == 1 && ["AXSheet", kAXPopoverRole].contains(node.attributes.role)
                || webDepth == nil && node.attributes.role == kAXMenuRole
            if overhangs, let frame = node.attributes.frame { area = area.union(frame) }
        }
        return area
    }

    package static func isEmptyButton(_ attributes: HandAttributes) -> Bool {
        attributes.role == kAXButtonRole && attributes.children.isEmpty && attributes[kAXSubroleAttribute] == nil
            && [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute].allSatisfy { trim(attributes[$0]).isEmpty }
            && ["", "button"].contains(trim(attributes[kAXRoleDescriptionAttribute]).lowercased())
    }

    /// A named button, checkbox, colour well or pop-up drawn inside this frame from its left edge.
    package static func namedControl(_ attributes: HandAttributes, insideLeftOf outer: CGRect) -> Bool {
        guard [kAXButtonRole, kAXCheckBoxRole, kAXColorWellRole, kAXPopUpButtonRole].contains(attributes.role),
              !trim(attributes[kAXTitleAttribute]).isEmpty || !trim(attributes[kAXDescriptionAttribute]).isEmpty,
              let frame = attributes.frame else { return false }
        return outer.insetBy(dx: -2, dy: -2).contains(frame) && frame.minX - outer.minX <= 6
    }

    /// A short state word a button holds besides its name; a value repeating the name stays out.
    package static func buttonValueShown(_ value: String, label: String) -> Bool {
        !value.isEmpty && value.count <= 40 && !value.contains("\n") && !label.localizedCaseInsensitiveContains(value)
    }

    package static func menuMark(_ mark: String?) -> String? {
        guard let mark = mark?.trimmingCharacters(in: .whitespaces), !mark.isEmpty else { return nil }
        return mark == "-" ? "mixed" : "checked"
    }

    /// Whether any element a few levels under these children shows on screen; a clamped, scrolled-away
    /// section holds only clamped slivers.
    package static func holdsShownContent(_ children: [AXUIElement], in viewport: CGRect) -> Bool {
        var budget = 40
        func shown(_ elements: [AXUIElement], depth: Int) -> Bool {
            for element in elements.prefix(8) {
                guard budget > 0 else { return false }
                budget -= 1
                if let frame = frame(element) {
                    let visible = frame.intersection(viewport)
                    if !visible.isNull, visible.width >= 2, visible.height >= 2 { return true }
                }
                if depth < 3, shown((TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [], depth: depth + 1) { return true }
            }
            return false
        }
        return shown(children, depth: 1)
    }

    /// Zero-size controls laid out in a row inside a drawn parent, each reporting only its left edge:
    /// the part of the parent from that edge to the next one. Nil unless every child is such a control.
    package static func slice(of index: Int, among children: [Int], in parent: Node, nodes: [Node]) -> CGRect? {
        let controls: Set<String> = [kAXPopUpButtonRole, kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole,
                                     kAXTextFieldRole, "AXComboBox", kAXMenuButtonRole]
        guard let outer = parent.attributes.frame, parent.attributes.role != kAXScrollBarRole,
              children.count == parent.attributes.children.count, children.count > 1 else { return nil }
        let bounds = outer.insetBy(dx: -1, dy: -1)
        var edges: [CGFloat] = []
        for child in children {
            let attributes = nodes[child].attributes
            guard controls.contains(attributes.role), let frame = attributes.frame,
                  frame.width < 0.5 || frame.height < 0.5, bounds.contains(frame.origin),
                  edges.last.map({ frame.minX > $0 + 1 }) ?? true else { return nil }
            edges.append(frame.minX)
        }
        guard let position = children.firstIndex(of: index) else { return nil }
        let left = max(edges[position], outer.minX)
        let right = position + 1 < edges.count ? edges[position + 1] : outer.maxX
        return CGRect(x: left, y: outer.minY, width: right - left, height: outer.height)
    }

    package static func isDialog(_ attributes: HandAttributes) -> Bool {
        let subrole = attributes[kAXSubroleAttribute] as? String
        return attributes.role == kAXGroupRole && (subrole == "AXApplicationDialog" || subrole == "AXApplicationAlertDialog")
    }

    package static func holdsDialog(_ children: [AXUIElement]) -> Bool {
        var budget = 60
        func search(_ elements: [AXUIElement], depth: Int) -> Bool {
            for element in elements.prefix(6) {
                guard budget > 0 else { return false }
                budget -= 1
                if isDialog(HandAttributes(element)) { return true }
                if depth < 6, search((TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [], depth: depth + 1) { return true }
            }
            return false
        }
        return search(children, depth: 1)
    }

    /// Depth follows listed ancestors; unlabeled containers never consume a number.
    /// With `offscreen`, elements scrolled out of view are listed too, marked, for search.
    package init(nodes: [Node], window: CGRect, full: Bool, registry: HandRegistry, cutShort: Bool = false, offscreen: Bool = false) {
        var above = 0, below = 0
        // The Emoji & Symbols palette says AXFocused on every character button (2,693 of 2,709).
        // When several claim focus, believe the app's focused element.
        let claims = nodes.filter { $0.attributes[kAXFocusedAttribute] as? Bool == true }
        var pid: pid_t = 0
        let appFocused = claims.count > 1 && AXUIElementGetPid(claims[0].element, &pid) == .success
            ? Self.element(TargetWindow.attribute(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute)) : nil
        let focused = { (element: AXUIElement) in claims.count == 1 || appFocused.map { CFEqual($0, element) } == true }
        var imageLabels: [Int: String] = [:]
        var wrappers = Set<Int>()
        var rawStack: [Int] = []
        var rawParents: [Int: Int] = [:]
        var rawChildren: [Int: [Int]] = [:]
        for (index, node) in nodes.enumerated() {
            while let last = rawStack.last, nodes[last].depth >= node.depth { rawStack.removeLast() }
            if let parent = rawStack.last {
                rawParents[index] = parent
                rawChildren[parent, default: []].append(index)
                if nodes[parent].attributes.children.count == 1, node.attributes.role == kAXImageRole {
                    imageLabels[parent] = Self.trim(node.attributes[kAXDescriptionAttribute])
                }
                // A SwiftUI toolbar item is a button wrapping one button of the same name (Print Center);
                // both press the same thing, so list only the inner one.
                func named(_ attributes: HandAttributes) -> String {
                    let title = Self.trim(attributes[kAXTitleAttribute])
                    return title.isEmpty ? Self.trim(attributes[kAXDescriptionAttribute]) : title
                }
                let outer = nodes[parent].attributes, inner = node.attributes
                if outer.children.count == 1, outer.role == kAXButtonRole, inner.role == kAXButtonRole,
                   !named(inner).isEmpty, named(inner) == named(outer) {
                    wrappers.insert(parent)
                }
            }
            rawStack.append(index)
        }
        // Preview's markup bar puts each tool and its arrow inside an unnamed, empty button.
        // Pressing that button through accessibility does nothing; the named tool it covers opens the
        // same menu. List only the tool.
        for siblings in rawChildren.values {
            for index in siblings where Self.isEmptyButton(nodes[index].attributes) {
                guard let outer = nodes[index].attributes.frame else { continue }
                if siblings.contains(where: { $0 != index && Self.namedControl(nodes[$0].attributes, insideLeftOf: outer) }) {
                    wrappers.insert(index)
                }
            }
        }
        var entries: [Entry] = []
        var listed: [(depth: Int, index: Int, clip: CGRect)] = []
        // Text siblings can together echo a control's label even when neither does alone.
        struct Siblings: Hashable { let parent: Int; let rawParent: Int }
        var siblings: [Siblings: [Int]] = [:]
        var invisibleScrollDepth: Int?
        var webDepth: Int?, dialogDepth: Int?
        // A list row without a title is not listed itself, so its selection was lost: the Fonts panel's
        // selected family, Finder's selected file. What is listed in its first part that lists
        // anything (a cell, usually) says so — the Fonts panel's cell holds an "Aa" sample before the name.
        var rowSelection: (depth: Int, value: Bool, at: Date, element: AXUIElement)?
        var selectedRowMarked = false
        var rowSelections: [HandRegistry.Key: (value: Bool, at: Date, element: AXUIElement)] = [:]
        for (index, node) in nodes.enumerated() {
            if let depth = invisibleScrollDepth {
                if node.depth > depth { continue }
                invisibleScrollDepth = nil
            }
            if let row = rowSelection, node.depth <= row.depth || (node.depth == row.depth + 1 && selectedRowMarked) { rowSelection = nil }
            if node.attributes.role == kAXRowRole, let selected = node.attributes[kAXSelectedAttribute] as? Bool,
               Self.trim(node.attributes[kAXTitleAttribute]).isEmpty, !wrappers.contains(index) {
                rowSelection = (node.depth, selected, node.attributes.observedAt, node.element)
                selectedRowMarked = false
            } else if node.attributes.role == kAXGroupRole, let parent = rawParents[index],
                      nodes[parent].attributes.role == kAXListRole,
                      let selected = nodes[parent].attributes[kAXSelectedChildrenAttribute] as? [AXUIElement] {
                rowSelection = (node.depth, selected.contains { CFEqual($0, node.element) },
                                nodes[parent].attributes.observedAt, nodes[parent].element)
                selectedRowMarked = false
            }
            if let depth = webDepth, node.depth <= depth { webDepth = nil }
            if let depth = dialogDepth, node.depth <= depth { dialogDepth = nil }
            let inWeb = webDepth != nil
            if node.attributes.role == "AXWebArea" { webDepth = node.depth }
            // A web dialog and everything in it count as shown, whatever frame Chromium reports for them.
            if inWeb, dialogDepth == nil, Self.isDialog(node.attributes) { dialogDepth = node.depth }
            let inDialog = dialogDepth != nil
            while let last = listed.last, last.depth >= node.depth { listed.removeLast() }
            if wrappers.contains(index) { continue }
            let attributes = node.attributes
            let role = attributes.role
            let title = Self.trim(attributes[kAXTitleAttribute])
            let description = Self.trim(attributes[kAXDescriptionAttribute])
            let rawParentRole = rawParents[index].map { nodes[$0].attributes.role }
            let tab = role == "AXTab" || (role == kAXRadioButtonRole && rawParentRole == "AXTabGroup")
            let name: String?
            if tab { name = "tab" }
            else {
                switch role {
                case kAXWindowRole: name = "window"
                case kAXSheetRole: name = "sheet"
                // Pages' Track Changes switch is a button with subrole AXSwitch and value 1/0;
                // listed as a button it lost its on/off state. SwiftUI toggles already come as checkboxes.
                case kAXButtonRole: name = attributes[kAXSubroleAttribute] as? String == "AXSwitch" ? "checkbox" : "button"
                case "AXLink": name = "link"
                case kAXTextFieldRole, "AXSecureTextField": name = "textfield"
                case kAXTextAreaRole: name = "textarea"
                case "AXComboBox": name = "combobox"
                case "AXDisclosureTriangle": name = "disclosure"
                case kAXCheckBoxRole: name = "checkbox"
                case kAXRadioButtonRole: name = "radio"
                case kAXPopUpButtonRole: name = "popup"
                case kAXMenuRole: name = "menu"
                case kAXMenuItemRole: name = "menuitem"
                case kAXSliderRole: name = "slider"
                // A date picker's own stepper reads 0.5 whatever the date; its arrows stay listed under the picker.
                case kAXIncrementorRole: name = rawParentRole == DateTimeValue.role ? nil : "stepper"
                case DateTimeValue.role: name = "datetime"
                // TextEdit's Table panel colour wells were left out entirely; pressing one opens Colors.
                case kAXColorWellRole: name = "colorwell"
                case kAXProgressIndicatorRole, kAXLevelIndicatorRole: name = "progress"
                case kAXMenuButtonRole: name = "button"
                case kAXCellRole: name = title.isEmpty ? nil : "cell"
                // An unnamed row can own the action while its cells only expose text.
                // Keep that exact action target visible instead of leaving only its label.
                case kAXRowRole: name = title.isEmpty && !Self.pressable(node.element) ? nil : "row"
                case "AXHeading": name = "heading"
                case kAXStaticTextRole: name = "text"
                case kAXImageRole: name = description.isEmpty && title.isEmpty ? nil : "image"
                case kAXScrollAreaRole: name = "scrollarea"
                // SwiftUI can leave a row's label as an unknown element that only has a description
                // (Print Center's sidebar "All Jobs, 0 jobs pending").
                // The Emoji & Symbols search results are pressable unknown elements.
                case "AXUnknown": name = !inWeb && !description.isEmpty ? (Self.pressable(node.element) ? "button" : "text") : nil
                case kAXGroupRole:
                    // A web dialog (role=dialog, cookie and consent prompts) usually covers the page: say so.
                    // Browser chrome uses the same subrole for its infobars, which are not that.
                    if inWeb, Self.isDialog(attributes) { name = "dialog" }
                    else { name = title.isEmpty && description.isEmpty ? nil : "group" }
                default: name = nil
                }
            }
            guard let name, attributes["AXHidden"] as? Bool != true,
                  var frame = attributes.frame else { continue }
            // Accessibility Inspector's Device pop-up reports 0×0 while the list wrapping only it is drawn
            // around it; take the wrapper's frame. Once a process is chosen the list holds
            // Device and Process, both 0×0 at their left edges; each takes its slice of the list. Zero-size
            // parts beside drawn ones (FileMerge's scroll bar arrows) stay collapsed; a closed submenu
            // (0×0, the only child of its menu item) is not a control and stays hidden.
            if !inWeb, ["popup", "button", "checkbox", "radio", "textfield", "combobox"].contains(name), frame.width < 0.5 || frame.height < 0.5, let parent = rawParents[index],
               let outer = nodes[parent].attributes.frame, outer.width >= 2, outer.height >= 2 {
                if nodes[parent].attributes.children.count == 1 {
                    frame = outer
                } else if let slice = Self.slice(of: index, among: rawChildren[parent] ?? [], in: nodes[parent], nodes: nodes) {
                    frame = slice
                }
            }
            // A native menu is drawn in a window of its own, so the scroll area it hangs off (a text
            // view's context menu, TextEdit) does not clip it.
            let clip = name == "menu" && !inWeb ? frame : listed.last?.clip ?? window
            let visible = frame.intersection(clip)
            // Chromium reports elements scrolled out of view with frames clamped to the edge of the
            // viewport, one point thick (measured), so a sliver is not on screen.
            let shown = inDialog || (!visible.isNull && visible.width >= 2 && visible.height >= 2)
            if !shown {
                if name == "scrollarea", !offscreen { invisibleScrollDepth = node.depth }
                // A closed submenu (TextEdit's context menu > Font) sits off screen until
                // its item is hovered; scrolling never brings it in, so it is not "above" or "below".
                if name == "menu", !inWeb, !offscreen {
                    invisibleScrollDepth = node.depth
                    continue
                }
                // A zero-size native part (FileMerge's scroll bar arrows, 0×0 on a modern scroller)
                // is collapsed, not scrolled away.
                let collapsed = !inWeb && (frame.width < 0.5 || frame.height < 0.5)
                if !offscreen {
                    if name != "scrollarea", name != "group", !collapsed {
                        if frame.maxY <= clip.minY + 1.5 { above += 1 } else { below += 1 }
                    }
                    continue
                }
            }
            var label = title.isEmpty ? description : title
            // A menu separator is an untitled, disabled, 11-point item (Pages' text menu);
            // it has no action and no text, and printed as "menuitem disabled" it read like a control.
            if name == "menuitem", !inWeb, label.isEmpty, frame.height <= 12,
               attributes[kAXEnabledAttribute] as? Bool == false { continue }
            if tab { label = label.replacingOccurrences(of: #" - [^-]+ - [\d.,]+ ?[KMGT]?B$"#, with: "", options: .regularExpression) }
            let rawValue = attributes[kAXValueAttribute]
            let secure = attributes.secure
            // A state/diff is part of action replies too; redact before quoting or shortening it.
            let value: Any? = secure ? (rawValue as? String).map(HandLog.secret)
                : name == "datetime" ? DateTimeValue.shown(value: rawValue, components: attributes[DateTimeValue.componentsAttribute]) : rawValue
            if name == "text" || name == "heading", let string = value as? String, !string.isEmpty {
                let shown = Self.trim(string)
                // SwiftUI text can carry its content in the description and a tag in the value
                // (Clock laps: "Lap 2, 1.85 seconds, …" + "Fastest"); the value alone would hide the row.
                if name == "text", !label.isEmpty, !shown.isEmpty, !label.contains(shown), !shown.contains(label) {
                    label += " · " + shown
                } else {
                    label = shown
                }
            }
            if name == "image" { label = description.isEmpty ? title : description }
            // Numbers marks a broken formula cell only in its help ("Formula error: …"); the label
            // just says "Formula result", and the picture shows a warning icon.
            if name == "cell" {
                let help = Self.trim(attributes[kAXHelpAttribute])
                if !help.isEmpty, !label.contains(help) { label += " · " + String(help.prefix(160)) }
            }
            if (name == "button" || name == "link"), label.isEmpty {
                // Pages' paragraph style rows carry the style name only in the value; the help is the
                // same "Press to apply the selected style." on every row.
                label = name == "button" ? Self.trim(value as? String) : ""
                if label.isEmpty { label = Self.trim(attributes[kAXHelpAttribute]) }
                if label.isEmpty {
                    let specific = Self.trim(attributes[kAXRoleDescriptionAttribute])
                    if specific.lowercased() != name { label = specific }
                }
                if label.isEmpty, name == "link" {
                    let url = (attributes["AXURL"] as? URL) ?? (attributes["AXURL"] as? String).flatMap(URL.init(string:))
                    if let url, let host = url.host { label = String(("→ " + host + url.path).prefix(60)) }
                }
                if label.isEmpty, name == "button" { label = imageLabels[index] ?? "" }
                if label.isEmpty, name == "button" {
                    var actions: CFArray?
                    AXUIElementCopyActionNames(node.element, &actions)
                    label = Self.customActionName((actions as? [String]) ?? []) ?? ""
                }
            }
            if name == "text", label.isEmpty { continue }
            let parent = listed.last.map { entries[$0.index] }
            let echoes = parent.map { Self.echoRoles.contains($0.role) } ?? false
            if echoes, name == "text", let parentIndex = listed.last?.index {
                siblings[Siblings(parent: parentIndex, rawParent: rawParents[index] ?? -1), default: []].append(entries.count)
            }
            var text = String(repeating: "  ", count: listed.count) + name
            let printedLabel = name == "text" && label.count > 200 ? String(label.prefix(200)) + "…" : label
            if !printedLabel.isEmpty { text += " " + Self.quote(printedLabel) }
            if Self.fields.contains(name) {
                let fieldValue = value as? String ?? ""
                text += " value=" + Self.quote(Self.shownFieldValue(fieldValue))
                let placeholder = Self.trim(attributes["AXPlaceholderValue"])
                if fieldValue.isEmpty, !placeholder.isEmpty { text += " placeholder=" + Self.quote(placeholder) }
            } else if name == "datetime", let current = value as? String {
                text += " value=" + Self.quote(current)
            } else if name == "slider" || name == "stepper" || name == "progress" || name == "colorwell", let value {
                let shown = (value as? NSNumber).map { Self.shownNumber($0) } ?? "\(value)"
                text += " value=" + Self.quote(shown)
            }
            else if name == "button", let current = value as? String, Self.buttonValueShown(Self.trim(current), label: label) {
                // Xcode's gutter test diamonds say "Passed" or "Failed" only in their value.
                text += " value=" + Self.quote(Self.trim(current))
            }
            else if name == "popup", let current = value as? String, !Self.trim(current).isEmpty, Self.trim(current) != label {
                // A select shows its current choice as its value.
                text += " value=" + Self.quote(Self.trim(current))
            }
            // A toggle beside the name (the Fonts panel's "favorite", Finder's folder disclosure) keeps its own state.
            let representsRow = !["checkbox", "radio", "disclosure"].contains(name) && (rowSelection.map { node.depth > $0.depth } ?? false)
            let selected: Bool
            if representsRow, let row = rowSelection {
                selectedRowMarked = true
                selected = row.value || attributes[kAXSelectedAttribute] as? Bool == true || (tab && (value as? NSNumber)?.boolValue == true)
                rowSelections[HandRegistry.Key(element: node.element)] = (row.value, row.at, row.element)
            } else { selected = attributes[kAXSelectedAttribute] as? Bool == true || (tab && (value as? NSNumber)?.boolValue == true) }
            if selected { text += " selected" }
            if name == "checkbox", (value as? NSNumber)?.intValue == 2 { text += " mixed" }
            else if name == "checkbox" || name == "radio", (value as? NSNumber)?.boolValue == true { text += " checked" }
            // A menu item's tick is its mark character (Pages' "Match Case"); "-" marks a mixed state.
            else if name == "menuitem", let mark = Self.menuMark(attributes[kAXMenuItemMarkCharAttribute] as? String) { text += " " + mark }
            if attributes[kAXFocusedAttribute] as? Bool == true, focused(node.element) { text += " focused" }
            // Chromium reports AXExpanded=false on nearly every web element; only say "collapsed" where opening is the action.
            if let expanded = attributes["AXExpanded"] as? Bool {
                if expanded { text += " expanded" }
                else if Self.collapsible.contains(name) { text += " collapsed" }
            }
            if attributes[kAXEnabledAttribute] as? Bool == false { text += " disabled" }
            if let edited = attributes.edited { text += " edited=\(edited)" }
            if !shown { text += " offscreen" }
            entries.append(Entry(element: node.element, text: text, role: role, parent: parent?.element,
                                 label: label, value: (value as? String) ?? (value as? NSNumber).map { $0.stringValue } ?? "",
                                 observedValue: secure ? nil : (value as? String) ?? (value as? NSNumber)?.stringValue, frame: frame))
            listed.append((node.depth, entries.count - 1, name == "scrollarea" ? visible : clip))
        }
        // Preview's Adjust Color sliders and Adjust Size fields have no title and no title element; the
        // only name is a "Exposure:" text on the same row to their left.
        for index in entries.indices where entries[index].label.isEmpty && Self.captioned.contains(entries[index].role) {
            guard let frame = entries[index].frame else { continue }
            let texts = entries.filter { $0.role == kAXStaticTextRole && $0.parent.map { p in entries[index].parent.map { CFEqual(p, $0) } ?? false } == true }
            let framed = texts.compactMap { text in text.frame.map { (label: text.label, frame: $0) } }
            // System Settings right-aligns a pop-up 200+ pt from its label ("Dock position on screen");
            // when the row holds just that text and this control, the distance does not matter.
            let alone = { () -> String? in
                let others = entries.filter { $0.role != kAXStaticTextRole && !CFEqual($0.element, entries[index].element)
                    && $0.parent.map { p in entries[index].parent.map { CFEqual(p, $0) } ?? false } == true
                    && $0.frame.map { abs($0.midY - frame.midY) <= 4 } == true }
                return others.isEmpty ? Self.loneRowCaption(for: frame, among: framed) : nil
            }
            guard let caption = Self.rowCaption(for: frame, among: framed) ?? Self.aboveCaption(for: frame, among: framed) ?? alone() else { continue }
            let entry = entries[index]
            let indent = entry.text.prefix { $0 == " " }
            let rest = entry.text.dropFirst(indent.count)
            let word = rest.prefix { $0 != " " }
            entries[index] = Entry(element: entry.element, text: indent + word + " " + Self.quote(caption) + rest.dropFirst(word.count),
                                   role: entry.role, parent: entry.parent, label: caption, value: entry.value,
                                   observedValue: entry.observedValue, frame: entry.frame)
        }
        // TextEdit's Table panel lists the Columns stepper before the Rows stepper, both unnamed, right
        // after the "Rows" text; a stepper takes the name of the field just left of it.
        // The Colors panel's value fields ("50%") sit just right of their named sliders the same way.
        for index in entries.indices where entries[index].label.isEmpty &&
            (entries[index].role == kAXIncrementorRole || entries[index].role == kAXTextFieldRole) {
            guard let frame = entries[index].frame else { continue }
            let owner = entries[index].role == kAXIncrementorRole ? kAXTextFieldRole : kAXSliderRole
            let fields = entries.filter { $0.role == owner && !$0.label.isEmpty
                && $0.parent.map { p in entries[index].parent.map { CFEqual(p, $0) } ?? false } == true }
            guard let name = Self.stepperField(for: frame, among: fields.compactMap { field in field.frame.map { (field.label, $0) } }) else { continue }
            let entry = entries[index]
            let indent = entry.text.prefix { $0 == " " }
            let rest = entry.text.dropFirst(indent.count)
            let word = rest.prefix { $0 != " " }
            entries[index] = Entry(element: entry.element, text: indent + word + " " + Self.quote(name) + rest.dropFirst(word.count),
                                   role: entry.role, parent: entry.parent, label: name, value: entry.value,
                                   observedValue: entry.observedValue, frame: entry.frame)
        }
        // System Settings' app lists (Screen Recording, Login Items) put the app name at the left of a table
        // cell and its switch 350 pt to the right, both unnamed in AX. A cell holding one text
        // and one unnamed checkbox is a labelled row; anything busier names nothing.
        // Login Items' background list is one flat group: per row a name, a subtitle under it, an info
        // toggle and the switch at the far right. A switch's label is the text that starts its row.
        for index in entries.indices where entries[index].label.isEmpty && entries[index].role == kAXCheckBoxRole {
            var name = Self.cellTextCaption(of: entries[index].element)
            if name == nil, TargetWindow.attribute(entries[index].element, kAXSubroleAttribute) as? String == "AXSwitch",
               let frame = entries[index].frame {
                let texts = entries.filter { $0.role == kAXStaticTextRole && $0.parent.map { p in entries[index].parent.map { CFEqual(p, $0) } ?? false } == true }
                name = Self.switchCaption(for: frame, among: texts.compactMap { text in text.frame.map { (label: text.label, frame: $0) } })
            }
            guard let name else { continue }
            let entry = entries[index]
            let indent = entry.text.prefix { $0 == " " }
            let rest = entry.text.dropFirst(indent.count)
            let word = rest.prefix { $0 != " " }
            entries[index] = Entry(element: entry.element, text: indent + word + " " + Self.quote(name) + rest.dropFirst(word.count),
                                   role: entry.role, parent: entry.parent, label: name, value: entry.value,
                                   observedValue: entry.observedValue, frame: entry.frame)
        }
        // GarageBand's project chooser shows each template as an unnamed thumbnail button with its name
        // ("Empty Project") under it, both inside one item of a collection list.
        for index in entries.indices where entries[index].label.isEmpty && entries[index].role == kAXButtonRole {
            guard let frame = entries[index].frame, let item = Self.collectionItem(of: entries[index].element),
                  let name = Self.tileCaption(for: frame, among: Self.texts(in: item)) else { continue }
            let entry = entries[index]
            let indent = entry.text.prefix { $0 == " " }
            let rest = entry.text.dropFirst(indent.count)
            let word = rest.prefix { $0 != " " }
            entries[index] = Entry(element: entry.element, text: indent + word + " " + Self.quote(name) + rest.dropFirst(word.count),
                                   role: entry.role, parent: entry.parent, label: name, value: entry.value,
                                   observedValue: entry.observedValue, frame: entry.frame)
        }
        // TextEdit's settings put two "Change..." buttons under one parent, one per font row;
        // the list alone cannot tell them apart. A button whose name a sibling button
        // shares gets its row's caption as row="…"; its name stays as the app gives it.
        for index in entries.indices where entries[index].role == kAXButtonRole && !entries[index].label.isEmpty {
            guard let frame = entries[index].frame else { continue }
            let sameParent = { (other: Entry) in other.parent.map { p in entries[index].parent.map { CFEqual(p, $0) } ?? false } == true }
            guard entries.contains(where: { $0.role == kAXButtonRole && $0.label == entries[index].label
                && !CFEqual($0.element, entries[index].element) && sameParent($0) }) else { continue }
            let texts = entries.filter { $0.role == kAXStaticTextRole && sameParent($0) }
            // Disk Utility's sidebar gives every mounted volume an "Eject" button in the volume's own cell;
            // the form-caption rule named only "TimeMachine", 76 pt to the left. A cell
            // holding one text and the button names it first.
            guard let caption = Self.cellTextCaption(of: entries[index].element)
                    ?? Self.rowCaption(for: frame, among: texts.compactMap { text in text.frame.map { (label: text.label, frame: $0) } }),
                  caption != entries[index].label else { continue }
            let entry = entries[index]
            guard let text = Self.rowTagged(entry.text, label: entry.label, caption: caption) else { continue }
            entries[index] = Entry(element: entry.element, text: text,
                                   role: entry.role, parent: entry.parent, label: entry.label, value: entry.value,
                                   observedValue: entry.observedValue, frame: entry.frame)
        }
        var dropped = Set<Int>()
        let byElement = Dictionary(uniqueKeysWithValues: entries.enumerated().map { (HandRegistry.Key(element: $0.element.element), $0.offset) })
        for (index, entry) in entries.enumerated() where entry.role == kAXStaticTextRole || entry.role == kAXImageRole {
            if let parent = entry.parent.flatMap({ byElement[HandRegistry.Key(element: $0)] }),
               Self.echoRoles.contains(entries[parent].role), !entry.label.isEmpty,
               entries[parent].label.contains(entry.label) { dropped.insert(index) }
        }
        for (group, indices) in siblings {
            if indices.map({ entries[$0].label }).joined(separator: " ") == entries[group.parent].label { dropped.formUnion(indices) }
        }
        entries = entries.enumerated().filter { !dropped.contains($0.offset) }.map(\.element)
        let observedAttributes = Dictionary(nodes.map { (HandRegistry.Key(element: $0.element), $0.attributes) }, uniquingKeysWith: { first, _ in first })
        for i in entries.indices {
            guard let a = observedAttributes[HandRegistry.Key(element: entries[i].element)] else { continue }
            let observedAt = a.observedAt
            let secure = a.secure
            var properties: [String: WindowState.Property] = [
                "role": .observed(entries[i].role, at: observedAt),
                "subrole": .observed(a[kAXSubroleAttribute] as? String, at: observedAt),
                "name": .observed(entries[i].label, at: observedAt),
                "value": .observed(secure ? nil : entries[i].observedValue, at: observedAt),
                "editing": .unknown(), "actions": .unknown()
            ]
            properties["edited"] = .observed(a.edited.map { String($0) }, at: observedAt, source: "AXEdited")
            for (key, attribute) in [("selected", kAXSelectedAttribute), ("focused", kAXFocusedAttribute), ("enabled", kAXEnabledAttribute), ("expanded", "AXExpanded")] {
                properties[key] = .observed((a[attribute] as? Bool).map { $0 ? "true" : "false" }, at: observedAt)
            }
            if let row = rowSelections[HandRegistry.Key(element: entries[i].element)] {
                // A filename's own AXSelected changes with active highlighting (Finder).
                // Match the listing's element-or-row selection, retaining the row separately
                // so a real row change is still rejected when the child remains highlighted.
                let selected = row.value || a[kAXSelectedAttribute] as? Bool == true
                properties["selected"] = .observed(selected ? "true" : "false", at: min(observedAt, row.at), source: "AX element or containing row")
                properties["rowSelected"] = .observed(row.value ? "true" : "false", at: row.at, source: "AX containing row or list")
                entries[i].selectionSource = row.element
            }
            if let frame = entries[i].frame {
                properties["screenRect"] = .observed("\(frame.minX),\(frame.minY),\(frame.width),\(frame.height)", at: observedAt)
            }
            entries[i].properties = properties
        }
        registry.assign(&entries)
        self.cutShort = cutShort
        omitted = full ? 0 : max(0, entries.count - 400)
        self.entries = full ? entries : Array(entries.prefix(400))
        sourceNodes = nodes
        sourceWindow = window
        includesOffscreen = offscreen
        self.above = above
        self.below = below
    }

    private static let fields: Set<String> = ["textfield", "textarea", "combobox"]
    // Grapher's Inspector puts "Color:" left of its area colour well, the well's only name.
    private static let captioned: Set<String> = [kAXSliderRole, kAXTextFieldRole, kAXPopUpButtonRole, kAXComboBoxRole, kAXColorWellRole]

    /// The caption of an unnamed control: the nearest text ending in a colon that sits on the control's row
    /// (centres within 4 pt) and ends at most 120 pt to its left. Returned without the colon.
    /// Without a colon, a text counts only when it starts its row and reads as words, not a value: Pages'
    /// "Before Paragraph" and "After Paragraph" fields had no other name.
    package static func rowCaption(for frame: CGRect, among texts: [(label: String, frame: CGRect)]) -> String? {
        let row = texts.filter { abs($0.frame.midY - frame.midY) <= 4 }
        let candidates = row.filter { text in
            let label = text.label.trimmingCharacters(in: .whitespaces)
            guard label.count > 1, label.count <= 40,
                  text.frame.maxX <= frame.minX + 2, frame.minX - text.frame.maxX <= 120 else { return false }
            if label.hasSuffix(":") { return true }
            return label.first.map { $0.isLetter && !$0.isLowercase } == true
                && !label.contains(where: \.isNumber)
                && !row.contains { $0.frame.maxX <= text.frame.minX + 2 }
        }
        guard let nearest = candidates.max(by: { $0.frame.maxX < $1.frame.maxX }) else { return nil }
        let label = nearest.label.trimmingCharacters(in: .whitespaces)
        return (label.hasSuffix(":") ? String(label.dropLast()) : label).trimmingCharacters(in: .whitespaces)
    }
    /// The one text beside a control in its table cell or row, when the control is the cell's only other
    /// control (icons do not count).
    package static func cellTextCaption(of element: AXUIElement) -> String? {
        guard let cell = Self.element(TargetWindow.attribute(element, kAXParentAttribute)),
              [kAXCellRole, kAXRowRole].contains(TargetWindow.attribute(cell, kAXRoleAttribute) as? String ?? ""),
              let children = TargetWindow.attribute(cell, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        let roles = children.map { TargetWindow.attribute($0, kAXRoleAttribute) as? String ?? "" }
        let texts = zip(children, roles).filter { $0.1 == kAXStaticTextRole }.map { Self.trim(TargetWindow.attribute($0.0, kAXValueAttribute)) }
        return cellCaption(texts: texts, others: roles.filter { $0 != kAXStaticTextRole && $0 != kAXImageRole }.count)
    }
    /// The name a lone checkbox takes from its table cell: exactly one non-empty text, and the checkbox the
    /// only other control (icons do not count).
    package static func cellCaption(texts: [String], others: Int) -> String? {
        guard others == 1, texts.count == 1, let text = texts.first, !text.isEmpty, text.count <= 60 else { return nil }
        return text
    }
    /// A switch's label: the text that starts the switch's row (centres within 4 pt) and ends left of it,
    /// however far. System Settings lays out every switch row as label at the left, switch at the right.
    package static func switchCaption(for frame: CGRect, among texts: [(label: String, frame: CGRect)]) -> String? {
        let row = texts.filter { abs($0.frame.midY - frame.midY) <= 4 && $0.frame.maxX <= frame.minX + 2 }
        guard let first = row.min(by: { $0.frame.minX < $1.frame.minX }) else { return nil }
        let label = first.label.trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty, label.count <= 60 else { return nil }
        return label.hasSuffix(":") ? String(label.dropLast()).trimmingCharacters(in: .whitespaces) : label
    }
    /// A listed button line with row="caption" right after its name; nil when the line does not start
    /// with that button name or is already tagged.
    package static func rowTagged(_ text: String, label: String, caption: String) -> String? {
        let indent = text.prefix { $0 == " " }
        let head = indent + "button " + quote(label)
        guard text.hasPrefix(head), !text.dropFirst(head.count).hasPrefix(" row=") else { return nil }
        return head + " row=" + quote(caption) + text.dropFirst(head.count)
    }
    /// The label of a control alone on its row with one text to its left that reads as words.
    package static func loneRowCaption(for frame: CGRect, among texts: [(label: String, frame: CGRect)]) -> String? {
        let row = texts.filter { abs($0.frame.midY - frame.midY) <= 4 }
        guard row.count == 1, row[0].frame.maxX <= frame.minX + 2 else { return nil }
        let label = row[0].label.trimmingCharacters(in: .whitespaces)
        guard label.count > 1, label.count <= 60, label.first.map({ $0.isLetter && !$0.isLowercase }) == true,
              !label.hasSuffix("."), !label.contains(where: \.isNumber) else { return nil }
        return label.hasSuffix(":") ? String(label.dropLast()).trimmingCharacters(in: .whitespaces) : label
    }
    /// Font Book's text size buttons have no title, description or help; their only name is the one
    /// custom action they carry ("Name:Decrease Font Size\nTarget:…\nSelector:…"). With more
    /// than one custom action none of them is the button's name.
    package static func customActionName(_ actions: [String]) -> String? {
        let named = actions.filter { $0.hasPrefix("Name:") }
        guard named.count == 1, let line = named[0].split(separator: "\n").first else { return nil }
        let name = line.dropFirst("Name:".count).trimmingCharacters(in: .whitespaces)
        return name.isEmpty || name.count > 60 ? nil : name
    }
    /// The named field a stepper belongs to: on its row (centres within 4 pt), ending at most 12 pt to its left.
    package static func stepperField(for frame: CGRect, among fields: [(label: String, frame: CGRect)]) -> String? {
        fields.filter { abs($0.frame.midY - frame.midY) <= 4 && $0.frame.maxX <= frame.minX + 2 && frame.minX - $0.frame.maxX <= 12 }
            .max(by: { $0.frame.maxX < $1.frame.maxX })?.label
    }

    /// The caption of an unnamed control from the text just above it: Finder's Info window puts
    /// "Name & Extension:" over its name field and Keynote's Animate pane "Delivery" over its pop-up.
    /// The text must start at the control's left edge or a disclosure's width inside it,
    /// end at most 8 pt above it, be no wider than it and read as words. A collapsed Info section left
    /// "Fetching…" at the same spot, so a status text ending in an ellipsis never counts, and two
    /// candidates name nothing.
    /// The item of a collection list (AppKit NSCollectionView) that holds `element`, at most three levels up.
    package static func collectionItem(of element: AXUIElement) -> AXUIElement? {
        var node = element
        for _ in 0..<3 {
            guard let parent = Self.element(TargetWindow.attribute(node, kAXParentAttribute)) else { return nil }
            if TargetWindow.attribute(parent, kAXRoleAttribute) as? String == kAXListRole,
               ["AXSectionList", "AXCollectionList"].contains(TargetWindow.attribute(parent, kAXSubroleAttribute) as? String ?? "") {
                return node
            }
            node = parent
        }
        return nil
    }

    /// The texts inside a collection item, with their frames.
    package static func texts(in item: AXUIElement) -> [(label: String, frame: CGRect)] {
        var found: [(label: String, frame: CGRect)] = []
        func walk(_ node: AXUIElement, _ depth: Int) {
            guard depth < 4, found.count < 8 else { return }
            for child in TargetWindow.attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                if TargetWindow.attribute(child, kAXRoleAttribute) as? String == kAXStaticTextRole, let frame = frame(child) {
                    let label = trim(TargetWindow.attribute(child, kAXValueAttribute))
                    if !label.isEmpty { found.append((label, frame)) }
                }
                walk(child, depth + 1)
            }
        }
        walk(item, 0)
        return found
    }

    /// A tile's caption: the one text that starts within 16 pt under the button and is centred under it.
    package static func tileCaption(for frame: CGRect, among texts: [(label: String, frame: CGRect)]) -> String? {
        let below = texts.filter { text in
            text.frame.minY >= frame.maxY - 2 && text.frame.minY - frame.maxY <= 16
                && text.frame.midX >= frame.minX && text.frame.midX <= frame.maxX
        }
        guard below.count == 1, texts.count <= 3 else { return nil }
        let label = below[0].label.trimmingCharacters(in: .whitespaces)
        return label.count > 1 && label.count <= 60 ? label : nil
    }

    package static func aboveCaption(for frame: CGRect, among texts: [(label: String, frame: CGRect)]) -> String? {
        let candidates = texts.filter { text in
            let label = text.label.trimmingCharacters(in: .whitespaces)
            guard label.count > 1, label.count <= 40, !label.hasSuffix("…"), !label.hasSuffix("..."), !label.hasSuffix("."),
                  text.frame.maxY <= frame.minY + 2, frame.minY - text.frame.maxY <= 8,
                  text.frame.minX >= frame.minX - 2, text.frame.minX <= frame.minX + 12,
                  text.frame.width <= frame.width + 2 else { return false }
            return label.first.map { $0.isLetter && !$0.isLowercase } == true && !label.contains(where: \.isNumber)
        }
        guard candidates.count == 1 else { return nil }
        let label = candidates[0].label.trimmingCharacters(in: .whitespaces)
        return (label.hasSuffix(":") ? String(label.dropLast()) : label).trimmingCharacters(in: .whitespaces)
    }
    /// A slider or stepper value to four decimal places: the Colors panel reports a brightness of
    /// 5.960464477539062e-08 or 0.9999990463256836 where it shows 0 and 1 (Keynote).
    package static func shownNumber(_ number: NSNumber) -> String {
        let value = number.doubleValue
        guard value.isFinite, abs(value) < 1e12 else { return "\(number)" }
        let rounded = (value * 10_000).rounded() / 10_000
        if let whole = Int(exactly: rounded) { return String(whole) }
        var text = String(format: "%.4f", rounded)
        while text.hasSuffix("0") { text.removeLast() }
        return text
    }

    private static let collapsible: Set<String> = ["disclosure", "popup", "combobox", "row"]
    private static let echoRoles: Set<String> = [kAXButtonRole, "AXLink", "AXTab", kAXMenuItemRole,
        "AXHeading", kAXRadioButtonRole, kAXCheckBoxRole, kAXPopUpButtonRole, kAXCellRole, "AXUnknown"]
    private static func pressable(_ element: AXUIElement) -> Bool {
        var names: CFArray?
        return AXUIElementCopyActionNames(element, &names) == .success && (names as? [String] ?? []).contains(kAXPressAction)
    }
    /// Chromium puts U+FFFC where an embedded object sits; with zero-width marks it reads as nothing.
    private static let invisible = CharacterSet(charactersIn: "\u{FFFC}\u{200B}\u{200C}\u{200D}\u{FEFF}\u{00A0}").union(.whitespacesAndNewlines)
    private static func trim(_ value: Any?) -> String {
        let string = value as? String ?? ""
        if string.unicodeScalars.allSatisfy({ invisible.contains($0) }) { return "" }
        // Xcode's Open Quickly paths put an icon before each part ("￼ MyPackage ￼ Sources ￼ MyPackage");
        // the mark prints as a box and keeps `find "MyPackage Sources"` from matching.
        if string.contains("\u{FFFC}") {
            return string.split(separator: "\u{FFFC}").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Search includes ancestors once, in document order, without changing the diff baseline.
    package func find(_ query: String) throws -> String {
        // The printed line holds the label, the value and a field's placeholder, which is often its only name.
        let matches = entries.filter { $0.label.localizedCaseInsensitiveContains(query) || $0.value.localizedCaseInsensitiveContains(query)
            || $0.content.localizedCaseInsensitiveContains(query) }
        guard !matches.isEmpty else {
            throw HandError("nothing matches \"\(query)\" among \(entries.count) accessible elements read" +
                            (cutShort ? "; traversal was cut short" : "") + "; hidden or inaccessible content may be missing", code: "not_found")
        }
        let byNumber = Dictionary(uniqueKeysWithValues: entries.map { ($0.number, $0) })
        var included = Set<Int>()
        for entry in matches {
            var current: Entry? = entry
            while let ancestor = current, included.insert(ancestor.number).inserted {
                current = ancestor.parentNumber.flatMap { byNumber[$0] }
            }
        }
        var lines = entries.filter { included.contains($0.number) }.map { $0.line() }
        lines.append("found · \(matches.count) of \(entries.count) elements")
        if cutShort { lines.append("cut short · \(entries.count) elements seen (the window is large)") }
        if let edited = documentModification?.windowEdited {
            lines.append("window edited=\(edited) · document modification unknown")
        }
        return lines.joined(separator: "\n")
    }

    package static let containerRoles: Set<String> = [kAXMenuRole, kAXScrollAreaRole, kAXGroupRole, kAXRowRole, kAXWindowRole,
                                              "AXSheet", kAXListRole, kAXTableRole, kAXOutlineRole, kAXTabGroupRole]

    package func output(since previous: HandState?, full: Bool) -> String {
        var lines: [String]
        if full || previous == nil {
            lines = entries.map { $0.line() }
            lines.append("full · \(entries.count) elements")
        } else if let previous {
            let old = Dictionary(uniqueKeysWithValues: previous.entries.map { ($0.number, $0) })
            let current = Set(entries.map { $0.number })
            // A new value beside an unchanged label (Disk Utility's "Used:" → "421 GB") names that label, since the diff leaves it out.
            // Kept elements that moved under a new container are shown there, or Finder's switch to columns
            // prints an empty new column while its files kept their numbers.
            let moved = Set(entries.filter { entry in
                guard let before = old[entry.number], let parent = entry.parentNumber else { return false }
                return before.parentNumber != parent && old[parent] == nil
            }.map(\.number))
            let added = entries.indices.filter { old[entries[$0].number] == nil || moved.contains(entries[$0].number) }.map { index -> String in
                let entry = entries[index]
                if moved.contains(entry.number) { return "~ " + entry.line() }
                guard index > 0 else { return "+ " + entry.line() }
                let before = entries[index - 1]
                // A container is not a value; Numbers' cell pop-up menu was printed "(after [284] "Table 1")".
                guard old[before.number] != nil, before.role == kAXStaticTextRole, before.parentNumber == entry.parentNumber,
                      !before.label.isEmpty, before.label.count <= 40,
                      !Self.containerRoles.contains(entry.role) else { return "+ " + entry.line() }
                return "+ " + entry.line() + " (after [\(before.number)] " + Self.quote(before.label) + ")"
            }
            let gone = previous.entries.filter { !current.contains($0.number) }
            // What vanished only needs to be recognizable, not reread in full.
            let removed = gone.map { entry -> String in
                let line = entry.line()
                return "- " + (line.count > 90 ? String(line.prefix(89)) + "…" : line)
            }
            // A long field prints only its ends; compare the whole value so an edit in the middle still shows.
            let changed = entries.filter { entry in !moved.contains(entry.number)
                && old[entry.number].map { $0.content != entry.content || $0.value != entry.value } ?? false }
                .map { "~ " + $0.line() }
            if previous.entries.count >= 20, gone.count * 2 > previous.entries.count, added.count * 2 > entries.count {
                // A new page: list it as it is now instead of the old one line by line.
                lines = entries.map { $0.line() }
                lines.append("new view · \(entries.count) elements (\(gone.count) earlier ones gone)")
            } else {
                lines = added + removed + changed
                let count = lines.count
                lines.append(count == 0 ? "unchanged · \(entries.count) accessibility elements; visual content may have changed" : "changed · \(count) lines (--full for everything)")
            }
        } else { lines = [] }
        if cutShort { lines[lines.count - 1] = "cut short · \(entries.count + omitted) elements seen (the window is large)" }
        if omitted > 0 { lines.insert("… \(omitted) more (use --full)", at: max(0, lines.count - 1)) }
        if above + below > 0 {
            let plus = partial ? "+" : ""
            let parts = [above > 0 ? "\(above)\(plus) above" : nil, below > 0 ? "\(below)\(plus) below" : nil].compactMap { $0 }
            lines.insert("out of view · \(parts.joined(separator: ", ")) — glue scroll to bring them in, glue find \"text\" searches the whole page",
                         at: max(0, lines.count - 1))
        }
        if let edited = documentModification?.windowEdited {
            lines.append("window edited=\(edited) · document modification unknown")
        }
        return lines.joined(separator: "\n")
    }

    /// Nothing but `element` (and where keyboard focus sits) differs from `previous`.
    package func onlyChanged(_ element: AXUIElement, since previous: HandState) -> Bool {
        func rest(_ state: HandState) -> [Int: String] {
            var lines: [Int: String] = [:]
            for entry in state.entries where !CFEqual(entry.element, element) {
                let content = entry.content
                lines[entry.number] = content.hasSuffix(" focused") ? String(content.dropLast(" focused".count)) : content
            }
            return lines
        }
        return rest(self) == rest(previous)
    }

    /// Printed IDs can survive a heuristic rematch. Guarded actions require actual AX identity,
    /// geometry, and property values to survive, not merely the same printed label.
    package func sameTargets(as other: HandState) -> Bool {
        guard matches(other), partial == other.partial else { return false }
        return zip(entries, other.entries).allSatisfy { lhs, rhs in
            CFEqual(lhs.element, rhs.element) && lhs.frame == rhs.frame && lhs.parentNumber == rhs.parentNumber
                && lhs.properties.mapValues { $0.evidence.map(\.value) } == rhs.properties.mapValues { $0.evidence.map(\.value) }
        }
    }

    /// The same elements and text, ignoring focus: a press moves focus at once even when a page load follows.
    package func sameContent(as other: HandState) -> Bool {
        func unfocused(_ text: String) -> String { text.replacingOccurrences(of: " focused", with: "") }
        return entries.count == other.entries.count && omitted == other.omitted && cutShort == other.cutShort
            && above == other.above && below == other.below && zip(entries, other.entries).allSatisfy {
                $0.number == $1.number && unfocused($0.content) == unfocused($1.content) && $0.value == $1.value
            }
    }

    package func matches(_ other: HandState) -> Bool {
        entries.count == other.entries.count && omitted == other.omitted && cutShort == other.cutShort
            && above == other.above && below == other.below && zip(entries, other.entries).allSatisfy {
            $0.number == $1.number && $0.content == $1.content && $0.value == $1.value
        }
    }

    /// Every diff reprints a changed field; a 45,000-character report in each click reply buries the change.
    package static let fieldValueLimit = 2_000
    /// The end stays visible because terminals and consoles append there.
    package static func shownFieldValue(_ value: String) -> String {
        guard value.count > fieldValueLimit else { return value }
        let head = fieldValueLimit / 4, tail = fieldValueLimit - head
        return String(value.prefix(head)) + "\n… \(value.count - head - tail) of \(value.count) characters not shown; glue text with a word from it reads the lines around that word …\n"
            + String(value.suffix(tail))
    }

    package static func quote(_ value: String) -> String {
        // JSON quoting keeps labels and field values on one line.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try? encoder.encode(value)
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    package static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    package static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = TargetWindow.attribute(element, kAXPositionAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(),
              let size = TargetWindow.attribute(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }

    /// Menus the app lists as windows of their own whose frame touches the attached window.
    package static func floatingMenus(in target: TargetWindow) -> [AXUIElement] {
        guard let window = target.screenFrame else { return [] }
        let windows = TargetWindow.attribute(AXUIElementCreateApplication(target.pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.filter { menu in
            guard TargetWindow.attribute(menu, kAXRoleAttribute) as? String == kAXMenuRole,
                  let bounds = frame(menu), bounds.width > 0, bounds.height > 0 else { return false }
            return touches(bounds, window)
        }
    }

    package static func touches(_ menu: CGRect, _ window: CGRect) -> Bool {
        window.insetBy(dx: -8, dy: -8).intersects(menu)
    }

    /// Read-only siblings of this exact document. Input callers must continue to
    /// establish current focus through detachedEditor/focusedOverlay at dispatch.
    package static func documentFormulaEditors(inWindow owner: AXUIElement) -> [AXUIElement] {
        var pid: pid_t = 0
        guard AXUIElementGetPid(owner, &pid) == .success,
              TableCommand.isNumbers(pid),
              let document = TargetWindow.attribute(owner, kAXDocumentAttribute) as? String,
              !document.isEmpty else { return [] }
        let app = AXUIElementCreateApplication(pid)
        guard let windows = TargetWindow.attribute(app, kAXWindowsAttribute) as? [AXUIElement],
              windows.contains(where: { CFEqual($0, owner) }) else { return [] }
        return windows.filter {
            !CFEqual($0, owner)
                && TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXWindowRole
                && TargetWindow.attribute($0, kAXSubroleAttribute) as? String == "AXFormulaEditingWindow"
                && TargetWindow.attribute($0, kAXDocumentAttribute) as? String == document
                && element(TargetWindow.attribute($0, kAXParentAttribute)).map { CFEqual($0, app) } == true
        }
    }

    /// Accept only the active app's orphan text editor inside its attached main window.
    /// A sibling window, ordinary app child, or stale editor must not receive our typing.
    package static func detachedEditor(in target: TargetWindow) -> AXUIElement? {
        detachedEditor(inWindow: target.element)
    }

    /// Whether reading AXFocusedUIElement would only hand back a proxy the app destroys again:
    /// an inactive app on the Java accessibility bridge (IntelliJ).
    package static func focusIsTransientProxy(_ pid: pid_t) -> Bool {
        guard let running = NSRunningApplication(processIdentifier: pid), !running.isActive else { return false }
        return AppTraits.uses(.java, pid: pid)
    }

    package static func detachedEditor(inWindow owner: AXUIElement, includingInactiveOverlay: Bool = false) -> AXUIElement? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(owner, &pid) == .success else { return nil }
        // An inactive Swing app returns a destroyed proxy for AXFocusedUIElement.
        // It supplies no usable detached receiver. Leave the window tree intact;
        // key dispatch must still establish and verify its actual receiver.
        if Self.focusIsTransientProxy(pid) { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard let main = element(TargetWindow.attribute(app, kAXMainWindowAttribute)), CFEqual(main, owner),
              let field = element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)),
              TargetWindow.attribute(field, kAXFocusedAttribute) as? Bool == true,
              [kAXTextFieldRole, kAXTextAreaRole, "AXSecureTextField"].contains(TargetWindow.attribute(field, kAXRoleAttribute) as? String ?? ""),
              hostedOutsideWindows(field, app: app),
              let bounds = frame(field), bounds.width > 0, bounds.height > 0,
              let window = frame(owner), window.contains(bounds) else { return nil }
        if TargetWindow.attribute(app, kAXFrontmostAttribute) as? Bool != true {
            // Observe the existing editor before app-local activation, so a batch can compare
            // its original identity/value instead of discovering a new receiver after begin.
            // Only the exact main window's focused editing overlay qualifies. Input-routing
            // callers keep the active-app requirement through the default argument.
            guard includingInactiveOverlay, inFocusedOverlay(field, app: app) else { return nil }
        }
        return field
    }

    /// The field hangs off the app itself, or off a borderless editing window the app lays over the
    /// document (Numbers' formula editor sits in an "AXFormulaEditingWindow"). Ordinary windows,
    /// dialogs and panels are not editors of the attached window.
    private static func hostedOutsideWindows(_ field: AXUIElement, app: AXUIElement) -> Bool {
        var current = element(TargetWindow.attribute(field, kAXParentAttribute))
        // Pages' formula field has no parent at all; its overlay window still lists it.
        if current == nil { return inFocusedOverlay(field, app: app) }
        for _ in 0..<4 {
            guard let node = current else { return false }
            if CFEqual(node, app) { return true }
            if TargetWindow.attribute(node, kAXRoleAttribute) as? String == kAXWindowRole {
                guard let parent = element(TargetWindow.attribute(node, kAXParentAttribute)), CFEqual(parent, app) else { return false }
                return isEditingOverlay(subrole: TargetWindow.attribute(node, kAXSubroleAttribute) as? String)
            }
            current = element(TargetWindow.attribute(node, kAXParentAttribute))
        }
        return false
    }

    private static func inFocusedOverlay(_ field: AXUIElement, app: AXUIElement) -> Bool {
        guard let window = element(TargetWindow.attribute(app, kAXFocusedWindowAttribute)),
              TargetWindow.attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
              let parent = element(TargetWindow.attribute(window, kAXParentAttribute)), CFEqual(parent, app),
              isEditingOverlay(subrole: TargetWindow.attribute(window, kAXSubroleAttribute) as? String) else { return false }
        var level = [window]
        for _ in 0..<3 {
            level = level.flatMap { (TargetWindow.attribute($0, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
            if level.contains(where: { CFEqual($0, field) }) { return true }
        }
        return false
    }

    package static func isEditingOverlay(subrole: String?) -> Bool {
        guard let subrole, !subrole.isEmpty else { return false }
        return !["AXStandardWindow", "AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXSystemFloatingWindow",
                 "AXUnknown", "Quick Look"].contains(subrole)
    }

    /// Every ancestor of the focused element that its own parent does not list as a child, with that parent,
    /// topmost first, when the parent chain still reaches the attached window. Empty when focus is already
    /// listed, or when every link is listed (the walk skipped that part on purpose: hidden, scrolled away, over budget).
    package static func orphanedFocus(in target: TargetWindow, listed: [AXUIElement]) -> [(AXUIElement, AXUIElement)] {
        // The inactive Swing focus proxy is invalid, not an unlisted editor.
        if Self.focusIsTransientProxy(target.pid) { return [] }
        let app = AXUIElementCreateApplication(target.pid)
        guard let focused = element(TargetWindow.attribute(app, kAXFocusedUIElementAttribute)),
              !listed.contains(where: { CFEqual($0, focused) }) else { return [] }
        return orphanLinks(from: focused, isTarget: { CFEqual($0, target.element) },
                          parent: { element(TargetWindow.attribute($0, kAXParentAttribute)) },
                          lists: { parent, child in
                              ((TargetWindow.attribute(parent, kAXChildrenAttribute) as? [AXUIElement]) ?? []).contains { CFEqual($0, child) }
                          })
    }

    /// Each item once, where it first appears; the rest keep their order.
    package static func firstSeen<E, K: Hashable>(_ items: [E], key: (E) -> K) -> [E] {
        var seen = Set<K>()
        return items.filter { seen.insert(key($0)).inserted }
    }

    package static func orphanLinks<E>(from focused: E, isTarget: (E) -> Bool, parent: (E) -> E?, lists: (E, E) -> Bool) -> [(E, E)] {
        var current = focused
        var orphans: [(E, E)] = []
        for _ in 0..<40 {
            if isTarget(current) { return orphans }
            guard let up = parent(current) else { return [] }
            if !lists(up, current) { orphans.insert((current, up), at: 0) }
            current = up
        }
        return []
    }

    /// The element's parent chain reaches `window`, or (parentless overlay fields) the window lists it near the top.
    package static func contains(_ element: AXUIElement, inWindow window: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<40 {
            guard let next = current else { break }
            if CFEqual(next, window) { return true }
            current = Self.element(TargetWindow.attribute(next, kAXParentAttribute))
        }
        var level = [window]
        for _ in 0..<3 {
            level = level.flatMap { (TargetWindow.attribute($0, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
            if level.contains(where: { CFEqual($0, element) }) { return true }
        }
        return false
    }

    /// A parent chain must still reach the attached window, not a sibling window in the same app.
    package static func contains(_ element: AXUIElement, in target: TargetWindow) -> Bool {
        var current: AXUIElement? = element
        var seen: [AXUIElement] = []
        for _ in 0..<80 {
            guard let next = current, !seen.contains(where: { CFEqual($0, next) }) else { break }
            if CFEqual(next, target.element) { return true }
            seen.append(next)
            current = Self.element(TargetWindow.attribute(next, kAXParentAttribute))
        }
        return detachedEditor(in: target).map { CFEqual($0, element) } ?? false
    }
}

/// AX identity gives each element a number for the lifetime of an attachment.
package final class HandRegistry {
    package struct Key: Hashable {
        let element: AXUIElement
        package static func == (lhs: Key, rhs: Key) -> Bool { CFEqual(lhs.element, rhs.element) }
        package func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }

    private struct Twin: Hashable {
        let text: String
        let role: String
        let parent: Int?
    }

    private struct LabelTwin: Hashable { let text: String; let role: String }

    /// A twin between the same two lines. SwiftUI rebuilds a whole list when a row expands, so
    /// equal-looking buttons (Accessibility Inspector's row arrows) must pair with the one
    /// beside the same text, not the first in order.
    private struct NeighborTwin: Hashable { let twin: Twin; let before: String; let after: String }

    private var numbers: [Key: Int] = [:]
    private var elements: [Int: AXUIElement] = [:]
    private var previous: [HandState.Entry] = []
    private var next = 0
    private var application: AXUIElement?

    /// Keep the same app object: messaging timeouts apply to an object, not its AX identity.
    package func prepare(_ pid: pid_t) {
        guard application == nil else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        application = app
    }

    package func app(_ pid: pid_t) -> AXUIElement {
        prepare(pid)
        return application!
    }

    package func element(_ number: Int) -> AXUIElement? { elements[number] }

    private func number(_ element: AXUIElement) -> Int {
        let key = Key(element: element)
        if let number = numbers[key] { return number }
        let number = next
        next += 1
        numbers[key] = number
        elements[number] = element
        return number
    }

    package func assign(_ entries: inout [HandState.Entry]) {
        let present = Set(entries.map { Key(element: $0.element) })
        let vanished = previous.filter { !present.contains(Key(element: $0.element)) }
        var strong: [Twin: [Int]] = [:]
        var weak: [LabelTwin: [Int]] = [:]
        var neighbors: [NeighborTwin: [Int]] = [:]
        var around: [Key: (String, String)] = [:]
        for (index, entry) in previous.enumerated() {
            around[Key(element: entry.element)] = (index > 0 ? previous[index - 1].content : "",
                                                   index + 1 < previous.count ? previous[index + 1].content : "")
        }
        for (index, entry) in vanished.enumerated() {
            let twin = Twin(text: entry.content, role: entry.role, parent: entry.parentNumber)
            strong[twin, default: []].append(index)
            weak[LabelTwin(text: entry.content, role: entry.role), default: []].append(index)
            let (before, after) = around[Key(element: entry.element)] ?? ("", "")
            neighbors[NeighborTwin(twin: twin, before: before, after: after), default: []].append(index)
        }
        var used = Set<Int>()
        var cursors: [Twin: Int] = [:]
        var parents: [Key: Int] = [:]
        func inherit(_ oldIndex: Int, at index: Int) {
            let old = vanished[oldIndex]
            used.insert(oldIndex)
            numbers.removeValue(forKey: Key(element: old.element))
            entries[index].number = old.number
        }
        // A rebuilt element stays where it was or keeps its size (a list scrolled while rebuilding). An
        // equal-looking one somewhere else in another size is a different control: Finder's toolbar search
        // field collapsed while the smart folder's rule row added an empty field.
        func near(_ oldIndex: Int, _ index: Int) -> Bool {
            guard let old = vanished[oldIndex].frame, let new = entries[index].frame else { return true }
            return old.intersects(new) || (abs(old.width - new.width) <= 1 && abs(old.height - new.height) <= 1)
        }
        // First reserve identity and parent-specific twins, those beside the same line before the rest.
        // Temporary negative numbers let us defer allocating new numbers until the pairing passes finish.
        for index in entries.indices {
            let key = Key(element: entries[index].element)
            entries[index].parentNumber = entries[index].parent.flatMap { parents[Key(element: $0)] }
            if let existing = numbers[key] { entries[index].number = existing }
            else {
                let twin = Twin(text: entries[index].content, role: entries[index].role, parent: entries[index].parentNumber)
                let neighbor = NeighborTwin(twin: twin, before: index > 0 ? entries[index - 1].content : "",
                                            after: index + 1 < entries.count ? entries[index + 1].content : "")
                if let match = neighbors[neighbor]?.first(where: { !used.contains($0) && near($0, index) }) { inherit(match, at: index) }
            }
            parents[key] = entries[index].number >= 0 ? entries[index].number : -(index + 2)
        }
        // Pairing equal twins by order is only sound when as many came as went. When a SwiftUI list
        // grows (Inspector rows) the old row can scroll out of view, and the first new
        // twin would silently take its number.
        var arrived: [LabelTwin: Int] = [:], left: [LabelTwin: Int] = [:]
        for entry in entries where entry.number < 0 { arrived[LabelTwin(text: entry.content, role: entry.role), default: 0] += 1 }
        for (index, entry) in vanished.enumerated() where !used.contains(index) { left[LabelTwin(text: entry.content, role: entry.role), default: 0] += 1 }
        func balanced(_ index: Int) -> Bool {
            let label = LabelTwin(text: entries[index].content, role: entries[index].role)
            return arrived[label] == left[label]
        }
        let positions = Dictionary(entries.indices.map { (Key(element: entries[$0].element), $0) }) { first, _ in first }
        for index in entries.indices where entries[index].number < 0 && balanced(index) {
            // A parent paired in this pass passes its number on to its children.
            if let parent = entries[index].parent, let at = positions[Key(element: parent)] {
                entries[index].parentNumber = entries[at].number >= 0 ? entries[at].number : -(at + 2)
            }
            let twin = Twin(text: entries[index].content, role: entries[index].role, parent: entries[index].parentNumber)
            var cursor = cursors[twin, default: 0]
            let candidates = strong[twin] ?? []
            while cursor < candidates.count, used.contains(candidates[cursor]) { cursor += 1 }
            if let match = candidates[cursor...].first(where: { !used.contains($0) && near($0, index) }) { inherit(match, at: index) }
            cursors[twin] = cursor
        }
        var weakCursors: [LabelTwin: Int] = [:]
        for index in entries.indices where entries[index].number < 0 && balanced(index) {
            let twin = LabelTwin(text: entries[index].content, role: entries[index].role)
            let candidates = weak[twin] ?? []
            var cursor = weakCursors[twin, default: 0]
            while cursor < candidates.count, used.contains(candidates[cursor]) { cursor += 1 }
            if let match = candidates[cursor...].first(where: { !used.contains($0) && near($0, index) }) { inherit(match, at: index) }
            weakCursors[twin] = cursor
        }
        parents = [:]
        for index in entries.indices {
            let key = Key(element: entries[index].element)
            if entries[index].number < 0 { entries[index].number = number(entries[index].element) }
            numbers[key] = entries[index].number
            elements[entries[index].number] = entries[index].element
            entries[index].parentNumber = entries[index].parent.flatMap { parents[Key(element: $0)] }
            parents[key] = entries[index].number
        }
        previous = entries
    }
}
