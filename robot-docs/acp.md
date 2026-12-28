# ACP adapter

The CLI presents ACP over stdio as newline JSON-RPC and translates each request
into a daemon operation. [`server.go`](../cli/internal/acp/server.go) owns the
connection, and accepted work belongs to the daemon, so an adapter that exits
leaves its turns running. See [sessions](sessions.md) for the actor and stream
it observes.

The adapter uses Coder's Go ACP SDK for v1 wire types. The v2 adapter reuses
method names and payloads where the draft preserves their shape. Albedo owns
stdin dispatch and the output queue so requests retain per-session arrival order
and slow editors have bounded buffered output.

## Requests

`routeForMethod` in [`server.go`](../cli/internal/acp/server.go) maps
`authenticate`, `session/list`, `session/new`, `session/resume`, `session/load`,
`session/close`, `session/delete`, `session/set_config_option`, and
`session/prompt`. The reader handles `initialize` and the `session/cancel`
notification before routing requests.

Each route declares whether it runs on a worker and whether requests targeting
one session keep arrival order while other sessions stay independent. An ordered
request reserves its session's place on the reader before its worker starts, so
two ordered requests cannot overtake each other. `session/close` and
`session/delete` join that ordering so an in-flight resume cannot outlive them.

The v1 adapter pins schema v1.32.0 in
[`testdata`](../cli/internal/acp/testdata/acp-schema-v1.32.0.json). It
advertises `loadSession`, the `resume`, `list`, `close`, and `delete` session
capabilities, MCP HTTP support, and the `image` and `embeddedContext` prompt
capabilities. Audio prompt blocks are unsupported because the shared provider
model has no audio input type. The adapter sends each live note the daemon
makes, such as the warning that one of the editor's MCP servers did not start,
as a `notice` update when the editor advertises `session.notices`, and otherwise
as agent text, which the schema's `Notice` allows ("Otherwise, Agents may use an
agent message when the information should still be surfaced to the user"). An
attach that replaces the editor's MCP servers answers what preparing the session
warned about in `warnings`, since those come before the stream it starts, and
the adapter tells the editor them the same way once it has the session.

## ACP v2 draft

The compatibility kit pins draft schema `2.0.0-alpha.16`. An editor selects v2
with `protocolVersion: 2` in `initialize`. The adapter advertises stdio and HTTP
MCP servers, image and embedded context inputs, and session deletion. Editors
use `session/resume` to attach to an existing session. Pass
`replayFrom: {"type":"start"}` to receive history through the captured cutoff
followed by a `replay_complete` notification. Omit the cursor to receive the
current session snapshot without retransmitting history. See
[v2 wire handling](../cli/internal/acp/load.go) and
[session attachment](../cli/internal/acp/load.go).

A successful `session/prompt` response carries the admitted user message ID.
Watch `state_update` for the transition back to idle and the turn's stop reason.
Requests received during a turn wait for admission, and cancellation discards
waiting requests. Retrying with the same session and `idempotencyKey` returns
the original message ID, including after reattachment, because the adapter uses
the daemon's durable input IDs to recognize retries. See
[prompt admission](../cli/internal/acp/session.go).

## Session lifecycle

Requests before a successful `initialize` receive JSON-RPC error `-32600`. An
unknown session on prompt, configuration, load, or resume receives `-32002` with
the requested `data.sessionId`. Closing or deleting an unknown session succeeds.

In v1, an explicit `session/close` cancels the outstanding editor prompt and
waits for its response before releasing the attachment.

[`state.go`](../cli/internal/acp/state.go) stores one session's lifecycle as a
value containing an observation phase, one activity slot, one queued activity,
and the daemon turn that work belongs to. Its transitions are pure and return
effects through interfaces for session actions and editor output.
[`session.go`](../cli/internal/acp/session.go) runs those effects against the
attached session. The session shares the adapter's editor writer and
diagnostics, and uses the daemon backend that attached it. Request routing and
attachment ownership stay with the [adapter](../cli/internal/acp/server.go). Add
a new state to the lifecycle value rather than adding a flag to `session`.

When an idle session loses its stream or lease, its next prompt or configuration
request reattaches using the saved workspace and editor MCP servers. The
[adapter](../cli/internal/acp/load.go) compares the new attachment's durable
history cutoff with the last observed transcript position. Recovery requires an
idle capture with no pending ACP input or unfinished output, and the replacement
stream must deliver its initial batch before the adapter admits the request. The
adapter releases a failed replacement lease, and cancellation discards any
prompt waiting for reattachment.

