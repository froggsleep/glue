# glue protocol

The format an agent uses to drive a window that another app (a host) has attached with `GlueSession`. glue defines it. The host forwards the request bytes to `GlueSession.handle` and returns the response bytes; it does not read or rewrite them. The agent, the relay and the host each depend only on this format, not on one another's versions.

## Request

```json
{ "protocol": 1, "id": "r-42", "args": ["click", "12", "--double"] }
```

- `protocol`: the format version the agent wrote.
- `id`: any string. The response returns it unchanged so a relay can pair them.
- `args`: the same words as the glue CLI after `glue`. Commands, flags, element numbers and `--state-token` behave as described in the glue skill.

The session acts on the one window the host attached. Who asked comes from the host (`handle(_:actor:)`), not from the request body. So `--window`, `--app` and `--as` are refused with `invalid_request`.

## Stopping

```json
{ "protocol": 1, "id": "r-42", "stop": true }
```

Stops the running request with that `id`; it then answers with `code: stopped`. The stop itself answers `ok: true`, or `not_running` when no request with that `id` is running. A host must deliver a stop while the request it names is still running, so it cannot queue requests for a session one behind another.

## Response

```json
{ "protocol": 1, "id": "r-42", "ok": true, "text": "…", "delivery": "delivered_verified", "retry": null, "code": null, "files": null }
```

`files` is present when `text` names captures (`screenshot`, `state --screenshot`): each entry has the `path` as written in `text`, its `type` and the bytes as `base64`, because the caller may be on another machine and cannot open that path.

`ok`, `text`, `error`, `delivery`, `retry` and `code` mean what they mean in the CLI (the skill's "Read results and recover"). Repeat a failed request only when `retry` is `safe`. With `--json`, `text` holds the JSON reading, including `complete` and `limits`.

Refusals made before the session runs anything, all with `retry: "safe"`:

| `code` | When |
|---|---|
| `unsupported_protocol` | `protocol` is outside the versions this build answers |
| `unsupported_command` | an app-only command: `windows`, `attach`, `detach`, `chat`, `save`, `log`, `report`, `help`, `skill`, `version` |
| `invalid_request` | the body is not a request, `args` does not parse, or it uses `--window`, `--app` or `--as` |

A detached session, a closed window and actions the user has not granted fail in the session with their usual codes.

## Capabilities

The host sends `GlueProtocol.capabilitiesJSON()` when it connects:

```json
{ "protocol": 1, "supported": [1], "commands": [{ "name": "click", "flags": ["double", "json", "pointer", "right"], "acts": true }, …] }
```

An agent chooses commands from this list instead of checking which host or glue build is installed. `acts` marks commands that change the window: they need the host's action grant and report `delivery`.

## Versioning

`protocol` goes up when a field changes meaning or a new field becomes required. A new optional field or a new command does not change it; the command shows up in `capabilities`. Decoders ignore fields they do not know. A build may answer more than one version; `supported` lists them.

## CLI socket

The bundled CLI and the running glue app use a separate local socket. The endpoint file still contains only `port token` followed by a newline. The normal request adds an optional `client` object. The reply adds an optional `server` object. Both have this shape.

```json
{"version":"0.3.1","build":"248","protocolVersion":1}
```

The server checks the protocol before dispatch. Clients without `client` still work. If `server` is absent, the CLI warns that the app is older and accepts its reply. For a version or build difference with the same protocol, it prints both builds and asks you to quit and reopen glue. Warnings go to stderr. The CLI leaves the version fields out of stdout.

Both socket refusals below return `delivery: not_delivered` and `retry: safe`.

| Code | When |
|---|---|
| `protocol_mismatch` | The client and server declare different socket protocols. |
| `panel_window_mismatch` | The current title of the panel selected by `GLUE_PANEL` does not match `--window`. |

## Read coverage

Check `complete` on `state`, `find` and `text` JSON. Any of the following limits makes it false.

| Limit | Meaning |
|---|---|
| `elements_omitted` | The 400-element listing cap left out `coverage.omitted` entries. Use `state --full --json`. |
| `partial_coverage` | Some rows or offscreen content were skipped. |
| `cut_short` | The walk hit a traversal limit. |
| `page_missing_covered` | A covered browser did not expose its page. |
| `text_truncated` | More text follows. Use `nextFrom` as the next `--from` offset. |

`picture_may_be_stale` concerns the picture only. It can appear when the tree is complete.

## Action log

Every request a session answers is written to the same action log as the glue app, in the same format: one JSON line per request in `~/Library/Logs/glue/actions-YYYY-MM-DD.jsonl` on the Mac that ran it, plus one line per attempted step of a `do` batch. That covers refusals, stops and requests that never parsed, so real use through any host and test runs through the glue CLI can be read side by side.

Three fields tell the records apart:

| Field | Value |
|---|---|
| `host` | `glue` for the glue app; otherwise the session's `hostName` (the host picks it, e.g. its app name) |
| `machine` | the Mac's host name, so logs gathered from several Macs stay separate |
| `wireID` | the request `id`, to match a record with the relay and the agent's turn; a stop shares the id of the request it stopped |

Text for password fields is replaced with `[secret: N chars]`, as in the CLI. The same happens when glue didn't confirm what kind of field it was. Other typed and set text is written as is. A request that does not parse keeps its command name when it is a known one and drops its arguments, but the error in `reply` can quote an unknown command or flag. `version` is the host app's version and build number, so a host's record names the host build, which pins the glue revision it carries.

The optional `engine` field records `swift` or `rust` when a panel dispatches a request. Older records and requests refused before dispatch have no engine.

### The person's own changes

Between requests, a change to the attached window that glue did not make is written as `command: "human"`, `actor: "person"`. `args` holds the kind (`value`, `title` or `selection`), the element's role and its label; `reply` says how long the element's text is now, never the text. Password fields get no length. The label comes from the control's title, description or placeholder, up to 80 characters. Repeated changes of one kind to one element become one record.

| Field | Value |
|---|---|
| `evidence` | `input` when the person's keyboard or mouse reached that app just before the change; `unknown` when Input Monitoring is off and only timing says it was not glue |
| `afterRequestID`, `afterWireID` | the agent request the change followed |
| `afterMS` | how long after that request ended |

With Input Monitoring granted, a change with no input before it is the app changing itself and is not written. Without it, changes in the first 1.5 seconds after a request are taken as that request's aftermath and skipped. Hosts ask for the permission with `GlueInputMonitoring.request()`; it is optional.

## Context for a question

Before any request, a host can send what the person is looking at with their question: `GlueSession.context(maxDimension:)` returns the attached window as PNG bytes and accessibility text (capped at `GlueContext.characterLimit`, with `truncated` set when more was left out), the capture the glue app makes before each of its own questions. With nothing attached, `GlueSession.screenContext(under:into:)` captures the screen under the host's panel and the front window's text. Both only read, so neither needs `actionsEnabled`, and neither goes through the wire format: the host attaches the result to its own message. `note` says why the picture is missing (usually no Screen Recording permission); the text still comes.
