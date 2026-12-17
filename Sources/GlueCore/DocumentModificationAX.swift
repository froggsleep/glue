import ApplicationServices
import Foundation

/// Reads only the exact window and its AXCloseButton. No tree walk, tab-name
/// inference, focus change, or input is needed to observe window chrome.
package enum DocumentModificationAX {
    package struct Access {
        var attribute: (AXUIElement, String) -> CFTypeRef? = { element, name in
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        var pid: (AXUIElement) -> pid_t? = { element in
            var pid: pid_t = 0
            return AXUIElementGetPid(element, &pid) == .success && pid > 0 ? pid : nil
        }
    }

    package static func observe(window: AXUIElement, pid: pid_t, path: String,
                        access: Access = Access()) -> DocumentModification.Evidence {
        func unknown(_ reason: String) -> DocumentModification.Evidence {
            .init(pid: pid, document: path, windowEdited: nil, source: "unavailable", reason: reason)
        }
        func element(_ value: CFTypeRef?) -> AXUIElement? {
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        func boolean(_ value: CFTypeRef?) -> Bool? {
            guard let value, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
            return (value as! CFBoolean) == kCFBooleanTrue
        }
        func documentMatches() -> Bool {
            guard pid > 0, path.hasPrefix("/"),
                  access.pid(window) == pid,
                  access.attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
                  let raw = access.attribute(window, kAXDocumentAttribute) as? String,
                  let url = URL(string: raw), url.isFileURL,
                  url.host == nil || url.host == "" || url.host == "localhost" else { return false }
            return url.standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path
        }
        func closeMatches(_ close: AXUIElement) -> Bool {
            guard access.pid(close) == pid,
                  access.attribute(close, kAXRoleAttribute) as? String == kAXButtonRole,
                  access.attribute(close, kAXSubroleAttribute) as? String == kAXCloseButtonSubrole,
                  let owner = element(access.attribute(close, kAXWindowAttribute)) else { return false }
            return CFEqual(owner, window)
        }
        guard documentMatches() else { return unknown("window PID or current AXDocument mismatch") }
        guard let close = element(access.attribute(window, kAXCloseButtonAttribute)), closeMatches(close) else {
            return unknown("exact close control is unavailable or belongs to another window")
        }
        guard let first = boolean(access.attribute(close, "AXEdited")) else {
            return unknown("close AXEdited is unavailable or not CFBoolean")
        }
        let firstWindow = boolean(access.attribute(window, "AXEdited"))
        // Requery identity as well as the value; matching filenames are not identities.
        guard documentMatches(),
              let current = element(access.attribute(window, kAXCloseButtonAttribute)),
              CFEqual(current, close), closeMatches(current),
              let second = boolean(access.attribute(current, "AXEdited")), first == second,
              firstWindow == boolean(access.attribute(window, "AXEdited")), documentMatches() else {
            return unknown("document, control identity or edited state changed during observation")
        }
        guard firstWindow == nil || firstWindow == first else {
            return unknown("window and close control edited flags conflict")
        }
        return .init(pid: pid, document: path, windowEdited: first,
                     source: "window AXCloseButton.AXEdited",
                     reason: "requeried window-scope flag; document modification and input receiver remain unknown")
    }
}
