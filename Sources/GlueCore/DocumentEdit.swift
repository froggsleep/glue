import AppKit
import ApplicationServices
import Foundation

/// Writes into a TextEdit, Pages or Word document's text, or a Numbers cell, and lists, moves or resizes the shapes,
/// pictures and other objects of a Keynote slide or Pages document, through the app's own Apple Events commands
/// instead of typing into the window or dragging on it.
///
/// The command names the attached window by its window number (Cocoa scripting reports it as the window's
/// `id`), so another document of the same app is never touched, and the app does not come forward.
/// Word reports no window id (`id of window` is missing value, `window number` is an index), so there the
/// window is found by its caption, which is the title glue reads, and two windows with that caption are refused.
/// It refuses while the person is in that document: the app is frontmost and its front window shows the
/// same document. Numbers keeps the person's place across the write: the active sheet and whichever of its
/// tables holds the selection, also when the write goes to another table or sheet. It also refuses while that
/// Numbers window has a cell editor open, even behind another app: any cell write closes the editor and commits
/// the half-typed entry, so the person's next keys replace the cell instead of continuing it.
/// An iWork object has no accessibility element, so a background drag cannot reach it;
/// objects are named by their number in the slide's or document's object list instead.
package enum DocumentEdit {
    package enum Operation: String, CaseIterable { case text, append, paragraph, cell, objects, move, size

        var isObject: Bool { self == .objects || self == .move || self == .size }
    }

    package struct Failure: HandFailure, LocalizedError {
        let message: String
        package let origin: String
        let code: String
        package var reason: String?
        package let scriptError: Int?

        init(message: HandMessage, code: String = "document_unverified", scriptError: Int? = nil,
             file: String = #fileID, line: Int = #line) {
            self.init(message: message.text, code: code, scriptError: scriptError, file: file, line: line)
            reason = message.template
        }

        @_disfavoredOverload
        init(message: some StringProtocol, code: String = "document_unverified", scriptError: Int? = nil,
             file: String = #fileID, line: Int = #line) {
            self.scriptError = scriptError
            self.message = String(message)
            self.code = code
            origin = handOrigin(file, line)
        }
        package var errorDescription: String? { message }
    }

    package struct Reply {
        let text: String
        let excerpt: Bool
        var pagesEditMayMoveSelection = false
        var pagesTextUnchanged = false
        var textEditAppendHasNoUndo = false
        var textEditAppendInheritsColor = false
        var textEditParagraphHasNoUndo = false
        var textEditWholeTextReplacesFormatting = false
        var textEditTextUsedParagraph = false
        var textEditTextUnchanged = false
        var textEditParagraphUnchanged = false
        var textEditRTFSaveMayComposeAccents = false

        var description: String {
            let saveNote = textEditRTFSaveMayComposeAccents
                ? "TextEdit can combine decomposed accents when saving as RTF. This reply reads the open document; it does not verify saved-file bytes.\n"
                : ""
            if textEditParagraphUnchanged {
                return saveNote + "The requested paragraph already matches exactly. glue did not write or add an Undo step.\n"
                    + (excerpt ? "Read-back excerpt (first 20000 characters; remaining text omitted):\n" : "The document reads:\n") + text
            }
            if textEditTextUnchanged || pagesTextUnchanged {
                return saveNote + "The requested text already matches the document exactly. glue did not write or add an Undo step.\n"
                    + (excerpt ? "Read-back excerpt (first 20000 characters; remaining text omitted):\n" : "It reads:\n") + text
            }
            let readback = excerpt
                ? "The app completed the edit. Read-back excerpt (first 20000 characters; remaining text omitted, not verified by this reply). Do not repeat the edit to retrieve the omitted text:\n" + text
                : "It now reads:\n" + text
            let pagesNote = pagesEditMayMoveSelection
                ? "Pages can move the caret or collapse the selection when appending text, replacing a paragraph or replacing the whole body. glue does not restore the previous selection.\n"
                : ""
            return saveNote + pagesNote + (textEditTextUsedParagraph
                ? "Only one paragraph differed, so glue replaced that paragraph. Formatting in other paragraphs stays in place; formatting within the replaced paragraph may change.\n"
                : "") + (textEditAppendHasNoUndo
                ? "TextEdit does not create a separate Undo step for this background append. Command-Z may undo earlier typing, or undo an earlier whole-text replacement along with this append.\nTextEdit may move the caret to the end. glue does not restore the earlier caret after appending.\nThe appended text starts with the last character’s font and size. TextEdit may substitute fonts for some characters, including Korean text and emoji. \(textEditAppendInheritsColor ? "Text color is inherited; other rich-text attributes are not copied." : "Text color and other rich-text attributes are not inherited.")\n"
                : textEditParagraphHasNoUndo
                    ? "TextEdit does not create a separate Undo step for this background paragraph replacement. Command-Z may undo earlier typing, or undo an earlier whole-text replacement along with this paragraph change.\nTextEdit may collapse a selection that overlaps the replaced paragraph to a caret. glue does not restore the earlier selection.\n"
                    : textEditWholeTextReplacesFormatting
                        ? "Replacing all text in TextEdit can reset fonts, sizes, styles, and colors even where the wording stays the same. glue does not preserve rich-text formatting or the earlier selection for this operation.\n"
                        : "") + readback
        }
    }

    // A separate AX selection write cannot atomically check whether input arrived.
    // Leave TextEdit's selection alone after append rather than overwrite a newer caret.

    // Foundation Process can decompose Unicode arguments on macOS. Transport the
    // TextEdit replacement or append as ASCII, then recover its original UTF-8 before sending the Apple Event.
    package static func textEditAppendArgument(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    package static let textEditAppendInputScript = """
    on textEditAppendText(encoded)
      set bytes to current application's NSData's alloc()'s initWithBase64EncodedString:encoded options:0
      return (current application's NSString's alloc()'s initWithData:bytes encoding:(current application's NSUTF8StringEncoding)) as text
    end textEditAppendText
    """

    // Frame the response in the script, so document text cannot impersonate a completion receipt.
    package static let textEditReplyScript = """
    on textEditReply(body)
      if (count characters of body) > 20000 then
        return "glue-excerpt-v1" & linefeed & (text 1 thru 20000 of body)
      end if
      return "glue-full-v1" & linefeed & body
    end textEditReply
    """

    package static func textEditReply(_ output: String, operation: Operation? = nil) throws -> Reply {
        let unchangedMarker = "glue-unchanged-v1\n"
        let unchanged = operation == .text && output.hasPrefix(unchangedMarker)
        let unchangedParagraphMarker = "glue-paragraph-unchanged-v1\n"
        let unchangedParagraph = operation == .paragraph && output.hasPrefix(unchangedParagraphMarker)
        let framedOutput = unchanged ? String(output.dropFirst(unchangedMarker.count))
            : unchangedParagraph ? String(output.dropFirst(unchangedParagraphMarker.count)) : output
        let paragraphMarker = "glue-paragraph-v1\n"
        let usedParagraph = operation == .text && !unchanged && framedOutput.hasPrefix(paragraphMarker)
        let paragraphOutput = usedParagraph ? String(framedOutput.dropFirst(paragraphMarker.count)) : framedOutput
        let richMarker = "glue-rich-append-v1\n"
        let richAppend = operation == .append && paragraphOutput.hasPrefix(richMarker)
        let output = richAppend ? String(paragraphOutput.dropFirst(richMarker.count)) : paragraphOutput
        for (prefix, excerpt) in [("glue-full-v1\n", false), ("glue-excerpt-v1\n", true)] {
            if output.hasPrefix(prefix) {
                // osascript adds one newline. Preserve the document's own leading/trailing newlines.
                var body = String(output.dropFirst(prefix.count))
                if body.hasSuffix("\n") { body.removeLast() }
                return Reply(text: body, excerpt: excerpt, textEditAppendHasNoUndo: operation == .append, textEditAppendInheritsColor: richAppend,
                             textEditParagraphHasNoUndo: (operation == .paragraph && !unchangedParagraph) || usedParagraph,
                             textEditWholeTextReplacesFormatting: operation == .text && !usedParagraph && !unchanged,
                             textEditTextUsedParagraph: usedParagraph, textEditTextUnchanged: unchanged,
                             textEditParagraphUnchanged: unchangedParagraph,
                             textEditRTFSaveMayComposeAccents:
                                body.unicodeScalars.contains { $0.properties.generalCategory == .nonspacingMark }
                                && Array(body.utf8) != Array(body.precomposedStringWithCanonicalMapping.utf8))
            }
        }
        throw Failure(message: "the app's edit completion reply was not recognized; the edit may have landed. Read the document before trying again")
    }

    // Compare UTF-8 data so canonically equivalent NFC/NFD strings remain distinct requests.
    package static let textEditIdenticalTextScript = """
    on textEditTextIsIdentical(oldText, newText)
      set oldString to current application's NSString's stringWithString:oldText
      set newString to current application's NSString's stringWithString:newText
      set oldBytes to oldString's dataUsingEncoding:(current application's NSUTF8StringEncoding)
      set newBytes to newString's dataUsingEncoding:(current application's NSUTF8StringEncoding)
      return (oldBytes's isEqualToData:newBytes) as boolean
    end textEditTextIsIdentical
    """

    // TextEdit's characters a thru b setter applies the string to each element, not one range.
    // Limit the alternative path to one changed LF-delimited paragraph with unchanged separators.
    // Compare NSStrings literally: AppleScript text equality ignores some Unicode distinctions.
    package static let textEditSingleParagraphScript = """
    on textEditCheckParagraphLength(oldText, newText)
      set oldString to current application's NSString's stringWithString:oldText
      set newString to current application's NSString's stringWithString:newText
      if ((oldString's |length|()) as integer) is not ((newString's |length|()) as integer) then error "glue: paragraph length changes undo positions" number 1012
    end textEditCheckParagraphLength
    on textEditCheckParagraphUndo(oldText, newText)
      my textEditCheckParagraphLength(oldText, newText)
      -- Earlier typing may belong to this paragraph. Equal length does not protect its Undo range.
      error "glue: paragraph replacement corrupts undo contents" number 1013
    end textEditCheckParagraphUndo
    on textEditSingleParagraph(oldText, newText)
      set oldString to current application's NSString's stringWithString:oldText
      set newString to current application's NSString's stringWithString:newText
      repeat with separatorCode in {13, 8232, 8233}
        set delimiterString to character id separatorCode
        if oldText contains delimiterString or newText contains delimiterString then return missing value
      end repeat
      set oldParts to oldString's componentsSeparatedByString:linefeed
      set newParts to newString's componentsSeparatedByString:linefeed
      set partCount to (oldParts's |count|()) as integer
      if partCount < 2 or partCount is not ((newParts's |count|()) as integer) then return missing value
      set changed to -1
      repeat with i from 0 to (partCount - 1)
        set oldPart to oldParts's objectAtIndex:i
        set newPart to newParts's objectAtIndex:i
        if not ((oldPart's isEqualToString:newPart) as boolean) then
          if changed is not -1 then return missing value
          set changed to i
        end if
      end repeat
      if changed is -1 then return missing value
      set oldPart to oldParts's objectAtIndex:changed
      if changed is (partCount - 1) and ((oldPart's |length|()) as integer) is 0 then return missing value
      set replacement to (newParts's objectAtIndex:changed) as text
      if changed < (partCount - 1) then set replacement to replacement & linefeed
      return {changed + 1, replacement}
    end textEditSingleParagraph
    """

    package enum Family: String { case textEdit, pages, numbers, word, keynote }

    package static func family(bundleID: String) -> Family? {
        switch bundleID {
        case "com.apple.TextEdit": return .textEdit
        case "com.apple.iWork.Pages", "com.apple.Pages": return .pages
        case "com.apple.iWork.Numbers", "com.apple.Numbers": return .numbers
        case "com.microsoft.Word": return .word
        case "com.apple.iWork.Keynote": return .keynote
        default: return nil
        }
    }

    package static let usage = "use glue doc text \"<text>\", glue doc append \"<paragraph>\", glue doc paragraph <n> \"<text>\" (TextEdit, Pages, Word) or glue doc cell [<sheet>::][<table>::]<A1> \"<value>\" (Numbers), or glue doc objects, glue doc move <n> <x>,<y>, glue doc size <n> <width>,<height> (Keynote slide, Pages document)"

    /// Checks the words after `doc` and returns the operation with its arguments for the script.
    package static func parse(_ args: [String]) throws -> (Operation, [String]) {
        guard let first = args.first, let operation = Operation(rawValue: first.lowercased()) else { throw Failure(message: usage, code: "invalid_request") }
        let rest = Array(args.dropFirst())
        switch operation {
        case .text, .append:
            guard rest.count == 1 else { throw Failure(message: usage, code: "invalid_request") }
        case .paragraph:
            guard rest.count == 2, let n = Int(rest[0]), n > 0 else { throw Failure(message: usage, code: "invalid_request") }
        case .cell:
            guard rest.count == 2, let (sheet, table, cell) = cellAddress(rest[0]) else { throw Failure(message: usage, code: "invalid_request") }
            return (operation, [cell, rest[1], table, sheet])
        case .objects:
            guard rest.isEmpty else { throw Failure(message: usage, code: "invalid_request") }
            return (operation, [""])
        case .move, .size:
            guard rest.count == 2, let n = Int(rest[0]), n > 0, let (a, b) = pair(rest[1]),
                  operation == .move || (a > 0 && b > 0) else { throw Failure(message: usage, code: "invalid_request") }
            return (operation, [String(n), String(a), String(b)])
        }
        return (operation, rest)
    }

    /// Numbers' own reference form: `B3`, `Table 2::B3` or `Sheet 2::Table 2::B3`. Empty names mean the active
    /// sheet and its first table.
    package static func cellAddress(_ address: String) -> (sheet: String, table: String, cell: String)? {
        let parts = address.components(separatedBy: "::").map { $0.trimmingCharacters(in: .whitespaces) }
        guard (1...3).contains(parts.count), let cell = parts.last,
              cell.range(of: "^[A-Za-z]{1,3}[0-9]{1,6}$", options: .regularExpression) != nil,
              !parts.dropLast().contains(where: \.isEmpty) else { return nil }
        return (parts.count == 3 ? parts[0] : "", parts.count >= 2 ? parts[parts.count - 2] : "", cell)
    }

    /// `300,400` in points, as the app's inspector shows them.
    package static func pair(_ text: String) -> (Int, Int)? {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]) else { return nil }
        return (a, b)
    }

    package static func supports(_ operation: Operation, _ family: Family) -> Bool {
        switch family {
        case .numbers: return operation == .cell
        case .keynote: return operation.isObject
        case .pages: return operation != .cell
        case .textEdit, .word: return operation != .cell && !operation.isObject
        }
    }

    /// Keynote's objects are those of the slide showing in the window; Pages' are the document's floating objects.
    /// Each line reads `<n> <class> at <x>,<y> size <width>x<height>`, with the object's text when it has some.
    package static func objectWrite(_ family: Family) -> String {
        let holder = family == .keynote ? "current slide of d" : "d"
        return """
                set holder to \(holder)
                set k to count iWork items of holder
                if op is not "objects" then
                  set n to a1 as integer
                  if n > k then error "glue: no object" number 1010
                  set x to iWork item n of holder
                  -- Read the flag inside try (some objects have none) but raise outside it, or the try swallows 1011
                  -- and the app's own "locked object" error (-10006) reaches the reply (Keynote).
                  set isLocked to false
                  try
                    set isLocked to locked of x
                  end try
                  if isLocked then error "glue: locked object" number 1011
                  if op is "move" then
                    set position of x to {a2 as integer, a3 as integer}
                  else
                    set width of x to a2 as integer
                    set height of x to a3 as integer
                  end if
                  set i0 to n
                  set i1 to n
                else
                  set i0 to 1
                  set i1 to k
                end if
                set out to ""
                repeat with i from i0 to i1
                  set x to iWork item i of holder
                  set p to position of x
                  set ln to (i as text) & " " & ((class of x) as text) & " at " & ((item 1 of p) as integer as text) & "," & ((item 2 of p) as integer as text) & " size " & ((width of x) as integer as text) & "x" & ((height of x) as integer as text)
                  try
                    set t to object text of x as text
                    if t is not "" then
                      if (count t) > 40 then set t to (text 1 thru 40 of t) & "…"
                      set ln to ln & " text \\"" & t & "\\""
                    end if
                  end try
                  set out to out & ln & linefeed
                end repeat
                if out is "" then return "(no objects)"
                return out
            """
    }

    /// The window number, the operation and its words arrive as arguments; nothing is spliced into the script.
    package static func appleScript(_ family: Family, bundleID: String, operation: Operation = .text) -> String {
        var write: String
        switch family {
        case .keynote:
            write = objectWrite(family)
        case .textEdit:
            write = """
                if op is "text" then
                  set a1 to my textEditAppendText(a1)
                  set currentText to text of d as text
                  if my textEditTextIsIdentical(currentText, a1) then return "glue-unchanged-v1" & linefeed & my textEditReply(currentText)
                  set changedParagraph to my textEditSingleParagraph(currentText, a1)
                  if changedParagraph is not missing value then
                    set n to item 1 of changedParagraph
                    my textEditCheckParagraphUndo(paragraph n of text of d as text, item 2 of changedParagraph)
                    set paragraph n of text of d to item 2 of changedParagraph
                    return "glue-paragraph-v1" & linefeed & my textEditReply(text of d as text)
                  end if
                  set text of d to a1
                else if op is "append" then
                  set a1 to my textEditAppendText(a1)
                  set t to text of d
                  if t is not "" and t does not end with linefeed then set a1 to linefeed & a1
                  if a3 is not "" then
                    set expectedBody to my textEditAppendText(a2)
                    if not my textEditTextIsIdentical(t as text, expectedBody) then error "glue: append source changed" number 1014
                    set richPayload to read POSIX file a3 as «class RTF »
                    if a4 is "" then error "glue: append style changed" number 1015
                    if not my textEditTextIsIdentical(my textEditAppendStyle(d), my textEditAppendText(a4)) then error "glue: append style changed" number 1015
                    if not my textEditTextIsIdentical(text of d as text, expectedBody) then error "glue: append source changed" number 1014
                    if frontmost and id of window 1 is wanted then error "glue: person in document" number 1004
                    tell text of d to make new paragraph at end with data richPayload
                    return "glue-rich-append-v1" & linefeed & my textEditReply(text of d as text)
                  else if t is "" then
                    tell text of d to make new paragraph at end with data a1
                  else
                    set endFont to font of last character of text of d
                    set endSize to size of last character of text of d
                    tell text of d to make new paragraph at end with data a1 with properties {font:endFont, size:endSize}
                  end if
                else
                  set a2 to my textEditAppendText(a2)
                  set n to a1 as integer
                  if n > (count paragraphs of text of d) then error "glue: no paragraph" number 1005
                  set old to paragraph n of text of d
                  if old ends with (return & linefeed) then
                    set a2 to a2 & return & linefeed
                  else if old ends with linefeed then
                    set a2 to a2 & linefeed
                  else if old ends with return then
                    set a2 to a2 & return
                  else if old ends with (character id 8233) then
                    set a2 to a2 & (character id 8233)
                  end if
                  if my textEditTextIsIdentical(old as text, a2) then return "glue-paragraph-unchanged-v1" & linefeed & my textEditReply(text of d as text)
                  my textEditCheckParagraphUndo(old as text, a2)
                  set paragraph n of text of d to a2
                end if
                return my textEditReply(text of d as text)
            """
        case .pages:
            write = """
                if op is "text" then
                  set a1 to my textEditAppendText(a1)
                  if my textEditTextIsIdentical(body text of d as text, a1) then return "glue-pages-unchanged-v1" & linefeed & (body text of d as text)
                  if a3 is "selection-protected" then error "glue: Pages body selection would collapse" number 1017
                  set body text of d to a1
                else if op is "append" then
                  set a1 to my textEditAppendText(a1)
                  if (count paragraphs of body text of d) is 0 then
                    set body text of d to a1
                  else
                    set paragraph -1 of body text of d to ((paragraph -1 of body text of d) & return & a1)
                  end if
                else
                  set n to a1 as integer
                  if n > (count paragraphs of body text of d) then error "glue: no paragraph" number 1005
                  set a2 to my textEditAppendText(a2)
                  if my textEditTextIsIdentical(paragraph n of body text of d as text, a2) then return "glue-pages-unchanged-v1" & linefeed & (body text of d as text)
                  if a3 is "selection-protected" then error "glue: Pages body selection would collapse" number 1017
                  set paragraph n of body text of d to a2
                end if
                return "glue-pages-written-v1" & linefeed & (body text of d as text)
            """
        case .word:
            // Paragraph marks stay: append adds one before the new text, paragraph n replaces up to its mark.
            write = """
                if op is "text" then
                  set content of text object of d to a1
                else if op is "append" then
                  set t to content of text object of d
                  if t is not "" and t is not return then insert paragraph at end of text object of d
                  insert text a1 at end of text object of d
                else
                  set n to a1 as integer
                  if n > (count paragraphs of d) then error "glue: no paragraph" number 1005
                  set r to text object of paragraph n of d
                  set e to end of content of r
                  if (content of r) ends with return then set e to e - 1
                  set content of (create range d start (start of content of r) end e) to a2
                end if
                return content of text object of d
            """
        case .numbers:
            // Writing a cell selects it, and a cell on another sheet makes that sheet active:
            // note the person's sheet and selected table first and put both back.
            write = """
                set homeSheet to active sheet of d
                set homeName to name of homeSheet
                set keptTable to missing value
                set kept to missing value
                repeat with t in tables of homeSheet
                  try
                    set kept to name of selection range of t
                    if kept is not missing value then
                      set keptTable to name of t
                      exit repeat
                    end if
                  end try
                end repeat
                set s to homeSheet
                if a4 is not "" then
                  try
                    set s to sheet a4 of d
                    get name of s
                  on error
                    error "glue: no sheet" number 1008
                  end try
                end if
                try
                  if a3 is "" then
                    set t to table 1 of s
                  else
                    set t to table a3 of s
                  end if
                  get name of t
                on error
                  error "glue: no table" number 1009
                end try
                set requestedValue to my textEditAppendText(a2)
                -- Reassigning the same formula still creates native Undo and clears Redo.
                -- Exact formula bytes skip the write; an existing error remains a failure.
                if requestedValue starts with "=" then
                  set existingFormula to formula of cell a1 of t
                  if existingFormula is not missing value then
                    if my textEditTextIsIdentical(existingFormula, requestedValue) then
                      set existingValue to value of cell a1 of t
                      if existingValue is not missing value then return existingValue as text
                      error "glue: unchanged formula has no calculated value" number 1016
                    end if
                  end if
                end if
                set value of cell a1 of t to requestedValue
                set cellValue to value of cell a1 of t
                set shown to cellValue as text
                if name of active sheet of d is not homeName then set active sheet of d to sheet homeName of d
                if keptTable is not missing value then
                  tell table keptTable of sheet homeName of d to set selection range to range kept
                end if
                -- Check the typed value after restoring the person's selection. Literal text
                -- "missing value" and a formula returning an empty string are valid results.
                if requestedValue starts with "=" and cellValue is missing value then error "glue: formula has no calculated value" number 1014
                return shown
            """
        }
        if operation.isObject { write = objectWrite(family) }
        if family == .word { return wordScript(write, bundleID: bundleID) }
        let nameCollisionGuard = family == .textEdit
            ? "if not (my textEditFilesAreDistinct(path of document of window 1, path of d)) then error \"glue: person in document\" number 1004"
            : "error \"glue: person in document\" number 1004"
        let prelude = family == .textEdit ? textEditFileIdentityScript + "\n" + textEditReplyScript + "\n" + textEditAppendInputScript + "\n" + textEditSingleParagraphScript + "\n" + textEditIdenticalTextScript + "\n" + textEditAppendStyleScript : ((family == .pages && (operation == .text || operation == .append || operation == .paragraph)) || family == .numbers ? "use framework \"Foundation\"\nuse scripting additions\n" + textEditAppendInputScript + ((family == .pages || family == .numbers) ? "\n" + textEditIdenticalTextScript : "") : "")
        let documentBinding = family == .textEdit
            ? "set d to a reference to document of window id wanted"
            : "set d to document of w"
        return """
        \(prelude)
        on run argv
          set wanted to (item 1 of argv) as integer
          set op to item 2 of argv
          set a1 to item 3 of argv
          set a2 to ""
          if (count argv) > 3 then set a2 to item 4 of argv
          set a3 to ""
          if (count argv) > 4 then set a3 to item 5 of argv
          set a4 to ""
          if (count argv) > 5 then set a4 to item 6 of argv
          tell application id "\(bundleID)"
            set d to missing value
            repeat with w in windows
              if id of w is wanted then
                \(documentBinding)
                exit repeat
              end if
            end repeat
            if d is missing value then error "glue: no window" number 1001
            if frontmost then
              set frontName to missing value
              try
                set frontName to name of document of window 1
              end try
              if id of window 1 is wanted then error "glue: person in document" number 1004
              if frontName is (name of d) then
                \(nameCollisionGuard)
              end if
            end if
        \(write)
          end tell
        end run
        """
    }

    /// A title collision may be relaxed only for two verified, distinct existing TextEdit files.
    /// Unknown paths, unsaved documents, links and two windows onto one file retain refusal.
    package static let textEditFileIdentityScript = """
    use framework "Foundation"
    use scripting additions
    on textEditFilesAreDistinct(frontPath, targetPath)
      if frontPath is missing value or targetPath is missing value then return false
      if frontPath is "" or targetPath is "" then return false
      try
        set fm to current application's NSFileManager's defaultManager()
        set frontAttrs to fm's attributesOfItemAtPath:frontPath |error|:(missing value)
        set targetAttrs to fm's attributesOfItemAtPath:targetPath |error|:(missing value)
        if frontAttrs is missing value or targetAttrs is missing value then return false
        if ((frontAttrs's objectForKey:"NSFileType") as text) is not "NSFileTypeRegular" then return false
        if ((targetAttrs's objectForKey:"NSFileType") as text) is not "NSFileTypeRegular" then return false
        set frontDevice to (frontAttrs's objectForKey:"NSFileSystemNumber") as text
        set targetDevice to (targetAttrs's objectForKey:"NSFileSystemNumber") as text
        set frontInode to (frontAttrs's objectForKey:"NSFileSystemFileNumber") as text
        set targetInode to (targetAttrs's objectForKey:"NSFileSystemFileNumber") as text
        return frontDevice is not targetDevice or frontInode is not targetInode
      on error
        return false
      end try
    end textEditFilesAreDistinct
    """

    package static func pagesReply(_ output: String) throws -> Reply {
        for (prefix, unchanged) in [("glue-pages-unchanged-v1\n", true), ("glue-pages-written-v1\n", false)] {
            if output.hasPrefix(prefix) {
                return Reply(text: String(output.dropFirst(prefix.count)).trimmingCharacters(in: .newlines),
                             excerpt: false, pagesEditMayMoveSelection: !unchanged, pagesTextUnchanged: unchanged)
            }
        }
        throw Failure(message: "the app's edit completion reply was not recognized; the edit may have landed. Read the document before trying again")
    }

    /// The first argument is the window's caption instead of its number.
    package static func wordScript(_ write: String, bundleID: String) -> String {
        """
        on run argv
          set wanted to item 1 of argv
          set op to item 2 of argv
          set a1 to item 3 of argv
          set a2 to ""
          if (count argv) > 3 then set a2 to item 4 of argv
          tell application id "\(bundleID)"
            -- Word answers -1708 to repeat with w in windows; it reads every caption in one event.
            set d to missing value
            set seen to 0
            set caps to {} & (caption of every window)
            repeat with k from 1 to count caps
              if item k of caps is wanted then
                set seen to seen + 1
                set d to document of window k
              end if
            end repeat
            if seen is 0 then error "glue: no window" number 1001
            if seen > 1 then error "glue: same caption" number 1007
            if frontmost then
              set frontName to missing value
              try
                set frontName to caption of active window
              end try
              if frontName is wanted then error "glue: person in document" number 1004
            end if
        \(write)
          end tell
        end run
        """
    }

    /// Word and Pages separate paragraphs with return; the reply reads them as lines. A bare return left in the reply
    /// sends a terminal back to the line start, so only the last paragraph shows (Pages append).
    package static func replyLines(_ output: String, _ family: Family) -> String {
        family == .word || family == .pages ? output.replacingOccurrences(of: "\r", with: "\n") : output
    }

    package static func interpret(output: String, error: String, status: Int32, family: Family? = nil) throws -> String {
        if status == 0 { return output.trimmingCharacters(in: .newlines) }
        let number = AppleScriptError.number(error)
        if family == .pages, AppleScriptError.isGuard(error, code: 1017, message: "Pages body selection would collapse") {
            throw Failure(message: "Pages would collapse the selected body text, so glue did not write", code: "selection_would_collapse", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1015, message: "append style changed") {
            throw Failure(message: "the end formatting changed while glue prepared the append; glue did not write. Read it again before retrying", code: "document_changed", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1014, message: "append source changed") {
            throw Failure(message: "the document changed while glue prepared the append; glue did not write. Read it again before retrying", code: "document_changed", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1004, message: "person in document") {
            // TextEdit's scripting order can disagree with its visible key window.
            // Preserve the refusal without asserting that the person is in the target.
            if family == .textEdit {
                throw Failure(message: "TextEdit could not confirm that this document is in the background, so glue did not write. Check the active document before trying again.", scriptError: number)
            }
            throw Failure(message: "the person is working in this document, so glue did not write; a write would change it under their caret. Wait until they switch to another app or document", code: "document_busy", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1001, message: "no window") {
            throw Failure(message: "the app's scripting could not find the attached window; run glue state and attach again", code: "window_gone", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1007, message: "same caption") {
            throw Failure(message: "two windows of this app have the same title, so glue cannot tell which document is attached; no edit was made", code: "ambiguous_window", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1008, message: "no sheet") {
            throw Failure(message: "the document has no sheet with that name; use the sheet name as Numbers shows it on the sheet tab", code: "not_found", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1009, message: "no table") {
            throw Failure(message: "that sheet has no table with that name; write the address as <table>::<cell> or <sheet>::<table>::<cell> with the names Numbers shows", code: "not_found", scriptError: number)
        }
        if family == .numbers, AppleScriptError.isGuard(error, code: 1016, message: "unchanged formula has no calculated value") {
            throw Failure(message: "The cell already contains this exact formula, but Numbers returned no calculated value. glue did not write or add an Undo step. Inspect the existing formula error before changing it.", code: "formula_unverified", scriptError: number)
        }
        if family == .numbers, AppleScriptError.isGuard(error, code: 1014, message: "formula has no calculated value") {
            throw Failure(message: "Numbers received the formula but returned no calculated value. The cell may contain a formula error; inspect it before replacing it. The previous value was not restored.", code: "formula_unverified", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1010, message: "no object") {
            throw Failure(message: "there is no object with that number; list them with glue doc objects first", code: "not_found", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1011, message: "locked object") {
            throw Failure(message: "that object is locked in the app, so glue did not move or resize it; the person can unlock it (Arrange › Unlock)", code: "disabled", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1005, message: "no paragraph") {
            throw Failure(message: "the document has fewer paragraphs than that; read it with glue text first", code: "not_found", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1013, message: "paragraph replacement corrupts undo contents") {
            throw Failure(message: "glue did not write: replacing a TextEdit paragraph can make Undo delete characters from the replacement, even when its length stays the same. Background paragraph replacement is not supported.", code: "unsupported_target", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1012, message: "paragraph length changes undo positions") {
            throw Failure(message: "glue did not write: changing a TextEdit paragraph's length can make Undo delete the wrong characters from earlier typing. This background paragraph edit is not supported.", code: "unsupported_target", scriptError: number)
        }
        if number == -1743 {
            throw Failure(message: "glue is not allowed to control this app yet. Ask the person to allow glue under System Settings › Privacy & Security › Automation", code: "automation_denied", scriptError: number)
        }
        throw Failure(message: "the edit result is uncertain; inspect the document before trying again: " + error.trimmingCharacters(in: .whitespacesAndNewlines), code: "script_failed", scriptError: number)
    }

    /// A Numbers cell being typed into is the focused text area of its window; with no editor open the table
    /// itself is focused. Writing any cell, in any table or sheet, closed that editor and committed what was
    /// typed so far, and the person's next key replaced the cell (12 of 12).
    package static func editorOpen(focusedRole: String?, focusedWindowTitle: String?, windowTitle: String) -> Bool {
        guard focusedRole == kAXTextAreaRole as String else { return false }
        return windowTitle.isEmpty || focusedWindowTitle == nil || focusedWindowTitle == windowTitle
    }

    package static func numbersEditorOpen(pid: pid_t, windowTitle: String, windowNumber: Int? = nil) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        // Numbers retains a formula editor when another document becomes key. Saving
        // or writing its document still commits it, even though it is no longer focused.
        if let windowNumber,
           let windows = TargetWindow.attribute(app, kAXWindowsAttribute) as? [AXUIElement],
           let target = windows.first(where: { BackgroundKeyRelay.exactNumber($0).map(Int.init) == windowNumber }),
           let document = TargetWindow.attribute(target, kAXDocumentAttribute) as? String,
           !document.isEmpty,
           windows.contains(where: {
               TargetWindow.attribute($0, kAXSubroleAttribute) as? String == "AXFormulaEditingWindow"
                   && TargetWindow.attribute($0, kAXDocumentAttribute) as? String == document
           }) {
            return true
        }
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let element = focused as! AXUIElement
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        var window: CFTypeRef?
        var title: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &window) == .success,
           let window, CFGetTypeID(window) == AXUIElementGetTypeID() {
            AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title)
        }
        return editorOpen(focusedRole: role as? String, focusedWindowTitle: title as? String, windowTitle: windowTitle)
    }

    package static let editorOpenMessage = "the person has a cell open for typing in this document, so glue did not write; any cell write closes their entry and their next keys replace the cell. Wait until they finish the entry (Return or Tab) or leave the cell, then try again"


    // Read the live final character, not a saved file or a previous selection. RTF
    // preserves its native color space; AX attributed text can verify composed tails.
    // If RTF cannot represent the requested bytes/attributes exactly, keep the
    // existing plain append path and its explicit formatting limitation.
    // Foundation can compose decomposed accents while encoding some fonts.
    // Let it encode native font/color tables, then encode only our suffix as
    // explicit UTF-16 RTF controls. Never rewrite the source document's RTF.
    package static func textEditExactRTF(_ text: String, attributes: [NSAttributedString.Key: Any]) -> Data? {
        let marker = "GLUERTFTEXT" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let template = NSAttributedString(string: marker, attributes: attributes)
        guard let data = try? template.data(from: NSRange(location: 0, length: template.length),
                    documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]),
              let slot = data.range(of: Data(marker.utf8)),
              data.range(of: Data(marker.utf8), in: slot.upperBound..<data.endIndex) == nil else { return nil }
        let controls = "{\\uc0 " + text.utf16.map { "\\u\(Int16(bitPattern: $0)) " }.joined() + "}"
        var result = data
        result.replaceSubrange(slot, with: Data(controls.utf8))
        return result
    }

    package static let textEditAppendStyleScript = """
    on textEditAppendStyle(d)
      tell application id "com.apple.TextEdit"
        if (count characters of text of d) is 0 then return "empty"
        set c to a reference to last character of text of d
        set f to font of c as text
        set z to size of c as text
        set rgb to color of c
        return f & linefeed & z & linefeed & (item 1 of rgb as integer as text) & linefeed & (item 2 of rgb as integer as text) & linefeed & (item 3 of rgb as integer as text)
      end tell
    end textEditAppendStyle
    """

    package static func textEditAppendStyle(windowNumber: Int, timeout: TimeInterval) async throws -> String {
        let script = """
        \(textEditAppendStyleScript)
        on run argv
          set wanted to item 1 of argv as integer
          tell application id "com.apple.TextEdit"
            repeat with w in windows
              if id of w is wanted then return my textEditAppendStyle(document of w)
            end repeat
          end tell
          error "glue: no window" number 1001
        end run
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, String(windowNumber)]
        let result = try await DocumentProcess.run(process, timeout: timeout)
        return try interpret(output: result.output, error: result.error, status: result.status, family: .textEdit)
    }

    package static func textEditAppendRTF(pid: pid_t, windowNumber: Int, addition: String) -> (body: String, data: Data)? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        let windows = TargetWindow.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let matches = windows.filter { BackgroundKeyRelay.exactNumber($0).map(Int.init) == windowNumber }
        guard matches.count == 1 else { return nil }
        func editors(_ e: AXUIElement, depth: Int = 0) -> [AXUIElement] {
            guard depth < 24 else { return [] }
            if TargetWindow.attribute(e, kAXRoleAttribute) as? String == kAXTextAreaRole { return [e] }
            return (TargetWindow.attribute(e, kAXChildrenAttribute) as? [AXUIElement] ?? []).flatMap { editors($0, depth: depth + 1) }
        }
        let fields = editors(matches[0])
        guard fields.count == 1, let body = TargetWindow.attribute(fields[0], kAXValueAttribute) as? String, !body.isEmpty else { return nil }
        let ns = body as NSString
        let tail = ns.rangeOfComposedCharacterSequence(at: ns.length - 1)
        var range = CFRange(location: tail.location, length: tail.length)
        var value: CFTypeRef?
        var attributes: [NSAttributedString.Key: Any]
        if AXUIElementCopyParameterizedAttributeValue(fields[0], kAXRTFForRangeParameterizedAttribute as CFString,
                    AXValueCreate(.cfRange, &range)!, &value) == .success,
           let data = value as? Data,
           let attributed = try? NSAttributedString(data: data,
                    options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil),
           Array(attributed.string.utf8) == Array(ns.substring(with: tail).utf8), attributed.length == tail.length,
           let font = attributed.attribute(.font, at: attributed.length - 1, effectiveRange: nil) as? NSFont {
            attributes = [.font: font]
            if let color = attributed.attribute(.foregroundColor, at: attributed.length - 1, effectiveRange: nil) {
                guard color is NSColor else { return nil }
                attributes[.foregroundColor] = color
            }
        } else {
            // RTF may compose this tail after reopening. It remains the native
            // font/color source: AX CGColor can label sRGB components as generic RGB.
            // Confirm the live bytes independently; canonical equality below is
            // only an RTF attribute-range match, never a source-byte comparison.
            guard let rtfData = value as? Data,
                  let native = try? NSAttributedString(data: rtfData,
                        options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil),
                  native.length > 0, native.string == ns.substring(with: tail),
                  let font = native.attribute(.font, at: native.length - 1, effectiveRange: nil) as? NSFont else { return nil }
            value = nil
            guard AXUIElementCopyParameterizedAttributeValue(fields[0], kAXAttributedStringForRangeParameterizedAttribute as CFString,
                        AXValueCreate(.cfRange, &range)!, &value) == .success,
                  let attributed = value as? NSAttributedString,
                  Array(attributed.string.utf8) == Array(ns.substring(with: tail).utf8), attributed.length == tail.length,
                  let rawFont = attributed.attribute(NSAttributedString.Key("AXFont"), at: attributed.length - 1, effectiveRange: nil) as? [String: Any],
                  let name = rawFont["AXFontName"] as? String,
                  let size = rawFont["AXFontSize"] as? NSNumber,
                  font.fontName == name, font.pointSize == CGFloat(size.doubleValue) else { return nil }
            attributes = [.font: font]
            if let color = native.attribute(.foregroundColor, at: native.length - 1, effectiveRange: nil) {
                guard color is NSColor else { return nil }
                attributes[.foregroundColor] = color
            }
        }

        let suffix = (body.hasSuffix("\n") ? "" : "\n") + addition
        guard let data = textEditExactRTF(suffix, attributes: attributes),
              let decoded = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil),
              Array(decoded.string.utf8) == Array(suffix.utf8), decoded.length == suffix.utf16.count else { return nil }
        // Other RTF defaults may appear on decoding; only the promised attributes
        // must be exact, including an absent foreground color.
        for i in 0..<decoded.length {
            let actual = decoded.attributes(at: i, effectiveRange: nil).filter { $0.key == .font || $0.key == .foregroundColor }
            guard NSDictionary(dictionary: actual).isEqual(to: attributes) else { return nil }
        }
        guard let current = TargetWindow.attribute(fields[0], kAXValueAttribute) as? String,
              Array(current.utf8) == Array(body.utf8), current.utf16.count == ns.length else { return nil }
        return (body, data)
    }

    /// Pages' native body writes collapse a saved selection. Check before dispatch;
    /// allow only exact no-ops in the native script while a selection exists.
    package static func pagesBodyHasSelection(pid: pid_t, windowNumber: Int) throws -> Bool {
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 1)
        func exactWindow() throws -> AXUIElement {
            let windows = TargetWindow.attribute(ax, kAXWindowsAttribute) as? [AXUIElement] ?? []
            let matches = windows.filter { BackgroundKeyRelay.exactNumber($0).map(Int.init) == windowNumber }
            guard matches.count == 1 else {
                throw Failure(message: "glue could not confirm the Pages window; no edit was sent")
            }
            return matches[0]
        }
        func bodies(_ element: AXUIElement, depth: Int = 0) -> [AXUIElement] {
            guard depth < 24 else { return [] }
            if TargetWindow.attribute(element, kAXRoleAttribute) as? String == "AXTextArea",
               TargetWindow.attribute(element, kAXDescriptionAttribute) as? String == "Body" {
                return [element]
            }
            return (TargetWindow.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
                .flatMap { bodies($0, depth: depth + 1) }
        }
        let window = try exactWindow()
        guard let document = TargetWindow.attribute(window, kAXDocumentAttribute) as? String,
              !document.isEmpty else {
            throw Failure(message: "glue could not confirm the Pages document; no edit was sent")
        }
        let fields = bodies(window)
        guard fields.count == 1,
              let value = TargetWindow.attribute(fields[0], kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else {
            throw Failure(message: "glue could not read the Pages body selection; no edit was sent", code: "selection_unverified")
        }
        var selection = CFRange()
        guard AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cfRange, &selection),
              selection.location >= 0, selection.length >= 0 else {
            throw Failure(message: "glue could not read the Pages body selection; no edit was sent", code: "selection_unverified")
        }
        let current = try exactWindow()
        guard CFEqual(window, current),
              TargetWindow.attribute(current, kAXDocumentAttribute) as? String == document else {
            throw Failure(message: "the Pages document changed while glue prepared the edit; no edit was sent", code: "document_changed")
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            guard let focused = TargetWindow.attribute(ax, kAXFocusedWindowAttribute),
                  CFGetTypeID(focused) == AXUIElementGetTypeID(),
                  let focusedNumber = BackgroundKeyRelay.exactNumber(unsafeBitCast(focused, to: AXUIElement.self)),
                  Int(focusedNumber) != windowNumber else {
                throw Failure(message: "the person is working in this document, so glue did not write; wait until they switch to another app or document", code: "document_busy")
            }
        }
        return selection.length > 0
    }

    package static func run(_ args: [String], pid: pid_t, windowNumber: Int?, windowTitle: String = "", timeout: TimeInterval = 15) async throws -> String {
        let reply = try await runReply(args, pid: pid, windowNumber: windowNumber, windowTitle: windowTitle, timeout: timeout)
        return reply.excerpt ? reply.description : reply.text
    }

    package static func runReply(_ args: [String], pid: pid_t, windowNumber: Int?, windowTitle: String = "", timeout: TimeInterval = 15) async throws -> Reply {
        let (operation, words) = try parse(args)
        guard let app = NSRunningApplication(processIdentifier: pid), let bundleID = app.bundleIdentifier,
              let family = family(bundleID: bundleID) else {
            throw Failure(message: "glue doc works in TextEdit, Pages, Word, Numbers and Keynote; in other apps use glue set or glue type", code: "unsupported_target")
        }
        guard supports(operation, family) else {
            switch family {
            case .numbers: throw Failure(message: "in Numbers use glue doc cell [<sheet>::][<table>::]<A1> \"<value>\"", code: "invalid_request")
            case .keynote: throw Failure(message: "in Keynote use glue doc objects, glue doc move <n> <x>,<y> or glue doc size <n> <width>,<height> on the slide showing in the window", code: "invalid_request")
            default: throw Failure(message: (operation.isObject ? "glue doc objects, move and size are for Keynote and Pages; " : "glue doc cell is for Numbers; ") + usage, code: "invalid_request")
            }
        }
        let windowArgument: String
        if family == .word {
            guard !windowTitle.isEmpty else { throw Failure(message: "glue could not read this window's title; run glue state and try again", code: "window_gone") }
            windowArgument = windowTitle
        } else {
            guard let windowNumber else { throw Failure(message: "glue could not read this window's number; run glue state and try again", code: "window_gone") }
            windowArgument = String(windowNumber)
        }
        if family == .numbers, numbersEditorOpen(pid: pid, windowTitle: windowTitle, windowNumber: windowNumber) {
            throw Failure(message: editorOpenMessage, code: "document_busy")
        }
        // TextEdit's scripting window order can lag behind AX after unminimizing.
        // Keep the native guard below, and refuse a target that is already focused in AX.
        if family == .textEdit, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
           let windowNumber {
            let ax = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(ax, 1)
            if let focused = TargetWindow.attribute(ax, kAXFocusedWindowAttribute),
               CFGetTypeID(focused) == AXUIElementGetTypeID(),
               BackgroundKeyRelay.exactNumber(unsafeBitCast(focused, to: AXUIElement.self)).map(Int.init) == windowNumber {
                throw Failure(message: "the person is working in this document, so glue did not write; a write would change it under their caret. Wait until they switch to another app or document", code: "document_busy")
            }
        }
        let script = appleScript(family, bundleID: bundleID, operation: operation)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        var scriptWords = words
        if family == .textEdit || (family == .pages && (operation == .text || operation == .append || operation == .paragraph)) {
            if operation == .text || operation == .append {
                scriptWords[0] = textEditAppendArgument(words[0])
            } else if operation == .paragraph {
                scriptWords[1] = textEditAppendArgument(words[1])
            }
        }
        if family == .numbers, operation == .cell {
            scriptWords[1] = textEditAppendArgument(words[1])
        }
        var payloadDirectory: URL?
        defer { if let payloadDirectory { try? FileManager.default.removeItem(at: payloadDirectory) } }
        do {
            let sourceStyle: String?
            if family == .textEdit, operation == .append, let windowNumber {
                sourceStyle = try await textEditAppendStyle(windowNumber: windowNumber, timeout: timeout)
            } else {
                sourceStyle = nil
            }
            if family == .textEdit, operation == .append, let windowNumber,
               let rich = textEditAppendRTF(pid: pid, windowNumber: windowNumber, addition: words[0]) {
                let confirmedStyle = try await textEditAppendStyle(windowNumber: windowNumber, timeout: timeout)
                guard Array(confirmedStyle.utf8) == Array(sourceStyle!.utf8) else {
                    throw Failure(message: "the end formatting changed while glue prepared the append; glue did not write. Read it again before retrying", code: "document_changed")
                }
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("glue-append-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                payloadDirectory = directory
                let file = directory.appendingPathComponent("append.rtf")
                try rich.data.write(to: file)
                scriptWords += [textEditAppendArgument(rich.body), file.path, textEditAppendArgument(sourceStyle!)]
            }
            if family == .pages, (operation == .text || operation == .append || operation == .paragraph),
               let windowNumber, try pagesBodyHasSelection(pid: pid, windowNumber: windowNumber) {
                if operation == .append {
                    throw Failure(message: "Pages would collapse the selected body text, so glue did not append", code: "selection_would_collapse")
                }
                // The script compares exact native text before this flag refuses a write.
                // Do not infer a no-op from AX text or restore selection after editing.
                if operation == .text { scriptWords.append("") }
                scriptWords.append("selection-protected")
            }
            process.arguments = ["-e", script, windowArgument, operation.rawValue] + scriptWords
            let result = try await DocumentProcess.run(process, timeout: timeout)
            if family == .textEdit && result.status == 0 {
                return try textEditReply(result.output, operation: operation)
            }
            if family == .pages, !operation.isObject, result.status == 0 {
                return try pagesReply(replyLines(result.output, family))
            }
            return Reply(text: try interpret(output: replyLines(result.output, family), error: result.error, status: result.status, family: family), excerpt: false, pagesEditMayMoveSelection: family == .pages && (operation == .text || operation == .append || operation == .paragraph))
        } catch DocumentProcess.Failure.timedOut {
            throw Failure(message: AutomationConsent.timeoutMessage(
                "the app did not answer within \(Int(timeout)) s; the edit may still land. Read the document before trying again", pid: pid), code: "script_timeout")
        } catch DocumentProcess.Failure.outputLimit {
            throw Failure(message: "the app returned too much document output; the edit may still land. Read the document before trying again", code: "script_failed")
        } catch DocumentProcess.Failure.cleanupIncomplete(let childPID) {
            throw Failure(message: "the document script (pid \(childPID)) has not stopped; the edit may still land. Check the document and process before trying again", code: "script_timeout")
        }
    }
}
