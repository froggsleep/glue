# Window state store

This page describes the Swift engine. Rust panels keep their own state in `RustCore/src/state.rs`.

`WindowStateStore` owns an attachment's observations, collection plan, element identities, and reader cursors. `HandState` is the AX collector/normalizer and an internal adapter for existing action-specific checks; neither the panel model nor CLI state output renders it directly.

## Read path

`Hands.read` asks the store for one of three plans: reuse a recent clean snapshot, refresh specific elements/subtrees, or collect the window again. Partial collection replaces nodes in the cached AX tree and reruns normalization in memory. It does not walk unaffected branches. A property refresh that finds a changed role, geometry or child set triggers full collection, as does an unknown target or an incomplete subtree. Full reads also run after two seconds of silence, without notification support, and after ten seconds of incremental updates. 

`HandObserver` passes the affected AX element and notification name. Invalidation is immediate; collection happens on the next read or action. An epoch check preserves events received during collection. AX objects remain private to the collector/registry. Published elements carry an identity generation so heuristic reuse of a printed number cannot transfer verification to a replacement control.

An element missing from a read becomes `unobserved`; an explicit destruction notification can mark it `destroyed`. Up to 512 missing elements are retained. Only present elements can be action targets. Screenshots have independent timestamps, geometry, and freshness. glue does not read meaning from the pixels.

## Consumers and actions

`ChatModel`, `state`, `find`, and action replies use the store. Readers default to actor names; `--reader` separates concurrent sessions using the same actor. Reader cursors and token history are bounded to 32 entries. Search cursors contain the results, ancestors, and modal context, rather than silently claiming the reader saw the whole window. Losing a cursor means the next response is full; expired tokens are rejected.

Actions on elements, points and keyboard focus pass through `Hands.preflight`, including batch steps. `js`, `paste` and `doc` use their own checks on the page or document. Numbered actions reread the target and window context, then compare relevant identity, parent, properties, geometry, and modal state with that reader's observation. Unrelated revisions are allowed. Coordinate and untargeted commands use broader comparisons. Separate guards still check focus, ownership, enabled state, and background input. There is no atomic lock against concurrent user input.

After a mutation, including partial failures, the view is invalidated. Verification reads collect new evidence. This path conservatively reads the whole window because an arbitrary action can have effects beyond its target. Action-specific readback checks use the collected state and update `ActionResult`; command return and a requested value being observed do not certify task completion.

`state --json` includes full/partial/reused-read and reused-element counters. JSON and plain text are two representations of the same store. Property source and observation time remain available in JSON. Editing state and task-level verification are not inferred.

## Verification

Run `swift test` for deterministic coverage of partial collection, unchanged-evidence reuse, independent reader cursors, missed/unknown notifications, collection races, replacement identity, incomplete coverage, modal changes, and token isolation.

The opt-in live test uses a standalone AppKit panel and real AX notifications. It changes only its own fixture, checks foreground-app preservation, and tests `Hands.snapshot` and `Hands.preflight` directly. It does not replace the installed glue app or measure arbitrary application success rates.

```sh
swiftc Tests/Fixtures/WindowStateFixture.swift -o /tmp/glue-state-fixture
fixture_dir=$(mktemp -d)
printf 'value:42' > "$fixture_dir/control"
/tmp/glue-state-fixture "$fixture_dir/control" &
fixture_pid=$!
GLUE_STATE_FIXTURE_PID=$fixture_pid GLUE_STATE_FIXTURE_CONTROL="$fixture_dir/control" \
  swift test --filter WindowStateLiveTests
kill "$fixture_pid"
```

`WindowStateWebFixture.swift` does the same for a WebKit page. Both fixtures run without activating
their app and read commands from the control file. The native fixture accepts `value:`, `other:`,
`move:` and `replace:`. The web fixture accepts `value:`, `other:` and `replace:`. Each writes its own
view of the value to `<path>.observed`. The web fixture writes script errors to `<path>.error`.

`WindowStateRealAppTests` runs against an open document of your choice. Set `GLUE_STATE_APP`,
`GLUE_STATE_TITLE` and `GLUE_STATE_REMOTE_ID`. It checks the exact title before it touches the
document, so use a disposable one.

These tests cover the store. They don't measure how often actions succeed in other apps.

## Partial trees and web values

Property refresh compares child order as well as membership. Reordered children need another
collection.

Chrome's visible read skips containers clamped to the viewport edge, which marks the tree partial.
A property refresh is still allowed on a partial tree because it compares the element's role, frame
and children. A subtree refresh on a partial tree collects the whole window again, and the refreshed
state keeps the partial flag.

WebKit hosts can omit `AXFocusedUIElement`. For a value write to a numbered web field, glue then
accepts that field's own confirmed focus. If the app reports a different focused element, the write
is rejected. Keyboard input needs the app's exact focused element. Chromium can omit it too, and then glue checks the field and its window instead.

## Windows outside the current Space

Window discovery checks each app's main and focused window, including when another window of that app
is visible. A window found earlier stays available while its AX identity, owner, role and WindowServer
number match. Hidden apps are excluded unless you attach by app and window title. Minimized windows, child controls
and closed windows are always excluded. An app
may expose only its main window on another Space, so glue can't find every document there.

Background key delivery checks the window's owner, number and frame. The window doesn't have to
appear in `AXWindows`, which can be empty on another Space.

## Native batches and Finder rows

In the background, native batches with keyboard, typing or menu steps keep one input context for all
their steps. This doesn't apply to Chromium windows or while a sheet is attached. glue checks
the first step before the context starts, then compares again and allows only the focus change caused
by activation. glue refuses requests for another window of the same process until the batch ends. Errors and
cancellation release the context, and the final snapshot is collected after that.

Finder exposes its inline name editor as a focused child of the application, with no focused
`AXWindow`. glue accepts it when the app is active, its main window is the target and the editor lies
inside that window. Key delivery also checks that the editor's window belongs to the target process.
The Open and Save panel service does not pass this check.

A filename's own `AXSelected` flag changes with active highlighting even when its row stays selected.
`rowSelected` holds the row's state separately. When a row becomes stale, entries that depend on it do
too, and preflight reads the row again with the target.

To rename a file, select its row, choose File > Rename, set the editor's value and confirm. Setting
the list's display field alone does not rename anything.

## Events received during collection

The store records the epoch of each scoped invalidation and of the latest window-wide one. Publishing
a read consumes only the events that read covered. If a known element changes during collection, it
and its dependent entries stay stale while unrelated controls remain usable. Unknown elements and
unscoped events invalidate the whole snapshot.

## Sheets and file choosers

Native sheets are explicit elements in the normalized state. Opening or replacing one changes the
modal context, and preflight rejects numbered controls outside the active sheet. Escape in a Chromium
native sheet uses the same verified Cancel path as native apps.

Chrome can expose a file chooser only through `AXFocusedWindow`. When that sheet belongs to the attached
window, glue skips resetting web accessibility. `AXOpen` on a file there activates Chrome, so glue
refuses `glue press N AXOpen` in the background. Select the file in the list and confirm with Open instead.

File columns expose selection through `AXSelectedChildren` on an `AXList`. Sidebar entries use
`AXSelected` on an `AXRow`. A click on a filename writes that selection and waits until the item is
confirmed. If a list says its selection is writable but returns `attributeUnsupported`, glue finds the
one matching field by role, value and frame in the active sheet and tries once more. It does not retry
when the match is ambiguous, the read is incomplete, or the front app or sheet has changed.
