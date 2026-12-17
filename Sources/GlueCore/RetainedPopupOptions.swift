import ApplicationServices
import Foundation

/// A short-lived reference to a native popup's own menu, never a title-only menu cache.
/// Some AppKit controls keep these items actionable after tracking ends. Reusing them
/// avoids opening another keyboard-consuming tracking loop while the person types.
package struct RetainedPopupOptions {
    package let popup: AXUIElement
    package let window: AXUIElement
    package let menu: AXUIElement
    package let document: String
    package let value: String
    package let options: [(AXUIElement, String)]
    package let changes: Int
    package let created: Date
    package let description: String?

    /// The pop-up represents its selection with one of its own option titles, each title once, so a
    /// press on a retained item can be confirmed by reading the pop-up's value back. Whether the items
    /// stay actionable after the menu closes is checked on the live menu (`init`), and Hands refuses
    /// a retained press that reopens menu tracking.
    package static func usable(value: String?, titles: [String]) -> Bool {
        guard let value, !value.isEmpty, titles.count >= 2 else { return false }
        return Set(titles).count == titles.count && titles.contains(value)
    }

    package static func fresh(created: Date, now: Date, changes: Int, currentChanges: Int?) -> Bool {
        let age = now.timeIntervalSince(created)
        return age >= 0 && age < 30 && currentChanges == changes
    }

    private static func parent(_ element: AXUIElement) -> AXUIElement? {
        guard let value = TargetWindow.attribute(element, kAXParentAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return value as! AXUIElement
    }

    package init?(popup: AXUIElement, window: AXUIElement, value: String,
          options: [(AXUIElement, String)], changes: Int?) {
        guard let changes, let first = options.first,
              let menu = Self.parent(first.0),
              let document = TargetWindow.attribute(window, "AXDocument") as? String,
              !document.isEmpty, !value.isEmpty,
              TargetWindow.attribute(popup, kAXRoleAttribute) as? String == kAXPopUpButtonRole,
              TargetWindow.attribute(menu, kAXRoleAttribute) as? String == kAXMenuRole,
              Self.parent(menu).map({ CFEqual($0, popup) }) == true,
              HandState.contains(popup, inWindow: window) else { return nil }
        self.popup = popup; self.window = window; self.menu = menu
        self.document = document; self.value = value; self.options = options
        self.changes = changes; self.created = Date()
        self.description = TargetWindow.attribute(popup, kAXDescriptionAttribute) as? String
        guard liveOptions() != nil else { return nil }
    }

    /// Re-read object identity, ownership, titles and enabled state. A missing attribute
    /// or any notification since capture discards the reference and uses normal discovery.
    package func read(popup: AXUIElement, window: AXUIElement, changes: Int?) -> [(AXUIElement, String)]? {
        guard Self.fresh(created: created, now: Date(), changes: self.changes, currentChanges: changes),
              CFEqual(self.popup, popup), CFEqual(self.window, window),
              TargetWindow.attribute(window, "AXDocument") as? String == document,
              TargetWindow.attribute(popup, kAXValueAttribute) as? String == value,
              TargetWindow.attribute(popup, kAXDescriptionAttribute) as? String == description,
              TargetWindow.attribute(popup, kAXEnabledAttribute) as? Bool == true,
              TargetWindow.attribute(popup, "AXExpanded") as? Bool != true,
              !((TargetWindow.attribute(popup, kAXChildrenAttribute) as? [AXUIElement]) ?? []).contains(where: {
                  TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXMenuRole
              }),
              Self.parent(menu).map({ CFEqual($0, popup) }) == true,
              HandState.contains(popup, inWindow: window) else { return nil }
        return liveOptions()
    }

    private func liveOptions() -> [(AXUIElement, String)]? {
        guard let children = TargetWindow.attribute(menu, kAXChildrenAttribute) as? [AXUIElement],
              !children.isEmpty, children.count == options.count else { return nil }
        for (child, option) in zip(children, options) {
            guard CFEqual(child, option.0),
                  TargetWindow.attribute(child, kAXRoleAttribute) as? String == kAXMenuItemRole,
                  TargetWindow.attribute(child, kAXTitleAttribute) as? String == option.1,
                  Self.parent(child).map({ CFEqual($0, menu) }) == true,
                  Hands.pickable(child) else { return nil }
        }
        return options.filter { TargetWindow.attribute($0.0, kAXEnabledAttribute) as? Bool == true }
    }
}
