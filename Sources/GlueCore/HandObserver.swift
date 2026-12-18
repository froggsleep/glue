import ApplicationServices
import Foundation

/// Notifications only record activity; the action task decides when the window is quiet.
package final class HandObserver {
    private var observer: AXObserver?
    private let window: AXUIElement
    /// Notifications registered on the window alone miss activity deep inside a web page;
    /// the application element reports every element of the process.
    private let application: AXUIElement
    private var registered: [(AXUIElement, String)] = []
    private(set) var lastChange = Date.distantPast
    private(set) var changes = 0
    package var onChange: ((AXUIElement, String) -> Void)?
    package var available: Bool { observer != nil }

    private static let names = [
        kAXLayoutChangedNotification, kAXValueChangedNotification, kAXUIElementDestroyedNotification,
        kAXCreatedNotification, kAXFocusedUIElementChangedNotification, kAXTitleChangedNotification,
        kAXSelectedChildrenChangedNotification, kAXRowCountChangedNotification,
        kAXWindowResizedNotification, kAXWindowMovedNotification,
    ]

    package init(_ target: TargetWindow) {
        window = target.element
        application = AXUIElementCreateApplication(target.pid)
        var created: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, context in
            guard let context else { return }
            let observer = Unmanaged<HandObserver>.fromOpaque(context).takeUnretainedValue()
            observer.lastChange = Date()
            observer.changes += 1
            observer.onChange?(element, notification as String)
        }
        if AXObserverCreate(target.pid, callback, &created) == .success, let created {
            let context = Unmanaged.passUnretained(self).toOpaque()
            for element in [application, window] {
                for name in Self.names where AXObserverAddNotification(created, element, name as CFString, context) == .success {
                    registered.append((element, name))
                }
            }
            if !registered.isEmpty {
                observer = created
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
            }
        }
        if !available { NSLog("hands: notifications unavailable for %@; falling back to polling", target.appName) }
    }

    /// The application registration also reports the process's other windows (Finder's desktop and
    /// status bars, a second document). Those cannot change this window's tree. Focus moves, new
    /// windows, sheets, and elements whose window cannot be resolved stay conservative.
    package static func otherWindow(_ notification: String, element: AXUIElement, window: AXUIElement,
                            elementWindow: AXUIElement?, elementWindowParent: AXUIElement?) -> Bool {
        guard notification != kAXFocusedUIElementChangedNotification, let elementWindow,
              !CFEqual(elementWindow, window), !CFEqual(element, elementWindow) else { return false }
        if let elementWindowParent, CFEqual(elementWindowParent, window) { return false }
        return true
    }

    /// One bounded IPC per unknown event; an unresponsive target falls back to invalidation.
    package func otherWindow(_ element: AXUIElement, _ notification: String) -> Bool {
        guard !CFEqual(element, window), notification != kAXFocusedUIElementChangedNotification else { return false }
        func attribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
            AXUIElementSetMessagingTimeout(element, 0.1)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success, let value,
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        let elementWindow = attribute(element, kAXWindowAttribute)
        return Self.otherWindow(notification, element: element, window: window, elementWindow: elementWindow,
                                elementWindowParent: elementWindow.flatMap { attribute($0, kAXParentAttribute) })
    }

    package func invalidate() {
        guard let observer else { return }
        // No remote IPC during teardown: an unresponsive target must not freeze every panel.
        // Removing the source also prevents callbacks from using this instance after release.
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        self.observer = nil
        registered = []
    }

    deinit { invalidate() }

    package static func quiet(start: Date, lastChange: Date, now: Date, cap: TimeInterval, observedSince: Date? = nil) -> Bool {
        // Carry quiet history, but keep the deadline relative to this settling call.
        let observed = observedSince ?? start
        return now.timeIntervalSince(start) >= cap ||
            (now.timeIntervalSince(observed) >= 0.06 && now.timeIntervalSince(max(observed, lastChange)) >= 0.12)
    }
}
