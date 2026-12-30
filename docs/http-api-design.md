# HTTP API behavior

This guide describes ordering, retries, recovery, and caller obligations for
daemon protocol 5. [OpenAPI](openapi.yaml) owns exact routes, methods, request
fields, response fields, variants, and limits. Its document-format version is
separate from the daemon protocol version.

[API architecture](http-api-architecture.md) owns implementation and persistence
boundaries. [Client API ownership](client-api.md) describes the Go adapter.
Follow [Change the HTTP API](contributing-api.md) when editing a contract or
adding an operation.

## Contract boundaries

Resources group domain operations rather than matching individual screens.
Session snapshots and collection reads return JSON, while the `GET /events`
WebSocket delivers live updates for sessions and the session list. Ordinary HTTP
requests perform changes.

An input ID identifies submitted intent across retries. A stream cursor
identifies an actor lifetime and position. A transcript checkpoint identifies
durable history. Those identities are not interchangeable.

The daemon owns execution, argument parsing, storage inspection, and bounded
progress. Clients own navigation, drafts, rendering, and confirmations. Local
discovery and process replacement remain application policy outside the API
connection.

Bounds apply before subscriber mailboxes, so model execution never waits for a
client socket to drain. [Session streams](http-streams.md) describes replay and
overflow behavior.

### Reading and changing the wire contract

OpenAPI defines required, optional, and nullable fields. `DynamicJSON` marks
provider-private or extension-specific data inside typed envelopes. A client may
ignore unknown response fields, but it must validate required fields and known
variants.

OpenAPI's byte-limit annotations require runtime checks, since JSON Schema
`maxLength` counts Unicode code points rather than encoded bytes.

