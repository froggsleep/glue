# glue

**Glue your AI agent to a Mac window. It gets eyes and hands that stay out of your way.**

![Codex splits a dinner bill in Calculator while a script types a message in the foreground.](docs/demo.gif)

Pick a window and a small chat panel appears beside it. Claude Code or Codex can answer questions
about that window, or click and type in it while you use another app. Other agents that can run
shell commands can use the `glue` command.

By default, glue doesn't move your pointer or bring windows to the front. If an action needs
either, glue stops and tells you. Some apps may still come forward on their own when glue uses them.

The panel runs the `claude` or `codex` command you already have installed and uses its sign-in, so
you don't need a separate API key.

[Download glue for Mac](https://reasonar.ai/glue/glue.zip) · [Release notes](RELEASE_NOTES.md)

## Requirements

- macOS 15 or later on Apple Silicon
- Claude Code or Codex CLI installed and signed in. Settings › Brain shows whether each is
  connected and can start the sign-in for you.

## Install

Unzip the download, move `glue.app` to Applications and open it. Allow Accessibility and
Screen Recording when prompted. If macOS asks you to reopen glue, do that before attaching a panel.

To try the demo, open Calculator and press ⌃⌥⌘G. Use the pin in the header to keep the
panel visible when you switch apps. Send this prompt, then type in another window.

> Split $186 plus 20% tip by 4 in Calculator.

To use the `glue` command in Terminal, open Settings › For Other Agents and click Install.
Make sure `~/.local/bin` is on your PATH. You can skip this step if you only use the panel.

### Build from source

You’ll need Xcode’s command line tools and Rust. We tested the official Rust 1.94.0 toolchain.

```sh
git clone https://github.com/froggsleep/glue.git && cd glue
git config core.hooksPath .githooks
./scripts/signing.sh   # once per machine, so permission grants survive rebuilds
./scripts/bundle.sh && open build/glue.app
```

`bundle.sh` also links `~/.local/bin/glue` to the app so the command works in Terminal. It
leaves the path alone if something other than glue is already there.

macOS ties each permission grant to the signature it saw. If you granted Accessibility or Screen
Recording to a build signed with a different key, macOS may still show both switches as on.
If glue can’t see a window after you switch builds, quit glue, reset its two grants, then
open it and allow both permissions again.

```sh
tccutil reset Accessibility ai.reasonar.glue
tccutil reset ScreenCapture ai.reasonar.glue
```

## Use

Press ⌃⌥⌘G to attach the panel to the frontmost window, and again to detach. Drag the panel
onto empty space to ask about the whole screen.

When you attach a new panel, glue starts Claude Code or Codex. Codex also opens an empty
conversation. Your question and window contents go to the model only when you press Send.
If you leave the panel unused for a minute, glue closes the idle process.

Follow-up messages use the same process. Closing the panel, moving it to another window,
or changing the model, thinking level or Hands setting stops it. If a request gets interrupted,
check the window before trying again. glue won’t repeat the request on its own.

Open Settings from the menu bar to adjust the panel and its controls.

- **Panel** sets the text size, background and whether panels stay visible when you switch apps.
- **Brain** lets you pick a model and thinking level and check your sign-in.
  glue asks each installed CLI for its models at launch and once an hour. If a CLI
  doesn’t reply, glue keeps its last list.
- **Eyes** sets screenshot size and how long glue keeps the images.
- **Hands** lets the model click and type by default. Use the hand in a panel to turn that off
  for one window. Foreground control is a separate switch. Leave it off to block actions that
  would move your pointer or bring a window forward.

New panels use Rust by default unless you already chose Swift.
To switch back to Swift, turn off **Use Rust for new panels** in Settings › Hands.
Detach the panel and attach it again. The change leaves open panels and their permissions alone.

## Permissions

glue needs Accessibility to find windows, read their text and act in them, and Screen
Recording to take screenshots. It walks you through both on first launch, and
Settings › Permissions shows where they stand.

## Privacy

The glue app has no server of its own and collects no analytics.

- Screenshots and window text go to Anthropic or OpenAI through your own `claude` or `codex`
  account. Don't attach glue to windows you wouldn't paste into a chat.
- Screenshots, chats and an action log are saved on your Mac. The log can include text you type,
  except in password fields, and stays in `~/Library/Logs/glue` until you delete it.
- Dictation uses Apple's speech recognition, which may send audio to Apple.
- Downloads and update checks go to reasonar.ai. The site counts each one without a cookie
  and without keeping your IP address in its analytics.

`glue report` stays local unless you use `--open`, which sends the report to GitHub to fill in an issue form.

## Contributing

If an action fails, run `glue report` and read it before sharing it in a public issue.
See [CONTRIBUTING.md](CONTRIBUTING.md) for how to report a failure or contribute code.

## For other agents

`glue skill` prints instructions for finding a window, attaching to it and acting on it.
The skill matches your installed version and you can print it even when the app is closed.
To install the skill for Claude Code, run these commands.

```sh
mkdir -p ~/.claude/skills/glue
glue skill > ~/.claude/skills/glue/SKILL.md
```

Other agents that read `SKILL.md` files can use the same output. Get a fresh copy after
updating glue. Check the installed version with `glue version` or `glue -V`. If the CLI warns
that the running app is older or a different build, quit and reopen glue.

Run `glue help` for the command list or `glue help click` for one command. Check `complete`
in state JSON. Use `glue state --full --json` when `coverage.omitted` is positive.

Agents should name themselves with `--as <name>` so the panel and the action log show who did
what. Hands has to be on for the panel they use, and the person watching can press Stop at any
time.

## License

MIT. See [LICENSE](LICENSE). Licenses for the software bundled in the app are in
[THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt).
