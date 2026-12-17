import ApplicationServices

/// A local AX observation, not a claim that the website saved or submitted the value.
package struct HandObservation {
    package let element: AXUIElement
    package let id: String
    package let role: String
    package let before: String?
    package let requested: String?
    /// Set when glue stepped the control and stopped within half a step of the request: the size of that step.
    package var nearestStep: Double?

    package static func capture(_ element: AXUIElement, id: String, requested: String?) -> HandObservation? {
        guard let role = TargetWindow.attribute(element, kAXRoleAttribute) as? String else { return nil }
        let toggles = [kAXCheckBoxRole, kAXRadioButtonRole]
        let fields = [kAXTextFieldRole, kAXTextAreaRole, "AXComboBox", kAXIncrementorRole, kAXSliderRole, DateTimeValue.role]
        guard requested == nil ? toggles.contains(role) : fields.contains(role) else { return nil }
        // Even a click on a secure control must not create a second path for its contents.
        guard TargetWindow.attribute(element, kAXSubroleAttribute) as? String != "AXSecureTextField" else { return nil }
        return HandObservation(element: element, id: id, role: role, before: currentValue(element), requested: requested)
    }

    /// The value as `capture` reads it, for checking a control directly between walks.
    package static func currentValue(_ element: AXUIElement) -> String? {
        let raw = TargetWindow.attribute(element, kAXValueAttribute)
        let role = TargetWindow.attribute(element, kAXRoleAttribute) as? String
        return role == DateTimeValue.role ? DateTimeValue.shown(element) : (raw as? String) ?? (raw as? NSNumber)?.stringValue
    }

    package func observedAfter(in state: HandState) -> String? {
        // Do not re-identify a replaced element by label: it may be a different control.
        let entry = state.entries.first { CFEqual($0.element, element) && $0.role == role }
        return entry?.observedValue
    }

    package func result(in state: HandState) -> String { result(after: observedAfter(in: state)) }

    /// The requested value is what the element now reports.
    package func observed(after: String?) -> Bool {
        guard let requested, let after else { return false }
        return valuesEqual(after, requested)
    }

    /// The action's own change was read back: the requested value, or a toggle that flipped.
    package func confirmed(after: String?) -> Bool {
        if requested != nil { return observed(after: after) }
        guard let before, let after else { return false }
        return !valuesEqual(before, after)
    }

    /// The element already held the requested value: nothing was there to apply.
    package func alreadyHeld(after: String?) -> Bool {
        guard let before, observed(after: after) else { return false }
        return valuesEqual(before, requested!)
    }

    package func needsPicture(after: String?) -> Bool {
        guard let requested else { return false }
        guard let after else { return true }
        return !valuesEqual(after, requested) && !landedOnNearestStep(after: after)
    }

    /// Font Book's size slider moves in steps of about 0.33, so a request of 5 stops at 5.0368; another
    /// `set` lands on the same step. That is the closest the control goes, not a stale read.
    private func landedOnNearestStep(after: String) -> Bool {
        guard let nearestStep, let requested, let x = Double(after), let y = Double(requested) else { return false }
        return abs(x - y) <= nearestStep / 2 + 4 * Double(Float.ulpOfOne) * max(abs(x), abs(y))
    }

    private func valuesEqual(_ a: String, _ b: String) -> Bool {
        if role == kAXSliderRole || role == kAXIncrementorRole,
           let x = Double(a), let y = Double(b), x.isFinite, y.isFinite { return Self.sameNumber(x, y) }
        if role == kAXTextAreaRole { return BackgroundTextRelay.exactText(a, b) }
        if role == kAXTextFieldRole || role == "AXComboBox" {
            return BackgroundTextRelay.exactText(a, b) || Self.sameNumberWithUnit(shown: a, written: b)
        }
        return a == b
    }

    /// Keynote keeps its opacity as a 32-bit float: a write of 0.537 reads back 0.5370000004768372, and ten
    /// 0.01 steps down from 1 read 0.9000001049. A few single-precision units apart is the same number.
    /// Near zero the units are measured at 1: System Settings' contrast slider stepped 0.2 → 0 read 1.49e-9.
    package static func sameNumber(_ a: Double, _ b: Double) -> Bool {
        a == b || abs(a - b) <= 4 * Double(Float.ulpOfOne) * max(abs(a), abs(b), 1)
    }

    /// A number field formats what it is given: Preview's text size field took "40" and read "40 pt" while
    /// the text kept 24 pt. That is the written value, not a stale one, so the hint about
    /// finishing the edit applies. Only a short unit after the same number counts.
    package static func sameNumberWithUnit(shown: String, written: String) -> Bool {
        guard let wanted = Double(written.trimmingCharacters(in: .whitespaces)), wanted.isFinite else { return false }
        let number = shown.prefix { $0.isNumber || $0 == "." || $0 == "-" }
        let unit = shown.dropFirst(number.count).trimmingCharacters(in: .whitespaces)
        guard let value = Double(number), value == wanted, (1...4).contains(unit.count) else { return false }
        return unit.allSatisfy { $0.isLetter || "%°\"′″".contains($0) }
    }

    /// Keynote's 0.01 step reads back as 0.0099999905 in single precision; three digits say what the control means.
    package static func shownStep(_ step: Double) -> String { String(format: "%.3g", step) }

    package func result(after: String?) -> String {
        func shown(_ value: String?) -> String {
            guard let value else { return "unavailable" }
            if role == kAXCheckBoxRole || role == kAXRadioButtonRole {
                return ["0": "unchecked", "1": "checked", "2": "mixed"][value] ?? HandState.quote(value)
            }
            return HandState.quote(value.count > 120 ? String(value.prefix(119)) + "…" : value)
        }
        let status: String
        if let after {
            if let requested {
                if valuesEqual(after, requested) { status = "requested value observed" }
                else if landedOnNearestStep(after: after), let nearestStep {
                    status = "nearest step observed (it moves in steps of \(Self.shownStep(nearestStep)); the request lies between two steps)"
                }
                else if let before, valuesEqual(before, after), [kAXTextFieldRole, kAXTextAreaRole, "AXComboBox"].contains(role) {
                    // Keynote presenter notes and Tips search report the write as done and keep the old text.
                    status = "the field still holds its old value; some apps accept a written value and ignore it. If the picture also shows the old text, click the field and use `glue type`"
                } else { status = "application unverified (accessibility value differs from request and may be stale; inspect the screenshot and application result before retrying)" }
            }
            else if let before { status = valuesEqual(before, after) ? "unchanged" : "changed" }
            else { status = "change unverified" }
        } else { status = "unverified (target unavailable in current state)" }
        return "observed [\(id)] · before=\(shown(before))" + (requested.map { " requested=\(shown($0))" } ?? "")
            + " after=\(shown(after)) · \(status)"
    }
}