The [contribution guide](contributing-api.md) separates required validation work
from the [existing verification evidence](#verification).

## Resource map

This table is a navigation guide, not an exhaustive route or method inventory.
The `paths` section of [OpenAPI](openapi.yaml) defines supported operations,
including routes not shown here.
[`server.gleam`](../apps/albedo/src/albedo/lifecycle/server.gleam) dispatches
core requests, while extensions dispatch their own services.

| Resource family                                                                                                  | Behavior in this guide                                                                               |
| ---------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| `/server`, `/server/shutdown`                                                                                    | [Readiness and instance-targeted shutdown](#server-identity-and-shutdown).                           |
| `/settings`, `/storage`, `/usage`                                                                                | [Shared settings and accounting](#server-settings-and-storage).                                      |
| `/sessions` and `/sessions/{session_id}`                                                                         | [Browsing, creation, configuration, deletion, and input](http-sessions.md).                          |
| `/sessions/{session_id}/shell-commands/{command_id}`                                                             | [Human shell commands](http-sessions.md#human-shell-commands), stop, and output reads.               |
| `/sessions/{session_id}/side-questions/{question_id}`                                                            | [Side questions](http-sessions.md#side-questions) and cancellation.                                  |
| Session history and active-output resources                                                                      | [Durable content](#durable-history) and [unfinished-output recovery](http-streams.md#session-watch). |
| Session context, catalog, reload, kernel, and compaction resources                                               | [Observation and runtime changes](#history-context-catalogs-and-runtime).                            |
| `/models`, `/agent-enquiries/{profile}`, `/workspaces`, `/hosts`, and session file and checkout-change resources | [Models and workspace observations](#models-workspaces-hosts-and-provider-login).                    |
| `/auth` and its login and account resources                                                                      | [Provider login](#models-workspaces-hosts-and-provider-login).                                       |
| `/extensions/{extension_name}`                                                                                   | [Extension-owned operations](http-extensions.md).                                                    |

Session creation uses the `SessionCreationRequest` union in OpenAPI. History
kinds come from `HistoryEntry`, and published event variants come from
`SessionEvent`. This guide explains their semantics without maintaining parallel
enum lists.

### Opening a chat

1. Use the supplied base URL and bearer token to read `/server`. Check protocol
   and required capabilities before opening a screen.
2. Read `/sessions` for the picker or family graph. Each row includes its
   metadata and bounded live state.
3. Read the selected session. Install its history, pending inputs, status,
   progress, and cursor together. Record a deliberate opening with one
   identified visit. Background reads do not count.
4. Follow the session on the `GET /events` socket, passing the installed cursor
   pair. Apply subsequent events, or replace the daemon-derived view on reset.
5. Send a message with an identified input `PUT`. Keep its local handle until
   the returned decision or matching stream event resolves it. Cancellation
   targets that input identity.
6. Fetch older history by durable position. Open context, catalog, or extension
   resources when the user needs them, and use the validator already displayed
   with a resource when editing it.

## HTTP rules

### Addressing and authentication

A client receives a base URL and daemon bearer token. Native local clients may
read the protected discovery record, while other clients receive both values
through explicit connection setup. No API method reads client installation
files, launches a daemon, or replaces one.

Every platform request, including the event socket's upgrade, uses
`Authorization: Bearer <daemon-token>`. The token grants operator access to this
daemon. This protocol has no user accounts, tenant isolation, or session ACLs,
and provider OAuth accounts are model-provider credentials rather than daemon
identities. Browser `OPTIONS` preflights are the exception to presenting a
bearer token. They return only allowed request metadata and cannot read or
mutate resources. The scheme name compares without case and one or more spaces
may follow it, as
[RFC 9110](https://www.rfc-editor.org/rfc/rfc9110.html#section-11.1) allows,
while the token compares exactly. A token in the query string authenticates
nothing.

The default listener remains loopback. Connections across an untrusted network
require HTTPS or an encrypted tunnel. Tokens never appear in URLs, response
bodies, diagnostic logs, or stream events.

Browser access uses an operator-configured list of exact allowed origins, which
the daemon reads at startup from the comma-separated `ALBEDO_HTTP_ORIGINS`. An
origin matches only byte for byte, so one that differs in case, scheme, port, or
a trailing slash is refused, as is a request with more than one `Origin`. The
daemon validates `Origin` before routing or reading a body, so a refused origin
gets 403 before any authentication or handshake check. Allowed preflights
advertise the supported method and headers, including `Authorization`,
`Content-Type`, `If-Match`, and `If-None-Match`. Responses vary by `Origin` and
expose `ETag`, `Location`, and `Retry-After`. There are no authentication
cookies or wildcard origins, and origin approval does not replace the bearer
check. That behavior follows the
[Fetch CORS protocol](https://fetch.spec.whatwg.org/#http-cors-protocol).

The WebSocket routes, `GET /events` and `GET /terminals/{terminal_id}`, upgrade
only an
[RFC 6455 opening handshake](https://www.rfc-editor.org/rfc/rfc6455.html#section-4.2.1):
`Upgrade: websocket` and a `Connection` that lists `Upgrade` (both without
case), `Sec-WebSocket-Version: 13`, and a `Sec-WebSocket-Key` that is base64 of
16 bytes. Any other request to them gets 400 and is never upgraded.

The daemon does not check the `Host` value beyond requiring exactly one; the
bearer token and the exact origin rule above are what admit a request. A
supplied origin or host never grants additional permission. Optional extension
intake routes declare their own authentication policy.

### Terminal output receipts

The [terminal socket](openapi.yaml) starts in streaming mode. A client that can
track parsing opts in after a `ready` with `flow` by sending `parsed` for that
flow with zero bytes. It then reports the cumulative length of live binary
payloads processed by the terminal emulator, before transport compression.
Exclude the initial replay announced by `history`. Count the first shell output
when `history` is zero. Report progress at least every 16 KiB or at the end of
the frame crossing that threshold. Do not wait for a screen repaint.

A new `ready` resets the count, including after an in-place restart. Receipts
apply only to the socket and flow that issued them. The daemon ignores stale,
duplicate and out-of-range counts. A client that does not opt in receives output
without sending receipts. A client that loses the socket can reattach to the
same terminal but must not resend uncertain input.

### Encoding, limits, and pagination

The SDK [`http_api.gleam`](../packages/albedo_sdk/src/albedo_sdk/http_api.gleam)
owns the response limit, request decoding, and paging tokens. It decodes with
[`albedo_json`](../packages/albedo_json/src/albedo_json.gleam), which refuses
duplicate keys and trailing content. The daemon
[`http_api.gleam`](../apps/albedo/src/albedo/http/http_api.gleam) owns request
body limits, and
[`http_coding.gleam`](../apps/albedo/src/albedo/http/transport/http_coding.gleam)
owns content-coding negotiation.

JSON uses UTF-8, `snake_case` field names, and tagged objects for variants. IDs
are opaque strings, and paths and query values use ordinary percent encoding.
Core timestamps are UTC RFC 3339 strings, while unknown historical timestamps
are `null`. Durations use explicitly named units. Counters and sequence numbers
are integers from zero through `2^53 - 1`.

Unknown request fields, duplicate JSON keys, invalid enum values, malformed
query values, and unknown query parameters return `400 invalid_request`.
Requests do not silently substitute defaults for invalid values. Clients may
ignore unknown response fields, while missing required fields and invalid known
variants fail decoding.

`PATCH` uses `application/merge-patch+json`. Omission keeps a value, `null`
removes an override or optional value, and `false` remains a real value. Arrays
replace the complete array. Writable fields are listed for each resource, and
[JSON Merge Patch](https://www.rfc-editor.org/rfc/rfc7396.html) defines these
rules.

Request and response bodies obey these byte limits, along with any stricter
limit declared on an OpenAPI operation:

- Ordinary JSON request bodies allow up to 64 KiB.
- A mesh board update allows up to 1 MiB, including the update envelope.
- Input admission allows up to 100,200,000 bytes, leaving room for ten encoded
  images and 20 MiB of decoded generic files.
- Raw media uploads allow up to 20 MiB.
- JSON responses and event socket frames allow up to 1 MiB.

HTTP body framing accepts valid fixed-length and chunked requests and enforces
the route's byte limit while reading. Ambiguous framing, unsupported content
encoding, and incomplete bodies fail without executing the operation. The daemon
does not process pipelined requests. If extra bytes arrive behind a request, the
daemon answers that request with `Connection: close` and discards the trailing
bytes unread so the client resends them on a new connection.

`zstd` is the daemon's content coding, and only proxy request bodies may also
use `gzip` (below). The daemon compresses JSON or text responses of at least 1
KiB when `Accept-Encoding` admits `zstd`. It never compresses a streamed body.
Limits and `ETag` values describe the decoded representation, and compressed
responses add `Vary: Accept-Encoding`. Image resources are never compressed.

Frames use a 64 KiB window (`windowLog 16` in `albedo_http_api`) instead of
level 1's 512 KiB default. That window size bounds the memory a client's decoder
must hold.

When `GET /server` lists the `zstd_requests` capability, a request body may use
`Content-Encoding: zstd`. The body must be a single frame that declares its
decoded size, and that size must fit the route's limit. Any other `zstd` request
returns `400`, and any other coding `415` with `Accept-Encoding` naming what the
route takes. The proxy's relay routes also take `gzip` (or `x-gzip`) of one or
more whole members, and hold a coded body to 100,200,000 bytes coded and
decoded. The CLI compresses bodies of 16 KiB or more, and a paired browser's
bindings request `zstd` responses and decode them. See
[Paired browser](../robot-docs/web.md#paired-browser).

Lists return `{ "items": [], "next": null }`. `next` is an opaque continuation
token tied to the query and representation, including `limit`. Follow-up
requests retain the original query and add `next`. `limit` defaults to 50 with a
maximum of 200. Tokens never contain credentials and cannot authorize access,
and a token from another query returns `400`. Missing singleton resources return
`404`, while an empty collection returns `200`.

Each page also respects its encoded byte limit, including JSON escaping. Catalog
entries, glances, input outcomes, and reset snapshots obey that bound even when
their item counts fit. Large content uses its documented paging path, and
summary text is shortened explicitly. A single catalog entry is at most 64 KiB,
and session glances include at most 16 entries of 8 KiB each.

Collection traversal uses a stable sort key and ID as its tie breaker, with
sessions ordered by most recent activity first. A traversal is not a frozen
global snapshot because concurrent edits can move rows between pages. Clients
key rows by ID and refresh on invalidation. History traversals use immutable
transcript positions and do not share this limitation.

### Revisions and errors

The [SDK HTTP contract](../packages/albedo_sdk/src/albedo_sdk/http_api.gleam)
encodes problems and validators for the daemon and extension services. The
domain owner checks the validator at its commit boundary.

An `ETag` validates the complete selected JSON representation. Configuration has
a separate representation from volatile session state. Session reads expose the
URL and validator for `/sessions/{session_id}/configuration`, and settings reads
expose the URL and validator for each literal `/settings/<group>` resource.
Editing those representations uses `If-Match` without conflicting with unrelated
progress or another settings group. Extension item reads likewise expose the
item's observed URL and validator.

`PATCH` and conditional `DELETE` require the observed `If-Match`. Missing
preconditions return `428`, and stale ones return `412`. Checks and the
corresponding commit occur under the owning resource's serialization or
transaction boundary. Validators are opaque, so clients never derive them from
an integer revision. Mutation envelopes carry new resource validators explicitly
and are not cached as canonical read representations.

Errors use `application/problem+json`, with `type: "about:blank"`, `title`,
`status`, `detail`, and a stable Albedo `code`. An optional `fields` array
contains JSON pointers and safe explanations, and identified operation decisions
can add a typed `decision` field. Clients branch on status and code, never
wording. Raw request bodies, secrets, and provider responses do not appear in
errors. [Problem Details](https://www.rfc-editor.org/rfc/rfc9457.html) defines
the common envelope.

| Status | Meaning                                                                              |
| ------ | ------------------------------------------------------------------------------------ |
| 200    | A read or synchronous operation returned its documented result                       |
| 201    | A resource was created. `Location` identifies it                                     |
| 202    | Input is durably accepted, or an explicitly identified action is underway            |
| 204    | A deletion or cancellation needs no response body                                    |
| 400    | Invalid syntax, fields, query, or identity timestamp                                 |
| 401    | Missing or invalid daemon token. Includes `WWW-Authenticate: Bearer`                 |
| 403    | Disallowed browser origin or caller permission                                       |
| 404    | Unknown current resource or disabled extension route                                 |
| 405    | Known path, unsupported method. Includes `Allow`                                     |
| 406    | Unsupported response media type                                                      |
| 409    | Busy state, identity conflict, stale catalog, or incompatible operation              |
| 410    | Retained deletion, expired identity, or obsolete prepared context                    |
| 412    | The observed representation or creation precondition no longer holds                 |
| 413    | Body exceeds its limit                                                               |
| 415    | Unsupported request media type                                                       |
| 422    | Content the daemon cannot act on, such as an MCP server that fails its check         |
| 428    | Required precondition is missing                                                     |
| 429    | Admission or rate limit. Includes `Retry-After` where a later new intent can succeed |
| 503    | Owner, storage, or upstream preparation is unavailable                               |

An exact path takes precedence over a template even when the template would
accept the method. For example, `GET /transfers/check` returns 405 with
`Allow: POST` after admission. It never looks up a transfer named `check`. The
daemon checks the caller before returning method details.

Authenticated JSON responses use `Cache-Control: no-store`. Content-addressed
media responses carry a strong `ETag`, honor `If-None-Match` (`304`) and
`If-Range`, and send `Cache-Control: private, max-age=31536000, immutable` when
requested with their content hash `v`. Clients may keep in-memory resource state
and validators. A follow that fails after it starts uses the stream failure
contract rather than an HTTP status.

### Retries and cancellation

Clients can retry reads after transient connection failures with capped backoff
and jitter, subject to the caller's deadline. Authentication and protocol errors
are actionable failures, not evidence that a daemon is absent.

Session creation, input admission, visits, and login creation retain the
original ID and encoded intent during recovery. Other changes have no automatic
replay after a lost response, though a precondition or a resource-specific
identity can make an explicit retry safe. The
[session contract](http-sessions.md) defines identified-operation recovery.

Canceling a client context stops its requests and subscriptions. It does not
undo an accepted input, interrupt a shared turn, stop a detached daemon, or
authorize replacing one. Those are separate operations. Transport cancellation
after a mutation was sent can leave its outcome uncertain.

## Server, settings, and storage

### Server identity and shutdown

`GET /server` reports readiness, daemon instance identity, protocol,
capabilities, build information, and observations. `instance_id` changes at each
startup. Build labels and digests are update information, not proof of API
compatibility.

Capabilities map feature names to contract versions. Attachment checks the
required versions in
[`daemon/connection.go`](../cli/internal/daemon/connection.go), and optional
operations check their advertised capability before invocation.
[Daemon attachment](daemon-lifecycle.md#client-development) explains the
connection boundary.

Quota readings retain their account, observation time, source, and safe failure
details. An unknown percentage remains unknown. `GET /usage/quota` answers the
latest reading of each limit, and `GET /usage/quota/history` pages saved
readings. See [quota observations](../robot-docs/quota.md) and the parameters on
the OpenAPI operation.

Reading a notice does not dismiss it. Dismissal is a shared UI setting.

`POST /server/shutdown` accepts `instance_id` and `timeout_ms`, defaulting to
5,000 with a maximum of 30,000. A different instance returns
`409 instance_changed`. The daemon marks itself draining, refuses new
admissions, stops active turns, flushes durable state, and closes. Accepted
waiting inputs remain durable for the replacement daemon. Kernels keep running
for it unless `stop_kernels` is true, in which case sessions save their
variables and stop their kernels. The `202` response reports `instance_id` and
`state: "draining"`. The client observes closure with a bounded wait and cannot
use this endpoint to start the replacement.

The interactive CLI still offers to keep or restart a discovered daemon, with
keeping it as the default. Its approved instance identifies the shutdown target.
[Daemon attachment and local startup](daemon-lifecycle.md) owns this user flow
and deliberate operator overrides.

### Mesh machines and boards

The [mesh routes](../apps/albedo/src/albedo/http/http_mesh.gleam) use the same
authentication as other daemon requests. A paired browser can read the machine
list and available pairing routes, but not pending invitations. The daemon
returns `404` when the mesh is disabled. Boards require a joined mesh.

The board index describes this machine's current revisions, including deletions.
A client saves one board against the mesh and machine identities from that index
and the revision it read. A new board has no base revision. Deleting a board
retains its ID and revision so an older client cannot recreate it.

A successful save confirms the local controller's write, not delivery to every
peer. On `409` or a lost response, read the index and board again. Keep pending
edits with their original mesh. Merge them with the new revision before saving
again, and never replay a write on another machine automatically.

### Shared settings

The [settings operations in OpenAPI](openapi.yaml) define group names, fields,
secret-presence metadata, and patch schemas.
[Persisted settings](../robot-docs/settings.md) links the implementation owners.

A group read supplies its canonical URL and validator. A patch changes one group
under its observed `If-Match`. It cannot partially apply a multi-group request,
and validation covers the complete candidate before publication. The
[settings recovery boundary](http-api-architecture.md#settings-crash-recovery)
coordinates participating readers and writers.

Provider keys and MCP secrets are write-only. Omission retains a secret, a
replacement string changes it, and `null` removes it. Reads expose presence and
names, not values, and response-only presence fields are invalid on writes.
Deleting a profile or MCP definition also removes its associated secrets.

MCP candidate validation runs before persistence, so a failed probe keeps the
previous definition and secrets. It answers `422` with a code for the kind of
failure (`mcp_server_unstartable`, `mcp_server_unreachable`,
`mcp_server_timeout`, `mcp_server_refused`, `mcp_server_malformed`, or
`mcp_server_incompatible`) and a detail naming the server and why. The
write-only `validate_connection` control can deliberately skip that probe and is
not a saved definition field.

Public and secret environment or header maps cannot declare the same name, and
header names compare without case. A definition cannot combine multiple bearer
sources, so switching sources requires removing the old one in the same patch.
Environment references resolve on the daemon host, and the probe uses the
candidate's resolved values.

Changing a provider profile does not select it. Changing the default profile
explicitly affects new sessions, and removing the selected default requires a
replacement or an explicit removal in the same patch.

Per-model raised-cap and compact-at choices affect subsequent prepared requests.
Both are keyed by the model `id` the catalog returns. A compact-at choice
supplies the compaction window when the model has no known window, while a known
model window caps the saved value. Existing requests retain their captured
settings.

Capability selection uses candidate IDs and the observed catalog revision. The
daemon resolves IDs to persisted preference keys, which prevents stale discovery
from changing a different file. Configured MCP enablement is separate from
capability selection, so a disabled definition remains unavailable even when
selected.

A successful patch distinguishes the saved resource from application state.
`composition_changed` describes a change to desired composition, not proof that
open sessions reloaded. The caller can list sessions with `needs_reload=true`
and explicitly reload them. Global services use new desired settings on
subsequent requests.

The exact group and mutation envelopes remain in OpenAPI. The
[settings model test](../apps/albedo/test/albedo/platform/settings/settings_model_test.gleam)
exercises conditional edits, secret retention and removal, refused candidates,
and persistence failure, and
[settings_test.py](../e2e/scenarios/storage/settings_test.py) checks how a save
reaches loaded sessions.

### Usage totals

`GET /usage` (capability `usage_summary: 1`) returns provider usage over the
last 1 to 90 days, defaulting to seven days ending with the client's today. The
`utc_offset_minutes` parameter (`-720` to `840`, default `0`) sets the client's
midnight. That single offset applies to every day in the range, so days before a
daylight-saving change are shifted by one hour, and an hour that straddles a
fractional-offset midnight counts toward the earlier day.

Optional `provider` and `account` filters narrow the daily totals and model
lines without changing `scopes`. Supplying `account` requires `provider`, and an
empty `account` selects rows without an account. Each read returns one snapshot
of hourly totals kept beside the request ledger.
[Provider requests](../robot-docs/provider-requests.md#usage-totals) owns how
those totals are kept.

### Storage accounting

`GET /storage` reports database, session, shared-image, and daemon-file
accounting. OpenAPI defines the report fields and section continuations.
[Storage reads in the Go adapter](../cli/internal/daemon/history.go) page those
sections without filesystem access.

Session estimates count pinned context, transcript content, cell sources,
payloads, and traces. Shared images count once outside session estimates, and
estimates do not claim allocated disk space per session. Database measurements
share one read boundary, while filesystem measurements describe the inspection
period. Session and file lists use separate `next` tokens within the response,
with each token identifying its section. A session token resumes after the last
session ID shown, so sessions written, added, or removed between pages never
void it. Totals always cover the complete store.

An online client needs no filesystem or Python access. Returned paths describe
the daemon's files and never authorize local deletion. Offline diagnosis and
approved cleanup remain explicit local operations under the ownership lock.

## History, context, catalogs, and runtime

### Durable history

[`projection.gleam`](../apps/albedo/src/albedo/records/history/projection.gleam)
and
[`http_transcript.gleam`](../apps/albedo/src/albedo/http/sessions/http_transcript.gleam)
own history projections and content paging.

`GET /sessions/{session_id}/history` accepts `view=entries|checkpoints`,
defaulting to `entries`, and one of `before`, `after`, or `next`. Positions are
durable transcript positions, unrelated to the actor cursor. Pages retain
ascending display order and include `older`, `newer`, and `high_water`. Default
entry count is 100 and maximum is 200, with a 256 KiB content budget.

Each entry has stable `id`, `position`, `kind`, `turn_id`, `input_id`,
`created_at`, `content`, nullable `checkpoint_id`, and `content_complete`. User
entries, assistant answers, and tool calls expose checkpoints for their
inclusive durable transcript row. Calls packed into one row share a checkpoint,
so a fork cannot split that row. Checkpoint view lists user turns for the TUI
fork picker. Entries expose recorded thinking duration as
`thinking_duration_ms`, while live thinking completion can report `elapsed_ms`.
Both values measure thinking duration, not the whole turn.

`HistoryEntry` in [OpenAPI](openapi.yaml) defines the complete kind and content
unions, including human `shell_command` outcomes. Content can contain text,
JSON, image metadata, and execution traces.

Tagged daemon notes retain their native origin as a JSON part with
`field: "origin"`. Tool names, native call IDs, normalized progress-call IDs,
activity summaries, and file diffs remain available. Provider-private fields are
explicit opaque data, and clients do not reinterpret them as execution
instructions.

The daemon pages on complete display groups when they fit. A large group uses
content references rather than growing a response past its bound. Preview
truncation is explicit and never changes the stored content. Checkpoint view
contains position, valid checkpoint ID, title, turn type, and bounded preview.
It provides the TUI tree and fork picker without a separate tree route.

`GET /sessions/{session_id}/history/content?entries=a:text,b:result,c` returns
full UTF-8 entry content as pages of `parts`, each with `entry_id`, `field`,
`offset_bytes`, `text`, and `complete`, for up to 200 `entry_id` or
`entry_id:field` selectors in order. Text and JSON fields use their exact stored
UTF-8 encoding. Offsets are bytes, and pieces end on UTF-8 boundaries. Opaque
`next` identifies the next unread entry or piece, bound to that request's path
and exact selectors, so continuation pages do not re-project earlier entries.
The decoded piece budget is 256 KiB and the batch page budget stays within the
common encoded response bound.

Image fields are not paged. An image's metadata gives its MIME type, dimensions,
byte count, and a reference to
`GET /sessions/{session_id}/history/{entry_id}/{field}?v=<hash>`. That route
returns the stored bytes with the image's own `Content-Type`, or returns a
daemon-fitted lossy WebP copy when `?edge=256|512|1024` is requested and either
image dimension exceeds that bound. Clients can reconstruct full arguments,
results, and images without filesystem access.

### Prepared context and request records

`GET /sessions/{session_id}/context` describes the latest actual prepared
request and never prepares a new one. The summary has
`state: "pending"|"ready"`, nullable `snapshot_id`, capture time, provider,
model, protocol, compaction observations, sections, and `window`. Each section
contains ID, label, kind, source, item count, UTF-8 byte count, page count, and
bounded preview. Pending state contains a reason. `window` names the session's
own window, the model's, the effective one compaction measures against, and its
source. It is answered in both states, because it needs no prepared request.

`GET /sessions/{session_id}/context/{snapshot_id}/sections/{section_id}`
requires a zero-based `page` query parameter. A page has `text`, omitted-content
explanation, page index, and page count. `text` has a 32 KiB UTF-8 limit and
ends on a character boundary. The daemon retains only the latest snapshot. If it
changes during navigation, requests for the old identity return
`410 context_changed` so the client refreshes the summary. A page never silently
comes from another prepared request.

`GET /sessions/{session_id}/requests` pages provider request records by durable
sequence. It exposes attempt identity, attribution, outcome, usage observations,
and links to transcript positions. Full provider request bodies and credentials
are absent, and unknown historical identities remain `null`. Estimated and
observed token counts have separate fields and sources. See
[provider request recording](../robot-docs/provider-requests.md).

`GET /models?view=cache-policy` reads the cache-policy table and its layer
diagnostics. Entries retain matching patterns, clock, tiers, prices, survival,
evidence, sources, and notes. `limit` and `next` page entries. Optional
`extension`, `host`, and `model` selectors return the first matching entry in
`matched`, independent of the displayed page. This view does not require a
provider profile and never connects to a provider. Catalog view remains the
default.

### Discovery and loaded composition

`GET /sessions/{session_id}/catalog` returns `discovery` and `loaded` as
separate fields. Optional `kind=extensions|skills|instructions|mcp|commands`
filters entries without changing these identities. `discovery` contains
`revision`, workspace, candidates, and diagnostics. It reflects current local
files and preferences, while remote files come from the last observed mirror.
Preparation refreshes stale mirrors. `loaded` contains its composition revision
and prepared command definitions. Reading discovery does not reload the prompt
or start a kernel.

Before a composition exists, `native_commands` supplies static HTTP declarations
from selected extensions. Clients use these declarations only while the loaded
revision is `null`. Observing `native_commands` does not prepare an extension or
start a kernel.

If desired discovery fails, `discovery` is `null` and `discovery_failure`
contains a safe reason, while retained loaded commands remain readable.
Successful discovery sets `discovery_failure` to `null`. Clients need a
discovery revision to edit selection.

Candidates retain source, resolved-source identity, enablement, shadowing,
dependencies, and diagnostics. OpenAPI defines their exact fields and the plugin
metadata available for extension inspection.

Selections use candidate IDs and the observed discovery revision. Paths are
daemon metadata, not client filesystem instructions. Diagnostics survive
missing, invalid, shadowed, and quarantined entries.

Command definitions contain ID, slash name, description, typed argument
declarations, caller permissions, and `delivery: "read"|"mutation"|"input"`.
They identify either a canonical HTTP operation or a durable input variant.
There is no public endpoint that accepts an arbitrary slash command string. The
CLI parses slash syntax into the named operation, while Python bindings call the
same domain owner with trusted model caller context.

Page descriptors declare display and form data together with typed HTTP actions.
The [command contract](../robot-docs/commands.md) and OpenAPI own their field
definitions.

An action resolves bindings from literals, the displayed row, submitted form
values, or the installed session snapshot. An edit binds `If-Match` to the row's
observed validator. The adapter does not fetch a newer validator just to
overwrite a stale screen.

Descriptors cannot change retry policy or authorization. The adapter rejects
foreign origins and undeclared extension routes. Result schemas are local JSON
Schema fragments without remote schema retrieval. Extension response bodies
remain explicit dynamic JSON values.

### Reload, kernel upgrade, and compaction

#### Session and model reload

`POST /sessions/{session_id}/reload` accepts
`target: "session"|"models"|"both"`, defaulting to `both`. Session reload
requires an idle session, builds the candidate composition before applying it,
and retains the previous composition when preparation fails. A rejected
application retains the previous composition only if the previous kernel
survives. If application ends without a definite outcome, the runtime installs
the candidate and reconciles kernel ownership, stopping or fencing the kernel as
needed. Failure does not imply rollback. Use the returned loaded revision and
fresh session observations.

Success preserves the Python namespace, except where an extension's declared
lifecycle requires restart, and the sent prompt prefix while the provider may
still hold it cached. The result includes loaded revision, restart requirements,
and warnings. Model reload reports success or failure per provider and keeps old
catalog data where refresh failed. It also reloads cache policy, reported
separately as `cache_policy` with state and failure. A session-only reload
returns `null` for `cache_policy`. `both` returns these outcomes explicitly, so
one confirmed refresh is not hidden by failure of the other.

#### Kernel upgrade and restart

`POST /sessions/{session_id}/kernel/upgrade` accepts an empty object and
requires an idle session. It stages the new kernel, reports the fate of live
jobs, copies supported namespace state, and swaps only after validation. Failure
keeps the previous kernel usable where the existing upgrade boundary permits it.
Stopped external jobs are reported as stopped and cannot be claimed restored.
The response contains old and new identities, upgrade state, stopped jobs, and
warnings.

`POST /sessions/{session_id}/kernel/restart` accepts an empty object and does
not require an idle session. It cancels queued inputs and the running turn as an
interrupt does, discards the saved variables, and stops the kernel and its jobs
without asking the kernel anything. The response waits for the stop and reports
the old kernel ID (`null` when none ran), the stopped jobs, and the cells that
ended. If stopping the kernel fails, the endpoint returns
`503 kernel_restart_failed`.

Reload and kernel actions keep their synchronous responses and do not replay
automatically after an uncertain result.

#### Compaction receipts

`PUT /sessions/{session_id}/compactions/{action_id}` accepts immutable
compaction intent under a current UUIDv7 and requires an idle session for new
work. The same ID and intent returns the retained receipt, while changed intent
returns `409 id_conflict`. `GET` on that URL reads the receipt. Acceptance is
durable before work starts, and connection cancellation does not cancel accepted
work. Identified HTTP admission allows one active compaction per session and at
most 64 across the daemon.

Receipts are retained for at least seven days after completion or interruption,
under the existing operation identity admission window. History does not expire
with a receipt. A daemon restart or loss of the session owner marks unfinished
receipts `interrupted` and does not replay the work. Such a receipt has no
definite result, because strategy selection or compaction effects may already
have committed. Inspect context and configuration before explicitly starting
another action with a new ID.

While an ACP attachment owns the session, both replay and receipt reads require
its token. After deletion the session no longer has an attachment, and retained
receipts can still be read by authenticated daemon clients.

The trusted in-process `command.Compact` bridge waits synchronously on the
session actor. It has no HTTP identity, receipt, or global admission slot.

A completed receipt contains the compaction result, including
`selection_applied`, the effective strategy, and any failure. A failed
compaction preserves a strategy that was successfully selected. HTTP errors
describe admission failures, while a completed receipt can contain a failed
domain result. ACP attachment ownership checks still apply to submission.

## Models, workspaces, hosts, and provider login

### Model metadata

`GET /models` reads metadata for a saved provider profile or an explicitly
supplied provider and endpoint. It returns model objects even when the provider
cannot enumerate every ID, so a manual model ID can still be selected. Unknown
limits remain `null`, and metadata retains its source and freshness.
[Model selection](../robot-docs/models.md) links the owning provider and catalog
code.

For a profile whose turns an external agent runs, the list is what that agent
last reported: its models under its own names, each with the reasoning levels
the agent listed for it. When nothing it reported is kept, a listing (a read
without `model`) starts the agent and asks it, which takes about two seconds for
`agy` and at most 20. It sends no prompt and never has the agent sign anyone in.
An agent that cannot be asked leaves the ids the profile's `agent.models` names
by hand, which may be none. No limit, default effort or price is known for such
a model, so those stay `null`. See
[agent profiles](../robot-docs/models.md#agent-profiles).

### Agent enquiries

`PUT /agent-enquiries/{profile}` asks the agent of a profile which models it
has, for a setup form that has not saved the profile yet. The body's `agent` is
the change a `providers` settings patch would save, and `extension` names the
extension of a profile that is not saved. Without `agent` the saved profile is
asked again. The daemon starts the agent, opens one conversation with no prompt
and no MCP server, keeps what it reported for `GET /models`, and ends the agent.
It saves no settings and makes no model request.

The enquiry is named by the profile, so there is at most one per profile:

- A `PUT` for the agent an enquiry is already asking joins it. Any other `PUT`
  replaces what was there: a running enquiry is given up, and a finished one is
  asked again.
- `GET` reads its `state`: `asking`, `signing_in`, `answered`, `failed` or
  `cancelled`. Poll it while it is `asking` or `signing_in`.
- `signing_in` means the agent wants a sign-in and was asked to provide one,
  which opens a browser on the daemon's machine. `message` says where to finish.
  The person has five minutes.
- `answered` lists the agent's `models`. The list is empty for an agent that has
  no model setting, whose model a person types.
- `failed` carries the reason in `message`, with what to run by hand when the
  agent's own sign-in did not work. A program that is not found or an unset
  environment reference fails the enquiry the same way.
- `DELETE` gives a running enquiry up, which ends the agent and its sign-in. It
  is idempotent, and a finished enquiry keeps its state.

Enquiries live in memory. A daemon restart forgets them, and `GET` then returns
`404 enquiry_not_found`. At most four run at once, and a fifth `PUT` is
`429 too_many_enquiries`. A `PUT` whose response was lost can be repeated: it
joins the running enquiry or asks again, and neither spends model quota.
Capability `agent_enquiries: 1` covers the three operations.

### Workspaces, files, and checkout changes

`GET /workspaces` without `location` lists recent canonical workspaces with use
counts and last activity. With `location`, it browses that directory. Optional
preview data includes VCS facts, language shares, and a bounded file tree. The
exact representation and limits are in [OpenAPI](openapi.yaml).

Passing `include=files` (alone or as `preview,files`) lists the directory's
files after its directories, ordered by name under the same pagination. Each
item includes `kind`, nullable `size` (null for a directory), and nullable
`ignored`. The `ignored` field reports whether git or a colocated jj repository
ignores the item, and is `null` outside a repository or in a jj repository
without git.

Git and jj facts retain their distinct typed variants, and a missing optional
VCS fact is `null` with a diagnostic rather than failing the whole directory.
The tree has at most 12 top-level entries and four children per directory, with
`more` counting omissions. Local and SSH locations share this representation.
Paths are interpreted and canonicalized on the daemon's host.

`GET /sessions/{session_id}/files?path=` reads one file on the session's
workspace host, locally or over the same SSH connection used for browsing.
`path` is absolute on that host, relative to the workspace, `~/...` in a local
workspace, or the host-prefixed spelling returned by the daemon. The answer
carries the canonical `path` (host-prefixed when remote), `size` in bytes,
`modified_at`, and `text`.

The endpoint reads only regular UTF-8 files without NUL bytes and returns these
errors when a file cannot be read:

- `413 file_too_large` when the file exceeds 1 MiB or cannot fit within the
  response limit.
- `415 file_not_text` when the file is binary or invalid UTF-8.
- `404 file_not_found` when the path is missing, a directory, or not a regular
  file.
- `503 workspace_unavailable` when the host is not ready, matching workspace
  browsing.

`GET /sessions/{session_id}/changes?base=uncommitted|upstream` reads every
change of the checkout enclosing the session's workspace, on the machine the
workspace is on. It returns the checkout (`kind`, `root`, `head`, `branch`), the
comparison base (`spec`, `label` such as `HEAD`, `@-`, `origin/main`, or
`trunk()`, and short commit), and the changed files sorted by path.

Each file entry includes `status`, the source path for a rename, line counts, a
binary flag, and either a unified diff or the omission reason (`binary`,
`too_large` past 256 KiB, or `budget` once 768 KiB of encoded diffs is spent, in
order). At most 1,000 files are listed before setting `truncated`. The endpoint
never writes to the repository. It performs no index refresh and creates no jj
snapshot or operation.

Each answer carries an `ETag` over its body, so a client can poll with
`If-None-Match` and receive `304` while a session works. Failures use distinct
codes:

- `409 not_a_repository` when the workspace is outside any checkout.
- `409 no_upstream` when an upstream base has nothing to compare with.
- `503 workspace_unavailable` when the workspace host is not ready.
- `502 vcs_failed` when git or jj fails.
- `504 vcs_timeout` when commands pass their 15 s deadline.

Capability `checkout_changes: 1` covers both `/sessions/{session_id}/changes`
and `include=files`.

### SSH hosts

`GET /hosts` reads known SSH targets and cached probe state.
`POST /hosts/{host}/probe` starts or joins a bounded probe, and repeated probes
coalesce. A read does not start SSH sign-in.
[Workspace and host ownership](../robot-docs/workspaces.md) links the daemon
implementation.

SSH sign-in remains an explicit operator action. A local CLI can perform the
existing terminal handoff using daemon-supplied target and control-path metadata
after confirmation. A client on another machine displays instructions for
signing in on the daemon host, because this API does not provide a browser
terminal. Filesystem failure codes distinguish missing workspace, needs-auth,
unreachable host, unsupported host, and permission denied.

### Provider login

`GET /auth` returns login providers, their form fields and supported flows,
redacted accounts, and account selection metadata without duplicating credential
values from settings. `PUT /auth/logins/{login_id}` uses UUIDv7 with a provider
and declared typed form values. The server records immutable login intent and
returns the URL, expiry, `state`, and manual-input instructions. First creation
returns `201`, an identical `PUT` returns the existing flow with `200`, and
changed intent returns `409 login_conflict`.

Same-ID comparison stays inside the daemon, includes the private form values,
and never opens a second flow on duplicate creation. Login secrets never appear
in the read representation or its fingerprint provenance fields. Fingerprints
are server-created and are not exposed for low-entropy login secrets.

`GET` inspects a flow, `PATCH` supplies `response` (such as a pasted callback
URL or provider code) under `If-Match`, and `DELETE` cancels it idempotently.
States are `waiting`, `exchanging`, `complete`, `failed`, `cancelled`, and
`expired`. Flow reads include bounded safe progress and globally unique opaque
account IDs that also identify their provider, and completed flows return
account metadata.

Terminal flow metadata remains for 15 minutes, uncompleted flows expire after
their advertised provider deadline, and at most eight flows are active. An
expired or evicted ID cannot restart a flow, and unknown IDs older than the
15-minute flow recovery window return `410`.

Login admission intent and terminal decisions survive daemon restart within
their retention window. A restart marks an unfinished flow `failed` with
`code: "daemon_restarted"` and never reuses a lost listener or exchange.
Repeating its `PUT` returns that retained failure, so starting again requires a
new login ID. The daemon retains only the protected secret material needed for
immutable-intent comparison and removes it when the record expires.

OAuth callbacks stay on provider-required daemon-owned loopback listeners and
validate provider state and PKCE where the provider supports it. Manual callback
input preserves remote-client usability. Secrets and callback codes stay out of
logs and stream events. Selecting an account updates a provider profile through
`/settings`. `DELETE /auth/accounts/{account_id}` refuses removal while a saved
profile still references it, and never interrupts a running request using
captured credentials.

## Client responsibilities

API operations are independent of UI shortcuts. Client-owned drafts, editors,
clipboard operations, animation, navigation, confirmations, and quit behavior do
not need daemon routes.

Human graph messages use ordinary user inputs addressed to the selected session.
Agent-originated mail uses trusted family permissions, so a client cannot forge
an agent sender by adding a role or caller field.

The daemon exposes bounded live state and full durable content separately. A
screen can show a preview without reconstructing tool arguments, but must use
content reads when the user requests the complete result. A reset replaces
daemon-derived state while preserving local drafts and unresolved operation
handles.

[Client API ownership](client-api.md) describes adaptation.
[API architecture](http-api-architecture.md) names persistence and lifecycle
owners. [Change the HTTP API](contributing-api.md) states contribution
requirements.

## Verification

These are examples of checked behavior, not an exhaustive coverage claim:

| Behavior                                                                                                                                                                                                                                                                                                                                                               | Evidence                                                                                                                                                                                      |
| ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| An ordinary HTTP consumer creates a session, admits input, reconnects, and reads history.                                                                                                                                                                                                                                                                              | [`http_consumer_test.py`](../e2e/scenarios/clients/http_consumer_test.py).                                                                                                                    |
| An input ID names one intent. A repeat replays its receipt, another intent returns `id_conflict`, a refused write leaves no receipt or queue row, and cancellation and retention change only intended data.                                                                                                                                                            | [`operations_ledger_test.gleam`](../apps/albedo/test/albedo/records/storage/operations_ledger_test.gleam).                                                                                    |
| Identified input keeps its intent, queue decision, and delivery state across a session's turns and a daemon restart.                                                                                                                                                                                                                                                   | [`held_input_test.gleam`](../apps/albedo/test/albedo/session/admission/held_input_test.gleam) and [`crash_durability_test.py`](../e2e/scenarios/storage/crash_durability_test.py).            |
| A current cursor replays later events in order, a replaced actor's or evicted cursor resets onto durable history, a reset that cannot read history hands out no cursor, and across generated reconnects, live readers and crash or graceful restarts, a client's rebuilt transcript equals durable history while a previous process's or foreign cursor always resets. | [`stream_replay_test.gleam`](../apps/albedo/test/albedo/session/history/stream_replay_test.gleam) and [`stream_replay_test.py`](../e2e/scenarios/clients/stream_replay_test.py).              |
| Collection queues hold at most 256 events and 1 MiB, overflow then close, wake once per rearm, and admit an invalidated session before the refresh.                                                                                                                                                                                                                    | [`bus_queues_test.gleam`](../apps/albedo/test/albedo/observation/bus_queues_test.gleam).                                                                                                      |
| A reader that stops reading blocks neither the turn nor other readers, and its reconnect resets onto durable history.                                                                                                                                                                                                                                                  | [`stream_pressure_test.py`](../e2e/scenarios/clients/stream_pressure_test.py).                                                                                                                |
| Unicode preview offsets and interleaved tool identities stay consistent with durable arguments.                                                                                                                                                                                                                                                                        | [`tool_progress_test.gleam`](../apps/albedo/test/albedo/observation/tool_progress_test.gleam).                                                                                                |
| Conditional settings edits preserve secrets, and a blocked committed recovery reports failure until recovery can finish.                                                                                                                                                                                                                                               | [`settings_test.py`](../e2e/scenarios/storage/settings_test.py). This does not establish coverage of every storage crash point.                                                               |
| Shell command retries and side-question continuation preserve identity without replaying external effects.                                                                                                                                                                                                                                                             | [`shell_commands_test.py`](../e2e/scenarios/runtime/shell_commands_test.py) and [`side_question_model_test.gleam`](../apps/albedo/test/albedo/session/agents/side_question_model_test.gleam). |

Controlled [session stream tests](../cli/internal/daemon/session_stream_test.go)
cover malformed batches and callback failure before cursor commit. The
[OpenAPI exchange checker](../cli/internal/testutil/testwire/exchange.go)
validates the requests and responses of Go end-to-end scenarios against the real
daemon, and validates exchanges against the fake daemons used in Go unit tests.
Neither check establishes coverage of operations that a scenario never invokes.

[Change the HTTP API](contributing-api.md#verify-the-change) states the checks
required for a new change. A requirement to test a failure boundary is not a
claim that every such test already exists.

## Related guides

- [Documentation index](readme.md)
- [Session lifecycle and recovery](http-sessions.md)
- [HTTP streams and recovery](http-streams.md)
- [Extension HTTP behavior](http-extensions.md)
- [API architecture](http-api-architecture.md)
- [Change the HTTP API](contributing-api.md)
