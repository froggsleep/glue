# Commits

- No `Co-authored-by` trailers and no tool attribution lines. `.githooks/commit-msg` rejects them.
- Work on a branch; main gets squash merges only.

# One generic path

glue drives any app through the same code. Product code does not branch on which app it is.

- No `bundleIdentifier ==`, `localizedName ==`, bundle-id string literals or per-app enums in `Sources/`. Write the condition as the symptom you observed: the AX write reported success but the value did not change, the app reports no focused element, the editable text is not exposed. If two apps hit the same symptom they share one branch.
- Toolkit traits read from the bundle (Qt, Java) are allowed when the symptom itself can't be observed safely. Keep them in `AppTraits.swift`.
- Test fixtures (fixture apps, test file names) never appear in product conditions.
- An app-specific AppleScript or Apple Event path shows the app can do it. It does not count as a fix. `DocumentEdit.family` is the single place that picks an AppleScript dictionary; everything else asks it.
- If a fix can only be written by app name, don't merge it. Write down why and move on.
