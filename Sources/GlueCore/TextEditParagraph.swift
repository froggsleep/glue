import Foundation

/// UTF-16 range of the paragraph's content, excluding its existing line terminator.
package enum TextEditParagraph {
    /// Preserve the document append command's LF separator and exact UTF-16 end position.
    package static func append(to before: String, text: String) -> (range: NSRange, text: String) {
        let separator = before.isEmpty || before.unicodeScalars.last?.value == 10 ? "" : "\n"
        return (NSRange(location: before.utf16.count, length: 0), separator + text)
    }

    /// Only an existing LF-delimited paragraph may differ; separators and every other byte stay intact.
    package static func singleChange(from before: String, to after: String) -> (number: Int, text: String)? {
        guard !before.unicodeScalars.contains(where: { [13, 8232, 8233].contains($0.value) }),
              !after.unicodeScalars.contains(where: { [13, 8232, 8233].contains($0.value) }) else { return nil }
        let old = before.components(separatedBy: "\n"), new = after.components(separatedBy: "\n")
        guard old.count > 1, old.count == new.count else { return nil }
        let changed = old.indices.filter { !old[$0].utf8.elementsEqual(new[$0].utf8) }
        guard changed.count == 1, let index = changed.first,
              !(index == old.count - 1 && old[index].isEmpty) else { return nil }
        return (index + 1, new[index])
    }

    /// Two adjacent changed LF paragraphs, with an unchanged paragraph on each side.
    /// Never include an unchanged paragraph inside the replacement range.
    package static func adjacentPairChange(from before: String, to after: String) -> (range: NSRange, text: String)? {
        guard !before.unicodeScalars.contains(where: { [13, 8232, 8233].contains($0.value) }),
              !after.unicodeScalars.contains(where: { [13, 8232, 8233].contains($0.value) }) else { return nil }
        let old = before.components(separatedBy: "\n"), new = after.components(separatedBy: "\n")
        guard old.count == new.count else { return nil }
        let changed = old.indices.filter { !old[$0].utf8.elementsEqual(new[$0].utf8) }
        guard changed.count == 2, let first = changed.first, let last = changed.last,
              first > 0, last < old.count - 1, last == first + 1,
              let start = try? range(in: before, number: first + 1),
              let end = try? range(in: before, number: last + 1) else { return nil }
        let range = NSRange(location: start.location, length: NSMaxRange(end) - start.location)
        let text = new[first...last].joined(separator: "\n")
        guard (before as NSString).replacingCharacters(in: range, with: text).utf8.elementsEqual(after.utf8) else { return nil }
        return (range, text)
    }

    package static func range(in text: String, number: Int) throws -> NSRange {
        let value = text as NSString
        guard number > 0, value.length > 0 else { throw DocumentEdit.Failure(message: "no such paragraph", code: "not_found") }
        var start = 0
        for index in 1...number {
            guard start < value.length else { throw DocumentEdit.Failure(message: "no such paragraph", code: "not_found") }
            var end = 0, contentsEnd = 0
            value.getParagraphStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
            if index == number { return NSRange(location: start, length: contentsEnd - start) }
            start = end
        }
        throw DocumentEdit.Failure(message: "no such paragraph", code: "not_found")
    }
}