The adapter logs idle stream or lease losses in diagnostics. A prompt arriving
before the adapter reads that loss is admitted to the old observation and then
fails as `observation_uncertain` once the read fails. Because the adapter cannot
tell a dead stream from a quiet one until a read fails, both outcomes are
expected after a daemon restart.

A disconnect during a turn or an uncertain write requires an explicit session
load or resume. `lost` is terminal. Because the adapter cannot prove which
output the editor already saw, it refuses further prompts and configuration
changes until the editor resumes. A configuration write marks `preparing` for
its duration.

`session/load` replays history only after the daemon accepts the event stream. A
stream that fails before subscribing, or fails to start within 30 seconds,
returns a response for the request instead of leaving it open. A session that
ended up `lost` fails the load rather than replaying into an observation nobody
can reconcile.

[Stored history](../cli/internal/daemon/history.go) supplies positioned rows to
[the loader](../cli/internal/acp/load.go), which flushes each bounded piece
before moving on and sends buffered live output after the load response.
`session/delete` detaches only after the daemon deletes the session, so a
refused delete leaves the editor's session usable.

## Configuration

[`option.go`](../cli/internal/acp/option.go) models each selector in one place
with its ACP id, name, category, choices, written value, and local meaning, so
the offered choices also serve as the validation rule. Model levels come from
the provider catalogue, and a session's own values come from its account. An
unreadable catalogue logs to diagnostics instead of silently shortening a
selector.

The adapter exposes four selectors:

- `model` offers the catalogue's models and keeps the session's current model
  selectable.
- `effort` offers `default` and the model's own levels. A session with no saved
  level reads as `default`, so picking `default` changes nothing.
- `contextWindow` offers `0` ("Automatic") and a fixed ladder of 50k, 100k,
  250k, 500k, 750k, and 1M, clipped to the model's usable window. The
  catalogue's default and maximum are not separate choices, and a window saved
  outside ACP stays selectable.
- `compactionStrategy` offers `auto`, which clears the session's choice.

[`app/acp.go`](../cli/internal/app/acp.go) owns the backend side. `ACPSettings`
holds one session's catalogue and selection together. `Catalog` lists what the
connection offers before a session exists, `Refresh` adds one session's
selection to a catalogue, and `Settings` returns both. Each write replaces the
value wholesale, so no caller merges partial results.

## Output and reconciliation

[The wire update definitions](../cli/internal/acp/load.go) define every session
update the adapter sends, keyed by `updateKind`. The writer coalesces
consecutive agent and thought chunks of one message up to 32 KiB and bounds its
queue at 4 MiB. [Transcript reconciliation](../cli/internal/acp/load.go) keeps
the bounded identity metadata that orders live output against durable replay,
marking the session `lost` instead of dropping the excess when it reaches its
limit.

`usage_update` is sent only once the window is known, because ACP requires a
non-null size. That window is the session's override or the model's configured
window, falling back to its catalogue window. `used` is the latest call's prompt
tokens, its total tokens, or the daemon's estimated request size, clamped to the
window. Cost is `USD`, or `credits` for a counted statement.

A compaction becomes one `compaction_update` (`completed` with the summary or
`failed` with the error), sent only when the client advertised
`clientCapabilities.session.compaction`. Its id combines the daemon generation
and stream sequence so a restarted actor does not reuse a boundary, while a
replayed row uses its durable entry.

The daemon's [input reader](../apps/albedo/src/albedo/http/http_api.gleam) uses
[generated decoders](../packages/albedo_wire/README.md) for ACP text, resource
links and embedded resource contents. Preserve annotations and metadata as
opaque JSON, including explicit nulls. They contribute to the stored input
identity. Check image support after looking up the input ID so that retrying an
unsupported image returns the original refusal.

A leading skill slash command activates the skill with the remaining prompt as
its arguments, and ordinary ACP text supports the same `$name` skill mentions as
native chat. Resource link metadata does not trigger mentions. See
[skills](../extensions/skills/README.md). A `/compact` prompt invokes compaction
only when it is the entire prompt in one exact text block. A command arriving
during a turn waits for admission like a queued prompt, using a 195 s deadline
that outlasts the daemon's action so the verdict reaches the editor.

