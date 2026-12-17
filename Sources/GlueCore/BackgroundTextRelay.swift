import AppKit
import ApplicationServices

/// Operates on an already resolved text element, without changing the app's key window.
/// This is a text-editing adapter, not a general keyboard-event replacement.
package struct BackgroundTextRelay {
    package let field: AXUIElement
    package let window: AXUIElement
    package struct Failure: LocalizedError, HandFailure {
        enum Kind {
            case unavailable, wrongWindow, unsupported, invalidRange, verificationFailed, ignored, multipleUnsupported, multipleNotKept
        }
        let kind: Kind
        package let origin: String
        init(_ kind: Kind, file: String = #fileID, line: Int = #line) {
            self.kind = kind
            origin = handOrigin(file, line)
        }
        package var errorDescription: String? {
            switch kind {
            case .unavailable: return "the field does not expose a text selection; no keys were sent"
            case .wrongWindow: return "the text field no longer belongs to the attached window; input stopped. Inspect the document before retrying because it may already have changed"
            case .unsupported: return "this field does not support background text editing"
            case .invalidRange: return "the field's selection is outside its text; nothing was inserted"
            case .verificationFailed: return "the app did not confirm the expected text or selection; inspect the field before retrying because it may have changed"
            case .ignored: return "the app accepted the accessibility text write but left the field unchanged; nothing was inserted"
            case .multipleUnsupported: return "this field takes one selection at a time; nothing was selected. Select and edit each passage in turn"
            case .multipleNotKept: return "this field kept only part of the requested selections; inspect its selection, then select and edit each passage in turn"
            }
        }
    }
    private func attribute(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(field, name as CFString, &value)
        return value
    }
    package static func belongs(_ field: AXUIElement, to window: AXUIElement) -> Bool {
        // A field in an attached sheet reports the sheet as AXWindow. Follow its parents to
        // the document, while still rejecting fields from another document in the same app.
        var current: AXUIElement? = field
        var seen: [AXUIElement] = []
        var owned = false
        for _ in 0..<80 {
            guard let element = current, !seen.contains(where: { CFEqual($0, element) }) else { break }
            if CFEqual(element, window) { owned = true; break }
            seen.append(element)
            var parent: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent)
            current = parent.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        }
        return owned || HandState.detachedEditor(inWindow: window).map { CFEqual($0, field) } == true
    }
    package static func confirmsFirstInput(actual: String, selection: NSRange, expected: String, caret: NSRange) -> Bool {
        !expected.isEmpty && Array(actual.utf8) == Array(expected.utf8)
            && selection == caret && caret.length == 0 && caret.location == (expected as NSString).length
    }
    /// Resolve a replacement only after the retained empty editor lost its AX identity.
    /// A stable direct parent and the app's focused element must name one exact new editor.
    package func replacementAfterFirstInput(parent: AXUIElement, expected: String, selection: NSRange,
                                    focused: AXUIElement?) throws -> AXUIElement {
        guard attribute(kAXParentAttribute) == nil, !Self.belongs(field, to: window),
              Self.belongs(parent, to: window), let focused, !CFEqual(focused, field),
              let actualParent = HandState.element(TargetWindow.attribute(focused, kAXParentAttribute)),
              CFEqual(actualParent, parent), Self.belongs(focused, to: window),
              TargetWindow.attribute(focused, kAXRoleAttribute) as? String == kAXTextAreaRole,
              TargetWindow.attribute(focused, kAXFocusedAttribute) as? Bool == true,
              let children = TargetWindow.attribute(parent, kAXChildrenAttribute) as? [AXUIElement] else {
            throw Failure(.wrongWindow)
        }
        let editors = children.filter { TargetWindow.attribute($0, kAXRoleAttribute) as? String == kAXTextAreaRole }
        guard editors.count == 1, CFEqual(editors[0], focused) else { throw Failure(.wrongWindow) }
        let replacement = BackgroundTextRelay(field: focused, window: window)
        guard Self.confirmsFirstInput(actual: try replacement.text(), selection: try replacement.selection(),
                                      expected: expected, caret: selection) else { throw Failure(.verificationFailed) }
        return focused
    }
    private func checkedText() throws -> NSString {
        guard Self.belongs(field, to: window) else { throw Failure(.wrongWindow) }
        guard let role = attribute(kAXRoleAttribute) as? String,
              [kAXTextAreaRole, kAXTextFieldRole, "AXComboBox"].contains(role),
              attribute(kAXSubroleAttribute) as? String != "AXSecureTextField",
              let value = attribute(kAXValueAttribute) as? String else { throw Failure(.unsupported) }
        return value as NSString
    }
    // Some editors expose rendered line breaks in AXValue but omit them from the
    // indexed string. Require both the exact shorter string and rejection of the
    // visible-length range; ordinary text areas must retain their original offsets.
    private func omittedLineBreak() throws -> Int? {
        let text = try checkedText() as String
        let units = Array(text.utf16)
        guard let line = units.firstIndex(of: 10), line < units.count - 1,
              units.filter({ $0 == 10 }).count == 1, !units.contains(13) else { return nil }
        func indexed(_ length: Int) -> (AXError, String?) {
            var range = CFRange(location: 0, length: length), value: CFTypeRef?
            let result = AXUIElementCopyParameterizedAttributeValue(field, "AXStringForRange" as CFString,
                AXValueCreate(.cfRange, &range)!, &value)
            return (result, value as? String)
        }
        guard indexed(units.count).0 == .noValue else { return nil }
        let shorter = indexed(units.count - 1)
        let expected = String(decoding: units.enumerated().filter { $0.offset != line }.map(\.element), as: UTF16.self)
        guard shorter.0 == .success, let value = shorter.1, Array(value.utf8) == Array(expected.utf8) else { return nil }
        return line
    }
    package static func unambiguousIndexedRange(_ range: NSRange, omittedBreak: Int) -> Bool {
        guard range.location >= 0, range.length >= 0, range.length < Int.max - range.location else { return false }
        return range.location != omittedBreak && range.location + range.length != omittedBreak
    }
    package static func logicalTextRange(_ range: NSRange, omittedBreak: Int) -> NSRange {
        guard range.location >= 0, range.length >= 0, range.length <= Int.max - range.location else { return range }
        let end = range.location + range.length
        let start = range.location > omittedBreak ? range.location + 1 : range.location
        let finish = end > omittedBreak ? end + 1 : end
        return NSRange(location: start, length: finish - start)
    }
    package static func indexedTextRange(_ range: NSRange, omittedBreak: Int) -> NSRange {
        let end = range.location + range.length
        let start = range.location > omittedBreak ? range.location - 1 : range.location
        let finish = end > omittedBreak ? end - 1 : end
        return NSRange(location: start, length: finish - start)
    }
    package func selection() throws -> NSRange {
        guard let raw = attribute(kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else { throw Failure(.unavailable) }
        var value = CFRange()
        guard AXValueGetValue(raw as! AXValue, .cfRange, &value) else { throw Failure(.unavailable) }
        let selected = NSRange(location: value.location, length: value.length)
        if let line = try omittedLineBreak() {
            guard Self.unambiguousIndexedRange(selected, omittedBreak: line) else { throw Failure(.unavailable) }
            return Self.logicalTextRange(selected, omittedBreak: line)
        }
        return selected
    }
    package func select(_ range: NSRange, validate: () throws -> Void = {}) throws {
        let text = try checkedText()
        guard range.location >= 0, range.length >= 0, range.location <= text.length,
              range.length <= text.length - range.location else { throw Failure(.invalidRange) }
        let line = try omittedLineBreak()
        let indexed = line.map { Self.indexedTextRange(range, omittedBreak: $0) } ?? range
        if let line, !Self.unambiguousIndexedRange(indexed, omittedBreak: line) { throw Failure(.invalidRange) }
        var value = CFRange(location: indexed.location, length: indexed.length)
        try validate()
        guard HandInput.set(field, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange, &value)!) == .success else {
            throw Failure(.verificationFailed)
        }
        // Chromium updates its accessibility selection after the setter returns.
        // Read back the exact range without sending the selection a second time.
        for attempt in 0..<10 {
            guard Self.belongs(field, to: window), try checkedText() == text else { throw Failure(.verificationFailed) }
            if try selection() == range { return }
            if attempt < 9 { Thread.sleep(forTimeInterval: 0.02) }
        }
        throw Failure(.verificationFailed)
    }
    package static func exactText(_ a: String, _ b: String) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }

    package func insert(_ string: String, validate: () throws -> Void = {}) throws {
        let before = try checkedText(), range = try selection()
        guard range.location >= 0, range.length >= 0, range.location <= before.length,
              range.length <= before.length - range.location else { throw Failure(.invalidRange) }
        let expected = before.replacingCharacters(in: range, with: string)
        // AX ranges are UTF-16 offsets. Canonically equivalent text can move them.
        guard try selection() == range, Self.exactText(try checkedText() as String, before as String) else {
            throw Failure(.verificationFailed)
        }
        try validate()
        guard HandInput.set(field, kAXSelectedTextAttribute as CFString, string as CFString) == .success else {
            throw Failure(.verificationFailed)
        }
        // Pages' body reports success and keeps its text. Only an unchanged field
        // after a short wait is safe to hand to another input path; anything else may be a partial edit.
        for attempt in 0..<6 {
            let after = try checkedText() as String
            if Self.exactText(after, expected) { return }
            if !Self.exactText(after, before as String) || after == expected { throw Failure(.verificationFailed) }
            if attempt < 5 { Thread.sleep(forTimeInterval: 0.04) }
        }
        guard try selection() == range, Self.exactText(try checkedText() as String, before as String) else {
            throw Failure(.verificationFailed)
        }
        try validate()
        throw Failure(.ignored)
    }
    /// The text the field should hold after inserting at the current selection.
    package func expectedInsertion(_ string: String) throws -> (before: String, expected: String, range: NSRange) {
        let before = try checkedText(), range = try selection()
        guard range.location >= 0, range.length >= 0, range.location <= before.length,
              range.length <= before.length - range.location else { throw Failure(.invalidRange) }
        return (before as String, before.replacingCharacters(in: range, with: string), range)
    }
    package func text() throws -> String { try checkedText() as String }
    /// A multiline editor may omit one rendered line break from its keyboard-updated caret.
    /// Only a whole-field replacement may explicitly move that collapsed caret to its intended end.
    package static func needsSingleNewlineCaretCorrection(text: String, actual: NSRange, expected: NSRange) -> Bool {
        let end = (text as NSString).length
        return text.utf16.filter { $0 == 10 }.count == 1 && !text.utf16.contains(13) && end > 0 && actual.length == 0 && expected.length == 0
            && actual.location == end - 1 && expected.location == end
    }
    package func selectAll() throws {
        try select(NSRange(location: 0, length: checkedText().length))
    }
    package static func deletionRange(in text: String, selection: NSRange) throws -> NSRange {
        let value = text as NSString
        guard selection.location >= 0, selection.length >= 0, selection.location <= value.length,
              selection.length <= value.length - selection.location else { throw Failure(.invalidRange) }
        if selection.length > 0 || selection.location == 0 { return selection }
        return value.rangeOfComposedCharacterSequence(at: selection.location - 1)
    }
    package func backspace(validate: () throws -> Void = {}) throws {
        let text = try checkedText()
        let range = try Self.deletionRange(in: text as String, selection: selection())
        if range.length == 0 { return }
        try select(range, validate: validate)
        try insert("", validate: validate)
    }
    package func placeCaret(at point: CGPoint) throws {
        try select(NSRange(location: range(at: point).location, length: 0))
    }
    package func selectWord(at point: CGPoint) throws -> NSRange {
        let text = try checkedText()
        let hit = try range(at: point)
        let selected = try Self.doubleClickRange(in: text as String, at: hit.location)
        try select(selected)
        return selected
    }
    package static func doubleClickRange(in text: String, at index: Int) throws -> NSRange {
        let attributed = NSAttributedString(string: text)
        guard index >= 0, index < attributed.length else { throw Failure(.invalidRange) }
        return attributed.doubleClick(at: index)
    }
    /// Select the words a person would drag over, named by their text. Only a single match is
    /// chosen: with two the person would have to pick one, so the caller names more of the text.
    package func select(text wanted: String) throws -> NSRange {
        let range = try Self.matchRange(of: wanted, in: checkedText() as String)
        try select(range)
        return range
    }
    /// Several passages selected at once, as a person ⌘-drags over each.
    /// Each text names one place; the ranges go to AXSelectedTextRanges in document order and are
    /// read back. A field that keeps only one selection is reported, not approximated.
    package func select(texts wanted: [String]) throws -> [NSRange] {
        let ranges = try Self.matchRanges(of: wanted, in: checkedText() as String)
        let text = try checkedText()
        let values = ranges.map { range -> AXValue in
            var value = CFRange(location: range.location, length: range.length)
            return AXValueCreate(.cfRange, &value)!
        }
        guard HandInput.set(field, "AXSelectedTextRanges" as CFString, values as CFArray) == .success else {
            throw Failure(.multipleUnsupported)
        }
        for attempt in 0..<10 {
            guard Self.belongs(field, to: window), try checkedText() == text else { throw Failure(.verificationFailed) }
            if selections() == ranges { return ranges }
            if attempt < 9 { Thread.sleep(forTimeInterval: 0.02) }
        }
        throw Failure(.multipleNotKept)
    }
    package func selections() -> [NSRange] {
        guard let raw = attribute("AXSelectedTextRanges") as? [AXValue] else { return [] }
        return raw.compactMap { value in
            var range = CFRange()
            return AXValueGetValue(value, .cfRange, &range) ? NSRange(location: range.location, length: range.length) : nil
        }
    }
    package static func matchRanges(of wanted: [String], in text: String) throws -> [NSRange] {
        let ranges = try wanted.map { try matchRange(of: $0, in: text) }.sorted { $0.location < $1.location }
        for (a, b) in zip(ranges, ranges.dropFirst()) where NSMaxRange(a) > b.location {
            throw TextMatchFailure.overlapping
        }
        return ranges
    }
    package static func matchRange(of wanted: String, in text: String) throws -> NSRange {
        let haystack = text as NSString
        guard !wanted.isEmpty else { throw TextMatchFailure.missing(wanted) }
        func all(_ options: NSString.CompareOptions) -> [NSRange] {
            var found: [NSRange] = [], from = 0
            while from < haystack.length {
                let hit = haystack.range(of: wanted, options: options, range: NSRange(location: from, length: haystack.length - from))
                guard hit.location != NSNotFound else { break }
                found.append(hit); from = hit.location + 1
            }
            return found
        }
        var hits = all([])
        if hits.isEmpty { hits = all([.caseInsensitive]) }
        guard !hits.isEmpty else { throw TextMatchFailure.missing(wanted) }
        guard hits.count == 1 else { throw TextMatchFailure.ambiguous(wanted, hits.count) }
        return hits[0]
    }
    package enum TextMatchFailure: LocalizedError, Equatable {
        case missing(String), ambiguous(String, Int), overlapping
        package var errorDescription: String? {
            switch self {
            case .missing(let text): return "the field's text does not contain \"\(text)\"; nothing was selected"
            case .ambiguous(let text, let count): return "\"\(text)\" appears \(count) times in the field; name more of the surrounding text so one place is meant. Nothing was selected"
            case .overlapping: return "two of the named passages overlap; name separate passages. Nothing was selected"
            }
        }
    }
    package func select(from: CGPoint, to: CGPoint) throws {
        let start = try range(at: from).location, end = try range(at: to).location
        try select(NSRange(location: min(start, end), length: abs(end - start)))
    }
    private func range(at point: CGPoint) throws -> NSRange {
        let text = try checkedText()
        // Chromium can return a successful zero range for screen-position queries.
        // Its character bounds use screen coordinates and resolve the actual glyph.
        var pid: pid_t = 0
        if AXUIElementGetPid(field, &pid) == .success, WebAccess.isChromiumFamily(pid) {
            return NSRange(location: try caretFromBounds(at: point, in: text), length: 0)
        }
        var point = point, raw: CFTypeRef?, range = CFRange()
        guard AXUIElementCopyParameterizedAttributeValue(field, kAXRangeForPositionParameterizedAttribute as CFString,
                AXValueCreate(.cgPoint, &point)!, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cfRange, &range) else {
            return NSRange(location: try caretFromBounds(at: point, in: text), length: 0)
        }
        return NSRange(location: range.location, length: range.length)
    }
    /// A visible glyph, for entering an iWork text object's editor without guessing its centre.
    package func point(atUTF16 index: Int) throws -> CGPoint {
        let text = try checkedText()
        guard index >= 0, index < text.length else { throw Failure(.invalidRange) }
        if let raw = attribute("AXVisibleCharacterRange"), CFGetTypeID(raw) == AXValueGetTypeID() {
            var visible = CFRange()
            guard AXValueGetValue(raw as! AXValue, .cfRange, &visible), index >= visible.location,
                  index - visible.location < visible.length else { throw Failure(.unsupported) }
        }
        guard let rect = bounds(text.rangeOfComposedCharacterSequence(at: index)), rect.width > 0,
              rect.minX.isFinite, rect.minY.isFinite else { throw Failure(.unsupported) }
        return CGPoint(x: rect.midX, y: rect.midY)
    }
    private func bounds(_ range: NSRange) -> CGRect? {
        var value = CFRange(location: range.location, length: range.length), raw: CFTypeRef?, rect = CGRect.null
        guard AXUIElementCopyParameterizedAttributeValue(field, kAXBoundsForRangeParameterizedAttribute as CFString,
                AXValueCreate(.cfRange, &value)!, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID(), AXValueGetValue(raw as! AXValue, .cgRect, &rect),
              rect.height > 0 else { return nil }
        return rect
    }
    /// Pages' body has no AXRangeForPosition but reports each character's bounds.
    /// Search the visible characters for the line under the point and the nearest edge on it.
    private func caretFromBounds(at point: CGPoint, in text: NSString) throws -> Int {
        var visible = NSRange(location: 0, length: text.length)
        if let raw = attribute("AXVisibleCharacterRange"), CFGetTypeID(raw) == AXValueGetTypeID() {
            var value = CFRange()
            if AXValueGetValue(raw as! AXValue, .cfRange, &value) { visible = NSRange(location: value.location, length: value.length) }
        }
        let end = min(text.length, visible.location + min(visible.length, 4000))
        var index = max(0, min(visible.location, text.length)), best: (distance: CGFloat, caret: Int)?
        while index < end {
            let character = text.rangeOfComposedCharacterSequence(at: index)
            defer { index = NSMaxRange(character) }
            guard text.substring(with: character) != "\n", let rect = bounds(character),
                  point.y >= rect.minY, point.y < rect.maxY else { continue }
            let distance = point.x < rect.minX ? rect.minX - point.x : point.x > rect.maxX ? point.x - rect.maxX : 0
            let caret = point.x < rect.midX ? character.location : NSMaxRange(character)
            if best == nil || distance < best!.distance { best = (distance, caret) }
        }
        guard let best else { throw Failure(.unsupported) }
        return best.caret
    }
    /// Gives the field keyboard focus inside its window and keeps the selection the app already has.
    package func focusKeepingSelection() throws -> NSRange {
        let text = try checkedText()
        let before: NSRange
        do { before = try selection() }
        catch let failure as Failure where failure.kind == .unavailable && text.length == 0 {
            // Keynote's empty presenter notes expose their first selection only after focus.
            // An empty field has only one possible caret; nonempty fields still require a read.
            before = NSRange(location: 0, length: 0)
        }
        guard HandInput.set(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { throw Failure(.verificationFailed) }
        for _ in 0..<10 {
            if attribute(kAXFocusedAttribute) as? Bool == true, try selection() == before { return before }
            Thread.sleep(forTimeInterval: 0.03)
        }
        throw Failure(.verificationFailed)
    }
}
