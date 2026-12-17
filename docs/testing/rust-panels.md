# Testing panel engines

The app includes both engines. New panels default to Rust on macOS 15 and later. An explicit choice in Settings › Hands takes precedence. Plain SwiftPM builds, including library consumers, still work without Cargo.

Use an official Rust toolchain with its matching standard library. The release tests used Rust 1.94.0 on Apple silicon.

```sh
cargo test --release --locked --manifest-path RustCore/Cargo.toml
scripts/with-rust.sh swift test -c release
scripts/with-rust.sh
```

Attach a panel to a disposable window and check its `engine` in `glue windows --json`. Change “Use Rust for new panels” in Settings › Hands. The open panel keeps its original engine. Detach it and attach a new panel to pick up the change. Read state again before using element numbers or state tokens. Check that the choice survives relaunch.

The Swift app still owns the panel, socket, conversation, access switches and audit log. In a Rust panel, the attached window capture, numbered state and commands share one Rust session. Unattached screen context, read-only context when hands are off, and the Swift library API keep their Swift paths. The app never repeats a failed Rust action in Swift. If a reply leaves delivery uncertain, inspect the window before retrying.

## Checks for a default change

- On a disposable window, turn foreground control off, on, and off again. Check actual focus and drag events in the target. Cancel a waiting command and detach during another. Verify that no later input arrives.
- While typing in another window, check the text and caret in both windows. Repeat with an input method composing text. Try switching windows during a batch and check how many steps ran.
- Verify a Pages edit when the document and body selection are readable. Test a selected range and an unreadable selection. Check adjacent cells in Numbers. Test Safari page scripts only in an environment where the browser already allows them.
- Compare the same tasks in both engines on a signed build. Record screen capture availability separately. A run without images cannot establish performance with screenshots enabled.
