import AppKit
import Foundation

/// Runs Numbers' Table menu commands (add rows and columns, transpose, merge) through Numbers' own Apple
/// Events commands on the attached window's selection, instead of choosing the menu item or sending its key.
///
/// With the attached document main, the menu and ⌥-arrow
/// paths already left Numbers behind (0 of 286 samples in front). With another Numbers document main, though,
/// `glue menu "Table > Add Row Below"` and "Transpose Rows and Columns" refused 4 of 4, because a background menu
/// acts on the main window. The Apple Events command names the window by its id, so it works either way.
/// It shares glue doc's rule: while the person is in that document, it does not write.
package enum TableCommand {
    package enum Action: String, CaseIterable {
        case rowAbove = "add row above", rowBelow = "add row below"
        case columnBefore = "add column before", columnAfter = "add column after"
        case transpose, merge, unmerge
        case fillDown = "autofill down", fillUp = "autofill up", fillRight = "autofill right", fillLeft = "autofill left"

        var isAutofill: Bool { rawValue.hasPrefix("autofill") }
    }

    package static func action(menu path: [String]) -> Action? {
        let words = path.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard let first = words.first, first == "table" else { return nil }
        // Table > Autofill Cells > Autofill Down. Numbers' scripting has no autofill command, and in the background the
        // menu kept its state from the last time Numbers was active: every Table item read disabled while B2:B6 was
        // selected, so the menu refused 12 of 12 with the document main and 6 of 6 with another document main.
        if words.count == 3, words[1] == "autofill cells" { return Action(rawValue: words[2]).flatMap { $0.isAutofill ? $0 : nil } }
        guard words.count == 2 else { return nil }
        switch words[1] {
        case "add row above": return .rowAbove
        case "add row below": return .rowBelow
        case "add column before": return .columnBefore
        case "add column after": return .columnAfter
        case "transpose rows and columns": return .transpose
        case "merge cells": return .merge
        case "unmerge cells": return .unmerge
        default: return nil
        }
    }

    /// Numbers' own shortcuts for the same items (Table menu).
    package static func action(key combo: String) -> Action? {
        let parts = Set(combo.lowercased().split(separator: "+").map(String.init))
        let option: Set = ["alt", "opt", "option"]
        guard parts.count == 2, !parts.isDisjoint(with: option) else { return nil }
        switch parts.subtracting(option).first {
        case "up": return .rowAbove
        case "down": return .rowBelow
        case "left": return .columnBefore
        case "right": return .columnAfter
        default: return nil
        }
    }

    /// The window number and the action arrive as arguments; nothing is spliced into the script.
    /// After adding a row or column the new one is selected, as the menu item leaves it.
    package static let appleScript = """
    on run argv
      set wanted to (item 1 of argv) as integer
      set act to item 2 of argv
      tell application id "__GLUE_APP__"
        set d to missing value
        repeat with w in windows
          if id of w is wanted then
            set d to document of w
            exit repeat
          end if
        end repeat
        if d is missing value then error "glue: no window" number 1001
        if frontmost then
          set frontName to missing value
          try
            set frontName to name of document of window 1
          end try
          if (id of window 1 is wanted) or (frontName is (name of d)) then error "glue: person in document" number 1004
        end if
        tell active sheet of d
          set t to missing value
          repeat with x in tables
            try
              if selection range of x is not missing value then
                set t to x
                exit repeat
              end if
            end try
          end repeat
          if t is missing value then error "glue: no selection" number 1006
          tell t
            set s to selection range
            set rowFirst to address of row of first cell of s
            set rowLast to address of row of last cell of s
            set colFirst to address of column of first cell of s
            set colLast to address of column of last cell of s
            if act is "add row above" then
              add row above row rowFirst
              set selection range to range ((name of cell colFirst of row rowFirst) & ":" & (name of cell colLast of row rowFirst))
            else if act is "add row below" then
              add row below row rowLast
              set selection range to range ((name of cell colFirst of row (rowLast + 1)) & ":" & (name of cell colLast of row (rowLast + 1)))
            else if act is "add column before" then
              add column before column colFirst
              set selection range to range ((name of cell colFirst of row rowFirst) & ":" & (name of cell colFirst of row rowLast))
            else if act is "add column after" then
              add column after column colLast
              set selection range to range ((name of cell (colLast + 1) of row rowFirst) & ":" & (name of cell (colLast + 1) of row rowLast))
            else if act is "transpose" then
              transpose
            else if act is "merge" then
              merge s
            else if act is "unmerge" then
              unmerge s
            else if act is "format" then
              -- The Format sidebar's Data Format pop-up raises the window to open; the range's format property does not.
              set wantedFormat to item 3 of argv
              if wantedFormat is "automatic" then
                set format of s to automatic
              else if wantedFormat is "number" then
                set format of s to number
              else if wantedFormat is "currency" then
                set format of s to currency
              else if wantedFormat is "percent" then
                set format of s to percent
              else if wantedFormat is "fraction" then
                set format of s to fraction
              else if wantedFormat is "scientific" then
                set format of s to scientific
              else if wantedFormat is "text" then
                set format of s to text
              else if wantedFormat is "date and time" then
                set format of s to date and time
              else if wantedFormat is "duration" then
                set format of s to duration
              else if wantedFormat is "checkbox" then
                set format of s to checkbox
              else if wantedFormat is "rating" then
                set format of s to rating
              else if wantedFormat is "slider" then
                set format of s to slider
              else if wantedFormat is "stepper" then
                set format of s to stepper
              else if wantedFormat is "pop up menu" then
                set format of s to pop up menu
              else
                error "glue: unknown format" number 1010
              end if
              -- Numbers drops a format its values cannot take (0.5 as Date & Time stayed automatic) without an error.
              set kept to 0
              repeat with c in cells of s
                if ((format of c) as text) is wantedFormat then set kept to kept + 1
              end repeat
              if kept is 0 then error "glue: format not taken" number 1011
              return "selected " & (name of s) & " now has that format in " & kept & " of " & (count of cells of s) & " cells; its first cell reads " & (formatted value of first cell of s as text)
            else
              -- Autofill: copy the edge cell of each column (down, up) or row (right, left) into the rest of the
              -- selection, value and format. A formula would need its references shifted, so it is refused instead.
              if act is "autofill down" or act is "autofill up" then
                if rowFirst is rowLast then error "glue: one line" number 1009
                set lineFirst to colFirst
                set lineLast to colLast
              else
                if colFirst is colLast then error "glue: one line" number 1009
                set lineFirst to rowFirst
                set lineLast to rowLast
              end if
              set plan to {}
              repeat with k from lineFirst to lineLast
                if act is "autofill down" then
                  set src to cell k of row rowFirst
                  set dst to range ((name of cell k of row (rowFirst + 1)) & ":" & (name of cell k of row rowLast))
                else if act is "autofill up" then
                  set src to cell k of row rowLast
                  set dst to range ((name of cell k of row rowFirst) & ":" & (name of cell k of row (rowLast - 1)))
                else if act is "autofill right" then
                  set src to cell colFirst of row k
                  set dst to range ((name of cell (colFirst + 1) of row k) & ":" & (name of cell colLast of row k))
                else
                  set src to cell colLast of row k
                  set dst to range ((name of cell colFirst of row k) & ":" & (name of cell (colLast - 1) of row k))
                end if
                if formula of src is not missing value then error "glue: formula " & (name of src) number 1007
                set end of plan to {src, dst}
              end repeat
              repeat with pair in plan
                set src to item 1 of pair
                set dst to item 2 of pair
                set f to format of src
                set v to value of src
                set format of dst to f
                try
                  set text color of dst to text color of src
                  set background color of dst to background color of src
                  set font name of dst to font name of src
                  set font size of dst to font size of src
                  set alignment of dst to alignment of src
                end try
                repeat with c in cells of dst
                  if v is missing value then
                    clear c
                  else
                    set value of c to v
                  end if
                end repeat
              end repeat
            end if
            return (row count as text) & " rows, " & (column count as text) & " columns; selected " & (name of selection range)
          end tell
        end tell
      end tell
    end run
    """

    package static func interpret(output: String, error: String, status: Int32) throws -> String {
        if status == 0 { return output.trimmingCharacters(in: .whitespacesAndNewlines) }
        let number = AppleScriptError.number(error)
        if number == 1007, let name = error.range(of: #"formula [A-Z]+[0-9]+"#, options: .regularExpression),
           AppleScriptError.isGuard(error, code: 1007, message: String(error[name])) {
            throw DocumentEdit.Failure(message: "the source cell \(error[name].dropFirst(8)) holds a formula, and glue's autofill copies values and cannot shift its references; nothing changed. Write each cell with glue doc cell instead", code: "unsupported_target", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1009, message: "one line") {
            throw DocumentEdit.Failure(message: "the selection is a single line in the fill direction, so there is nothing to fill; select the source cell and the cells to fill. Nothing changed", code: "selection_unavailable", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1011, message: "format not taken") {
            throw DocumentEdit.Failure(message: "Numbers kept the cells' old data format, as their values cannot be shown in that one (for example a number as Date & Time); nothing changed. Enter values that format can show, or pick another format", code: "option_unverified", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1010, message: "unknown format") {
            throw DocumentEdit.Failure(message: "Numbers' Data Format has no such format; nothing changed", code: "option_not_found", scriptError: number)
        }
        if AppleScriptError.isGuard(error, code: 1006, message: "no selection") {
            throw DocumentEdit.Failure(message: "no table on this sheet has a selection; select cells first, for example with glue click on a cell", code: "not_found", scriptError: number)
        }
        // Numbers' own refusal, where its menu would show the item disabled (a single cell, or a
        // selection with nothing merged). Raw, it read as a script offset and "execution error"; nothing changed either way.
        if error.contains("cannot be merged") {
            throw DocumentEdit.Failure(message: "Numbers cannot merge this selection, as its Merge Cells item would be disabled; select two or more neighbouring cells that are not merged yet. Nothing changed", code: "disabled", scriptError: number)
        }
        if error.contains("cannot be unmerged") {
            throw DocumentEdit.Failure(message: "the selection has no merged cells, so Numbers had nothing to unmerge; select the merged cell itself. Nothing changed", code: "disabled", scriptError: number)
        }
        return try DocumentEdit.interpret(output: output, error: error, status: status)
    }

    package static func run(_ action: Action, pid: pid_t, windowNumber: Int?, timeout: TimeInterval = 15) async throws -> String {
        try await run([action.rawValue], pid: pid, windowNumber: windowNumber, timeout: timeout)
    }

    /// The Format sidebar's Data Format pop-up, by the names it lists, mapped to Numbers' scripting format names.
    /// Choosing from the pop-up in the background is refused because opening it raises the window.
    package static func dataFormat(_ shown: String) -> String? {
        let word = shown.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "-", with: " ")
        switch word {
        case "automatic", "number", "currency", "fraction", "scientific", "text", "duration", "checkbox", "slider", "stepper":
            return word
        case "percentage", "percent": return "percent"
        case "date & time", "date and time": return "date and time"
        case "star rating", "rating": return "rating"
        case "pop up menu": return "pop up menu"
        default: return nil
        }
    }

    package static let dataFormatHelp = "Choose how to display values in the selected cells"

    package static let dataFormatNames = "Automatic, Number, Currency, Percentage, Fraction, Scientific, Text, Date & Time, Duration, Checkbox, Star Rating, Slider, Stepper or Pop-Up Menu"

    package static func setFormat(_ shown: String, pid: pid_t, windowNumber: Int?, timeout: TimeInterval = 15) async throws -> String {
        guard let format = dataFormat(shown) else {
            throw DocumentEdit.Failure(message: "Numbers' Data Format has no \(HandState.quote(shown)); use one of \(dataFormatNames). Nothing changed", code: "option_not_found")
        }
        return try await run(["format", format], pid: pid, windowNumber: windowNumber, timeout: timeout)
    }

    package static func formatReply(_ shown: String, _ result: String) -> String {
        "set the selection's data format to \(HandState.quote(shown)) through Apple Events (path: apple-events), as the Format sidebar's Data Format pop-up would; the pop-up itself was not opened, no key or menu was used and Numbers stayed where it was. The table \(result)"
    }

    private static func run(_ arguments: [String], pid: pid_t, windowNumber: Int?, timeout: TimeInterval) async throws -> String {
        guard let windowNumber else { throw DocumentEdit.Failure(message: "glue could not read this window's number; run glue state and try again", code: "window_gone") }
        let script = try script(bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, String(windowNumber)] + arguments
        return try await execute(process, pid: pid, timeout: timeout)
    }

    static func execute(_ process: Process, pid: pid_t, timeout: TimeInterval) async throws -> String {
        do {
            let result = try await DocumentProcess.run(process, timeout: timeout)
            return try interpret(output: result.output, error: result.error, status: result.status)
        } catch DocumentProcess.Failure.timedOut {
            throw DocumentEdit.Failure(message: AutomationConsent.timeoutMessage(
                "Numbers did not answer within \(Int(timeout)) s. The change may still land. Inspect the table before trying again", pid: pid), code: "script_timeout")
        } catch DocumentProcess.Failure.outputLimit {
            throw DocumentEdit.Failure(message: "The table command returned too much output. Check the table before trying again", code: "script_failed")
        } catch DocumentProcess.Failure.cleanupIncomplete(let childPID) {
            throw DocumentEdit.Failure(message: "The table command (pid \(childPID)) is still running. Check the process and table before trying again", code: "script_timeout")
        }
    }

    package static func isNumbers(bundleID: String) -> Bool {
        DocumentEdit.family(bundleID: bundleID) == .numbers
    }

    package static func script(bundleID: String) throws -> String {
        guard isNumbers(bundleID: bundleID) else {
            throw DocumentEdit.Failure(message: "the attached app is not Numbers; no table command was sent", code: "not_found")
        }
        return appleScript.replacingOccurrences(of: "__GLUE_APP__", with: bundleID)
    }

    package static func isNumbers(_ pid: pid_t) -> Bool {
        isNumbers(bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
    }

    package static func reply(_ action: Action, _ shown: String) -> String {
        if action.isAutofill {
            return "filled the selection \(action.rawValue.dropFirst(9)) through Apple Events (path: apple-events), copying each edge cell's value and format; Numbers' scripting has no autofill command, so this is glue's copy, not Numbers' menu, and number series are not extended. No key or menu was used and Numbers stayed where it was. The table now has \(shown)"
        }
        return "ran Numbers' \(action.rawValue) command through Apple Events (path: apple-events); no key or menu was used and Numbers stayed where it was. The table now has \(shown)"
    }

    /// Added to a background key or menu reply in TextEdit, Pages or Numbers when no Apple Events command covers it.
    package static let keyPathNote = "path: keys — the app's scripting has no command for this, so glue used its menu or shortcut; while another window of the app is main the app may need to come forward"
}
