# How Hands works

Hands lets a model read and act on the window its panel is attached to. Claude Code and Codex use it by running the `glue` command from their shell tool. You can run the same commands in Terminal. For the full command list, run `glue skill` or read [skills/glue/SKILL.md](../skills/glue/SKILL.md).

This page covers the parts that are useful when you change the code.

## Foreground control

Foreground control is off by default. A model can't turn it on. While it is off, glue refuses `focus`, `AXRaise`, `--pointer`, automatic window raises and any fallback that would move the real pointer. The same rule applies to each step in `glue do`.

Actions that go through accessibility still work in the background. Some apps come forward on their own after one of these actions. glue reports the change when it sees one.

Behavior below that raises a window requires foreground control.

## One executable

`glue.app/Contents/MacOS/glue` runs the app when it has no arguments. With a subcommand such as `state` or `click`, it connects to the running app, sends one request, prints the reply and exits.

`Runner` puts the executable's directory first on the `PATH` it gives to `claude` and `codex`. `scripts/bundle.sh` also links `~/.local/bin/glue` for use in Terminal.

Run `glue help` for the command list. Use `glue help click`, `glue click -h` or `glue click --help` for one command. `glue --version` and `glue -V` print the local version.

The CLI parses and checks the request before connecting. A usage error exits 1 even when the app is closed. Help flags work only as the first word or the sole word after the command. `glue type 8 -h` types `-h`. Use `--` for literal arguments and `=` for option values starting with `--`, as in `--window=--x`. Only a real `--json` option changes the output, including for errors.

## Transport

The app listens on an ephemeral port on 127.0.0.1. It writes the port and a token to `~/Library/Application Support/glue/hand.port`, readable only by your account. The token changes at each launch and every request must carry it.

glue uses TCP because Codex's macOS sandbox blocks Unix sockets, even inside a writable workspace. It allows loopback connections when `sandbox_workspace_write.network_access=true`.

