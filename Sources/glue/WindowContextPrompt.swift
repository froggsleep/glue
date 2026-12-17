import GlueCore
import Foundation

extension WindowContext {
    func prompt(question: String, provider: Provider, nativeActions: Bool = false, buttonLabels: Bool = false,
                lineMenu: Bool = false) -> String {
        let tag = wholeScreen ? "screen" : "window"
        var lines = [wholeScreen ? "The user is asking about everything on their screen right now."
                                 : "The user is looking at one window and asking about it.",
                     wholeScreen ? "<screen name=\"\(title)\" front_app=\"\(app)\">"
                                 : "<window app=\"\(app)\" title=\"\(title)\">"]
        if let imagePath, provider == .claude {
            lines.append("Screenshot of the \(tag): \(imagePath.path) (read this image file)")
        }
        if !text.isEmpty {
            lines += [hands && !wholeScreen ? "Elements of the window, numbered for glue:" : wholeScreen ? "Text read from the front window (\(app)):" : "Text read from the window:", text]
        }
        lines.append("</\(tag)>")
        if hands, !wholeScreen {
            let jump = lineMenu
                ? "Only for Go > Line Number… use glue do 'go-line 42' with the requested line number. It opens and confirms the dialog."
                : ""
            let native = nativeActions ? """
            Select a numbered thumbnail with glue click N. Count thumbnails in list order, starting at 1.
            Follow the menu path the user named. For other menu commands, use glue menu "Menu > Item…".
            \(jump)
            For a timeline, use glue set N seconds
            with the numeric value in seconds. Check the returned position before reporting success.
            For a tab or sheet with a matching inline name field, use that field and confirm the edit.
            For a selected tab renamed through a menu dialog, use one command with the exact old name,
            new name and menu path, e.g. glue do 'rename-tab "Old" "New" "Sheet > Rename Sheet…"'.
            Use this directly, without opening the dialog or clicking the selected tab first.
            """ : ""
            // A visible-only outline can omit duplicate labels. Match the
            // engine's refusal to resolve a name from an incomplete listing.
            let incomplete = text.contains(" (lower bounds)") || text.contains("cut short ·")
                || text.contains("omitted (use --full)")
            let useLabels = buttonLabels && !incomplete
            let short = provider == .codex && useLabels
            let targeting = short ? """
            For a sequence of uniquely named buttons, use one command: `glue do clicks 'Start here' 7 Go`.
            Each argument is one exact button label, even a digit. Quote labels with spaces.
            For digit buttons, copy one digit per argument. Never use element numbers with clicks.
            For punctuation or mixed actions use glue do with individual steps such as click @7. Use element numbers
            for duplicate or unnamed buttons and other controls.
            """ : useLabels ? """
            Click a uniquely named button by its exact label with @. For a sequence of buttons,
            use one command such as `glue do 'click "@Start here"; click @7; click @Go'`.
            For digit buttons, copy each digit after @. Do not translate it to an element number.
            Use element numbers for duplicate or unnamed buttons and other controls.
            """ : ""
            let numbered = buttonLabels && incomplete ? "Use the listed element numbers for each click, including digit buttons. Button labels are unavailable for this partial listing." : ""
            let first = nativeActions && provider == .codex && !text.isEmpty
                ? "For a clear, authorized action, call the tool first without a progress message. Report the result after checking it.\n"
                : ""
            lines.append("""
            <hands>
            \(first)You are inside a glue panel. The installed glue skill is for external agents finding and
            attaching windows. This panel already supplies the window, identity and command reference.
            Use `glue` from the shell without --as or --window. Never attach, detach, or switch windows.
            If `glue` is missing from PATH, use \(Hands.commandPath).
            \(Hands.commands)
            \(targeting)\(numbered)
            \(text.isEmpty ? "Nothing of the window was sent with this question; run `glue state` to see it before you act."
                           : "The listing above is the current state — \(useLabels ? "use the button labels and element numbers above" : "act on those numbers directly"); run `glue state` only\nafter something changed.") It shows what is on screen; "out of view" counts the rest of the page,
            which glue find searches and glue scroll brings in. Numbers stay the same while this panel is attached; a diff lists only
            what appeared, vanished or changed. Every action prints the changes it caused.
            Panel type and set compose Hangul syllables. For literal decomposed text use GLUE_LITERAL_TEXT=1 glue.
            Act only when the user asked for an action. If the listing identifies the targets unambiguously,
            start with the action itself. Batch known steps in one \(short ? "`glue do clicks` or `glue do`" : "`glue do`"). Stop and look when the next step
            depends on the result. Page loads wait up to 10 s automatically.
            Keep text exact, including line breaks and Unicode. In a numbered text field, use that number
            for every edit. Pair each unique selection with its replacement: glue do 'select 12 "old"; type 12 "new"'.
            To append to a known plain-text ending, select the unique suffix and type it back with the addition
            in the same field. Avoid moving the caret with keys and then typing into whichever field has focus.
            \(native)
            Stop if an agreement or permission prompt blocks the task. Leave the choice to the person.
            Check the returned changes. Never replay a partially completed batch.
            Keys go to this window's process even while it is behind. Some apps ignore keys while inactive;
            Foreground control is off by default. If an action requires focus, report that limitation; do not use focus, AXRaise, --pointer or another tool to take focus. glue actions N lists an element's AX actions.
            Files you make go in your working directory; you cannot write anywhere else. To hand one to the user, run
            `glue save <path>` — it copies the file into their Downloads folder and prints the new path — then link it
            as [name](file:///…) with spaces written as %20. Never link a bare path without file://.
            </hands>
            """)
        }
        if handsUnavailable {
            lines.append("The glue command is not available for this question; answer from the screenshot and text.")
        }
        lines += ["", question]
        return lines.joined(separator: "\n")
    }
}
