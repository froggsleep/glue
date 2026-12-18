# glue release notes

## Next

## 0.3.3

- Panels move more smoothly when you drag them or move the window they follow. Drag a panel over another window to highlight it, then let go to attach it.
- The model picker checks Claude Code and Codex for available models and thinking levels at launch and every hour. If either command doesn't respond, glue keeps its last list.

## 0.3.2

- `glue report` shows the app's name in full. Before, a one-letter password typed into that app hid matching letters in the name, which also showed where those letters were.

## 0.3.1

First public release.

- Attach a chat panel to any Mac window. Claude Code or Codex can read the window and click or type in it while you work in another app.
- glue uses the `claude` or `codex` command you already have, with its sign-in, so you don't need a separate API key.
- Other agents can control windows with the `glue` command. `glue skill` prints instructions for them.
- After a failed action, `glue report` shows what happened so you can share it in an issue.
- Requires macOS 15 or later on Apple silicon.