A `/mcp-sign-in [server]` prompt, alone in one text block, runs no turn: in v1
the adapter answers it itself
([local command handling](../cli/internal/acp/validation.go)). It reads the
session's `acp.mcp_servers` from `GET /sessions/{id}`, picks the HTTP server it
names or, without a name, the only one that needs a sign-in, and for a named one
albedo does not sign in to here answers with its `auth.reason`; it starts
`PUT /sessions/{id}/acp-mcp-sign-ins/{login_id}` with the server's name and the
`browser` flow, so the adapter never reads or sends the server's URL. It answers
as agent text with the authorization URL, the server's origin and, once known,
its issuer and the workspace the sign-in is for, then ends the prompt with
`end_turn`; with nothing needing a sign-in, it says so. A failure answers with a
fixed sentence, chosen by a refusal's `code`, never an error's text, which may
carry a URL. Nothing it sends holds a token or the editor's header values. It is
the session's activity, as `/compact` is: it waits for a running prompt, a
prompt sent while it runs is refused, `session/cancel` stops its requests and
answers it `cancelled` with nothing else, and `session/close` waits for that
answer.

A `/mcp-sign-out <server>` prompt runs the same way. It signs out of the sign-in
that server uses, the one for the session's workspace and the server's URL,
through `DELETE /sessions/{id}/acp-mcp-servers/{name}/sign-in`, and answers with
the workspace that lost it; without a name it asks for one. V2 lists none of
these local commands, since none has a durable user-message receipt.

## Prompt context

