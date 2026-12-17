import GlueCore

enum HandHelp {
    static let overview = """
    glue lets you read and control a Mac window from the terminal.
    glue windows → glue attach w1 → glue state → glue click 12
    Use the window ID and element number from your own results.

    \(Hands.panelCommands)
    Inspect
      glue state        List controls and numbers. Use --full beyond 400
      glue find         Find controls by label or value
      glue text         Read or search page text
      glue actions      List a control's accessibility actions
      glue screenshot   Capture the window
      glue wait         Pause and refresh state
    Interact
      glue click        Click a number or point
      glue type         Insert text
      glue set          Replace a field value
      glue select       Select an option or text
      glue key          Send a key or shortcut
      glue press        Perform an accessibility action
      glue menu         Choose a menu item
      glue hover        Move over a target
      glue drag         Drag between targets
      glue scroll       Scroll by pages
      glue focus        Bring the window forward
      glue do           Run several steps in order
    Browsers and documents
      glue open         Navigate to an address
      glue close-tab    Close a tab opened by glue
      glue js           Run JavaScript in the current page
      glue paste        Paste into a web editor
      glue doc          Read objects, edit or save a document
    Run glue help <command> for its flags and examples, for example glue help click.
    """

    private static let examples = [
        "windows": ["--json"], "attach": ["w1", "--app \"Notes\" --window Budget"], "detach": ["--window Budget"],
        "chat": ["5", "--since 12:30 --short"], "save": ["chart.png"], "log": ["5 --json"], "report": ["--last"],
        "help": ["click"], "state": ["--json --full"], "find": ["\"Sign in\""], "click": ["12", "340,120 --double"],
        "type": ["8 \"hello\"", "-- --help"], "set": ["12 \"hello\""], "key": ["cmd+t"], "scroll": ["12 down 2"],
        "press": ["12 AXShowMenu"], "actions": ["12"], "wait": ["800"], "hover": ["12"], "drag": ["12 30"],
        "select": ["12 \"Option 2\""], "text": ["--from 20000", "Budget"], "open": ["example.com --new-tab"],
        "menu": ["\"File > Save\""], "js": ["'return document.title'"], "paste": ["\"hello\""],
        "doc": ["save", "paragraph 2 \"hello\""], "do": ["'click 12; type \"hello\"; key return'"]
    ]

    static func topic(_ name: String) throws -> String {
        guard let signature = HandRequest.signatures[name], let flags = HandRequest.flagsByCommand[name] else {
            throw HandRequest.invalid("unknown help topic \(name)", command: "help")
        }
        var lines = ["usage: glue " + name + signature.arguments]
        var options = flags.sorted().map { "--" + $0 }
        options.append("--as <actor>")
        if !HandRequest.localCommands.contains(name) {
            options += ["--window <title>", "--reader <id>"]
        }
        if Hands.mutatesState(name), name != "do" { options.append("--state-token <token>") }
        switch name {
        case "attach": options.append("--app <name>")
        case "text": options.append("--from <offset>")
        case "chat": options.append("--since <time>")
        case "state": options.append("--all (alias for --full)")
        default: break
        }
        lines.append("flags: " + options.joined(separator: " "))
        switch name {
        case "windows", "attach": lines.append("Ignores GLUE_PANEL. --window filters titles. IDs last until glue quits.")
        case "click": lines.append("Use --right for a context menu or --double for two clicks. --pointer requires foreground control.")
        case "log": lines.append("Show the last N records (default 20). --json prints one object per line.")
        case "chat": lines.append("Show the last N messages (default 20). --short keeps the first line of each message.")
        case "text": lines.append("Read up to 20000 characters or search the whole page. Use --from to continue a read.")
        case "type": lines.append("Use --enter only for the focused field, without a number.")
        case "state": lines.append("Use --full to remove the 400-element cap. Check complete and limits in JSON.")
        case "wait": lines.append("Wait 0 to 60000 milliseconds. The default is 500.")
        case "report": lines.append("Show the latest failure or use --last for the latest action. Include up to 100 earlier steps (default 10). Only --open sends the report to GitHub.")
        case "do": lines.append("Separate steps with a semicolon. All steps are checked before the first action.")
        case "doc": lines.append(DocumentEdit.usage)
        default: break
        }
        if !HandRequest.localCommands.contains(name), name != "windows", name != "attach" {
            lines.append("If GLUE_PANEL is set, --window must name the same window.")
        }
        if ["type", "set", "select", "paste", "find", "text", "js", "do"].contains(name) {
            lines.append("Put -- before text that starts with a dash, as in glue type -- --help.")
        }
        for suffix in examples[name] ?? [""] { lines.append("  glue " + name + (suffix.isEmpty ? "" : " " + suffix)) }
        return lines.joined(separator: "\n")
    }
}
