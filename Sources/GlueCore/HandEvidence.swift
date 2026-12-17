import ApplicationServices
import Foundation

/// One command or batch step. Never infer confirmation from a rendered reply:
/// it can contain arbitrary page text, including the words “· verified”.
package struct HandEvidence {
    package var directlyConfirmed = false
    package var readback: Bool?
    package var confirmed: Bool { readback ?? directlyConfirmed }

    package func delivery(sent: Bool, succeeded: Bool) -> HandReply.Delivery {
        guard sent else { return .notDelivered }
        return succeeded && confirmed ? .deliveredVerified : .deliveredUnverified
    }
}

/// Preserve each completed step even if execution stops. A wait or a no-op
/// contributes no input, and the last confirmed field cannot vouch for earlier steps.
package struct HandBatchEvidence {
    private(set) var steps: [HandReply.Delivery] = []

    package mutating func record(_ delivery: HandReply.Delivery) {
        steps.append(delivery)
    }

    package var confirmed: Bool {
        steps.contains(.deliveredVerified) && !steps.contains(.deliveredUnverified)
    }

    package var summary: String {
        guard !steps.isEmpty else { return "" }
        return "\nsteps · " + steps.enumerated().map { "\($0.offset + 1) \($0.element.rawValue)" }.joined(separator: ", ")
    }
}

/// Only the original field and the complete expected edit count. This stays
/// in memory until the next read, never in the log or in the action summary.
package struct HandTextEdit {
    package let element: AXUIElement
    package let role: String
    package let expected: String

    /// UTF-16 offsets are the units used by accessibility, even for a single emoji.
    package static func progress(before: String, range: NSRange, inserted: String) -> (text: String, selection: NSRange) {
        guard !inserted.isEmpty else { return (before, range) }
        return ((before as NSString).replacingCharacters(in: range, with: inserted),
                NSRange(location: range.location + inserted.utf16.count, length: 0))
    }

    package static func capture(_ field: AXUIElement, in window: AXUIElement, inserting text: String) -> Self? {
        let relay = BackgroundTextRelay(field: field, window: window)
        guard let role = TargetWindow.attribute(field, kAXRoleAttribute) as? String,
              let edit = try? relay.expectedInsertion(text),
              !BackgroundTextRelay.exactText(edit.before, edit.expected) else { return nil }
        return Self(element: field, role: role, expected: edit.expected)
    }

    package func matches(_ value: String?) -> Bool? {
        value.map { BackgroundTextRelay.exactText($0, expected) }
    }

    package func matches(in state: HandState) -> Bool? {
        let field = state.entries.first { CFEqual($0.element, element) && $0.role == role }
        return matches(field?.observedValue)
    }
}
