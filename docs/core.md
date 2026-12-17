# GlueCore

`GlueCore` is the macOS Swift library used by the glue app. Another host can link it without launching glue, opening its socket, or loading its chat UI or Sparkle updater.

Add the glue repository as a Swift package dependency and select the `GlueCore` product. macOS 15 or later is required. The public entry point is `GlueSession`.

Plain SwiftPM builds use Swift. To include Rust, run `../glue/scripts/with-rust.sh swift build --package-path "$PWD" -c release` from a sibling host checkout. Both apps use `GlueEngine.preferred(rust:)` for new panels. With Rust included, new panels use it by default on every supported macOS version. Pass `panelEngine: .swift` to switch back for a new session. Check `session.panelEngine` for the engine in use. When foreground access is withdrawn, call `cancelCurrentRequest()` immediately so pending steps cannot keep the old grant.

```swift
import GlueCore

// Keep one session alive for each conversation attached to a window.
let session = GlueSession(captureDirectory: capturesURL)
session.onEvent = { event in /* update the host panel from session.frame */ }
session.onAction = { text in /* append an action note to the conversation */ }
try await session.attach(processID: targetPID, windowID: windowNumber)
session.actionsEnabled = true
let result = await session.perform(["state", "--full"], actor: "Host")
// Use the returned element IDs for subsequent requests on this session.
await session.detach()
```

`perform` returns `ok`, `text` and `error`, plus `delivery`, `retry` and `code` with the same meanings as the CLI's (see the glue skill's "Read results and recover"). Repeat a failed request only when `retry` is `safe`. Read commands with `--json` add `complete` and `limits` (see the same section) so a partial tree is not taken for the whole window.

A host that relays requests from an agent elsewhere uses `session.handle(body, actor:)` and `GlueProtocol.capabilitiesJSON()` instead of `perform`. The format is in [protocol.md](protocol.md); the host forwards it without reading it.

Call the API on the main actor. `attach` selects an exact window within its process and revokes the previous binding. Each new binding starts with actions disabled. `stop` cancels the request and keeps the binding; `detach` revokes it. Both await key release and relay cleanup. Cancelling the task awaiting `perform` cancels that request. Window closure revokes the binding, with an accessibility notification and a one-second fallback check.

The library provides window identity and observation, accessibility reads, captures, guarded input, document operations, and per-binding state. `GluePanelLayout.frame` and `GluePanelMotion` provide the same placement geometry and spring motion used by the glue panel. While the user drags a host panel, `GlueWindowTarget.under(_:)` names the window under the cursor (never one of the host's own) and `GlueDropHighlight` rings it, as glue does; on drop, pass the target's `processID` and `windowID` to `attach`. The host provides its window picker, panel presentation, conversation, model connection, permission UI, and storage. The host also owns the foreground-control setting; it defaults to off. Accessibility and Screen Recording grants belong to the host executable, so glue's existing grants do not transfer to the host.

`onEvent` reports movement, visibility, focus, closure, and detachment. `frame` uses AppKit screen coordinates. Keep the same host conversation when moving its panel; the library does not create or copy conversations. Closing a host panel should await `detach` before releasing the session.

The glue CLI, its socket and chat storage belong to the app target. `Attachment` and `ChatModel` connect to the core through package protocols. The core does not import those types or read the app's settings.

Run the public API smoke host with `swift run --package-path Examples/CoreHost CoreHost`. It sends no GUI input. Run `swift test` for the app regression suite and the core host tests.
