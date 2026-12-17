# Native macOS controls

Use disposable files for these checks. `swift test` does not exercise other apps' accessibility implementations; run these scenarios against the bundled app before changing keyboard focus or action settling.

## Finder field editor

1. Open a scratch directory containing a text file in Finder's list view and attach glue.
2. Select its filename, send Return, and read state.
3. Confirm the name editor is listed as a focused text field.
4. Send Cmd+A, type a full filename, and Return. Verify the actual file was renamed.
5. Repeat with another Finder window open. That window's state must not include the focused editor belonging to the scratch window.

Finder exposes the rename editor directly under its application, without an AXWindow or a parent chain through the window. Accept it only when the app is frontmost, its main window is the attachment, the app's focused text editor is focused, its direct parent is the application, and its bounds fit inside that window.

## TextEdit keyboard targeting and replacement

1. Open a scratch text file containing `Beta 23`.
2. Activate Calculator, then send Cmd+F to the attached TextEdit window without an explicit `focus`.
3. Confirm the search field opens; find Beta and replace all with Delta.
4. Activate Calculator again, then send Cmd+S to TextEdit. Verify the saved file contains `Delta 23`.
5. Open a second TextEdit document containing a sentinel. Type into the first attachment and save; only its file may change.

Native keyboard commands activate and verify the attached main window before sending keys. Chromium retains its background input behavior. This intentionally brings native windows forward.

TextEdit can apply Replace All and return AX error -25205 (`attributeUnsupported`). After an AX error, wait for the state to settle. If a standalone action changed the window, return the changed state and screenshot with an explicit unconfirmed-result warning, without claiming semantic success or sending another click. If there was no observed change, keep the error. A batch stops on the uncertain action and reports that its remaining steps were not run.

## Calculator mode transition

1. Open the mode menu and choose Scientific.
2. Check the click's own reply contains the scientific controls; do not rely on a later state call to hide an early return.
3. Compute square root of 144 and verify 12 in both state and screenshot.
4. Switch back to Basic and check the click reply removes scientific controls.
5. Repeat both transitions. Native actions take a confirming snapshot after the initial notification quiet period, because menu animations can report activity before their content changes. The confirming snapshot is skipped only when the app reported changes, no menu is on screen and the first snapshot already shows the action's own change (the observed control's requested value or flip, or every step verified).

## Dialogs and sheets

- Stickies: open Find from a disposable note, list/attach its `AXDialog`, enter search/replacement text, click Next then Replace, and inspect the note itself. The Find panel may return an AX error while its main note changes; error responses include read-only main-window text for this case.
- Preview: duplicate a test PNG, open Save, enter a unique filename with `type`, save, and verify that exact filename and pixels on disk. Process-directed Unicode events were ignored by its save sheet. Native keyboard events now use the active input stream after checking target ownership on each key-down; key-up and modifier release must still run if a shortcut changes focus.
- Dictionary: search an English word and switch to English Thesaurus; verify definition and synonyms are readable.
- System Settings: search Appearance and open the result without changing a setting.

`unchanged` describes accessibility elements only, not pixels. Preview image rotation can change the saved image while leaving those elements identical.

## Background Numbers formula typing

In a disposable Numbers table, put 3, 5 and 7 in B2:B4 and 2 in C3. Keep another app in front and foreground control off.

1. Select C3 with `glue click N`, then `glue type "=SUM(B2:B4)"`. The formula editor must stay open and C3 must still report `2, Is Editing`.
2. Send Return. C3 must report `15, Formula result`. Undo must restore 2.
3. Select C3 and type `=1+2`, then Escape. C3 must remain 2.
4. Select C3, type `=SUM(B2:B4)`, then type `+1` and Return. C3 must report `16, Formula result`. Undo must restore 2.
5. Repeat three times without detaching the panel. Read `state --json` before each selection. Inspect the cell through a separate accessibility client and watch foreground app, active Space and pointer throughout.

`type` keeps the verified formula editor open. `set` commits the formula. Structured state replies use compact JSON and have a 16 MiB transport limit; incoming requests retain the 1 MiB limit. Repeatedly opening editors must not break state retrieval as retired elements accumulate.