[`validation.go`](../cli/internal/acp/validation.go) translates editor block
fields to the daemon request.
[`http_api.gleam`](../apps/albedo/src/albedo/http/http_api.gleam) checks the
block shape, field sizes, image count, resource links and base64 resource blobs.
[Input admission](../apps/albedo/src/albedo/http/sessions/http_session_inputs.gleam)
checks for a [stored decision](operations.md#ownership-and-atomicity) before
validating the images. Applying the full input schema before this lookup would
prevent a retry from returning the original refusal.

[`acp.gleam`](../apps/albedo/src/albedo/assembly/acp/acp.gleam) renders the
model and display text separately. Resource links remain references. The daemon
uses an embedded resource's supplied `text` or base64 `blob` as model context,
labeled with its URI, optional MIME type, and payload encoding. It does not
fetch an embedded resource URI. History displays a resource label without its
payload. Only editor text blocks contribute skill mentions.

Image blocks use the existing user image input. The daemon checks the declared
MIME type against the supplied PNG, JPEG, or WebP and accepts up to ten images
per prompt. Provider image limits still apply. A malformed block or invalid
image returns a parameter error and leaves the session usable. History displays
the image type and optional URI without the base64 data. The submission identity
includes the ordered blocks, payloads, and metadata, so an altered payload
cannot reuse an accepted input ID.

## Session snapshots

In v1, after a successful new, resume, or load response, the adapter sends the
session's current title, available commands, and plan. A load replays transcript
output first and reads the current snapshots after replay.

For live changes, the adapter rereads the resource named by a matching
session-stream invalidation. One worker per attachment serializes the reads,
coalesces pending invalidations, and sends a replacement only when its visible
value changes. If a read fails, the adapter logs the failure and keeps the last
value. The local `compact` command is still offered if the first command read
fails. See [`resources.go`](../cli/internal/acp/resources.go).

- `available_commands_update` contains eligible skill commands, and v1 also
  offers `compact`. A first preparation or catalog reload can add, remove, or
  change a command. See [skills](../extensions/skills/README.md).
- `session_info_update` carries the daemon's effective display title, with
  `null` for no title. Changes can arrive while the session is idle. See
  [generated titles](sessions.md#generated-titles).
- V2 clients and v1 clients advertising `clientCapabilities.plan` receive
  `plan_update` with an items plan named `checklist`, while other clients
  receive `plan`. Each contains the retained checklist in creation order, where
  open items are `pending`, checked items are `completed`, and all entries have
  `medium` priority. An empty checklist sends an empty entries array, and each
  update replaces the whole plan. The daemon serves the snapshot through
  [`GET /sessions/{session_id}/acp-plan`](../docs/openapi.yaml). The
  [checklist extension](../extensions/checklist/README.md) announces the change
  after a successful checklist write. The SDK asks the first installed
  [plan reader](../packages/albedo_sdk/src/albedo_sdk/extension.gleam) for the
  retained rows even if the session disabled its extension. Without a reader the
  daemon returns an empty plan.

## Ownership and recovery

[`acp_attachments.gleam`](../apps/albedo/src/albedo/assembly/acp/acp_attachments.gleam)
owns writer attachments and overlays in a daemon-lifetime actor. Before test
time scaling, the normal lease is 20 seconds and the heartbeat interval is 5
seconds. Attachments and overlays are not durable across a daemon or attachment
actor restart. The actor reads lease deadlines through the clock passed to
`start_with_clock`. `start` passes the monotonic clock, while a test passes a
fake clock to cross a deadline without waiting.

The session actor checks the attachment token when authorizing ACP cancellation.
A missing or lost attachment returns `attachment_lost`, an enabled overlay
needing restoration returns `overlay_reattach_required`, and a failed reload can
return `overlay_installed_reload_failed`. The attachment holder can also compact
its own session through the compaction route or set fast mode to change turn
cost, and it can move the session to another daemon and detach it from the
editor. A client without a token still gets `acp_owned`, whereas a wrong token
gets `attachment_lost`. See
[`acp_session.gleam`](../apps/albedo/src/albedo/assembly/acp/acp_session.gleam).

Each change under `/sessions/{session_id}` in
[`docs/openapi.yaml`](../docs/openapi.yaml) declares
`x-albedo-acp-other-clients`. `refused` means a client without the attachment
receives `acp_owned` or `attachment_lost`, whereas `allowed` requires an
`x-albedo-acp-reason` explaining why any client may make the change. The API
generator ([`cli/tools/apigen`](../cli/tools/apigen/metadata.go)) rejects a
change without a declaration. The ownership sweep in
[`e2e/scenarios/clients/acp_daemon_test.py`](../e2e/scenarios/clients/acp_daemon_test.py)
sends every `refused` operation to an ACP session both without a token and with
another connection's token. Declare a new route before adding its guard, and
give an `allowed` route the reason a reviewer needs.

The daemon's
[`session_history`](../apps/albedo/src/albedo/session/history/session_history.gleam)
assigns live text only to assistant entries with text parts, so speaker metadata
must not make hidden provider records claim a streamed reply.

## MCP overlays

The Go adapter forwards stdio and Streamable HTTP MCP servers on `session/new`,
`session/load`, and `session/resume`. V1 skips legacy SSE servers with a
diagnostic, while v2 rejects them with an invalid-params error. Streamable HTTP
can carry SSE responses.

On create and reattach, the daemon rejects duplicate editor names and drops
editor servers whose names appear in the installed `McpServersPlugin` settings.
Remaining stdio servers require absolute command paths and unique environment
variable names, while remaining HTTP servers require case-insensitively unique
header names and an endpoint accepted by the MCP extension. The daemon compares,
probes, fingerprints, and stores this effective overlay, leaving an empty
overlay if all names are configured. A server that does not start or answer
discovery does not fail the overlay, as ACP's session setup asks: "If a server
fails to launch or connect, the Agent SHOULD continue without that server and
tell the user". The session warns about it, its watcher probes it with the
editor's own environment and headers, and it joins once it opens. Only an
invalid definition fails the overlay.

An HTTP server the editor gives no `Authorization` header signs in with OAuth
when it answers 401, as a configured server does, and its note, context line and
refused calls tell the user to run `/mcp-sign-in <server>` in the editor. Its
sign-in belongs to the session's workspace and the server's canonical URL:
sessions of that workspace whose editor supplies the URL share it, and another
workspace signs in for itself. Nothing is written for the server until the user
signs in; until then its last 401 challenge lives in memory with the overlay. A
server the editor does give one never signs in, and a 401 makes it offline until
the editor's credentials change. See
[MCP](../extensions/mcp/README.md#editor-servers-over-acp).

`GET /sessions/{id}` lists the editor's servers under `acp.mcp_servers`, each
with its `name`, `kind`, `origin` (scheme, host and port only, an IPv6 host in
brackets), `availability` and `auth`. `availability` is `unknown` until the
session prepares with the overlay, then `open`, or `unavailable` with the kind
and the one-line reason the session's warning gives, from the preparation's
report (`editor_mcp.Overlay.report`), so clients and the session say the same.
`auth` is the sign-in the installed `EditorMcpPlugin` reads for the session's
`workspace`, which it names, and `needs_sign_in` when the preparation found the
server asking for one, or `unavailable` with the reason for a server albedo does
not sign in to here, such as one over plain http on another machine; it is null
for a stdio server and for one the editor gave an `Authorization` header.
Session listings leave the member out, since each entry would read `creds.json`.

`PUT /sessions/{id}/acp-mcp-sign-ins/{login_id}` with `{"server": name}` starts
the sign-in of one of them by name, for the session's workspace, without the
client seeing its URL
([`http_acp.sign_in`](../apps/albedo/src/albedo/http/connections/http_acp.gleam)).
It is the only way an editor server's sign-in starts: `PUT /auth/logins` refuses
an `mcp-editor:` provider before fetching anything. It takes the URL and the
last challenge from the session's overlay, has the `EditorMcpPlugin` start the
sign-in, starts that login through `http_auth.start_resolved`, and answers it;
its provider shows only the server's origin, and the client follows it at
`/auth/logins/{login_id}`.
`DELETE /sessions/{id}/acp-mcp-servers/{name}/sign-in` signs out of the same
server. Both refuse a session not created over ACP (`409 not_acp_session`), one
whose overlay a restart lost (`409 overlay_reattach_required`), a name the
editor did not supply (`404 editor_mcp_server_unknown`), and a stdio server or
one the editor gave an `Authorization` header
(`409 editor_mcp_server_no_sign_in`). A released attachment keeps its overlay,
so its servers still sign in. Any client may call them: a sign-in changes no
session and serves every session of the workspace whose editor supplies that
URL, and the daemon has one user, whose every authenticated client already
controls every session. The web's session view
([web](web.md#editor-mcp-servers)) and the terminal's `/mcp` page
([terminal](tui.md#mcp-servers)) offer both.

[`http_acp`](../apps/albedo/src/albedo/http/connections/http_acp.gleam) starts
candidates with the installed `EditorMcpPlugin`. Both plugins respond while
their extensions are disabled. Without an `McpServersPlugin`, no names are
reserved. Without an `EditorMcpPlugin`, a non-empty overlay fails with
`409 mcp_overlay_failed`. See
[plugins](plugins.md#mcp-settings-and-editor-probes). The daemon stores keyed
fingerprints of server configuration while the attachment actor holds the live
overlay. For HTTP, the endpoint and literal header values affect the
fingerprint, whereas header order and name casing do not. The overlay also keeps
each server's endpoint fingerprint (`acp.endpoints`), keyed the same way but
over the url, or the command and arguments, and the names of headers or
variables without their values, which an editor server's MCP subscriptions keep
so a rotated token does not count as a different server.

[`acp_session.publish`](../apps/albedo/src/albedo/assembly/acp/acp_session.gleam)
publishes at an idle session boundary and restores the previous durable
requirement if publication fails. A session that requires an absent overlay must
reattach before using it. Overlay contents and credentials are runtime
configuration and must be handled accordingly.

When an editor restores an overlay after restart, reload compares the tools in
the previous prepared composition even if the session has not acquired a Python
kernel. Comparing against that composition lets the next model request see the
restored MCP catalogue.

Session preparation reaches the overlay through
[`acp_overlay.resolve`](../apps/albedo/src/albedo/assembly/acp/acp_overlay.gleam),
which the composition binds to `extension.Preparation.editor_overlay`. It reads
the ACP marker first and returns `None` for a session without one, so ordinary
turns do not load `acp_session`. Its catalogue lookup and save callbacks keep
the revision it captured. See
[MCP](../extensions/mcp/README.md#editor-servers-over-acp).

## Protocol compatibility

The [upstream compatibility kit](https://github.com/agentclientprotocol/acp-tck)
checks ACP v1 and the v2 draft against the checkout's stdio adapter. The
[compatibility test](../e2e/scenarios/clients/acp_tck_test.py) runs in the full
end-to-end gate with a private daemon and scripted provider. The v2 provider
calls the Python tool to write a workspace file so the kit can check tool
progress and file changes. Its output gives the path to the JSON report, which
includes the verdict and unexercised requirements. Any failed requirement,
including an advisory one, fails the gate.

To run it on its own after building the CLI:

```sh
nix develop -c go -C cli build -o bin/ ./cmd/albedo...
nix develop -c e2e/run.sh e2e/scenarios/clients/acp_tck_test.py
```

Test the adapter's own protocol and recovery rules against the fake daemon in
[`cli/internal/acp`](../cli/internal/acp/daemon_scenarios_test.go), and the
daemon's attachment, block, and overlay rules in
[`apps/albedo/test/albedo/assembly/acp`](../apps/albedo/test/albedo/assembly/acp).
The [adapter integration tests](../e2e/scenarios/clients/acp_test.py) keep only
the journeys that need both processes: mixed turns streamed and replayed by
`session/load`, and an editor MCP server whose process lives as long as its
session.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Session attachment](sessions.md)
- [MCP extension](../extensions/mcp/README.md)
