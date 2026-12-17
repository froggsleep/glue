import AppKit
import CoreServices
import Foundation

/// Whether macOS has already answered if glue may send Apple Events to an app.
///
/// The first command to an app glue has not controlled before makes macOS ask the person in a dialog, and
/// osascript waits on that dialog. In testing, the first call to Chrome, TextEdit and
/// Safari each ran out the 15 s timeout that way, and the reply only said the app did not answer.
package enum AutomationConsent {
    package enum State: Equatable { case allowed, denied, notAsked, pending, unknown }

    /// Bundle IDs whose consent read is still blocked, so a stuck read is not started again for each command.
    private static var inFlight = Set<String>()
    private static let lock = NSLock()

    /// `state(bundleID:)` that gives up after `wait`. On macOS 27 the read itself
    /// blocked with no end while TextEdit's consent dialog for glue was queued behind another open consent
    /// dialog, and the command's reply never came. A read that does not come back is reported as `pending`:
    /// macOS has not decided yet.
    package static func state(bundleID: String, wait: TimeInterval,
                      read: @escaping (String) -> State = { state(bundleID: $0) }) -> State {
        lock.lock()
        guard !inFlight.contains(bundleID) else { lock.unlock(); return .pending }
        inFlight.insert(bundleID)
        lock.unlock()
        let done = DispatchSemaphore(value: 0)
        let box = StateBox()
        DispatchQueue.global(qos: .utility).async {
            box.value = read(bundleID)
            lock.lock(); inFlight.remove(bundleID); lock.unlock()
            done.signal()
        }
        return done.wait(timeout: .now() + wait) == .timedOut ? .pending : box.value
    }

    private final class StateBox: @unchecked Sendable { var value = State.unknown }

    /// Never asks: with `askUserIfNeeded` false this only reads what macOS already decided.
    package static func state(bundleID: String) -> State {
        var target = AEAddressDesc()
        let bytes = Array(bundleID.utf8)
        guard AECreateDesc(DescType(typeApplicationBundleID), bytes, bytes.count, &target) == noErr else { return .unknown }
        defer { AEDisposeDesc(&target) }
        switch AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard), AEEventID(typeWildCard), false) {
        case noErr: return .allowed
        case -1743: return .denied      // errAEEventNotPermitted
        case -1744: return .notAsked    // errAEEventWouldRequireUserConsent
        default: return .unknown
        }
    }

    /// The reply for a command that ran out of time: if macOS is still waiting on the consent dialog, say
    /// that, because the command runs as soon as the person clicks Allow.
    package static func timeoutMessage(_ fallback: String, appName: String, state: State) -> String {
        switch state {
        case .notAsked:
            return "macOS is asking the person whether glue may control \(appName), and the command is waiting on that dialog. "
                + "Ask them to click Allow; the command runs once they do, so read the result before trying again"
        case .pending:
            return "macOS has not decided whether glue may control \(appName): its consent dialog is waiting, possibly behind "
                + "another consent dialog that is still open, and \(appName) answers no Apple Events until it is decided. "
                + "Ask the person to answer the open consent dialogs; the command runs once they allow it, so read the result before trying again"
        default:
            return fallback
        }
    }

    package static func timeoutMessage(_ fallback: String, pid: pid_t) -> String {
        guard let app = NSRunningApplication(processIdentifier: pid), let bundleID = app.bundleIdentifier else { return fallback }
        return timeoutMessage(fallback, appName: app.localizedName ?? bundleID, state: state(bundleID: bundleID, wait: 2))
    }
}
