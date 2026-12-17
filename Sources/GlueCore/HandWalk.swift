import AppKit
import ApplicationServices
import Foundation

/// All tree reads and registry changes share one queue, leaving the panel free to draw.
package enum HandWalk {
    package static let queue = DispatchQueue(label: "hands.walk")

    package static func perform<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [owner = HandInput.counter] in
                HandInput.$counter.withValue(owner) { continuation.resume(with: Result { try body() }) }
            }
        }
    }
}

/// Missing attributes (including AX error values) behave like nil.
package struct HandAttributes {
    package static let names = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXValueAttribute, "AXHidden", kAXPositionAttribute, kAXSizeAttribute,
        kAXEnabledAttribute, kAXSelectedAttribute, kAXSelectedChildrenAttribute, kAXFocusedAttribute, "AXPlaceholderValue",
        "AXURL", kAXHelpAttribute, kAXRoleDescriptionAttribute, "AXExpanded", kAXChildrenAttribute,
        kAXMenuItemMarkCharAttribute, DateTimeValue.componentsAttribute, "AXEdited",
    ]
    package let observedAt = Date()
    package let values: [String: Any]

    package init(values: [String: Any]) { self.values = values }

    package init(_ element: AXUIElement) {
        var result: CFArray?
        let start = Date()
        // A Swing tab group (Java accessibility bridge, IntelliJ) creates invalid tab
        // proxies when AXChildren or AXValue is read. Their destruction makes an otherwise unchanged
        // editor stale. AXContents plus AXVisibleChildren expose the content and real visible tabs
        // without creating those proxies. Keep all observer invalidation unchanged.
        var pid: pid_t = 0
        let toolkits = AXUIElementGetPid(element, &pid) == .success ? AppTraits.toolkits(pid) : []
        let role = TargetWindow.attribute(element, kAXRoleAttribute) as? String
        let tabContents = role == kAXTabGroupRole
            && toolkits.contains(.java)
        var requestedNames = Self.namesForRead(tabContents: tabContents, toolkits: toolkits)
        // Piggyback on the existing window read. Never probe these on children.
        if role == kAXWindowRole { requestedNames += [kAXMinimizedAttribute, "AXFullScreen"] }
        if role == kAXTextFieldRole || role == kAXTextAreaRole { requestedNames.append("AXEditable") }
        let error = AXUIElementCopyMultipleAttributeValues(element, requestedNames as CFArray, [], &result)
        // The application's timeout is not inherited by children (AXUIElement.h). Only slow nodes
        // need their own timeout; subsequent calls on that object will then be bounded.
        if Date().timeIntervalSince(start) > 0.25 { AXUIElementSetMessagingTimeout(element, 1.0) }
        var values: [String: Any] = [:]
        if error == .success, let array = result as? [Any] {
            for (name, value) in zip(requestedNames, array) {
                if value is NSNull { continue }
                if CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID(),
                   AXValueGetType(value as! AXValue) == .axError { continue }
                values[name] = value
            }
        }
        if tabContents {
            let contents = values["AXContents"] as? [AXUIElement] ?? []
            let visible = values[kAXVisibleChildrenAttribute] as? [AXUIElement] ?? []
            var seen = Set<HandRegistry.Key>()
            values[kAXChildrenAttribute] = (contents + visible).filter {
                seen.insert(HandRegistry.Key(element: $0)).inserted
            }
        }
        // Remote file-panel columns expose their list through AXContents while
        // AXChildren is absent. Preserve that content in the normal bounded walk.
        if values[kAXRoleAttribute] as? String == kAXScrollAreaRole,
           (values[kAXChildrenAttribute] as? [AXUIElement] ?? []).isEmpty,
           let contents = TargetWindow.attribute(element, "AXContents") as? [AXUIElement] {
            values[kAXChildrenAttribute] = contents
        }
        self.values = values
    }

    package static func namesForRead(tabContents: Bool, toolkits: Set<AppTraits.Toolkit> = []) -> [String] {
        var requested = tabContents
            ? names.filter { $0 != kAXChildrenAttribute && $0 != kAXValueAttribute }
                + ["AXContents", kAXVisibleChildrenAttribute]
            : names
        // Qt's Cocoa bridge can return dangling selected-child interfaces after an
        // edit; its accessibilitySelectedChildren getter then crashes (Qt Creator 20.0.2).
        // Leave that optional relation unknown in every Qt app. Read the current tree, per-row
        // AXSelected and text selection normally; never infer an empty selection.
        if toolkits.contains(.qt) {
            requested.removeAll { $0 == kAXSelectedChildrenAttribute }
        }
        return requested
    }

    subscript(_ name: String) -> Any? { values[name] }
    /// This is the element's explicit flag, not proof of a document's input receiver.
    /// Native close controls may expose it even when their window does not.
    package var edited: Bool? {
        guard let value = self["AXEdited"], CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
        return value as? Bool
    }
    package var role: String { self[kAXRoleAttribute] as? String ?? "" }
    package var secure: Bool { role == "AXSecureTextField" || self[kAXSubroleAttribute] as? String == "AXSecureTextField" }
    package var children: [AXUIElement] { self[kAXChildrenAttribute] as? [AXUIElement] ?? [] }
    package var frame: CGRect? {
        guard let position = self[kAXPositionAttribute], CFGetTypeID(position as CFTypeRef) == AXValueGetTypeID(),
              let size = self[kAXSizeAttribute], CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }
    package var descends: Bool {
        switch role {
        case kAXStaticTextRole, kAXImageRole, kAXSliderRole, kAXCheckBoxRole, kAXRadioButtonRole,
             kAXTextFieldRole, kAXTextAreaRole, kAXPopUpButtonRole, "AXDisclosureTriangle": return false
        case kAXMenuBarItemRole: return self["AXExpanded"] as? Bool == true
        default: return true
        }
    }
    /// A leaf's buttons still count: a native search field holds its clear button there, and Safari's
    /// find bar titles that button "1 of 3 matches". AppKit's find bar puts the count ("3") in a text
    /// child of the search field instead. Other text children only repeat the value.
    /// Xcode's navigator filters hold toggles too ("Show Only Included Tests").
    package func keepsChild(_ child: HandAttributes) -> Bool {
        if descends { return true }
        guard role == kAXTextFieldRole else { return false }
        if [kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole].contains(child.role) { return true }
        guard self[kAXSubroleAttribute] as? String == "AXSearchField", child.role == kAXStaticTextRole,
              let text = child[kAXValueAttribute] as? String, !text.isEmpty else { return false }
        return text != self[kAXValueAttribute] as? String
    }
}