Each request and reply is one line of JSON. The optional `client` and `server` fields carry the version, build and socket protocol in this exchange. A build or version difference prints one warning to stderr. An older app without version data still works and gets the same warning. The app refuses a different protocol before dispatch. See [protocol.md](protocol.md#cli-socket).

```json
{"panel": "<uuid or empty>", "token": "…", "command": "click", "args": ["12"], "flags": {"right": true}}
{"ok": true, "text": "<what the command prints>"}
```

The client prints errors to stderr, or to stdout as JSON with `--json`, and exits with 1. If it can't reach the app, it prints `glue is not running` and exits with 2.

## Choosing a window

The app sets `GLUE_PANEL` for the processes it starts, so their commands go to the right panel. A command from Terminal uses the only attached panel. If there are several, pass `--window "<title substring>"`.

When both selectors are present, the panel's current title must match the substring. Matching ignores case and treats straight and curly quotes alike. A mismatch returns `panel_window_mismatch`. Unset `GLUE_PANEL` or drop `--window`. This includes `detach`, which can still use the ID alone after a window closes. `windows` and `attach` ignore `GLUE_PANEL`. The panel prompt asks agents to omit `--window`. The local commands `log`, `skill` and `version` reject `--window` and `--reader`.

Element numbers belong to one attachment. An unknown number, or an element that has left the window, returns an error. A panel that isn't attached to a window can't act.

## Window state

`glue state` walks the accessibility tree and prints the elements a model can read or use.

```
[0] window "Inbox"
  [1] tab "Inbox" selected
  [2] tab "Drafts"
  [3] button "Compose"
  [4] textfield "Search mail" value="" focused
  [5] checkbox "Remember me" checked
```

- Unlisted containers don't get a number or an indent level.
- Text that only repeats the label of its button, link, tab or cell is left out.
- A button or link without a name uses its help text, role description, URL or image description when one is available.
- A normal listing stops at 400 elements. `--full` lifts that cap. The walk itself stops after 5,000 nodes or 2.5 seconds, and the footer says so when it was cut short.
- Elements outside the visible part of the window are counted in the footer. `glue find` searches them too.

An element keeps its number until the panel detaches or moves to another window. If an app rebuilds its controls, glue pairs the new element with the old one by text and role, and prefers one under the same parent. Gaps are normal.

In JSON, `state`, `find` and `text` report `complete` and `limits`. A capped state has `complete: false`, `elements_omitted` in `limits` and a count in `coverage.omitted`. Read `glue state --full --json` to remove the cap. Check for `partial_coverage`, `cut_short` and `page_missing_covered` even then. A stale picture alone does not change tree completeness.

Page text, search results and the text sent with a question skip secure fields by role and subrole. A page with more text has `complete: false` and `text_truncated`. Continue with `glue text --from N` using `nextFrom`. An offset beyond the end returns the ordinary empty result.

A reader's first `state` prints the current listing. Once that reader has seen the window, `state` prints only what was added, removed or changed. Use `--full` for the whole list. [window-state-store.md](window-state-store.md) explains how glue decides what to read again.

### Web pages

Chromium and Electron build the accessibility tree of a page only when a client asks. glue asks when it attaches or reads, asks again at intervals if no page appears, and waits up to 3 seconds in the first read.

Chrome stops drawing a page when other windows cover it completely. Animation frames pause, and the page may not respond to a click until the window shows again. If Chrome was started without `--force-renderer-accessibility`, a covered window may list no page at all. Safari also pauses covered pages.

Some accessibility presses and value writes still work on a covered page. For actions that need the page drawn, glue uncovers the window if foreground control is on and stops if it is off. Reads and screenshots never raise the window, so their replies say when the page may be out of date. Playwright turns this pausing off. Test covered windows in a browser started without Playwright.

For large tables, `state` reads the visible rows when the app provides them. Reading an offscreen cell can make some apps rebuild their rows during the walk.

## Actions

After an action, glue waits for accessibility notifications to go quiet, for up to 1.5 seconds. It then reads the window and prints `ok` with what changed. If the app sends no notifications, glue compares repeated reads instead.

Use `--enter` only with focused typing. `glue type 8 "text" --enter` fails before insertion. Element numbers are unsigned 32-bit integers. Numbered typing requires a positive field number. Points can have negative coordinates but both numbers must be finite. Scroll distances must be finite and positive. `wait` accepts 0 to 60000 milliseconds.

The CLI checks every step before connecting. Both engines check key names and modifiers with the same tables they use to send keys. A static error names the step and returns `invalid_request`, `not_delivered` and `retry: safe`. Literal arguments work within each step, as in `glue do 'type -- --json'`.

`glue do` runs several steps and prints one set of changes at the end. Quotes and backslash escapes work inside a step, but there is no shell expansion. If a step fails, the batch stops, names the step and prints the current changes. Earlier steps may already have acted.

### Pointer clicks without moving the pointer

`glue click N` uses `AXPress` for most elements that offer it. Files and list rows are selected through accessibility. For text fields and text areas without `AXPress`, Rust focuses the field and checks the caret through accessibility.

On macOS 26, a plain `CGEvent` posted to a process did nothing in TextEdit or Chromium, even when the app was active. Events built this way work:

1. Create the event with `NSEvent.mouseEvent` and the target window number, then convert it with `.cgEvent`.
2. Set `kCGMouseEventSubtype` to 3 and put the window number in fields 91 and 92.
3. Set the point inside the window with the private `CGEventSetWindowLocation`, found through `dlsym`. If the symbol is missing, glue posts the event without it.

Sheets, popovers, menus and address bar suggestions can have their own windows. glue sends the click to the window that owns the point. A standard window in front doesn't take a click meant for the attached window behind it.

Text views in an inactive app ignore the first click. glue holds ⌘ for that click, but only over native text fields, text areas and combo boxes. ⌘ would change what a button or link does.

Minimized windows and hidden apps can't take pointer events.

### Keyboard input

In a focused text field, `key cmd+a` selects the text through accessibility when possible. Rust sends other front-window shortcuts through the system keyboard event tap and keeps background keys directed to the target process. Check the result when glue cannot verify a shortcut. glue checks that the focused element belongs to the attached window before it types. If an app shows a native menu, glue refuses to type because the menu would take the keys.

`glue set` writes the value through accessibility. If a field refuses the write or keeps its old value, glue can type into it instead after checking that it has focus. Some apps apply it only when editing ends. The reply suggests a Tab or Return in that case.

### Menus, sheets and dialogs

`glue menu` finds items without opening the menu when it can. Some apps fill a menu only after it opens, so glue may open it, read it and close it again.

When an action opens a sheet, its controls appear in the returned changes. While a sheet is open, glue rejects actions on controls behind it. If another window opens, attach to it before you use it.

## Actions checked by Rust panels

Rust panels confirm some actions by reading the result back from the app.

| Command | What glue checks |
|---|---|
| `glue click @7` | Presses the button labeled "7". Quote labels with spaces, as in `glue click "@Next step"`. If two buttons share a label, use the element number. |
| `glue do clicks "Start here" 7 Go` | Finds every button before the first press and checks each one again before its turn. |
| `glue click N` on a file name or slide thumbnail | The list reports that row, and no other, as selected. The file stays closed. |
| `glue do 'go-line 42'` | The **Go > Line Number…** dialog closes, the caret reaches the line and the text is unchanged. |
| `glue do 'rename-tab "Draft" "Budget" "Sheet > Rename Sheet…"'` | The selected tab has the new title and the other tabs keep their titles and order. |
| `glue set N 10` on a timeline | For a whole second, the playhead lands less than half a second away. |

Run `go-line` and `rename-tab` on their own, with the document in front and the dialog closed. `rename-tab` supports English menu paths of the form `X > Rename X…`.

In a list of 2 to 64 `thumbnail` entries with distinct titles, glue can move the selection with arrow keys, up to 16 places. It stops if the order changes or the list loses focus.

If a short edit leaves a web text field unchanged, glue can send the text once as keyboard input. This works for one line of up to 20 UTF-16 code units. Password fields are excluded.

If glue recognizes a terms prompt in a dialog, it stops before sending input so you can review it.

## What the panel sends

What goes with a question depends on the Eyes and Hands settings for that panel.

| Eyes | Hands | Sent with the question |
|---|---|---|
| On | On | A screenshot, a numbered listing and instructions for the `glue` command |
| On | Off | A screenshot and the window's readable text |
| Off | On | Instructions for the `glue` command, so the model can read the window if it needs to |
| Off | Off | Only your question |

`WindowContextPrompt.swift` builds the text.

When a new conversation starts with Eyes and Hands on, the Rust panel prepares a screenshot while you write. A change in the window invalidates it. If the window keeps changing when you press Send, glue can send the controls without a picture, as long as two complete reads agree. Otherwise it asks you to try again.

`Runner` limits what each process can do:

| | Hands on | Hands off |
|---|---|---|
| Claude Code tools | `Bash` and `Read`, with `glue` preapproved | `Read` |
| Codex sandbox | `workspace-write` with network access | `read-only` |

Claude Code always runs with `--strict-mcp-config`, so your MCP servers aren't loaded into the panel.

The transcript gets a note for each action, such as `Clicked "Log in"` or `Pressed ⌘T`. Press Stop to cancel the current action.

## Limits

- Hands works on one attached window. It can't act on the whole screen.
- glue doesn't ask for approval before each action.
- Posted drag events don't start a native drag session, so HTML5 drag and drop doesn't work.
- Open and Save panels run in a separate macOS process and ignore posted clicks. Use `glue click N`, `glue press N AXOpen` or a typed path.
