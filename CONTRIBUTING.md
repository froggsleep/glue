# Contributing to glue

## Report a problem

A report is the most useful way to contribute. Pull requests are welcome too.

After an action fails, run `glue report` in Terminal. It works even when glue is closed.
If glue said ok but nothing happened, run `glue report --last`. It picks the latest action
on a window, such as a click or typing, and skips reads.

You get the chosen action, up to 10 earlier steps and up to three later ones from the same
panel. Use `glue report N` to choose 0 to 100 earlier steps and `--json` for JSON.

We usually can't reproduce what happened on your Mac, so the report is detailed. It covers:

- your Mac, macOS and glue versions, the app and its version, the window size and permissions
- what glue did at each step, how long it took, which kind of control it used and what changed
- why a step failed and where in glue's source that happened
- for typed text, a rough length, line breaks and writing systems, but nothing for password fields
- named keys, shortcuts, menu depth and scroll direction

It leaves out the text you typed, window titles, screen contents and replies.

GitHub issues are public. Read the report before sharing it. Never paste `glue log` output.
[Open a bug report](https://github.com/froggsleep/glue/issues/new?template=bug_report.yml)
and describe what you tried and what happened instead. Paste the report if you can.
`glue report --open` sends the report to GitHub to fill in the form. You decide whether to submit it.

We credit reporters in the release notes unless they prefer not to be credited.

## Contribute code

Start from a report. Open an issue before making a large change.
Add a test that reproduces the symptom. Follow [AGENTS.md](AGENTS.md) and use one
path for every app that shows the same symptom. Never branch on an app name or bundle ID.

Install Xcode’s command line tools and Rust. From the repository root, run

```sh
scripts/with-rust.sh
swift test
cargo test --release --locked --manifest-path RustCore/Cargo.toml
scripts/with-rust.sh swift test -c release
```

The first command builds with both engines. The tests cover Swift alone, Rust alone
and the app with both engines. See [panel testing](docs/testing/rust-panels.md) for manual checks.

Work on a branch. Leave co-author trailers and tool attribution lines out of commit messages.
