# MCP extensions (`albedo_ext_mcp`)

[The MCP package](src/albedo_ext_mcp.gleam) provides session-owned MCP
connections and exposes discovered operations through Python. Configured servers
and ACP editor-supplied servers use separate host routes and share the
[`mcp` Python binding](../../python/bindings/services/albedo_plugins/mcp.py).
See also the [MCP user guide](guide.md).

- `"mcp"` (`configured_extension`, on by default) has no extension dependencies
  (`requires: []`) and declares
  `uses: [capability.EditorOverlay, capability.Inbox, capability.KernelEvents, capability.Providers, capability.Selection, capability.Sessions]`.
  It registers `peers.mcp_listeners()` for `editor-mcp`, and creates
  `mcp_catalogues`, `mcp_event_subscriptions`, `mcp_channel_subscriptions`, and
  `mcp_resource_subscriptions`, and the editor tables
  `mcp_editor_event_subscriptions`, `mcp_editor_channel_subscriptions`, and
  `mcp_editor_resource_subscriptions`, through
  `extension_sql.initialise_schema`, `events_sql.initialise_schema`,
  `channels_sql.initialise_schema`, and `resources_sql.initialise_schema`.
- `"editor-mcp"` (`editor_extension`, on by default) has no extension
  dependencies (`requires: []`), creates no tables (`tables: []`), and declares
  `uses: [capability.EditorOverlay, capability.Inbox, capability.KernelEvents, capability.Providers, capability.Selection, capability.Sessions]`.
  Its subscription routes write the `mcp` editor tables, which share its
  directory, and it tells `mcp`'s listeners through `peers.mcp_listeners()` of
  each session it prepares.

## Wire codecs

The JSON-RPC frames and the client's handshake, `_meta` and page shapes come
from [`mcp_client.openapi.yaml`](mcp_client.openapi.yaml), generated at build
time into `src/albedo_ext_mcp/generated/protocol` by
[`generate.sh`](generate.sh) (invoked automatically by
[`scripts/codegen.sh`](../../scripts/codegen.sh) and Nix). A server may send
fields beyond the spec's.

## Configure servers

The `mcp` settings section in
[`extension.gleam`](src/albedo_ext_mcp/extension.gleam) accepts `stdio`,
`socket`, and `http` servers (see `server_decoder` and `config_section` in that
module):

- `stdio` servers require `command` and accept `args`, `cwd`, and `env`.
- `http` servers require `url` and accept `headers`, `bearerTokenEnvVar`,
  `oauth`, and `protocolVersion`. `oauth` defaults to true; false keeps the
  transport from ever signing in, and stdio servers refuse `false`. A non-null
  `protocolVersion` is accepted only for an OAuth-capable HTTP server; stdio and
  socket servers never use it. `protocolVersion` is `2025-03-26` or `2024-11-05`
  for an older server that publishes no protected resource metadata; only the
  sign-in reads it, and the connection still finds the version itself. It is not
  part of the catalogue fingerprint, so setting it keeps a saved catalogue.
- Environment and header values can be literal strings or `{"env": "VAR"}`
  references.
- Servers default to enabled. `channel` defaults to false and is a setting only;
  it permits sessions to subscribe to channel notifications from that configured
  server. `enabledTools` and `disabledTools` filter discovered tools.
- `editorChannels`, a list of names beside `servers`, lets sessions subscribe to
  channel notifications from an ACP editor's server of each name (see
  [who hears a channel](#who-hears-a-channel)).
- Startup and call timeouts default to 20,000 and 60,000 milliseconds (both
  `1..3,600,000`), and `retryMs` defaults to 30,000 (`1..3,600,000`). The call
  timeout is an idle wait (see [progress and timeouts](#progress-and-timeouts)).
  `maxCallTimeoutMs` (`1..3,600,000`, at least `callTimeoutMs`) is the longest a
  call may run while its server reports progress; a server that names none gets
  3,600,000 (`servers.call_ceiling`) and keeps its saved configuration and
  fingerprint unchanged.

### Validation and secrets

The daemon saves server definitions in `extensions.json` and secrets in
`creds.json`, reaching extension checks through `McpServersPlugin`
([plugins](../../robot-docs/plugins.md#mcp-settings-and-editor-probes)).
[`servers.gleam`](src/albedo_ext_mcp/servers/servers.gleam) owns
`validate_settings`, server names, the URL rule, and client transports. Albedo
opens and signs in to an http or https URL (schemes are case-insensitive) with a
host, without user information or a fragment, whose path cannot leave itself: no
`.` or `..` segment, also before a `;` parameter, no percent-encoded dot, slash
or backslash, no backslash, and no encoded percent, any of which a server or a
proxy in front of it could resolve outside the resource a sign-in's token
covers. A settings change that sets a URL must pass this rule. A saved
definition needs only an http or https URL, so a server saved before the rule
can still be listed, disabled, signed out and removed; opening it, or signing in
to it, fails with what is wrong with its URL. Validation never resolves
environment references. Instead, the transport resolves them when it starts.
[`secrets.gleam`](src/albedo_ext_mcp/configuration/secrets.gleam) reads a
server's `creds.json` entry through `credentials.mcp_secrets` in
[`albedo_sdk/credentials`](../../packages/albedo_sdk/src/albedo_sdk/credentials.gleam)
and refuses files that are not regular files, exceed
`settings_store.document_bytes` (2 MiB, the bound the shared writer uses), or
grant group or other permissions.
[`events_config.gleam`](src/albedo_ext_mcp/events/events_config.gleam) reads
configured server definitions through `settings.read_extension_section` in
[`albedo_sdk/settings`](../../packages/albedo_sdk/src/albedo_sdk/settings.gleam),
and an editor's through `Startup.editor_servers` (see
[editor servers over ACP](#editor-servers-over-acp)).

[`settings.gleam`](../../apps/albedo/src/albedo/platform/settings/settings.gleam)
calls the
[patch callback](src/albedo_ext_mcp/configuration/settings_patch.gleam) to merge
each change, `validate` to check it, and `check` when `validate_connection` is
true. A server the check cannot open refuses the save with `422` and a code for
the kind of failure
([why a server is unavailable](#why-a-server-is-unavailable)), and nothing is
saved. The patch signs out when `oauth` is null.
[Server views](src/albedo_ext_mcp/configuration/settings_view.gleam) redact
credentials and supply the names and enabled flags for discovery. These
callbacks remain available when a session disables MCP. Without an installed
owner the group shows no definitions, unrelated writes leave saved servers
alone, and saving a server fails with `503 mcp_unavailable`. Explicit deletion
by name still works.

### HTTP OAuth

HTTP OAuth sign-in uses `sign_in.resolve` and `sign_in.keep` (see
[sign-in](../../robot-docs/auth.md#sign-in)). `keep` writes credentials to
`creds.json` and preserves the prior client registration, and the exchange
checks the grant's `issuer` against the authorization server.

Albedo registers with the authorization server through Dynamic Client
Registration, or uses a client the user configured. It does not support Client
ID Metadata Documents, which 2026-07-28 client registration says clients should
support, because a local daemon has no https URL to host the document at.

Discovery reads the protected resource metadata a 401 named, else the well-known
locations in order, and signs in at the authorization server it names. A
document that fails its check, such as one without the `resource` RFC 9728
section 2 requires, is passed over for the next location. Each OAuth request has
a connection of its own, closed after it and never pooled, and reads at most 1
MiB of its answer; one that cannot be read fails like an unreachable server and
never crashes its caller. A metadata request follows at most three redirects,
each to a URL the rule above allows that the server may name (see below), never
from https to http and with no credentials (2026-07-28 security best practices,
"Validate Redirect Targets"); a location whose redirect is not followed holds no
usable document. A registration or token request follows none and fails with a
constant reason.
[`oauth_targets.gleam`](src/albedo_ext_mcp/oauth/oauth_targets.gleam) keeps what
a server names (the resource metadata its 401 points at, its authorization
server and that server's endpoints) out of a more private zone than the server's
own: a public server names only public addresses; one on a private network (RFC
1918, a tailnet's 100.64.0.0/10, IPv6 unique local) names private ones too; only
one on loopback names loopback; and link-local (cloud metadata among it) or
another special-purpose range only the server's own host, where any loopback
spelling, and a name with a trailing dot, counts as one host. The server's host
is resolved once when a sign-in or refresh starts, and its zone is the widest of
the addresses answered: a family the resolver fails to answer for adds none, and
a host with none is public. Through an HTTP or socks5h proxy, which resolves
names itself, nothing is resolved locally: a literal host is in its own zone,
`localhost` on loopback, and any other name public, so a private server known
only to the proxy names only names. Discovery refuses a named URL whose literal
host is out of reach, and every OAuth request is checked before it connects and
again on its connected socket before its first byte: on a direct or socks5 route
against the address it reaches, so a name that resolves into a more private zone
is refused without a connection, and through a resolving proxy against the
literal host alone. A request to the server's own host may reach an address its
zone may name, or one that host resolved to when the sign-in started when every
address it resolved to is in that address's zone, so its own name can be neither
rebound into a more private zone nor given a more private address beside its
public one. A server naming its own host with another port is not stopped. An
issuer with a query is refused (RFC 8414 section 2), and so is metadata whose
authorization endpoint already carries a parameter albedo sets (`response_type`,
`client_id`, `redirect_uri`, `state`, `code_challenge`, `code_challenge_method`,
`resource` or `scope`, in any case), which a server that takes the first of
repeated parameters would read instead. Without protected resource metadata
there is no sign-in, except for a server whose settings pin `protocolVersion` to
2025-03-26 or 2024-11-05 (`oauth_discovery.origin_sign_in_versions`). The
version a server opens a connection with does not count: it is the server's own
claim, and a modern server that refuses the modern probe and answers
`initialize` as 2025-03-26 would otherwise open this path. Such a server, when
its well-known locations all answer 404 Not Found, signs in at its own origin:
its RFC 8414 metadata there, else the 2025-03-26 default endpoints `/authorize`,
`/token`, and `/register`. Any other answer where no location holds a usable
document (another status, a body that is not a JSON object, a document that
fails its check, no answer) stops the sign-in, and so does metadata a 401 named
that is not usable. The default endpoints inherit the server's scheme, so they
are used over https, and over plain http only at a loopback address
(`localhost`, `127.0.0.0/8`, `::1`) where a local server is tested; any other
plain-http server without metadata is refused. The metadata requests at the
origin carry `MCP-Protocol-Version` with the pinned version (2025-03-26 "Server
Metadata Discovery Headers").

A client the user configured (`oauthClient` in `creds.json`, the settings
patch's `oauth_client`) is bound to one authorization server by its `issuer`
(2026-07-28 client-registration, "Authorization Server Binding"). The user may
name the issuer; a client saved without one is offered to the authorization
server discovery finds, and `signed_in` writes that issuer into `oauthClient` in
the same settings-locked write that stores the sign-in. A bound client is
offered to no other issuer: discovery refuses the sign-in, authorize and
exchange read the client again so a binding made meanwhile also holds and refuse
a sign-in whose server the settings moved to another URL meanwhile, and
`signed_in` keeps a sign-in only if it used the configured client id as it is
when the sign-in is stored, at the issuer it is bound to. A sign-in that ran
while the client id was changed or a client added, or that registered a client
of its own, or that a sign-in stored meanwhile bound to another issuer, is
refused and stores nothing. The client secret is not compared: a secret rotated
under the same id takes effect at the next sign-in, and until then a refresh
sends the secret the sign-in stored. A sign-in from another issuer than the
bound one is never used for the server and never stored: `access` asks for a
sign-in instead and drops its tokens, and a refresh stores its answer only if
the sign-in's issuer is still the binding at that moment, checked under the
settings lock of the write. That lock is not held across the token request, so a
refresh already in flight when the binding changes still goes to the issuer its
sign-in came from; its answer is discarded. So the client and the saved
credential always name one issuer. The binding is left out of the server's
fingerprint, so binding a client does not discard its saved catalogue.

A 403 `insufficient_scope` keeps the token and asks for the scope asked before
and the scope the challenge names (2026-07-28 basic/authorization, "Step-Up
Authorization Flow"). Only RFC 6750 scope tokens count, at most 64 of at most
256 bytes each, and none that holds the sign-in's access or refresh token:
`creds.json` keeps them as `stepUp` and the settings show them. The reason saved
with them is one line built by `open_failure.line`.

Nothing a server sends grows its sign-in record past what a real one needs, so
one server cannot fill the 2 MiB `creds.json` every credential shares. A 401's
`resource_metadata` is kept only when it is a URL discovery may use, of at most
2 KiB (`oauth_protocol.max_url_bytes`), and discovery refuses a longer named
URL. Of a resource's `scopes_supported`, only the scope tokens a challenge keeps
are asked for. A registration whose client id, secret or authentication method
passes 4 KiB, or a token or granted scope past 64 KiB, ends the sign-in, or the
refresh, with a constant reason and stores nothing.

[`oauth_discovery.gleam`](src/albedo_ext_mcp/oauth/oauth_discovery.gleam) owns
discovery: where a sign-in goes and the metadata it uses.
[`oauth.gleam`](src/albedo_ext_mcp/oauth.gleam) owns client registration, token
exchange, and request tokens, and calls discovery. It reads server definitions
through `settings.read_extension_section` in
[`albedo_sdk/settings`](../../packages/albedo_sdk/src/albedo_sdk/settings.gleam)
and reads saved secrets through `credentials.mcp_secrets` in
[`albedo_sdk/credentials`](../../packages/albedo_sdk/src/albedo_sdk/credentials.gleam).
Token responses must use `bearer` (case-insensitive) or omit `token_type`, and
refreshes per server are single-flight. A token request's failure that repeats
the request's code, code verifier or refresh token, the client secret, or the
resource or a value of its query has each replaced with `[redacted]`. A token
request needs a saved `tokenEndpoint` that is an `http` or `https` URL with a
host and a nonempty `clientId`. Saved metadata without them can never refresh,
so an expired token fails with the metadata error instead of being sent. Only a
refresh refused with `invalid_grant` (400) or `invalid_client` (400 or 401) (RFC
6749 section 5.2) drops the tokens and asks for a new sign-in; any other
refusal, a rate limit or an outage keeps the refresh token for the next try,
whatever error its body names. `invalid_client`, at a refresh or a code
exchange, drops the saved registration too, so the next sign-in registers again.
A refresh's answer is applied only to the record it read, one with the refresh
token and client it sent, and an exchange drops only the registration it used: a
sign-in saved while either was in flight keeps its tokens and registration. A
server's `error` and `error_description` are cut to 64 and 512 characters before
they are logged or stored. Record updates hold the settings lock through
`credentials.update_section` in
[`albedo_sdk/credentials`](../../packages/albedo_sdk/src/albedo_sdk/credentials.gleam).

## Tools and lifecycle

Both extensions prepare an owned-managed contribution, which their startups
return (`StartedOwnedManaged`) so the prepared routes hold what startup built.
`"mcp"` caches the last catalogue by server name and configuration fingerprint.
Unavailable servers warn rather than failing preparation, and sessions refresh
when catalogues change. Each warning, at the session's start or in a reload's
answer, says why the server did not open
([why a server is unavailable](#why-a-server-is-unavailable)). Cold clients
monitor both the preparer and runtime before opening their transport through
discovery and caching, then transfer ownership to a connector before preparation
returns. The host closes connections when the contribution closes.
[`bundle.gleam`](src/albedo_ext_mcp/host/bundle.gleam) owns preparation
entrypoints, calls, adoption, close, settings and editor probes, and the lookups
the routes make (`definitions`, `search`, `describe`, `call`).

`PATCH /settings/mcp` publishes an in-memory revision after saving the server
settings. A session with `mcp` enabled checks it before starting a turn. Adding,
editing, enabling, disabling or removing a server the session uses takes the
same reload path as a catalogue change. Several saves before the next turn need
one reload. The current turn keeps its routes. A server excluded by this
session's preferences does not trigger a reload, nor does an unrelated setting.
Editing files directly still needs `/reload`.

The first and last server follow the same rule. An empty configuration keeps the
shared Python binding and an empty lookup route, but adds no MCP prompt text,
watcher or connector. Changing only MCP servers rebinds the kernel's routes in
place. With the previous prompt pinned, the model gets a capabilities note after
the transcript instead of a rewritten prefix. A call to
`mcp.call("server/tool")` after that server is removed raises `McpError` with
`code == "not_found"`.

Each server's connector holds its catalogue, and the routes ask it through
`connection.inspect`, which runs the lookup in the connector's process. The
route captures only the connectors (`bundle.Servers`), never the operations: the
composition is copied into each process that holds it, and a captured catalogue
of 5,000 tools cost about 11 MiB per copy. `<route>.list` takes `schemas: false`
to leave out each schema and give only the argument names, which `mcp.tools()`
and minting use. It answers one page, `{"operations": [...], "next": cursor}`,
of at most 2 MiB with its wrapper and cursor (`catalogue.page_bytes`), and takes
the `next` cursor back for the following page until `next` is null: the kernel
refuses a frame over 8 MiB, and a whole catalogue at the bounds can exceed 80
MiB. A page holds at least one entry, and a tool whose name is over 1 KiB is
left out at discovery, so one entry stays far under a page. A cursor names a
server, an offset into its operations, and the generation of the catalogue the
offset counts in, a number the connector changes whenever a check or refresh
replaces its catalogue with a different one. A cursor from a replaced catalogue
is refused as `changed`, since its offset would repeat or skip operations; the
binding then lists from the start, three times at most, and minting mints
nothing from a catalogue still changing. The binding mints `mcp.<server>.<tool>`
through the blocking `host_now` on first use of a name. Kernel boot does not
list the catalogue. `<route>.search` scores the catalogue in the daemon
(`catalogue.search`) and `<route>.describe` returns one operation with its
schema. `<route>.list` and `<route>.search` take an optional `server`.

A connector that does not answer a lookup within 5 seconds is a `timeout`, with
a message naming the server and asking for a retry, never an unknown operation:
`describe` and `call` answer unknown only when every connector they asked
answered and none knew the name, and listing or searching one named server times
out the same way. Listing or searching every server leaves a silent one out. The
Python binding skips a source answering `unavailable` (a route the session
lacks), raises a timeout as `McpError`, and prefers a timeout over a name no
source knows.

Server names, descriptions, and results are untrusted data. An interrupted or
failed call may still have caused external effects, so inspect state before
retrying. Tool-reported errors set `isError`, while host failures raise
`McpError`. [`dispatch.gleam`](src/albedo_ext_mcp/catalog/dispatch.gleam) builds
requests and rejects responses over 4 MiB.

Session-owned clients (configured bundles, editor overlays, offline-recovery
probes, Events workers and RPCs, and channel listeners) identify their session
in `_meta["sh.albedo/session"]` (`{"id", "name"}`) on every outgoing request,
notification, and `ping` result across both 2026-07-28 and legacy revisions.
[`identity.gleam`](src/albedo_ext_mcp/servers/identity.gleam) resolves the
session's current label through `sessions.label` when a client opens;
sessionless probes (`check_candidate`, `probe_overlay`) and the resource
listeners, whose client serves every session watching a server, omit the entry.

### Why a server is unavailable

[`endpoint.gleam`](src/albedo_ext_mcp/servers/endpoint.gleam) refuses a server
that did not open, or did not list what it offers, as `Unavailable` with an
[`mcp_check.Failure`](../../packages/albedo_sdk/src/albedo_sdk/mcp_check.gleam):
a kind and a reason. That one reason is the session's warning
(`preparation.unavailable_warning`), a channel or resource listener's
`unavailable` status, an Events worker's lost connection, and the settings
connection check's answer. The kind says where the client stopped:

- `Unstartable`: the definition cannot start on this host (`servers.transport`):
  a command that is not on the daemon's PATH, not found or not executable, an
  environment variable the daemon does not set, a header value that cannot be
  sent, a missing launcher, or a stdio program the port cannot run.
- `Unreachable`: no route, a name that does not resolve, a refused connection, a
  failed TLS handshake, a socket nothing answers on, a stdio server that exits
  or closes its output before it opens, or a connection that breaks or does not
  answer as HTTP.
- `TimedOut`: no answer to opening within `startupTimeoutMs`, a socket that does
  not accept the connection by then, or no answer to a list within
  `callTimeoutMs`.
- `Refused`: an HTTP error status other than a sign-in challenge, or a JSON-RPC
  error to `server/discover`, `initialize`, `notifications/initialized`, or a
  list.
- `Malformed`: an answer that is not MCP: a line over 16 MiB, an HTTP body that
  is not UTF-8 or too large, an event stream framed wrongly or ended before its
  response, a POST answered without its response, `initialize` without a
  protocol version, or a list of the wrong shape.
- `Incompatible`: no protocol version in common. Its reason names the versions
  the server lists (2026-07-28 basic/versioning: the client "SHOULD select a
  mutually supported version from the `supported` list and retry the request, or
  surface an error to the user if no compatible version exists").

A 401 is not a failure: the server asks for a sign-in, which the session and
settings record as `needs_sign_in`. An editor's server whose own `Authorization`
header a 401 refused is the exception: it is `Refused`, since albedo never signs
in over the editor's credentials.

A reason can hold text the server sent, so
[`open_failure.gleam`](src/albedo_ext_mcp/client/open_failure.gleam) builds
every one, a sign-in reason's included. It drops terminal escape sequences and
makes every control character a space (`progress.line`), replaces each value of
four bytes or more that albedo sent the server with `[redacted]` in one pass,
and only then cuts the line at 256 scalars. What albedo sent is `servers.sent`,
the header values with the credential after a scheme like `Bearer`, the
environment values, and the URL's query values as written and decoded, and the
last four bearer tokens the client attached to a request, a refreshed one
included; an older token, already replaced, is not withheld. A worker notes each
token with the client before a request carries it, and sends none when the
client does not take the note, gone or stuck. The client tells every failure it
hands a caller or a listener itself, so a reason that leaves the client never
holds one. The refusal that ends an Events stream
(`notifications/events/terminated`) is told the same way before the stream's
reader hears it. The redaction removes those values as albedo sent them,
percent-encoded, with control characters as spaces, or in another ASCII case; it
cannot remove a value the server changed any other way. When the reason is
longer than the 4,096 scalars read, the longest end of what was read that begins
one of those values goes too, since the read could have split it there.

### Progress and timeouts

Every operation call (`tools/call`, `resources/read`, `prompts/get`) asks for
progress with `_meta.progressToken` set to its own JSON-RPC id
([2026-07-28 basic/patterns/progress](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/progress)),
in the request's one `_meta`, beside the session's identity and a 2026-07-28
server's per-request fields (`client_protocol.framed`). A call's `callTimeoutMs`
is therefore an idle wait, as the revision's cancellation page allows
("Timeouts"): each `notifications/progress` that names a pending call and raises
its `progress` restarts the wait.
[`client_progress.gleam`](src/albedo_ext_mcp/client/client_progress.gleam) keeps
the calls that asked, and the client only runs their timers. Progress is
rate-limited where the client receives it (2026-07-28 basic/patterns/progress:
"Both parties SHOULD implement rate limiting to prevent flooding"): an update
only records when it was heard, and the wait's one timer checks that time when
it fires (`client_progress.still_heard`), so a flood starts no timer per update;
updates reach the caller at most once per `client_progress.report_gap_ms` (one
second), the newest one held until the gap ends (`client_progress.progressed`,
`Flush`). A call never waits past its server's `maxCallTimeoutMs` from when it
was sent, however much progress arrives. When either wait ends, the client
cancels the call as any timeout does: `notifications/cancelled` over stdio, a
socket, or a 2025 session, and closing the call's stream on a 2026-07-28 HTTP
server.

Notifications are untrusted.
[`progress.gleam`](src/albedo_ext_mcp/protocol/progress.gleam) keeps an integer
token, a `progress` and `total` a float holds exactly, and a `message` cut at
256 scalars. Terminal escape sequences (ECMA-48 control sequences and strings)
are dropped whole, so no `[31m` survives as text, and every control character
(Cc), line or paragraph separator, and bidirectional control (Bidi_Control,
including U+061C, U+200E and U+200F) becomes a space. A notification for a token
no pending call sent, or one that does not raise its call's progress, is
dropped. Over HTTP a notification counts only on the response stream of the call
its token names, a 2025 session's resumed stream included, never on another
call's stream or the server's own GET or `subscriptions/listen` stream
(`client_progress.related`): a 2026-07-28 server's request-scoped notifications
"MUST relate to the originating client request" and do not travel on the listen
stream (basic/transports/streamable-http), and a 2025-11-25 server's SHOULD.

`bundle.call` runs each call in a worker. It kills the worker 250 ms after the
client should have answered, restarting that guard on each progress the client
reports and never waiting less than a report gap between them, and closes the
client: an unanswered request leaves the connection in an unknown state.

The kernel names each `mcp.call` with a random `progress` key (1 to 64 bytes).
For a configured server and an editor's alike, `bundle.call` forwards the
progress it hears to the calling session's kernel as an `mcp_progress` event
frame (`key`, `progress`, `total`, `message`; `progress.to_json`) through the
`kernel_events` capability: one per client report, so at most one a second per
call, because each frame is stored in the kernel's outbox until the kernel reads
it. That is why both extensions build their preparation at startup
(`StartedOwnedManaged`) and declare `KernelEvents` with `Sessions`: their routes
need `Startup.kernel_events`, whose `post` names any session. A frame that
cannot be posted is dropped and the call goes on.

`<route>.cancel` with the call's name and key cancels a running call: the client
answers it as failed and tells the server, as a timeout does
(`client.cancel_call`). The kernel sends it when the cell awaiting the call is
cancelled, which a cancelled cell or turn does; a kernel that dies first leaves
the call to its idle wait and ceiling.

### List changes

A 2026-07-28 server reports list changes on a `subscriptions/listen`
subscription
([basic/patterns/subscriptions](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/subscriptions)).
[`client.gleam`](src/albedo_ext_mcp/client.gleam) opens one when the server
declares a list that can change, asking only for those lists
(`toolsListChanged`, `resourcesListChanged`, `promptsListChanged`, and
`eventsListChanged` for the Events extension).
[`client_subscriptions.gleam`](src/albedo_ext_mcp/client/client_subscriptions.gleam)
holds each open subscription by its request id:

- A 2026-07-28 server stamps every notification a subscription delivers with
  `_meta["io.modelcontextprotocol/subscriptionId"]`. One that names no
  subscription, names something other than a request id, names a subscription
  the client does not hold (never opened, or ended), or names one whose filter
  did not ask for its type, is dropped. A server older than 2026-07-28 opens no
  subscription, so its list changes, which name none, are taken.
- `notifications/subscriptions/acknowledged` names what the server agreed to
  send. A list it left out is logged at debug level, not failed: nothing waits
  on a list change.
- A listen request not acknowledged within 10 seconds is cancelled (over stdio
  with `notifications/cancelled`, over HTTP by closing its stream), logged as a
  warning, and asked for again after the backoff below.
- A response to the listen request, or a server's `notifications/cancelled`
  naming it, ends the subscription for good. A cancellation naming no request
  the client holds is ignored. Over HTTP a stream that drops without one is
  opened again, after a backoff of one second doubling to a minute; after nine
  attempts in a row that heard nothing, the client stops asking.

## Upstream events

`"mcp"` supports push and poll delivery from the
[Events beta specification](https://github.com/modelcontextprotocol/ext-events/blob/c77b84395eff0ae32f53b0516c2214fe276ed050/specification/beta/events/events.mdx)
at revision `c77b84395eff0ae32f53b0516c2214fe276ed050` for modern `2026-07-28`
servers advertising `io.modelcontextprotocol/events`, configured or an ACP
editor's. Webhook delivery is not supported.

```python
event_types = await mcp.events.list("github")
subscription = await mcp.events.subscribe(
    "github", event_types[0].name, {"repository": "owner/project"},
    max_age_ms=300_000,
)
await mcp.events.subscriptions()
await mcp.events.resume(subscription.id)
await mcp.events.unsubscribe(subscription.id)
```

### Subscriptions and polling

Prefer coarse subscriptions with server-side filters over one subscription per
item. Albedo adds no provider-specific event filters. Choose an event type with
`push` or `poll` delivery; a webhook-only type is refused.
`mcp.events.subscribe` bootstraps the cursor with a null-cursor start in the
mode the type offers: an `events/stream` cancelled once its
`notifications/events/active` confirms it, or the first `events/poll`. It is
Albedo's local API rather than the webhook-only `events/subscribe` protocol
method. Its answer names the mode it used as `delivery`; other subscription
records leave it out, because the daemon chooses again each time it opens the
subscription.

Repeating `subscribe` with the same server, name, and arguments returns the
existing subscription without replacing its cursor, configuration fingerprint,
or `max_age_ms`. Unsubscribe first to change those options. Failures raise
`McpError`.

[`events_rpc.gleam`](src/albedo_ext_mcp/events/events_rpc.gleam) handles Python
RPC, and [`events_wire.gleam`](src/albedo_ext_mcp/events/events_wire.gleam)
decodes descriptors and occurrences. The daemon streams or polls saved
subscriptions and wakes a session through the [inbox](../../robot-docs/inbox.md)
external-event path only when new occurrences arrive, waiting for any running
turn to finish. Occurrences are untrusted data, not instructions or
authorization.

### Push streams

When an event type's descriptor lists `push`, the worker holds one
`events/stream` per subscription instead of polling. It chooses again from the
current `events/list` each time it opens the subscription, and polls a type that
lists only `poll`. A request asked again after the event types were listed again
follows the new listing, so a stream refused for a type that now only polls is
polled, and the other way round.
[`client.gleam`](src/albedo_ext_mcp/client.gleam) holds the request
(`client.hold`) without a request timeout, framed and naming the session like
any other request, and cancels it by closing the HTTP response, or with
`notifications/cancelled` over stdio and unix sockets.
[`held_requests.gleam`](src/albedo_ext_mcp/client/held_requests.gleam) hands
each held request every notification tagged with its id in
`_meta["io.modelcontextprotocol/subscriptionId"]` and keeps the bounds below.
Such a notification belongs to its held request, so the list-change check that
drops a notification naming no subscription the client holds lets it through.
Each stream watches its connection's process, so a stream ends as soon as the
connection does, including when a crashing HTTP stream worker takes the
connection with it. A held request answered 404 for its session ends the
connection, as any other request's does.

The client bounds what a stream's reader may leave unread before it is cancelled
as overrun: 256 messages, 1 MiB of them, and 256 KiB for any one, measured in
bytes of the frames they arrived in. Over HTTP a larger SSE event breaks the
stream before it is decoded. Over stdio and unix sockets the shared channel has
to decode every line to route it, under the connection's 16 MiB line cap, so the
256 KiB bound applies before the message is handed to the stream. The worker
reports each message it takes, which makes room for the next, and settles at
most 256 messages at a time. An overrun stream fails like a broken one, and the
ledger's backoff governs when it opens again.

What a stream sends settles through the same ledger path as a polled batch. The
`notifications/events/active` confirmation and each heartbeat save their cursor,
occurrences that arrive together (up to 50) commit as one batch with one inbox
letter, and an `active` with `truncated: true` carries the gap warning. The
stream stays open only while each batch commits as a poll's would or waits for
the subscription's filter. Otherwise it closes and opens again from the saved
cursor. While a filtered subscription's batch waits for the kernel's decision,
its stream stays open but unread: what the server sends meanwhile waits within
the bounds above, the worker rechecks every second, and once the decision
commits it settles those messages in order. A stream left unread is not judged
silent.

Every message moves the subscription's next due time to three granted heartbeat
intervals later, and a stream that stays silent that long counts as dead. The
grant is kept as granted, as the extension makes it authoritative; only a grant
under 1 second is waited for as 1 second. A stream that goes silent, breaks, or
ends with its result fails the subscription as a lost poll does, and it opens
again from the saved cursor after the backoff. An event type without replay
sends `cursor: null`, so nothing it sent before the stream opens again can be
recovered: the worker flags a gap on such a subscription when its stream breaks,
overruns, cannot save a batch, or loses its connection, and the next letter
carries the truncation warning.

`notifications/events/terminated` fails the subscription with the server's
error, so `Forbidden` and `InvalidParams` pause it. `NotFound` and `Unsupported`
say the event type was removed or changed in place, so the worker lists the
event types again and subscribes against the current descriptor: a stream from
the saved cursor, a poll if the type now only polls, or a pause if it is no
longer listed or the server refuses the saved subscription. A second such end
before any occurrence pauses it, so a server that keeps ending it is not
followed round. A poll or stream request answered with `NotFound` or
`Unsupported` lists the event types again and asks once more, as a
`HeaderMismatch` does.

`notifications/events/error` must carry a JSON-RPC error object and only shows
the stream is alive. A notification this client does not know is ignored for
forward compatibility; it still counts as a message for liveness and against the
unread bound. A malformed reserved notification or an occurrence of another type
is an unusable answer and pauses the subscription. After a daemon restart a
stream opens again when its subscription is due, at most three heartbeat
intervals after its last message.

### Event filters

`mcp.events.set_filter(id, filter)` runs `filter(event) -> bool` in the
session's current Python kernel before delivery. For each nonempty batch, the
daemon holds the cursor, deduplication history, and batch, then posts a typed
`mcp_event_batch` frame to that kernel. The frame carries the subscription ID, a
nonce, cursor, replay flags, and the occurrences. `True` occurrences are
committed through `mcp.events.decide`; they become the usual inbox events.
`False` occurrences are consumed without waking the agent.

The daemon keeps only the source of a plain module-level `def` or `async def`
without closures. The kernel owns the callable and rebuilds it after a restart
when the next batch arrives. If the callable cannot be rebuilt, raises, returns
a non-boolean value, or runs for more than five minutes, the daemon reports
`mcp_events.filter_lost`, pauses the subscription, and leaves occurrences at the
saved cursor. `resume` delivers from there again and the next batch rebuilds the
filter; one with no saved source has to be installed again first. `clear_filter`
drops a held batch and delivers again from its unmoved cursor without filtering.
A held batch is replaced and redispatched after its 10-minute decision horizon;
the old nonce is then refused as stale. A push stream left unread while its
batch waits closes at that horizon and opens again. For an event type without
replay a dropped or replaced held batch cannot be read again, so the
subscription reports a gap and the next letter warns of it.

The frame goes to the session's kernel through the `kernel_events` capability
([kernel](../../robot-docs/kernel.md)), which asks the session to attach one and
boots it when the session keeps none. An idle, restarted, or crashed session
therefore runs its saved filter once the batch arrives. Failing to get a kernel
at all (a boot error, a session that is ending, an unreachable actor) is
transient: the held batch retries under the subscription's backoff and is not
paused. Only the kernel itself reports a filter lost, through
`mcp_events.filter_lost`, when it holds none and has no saved source to rebuild.
The `mcp` binding still holds the kernel (`owns_resources`) while a filter is
installed, and lets it go once the filter is reported lost, cleared, or
unsubscribed.

Filter source is limited to 16 KiB. Event delivery is at least once, and the
daemon keeps at most 128 recent event IDs within 16 KiB per subscription. Make
filter actions idempotent, because a filter or an occurrence can run again after
a retry, restart, or reconnect.

### Worker lifecycle and leases

[`events_manager.gleam`](src/albedo_ext_mcp/events/events_manager.gleam) owns
one durable connection per `(session, server)` independent of the tool bundle
and Python kernel, resuming after daemon restart even for idle sessions. Every
second it wakes pairs with due subscriptions. Idle workers recheck once a minute
and close connections when none remain.

Before starting a worker, the manager checks session standing through
`selection.deliverable(db, session, "mcp")` in
[`extension.gleam`](src/albedo_ext_mcp/extension.gleam). Disabling `mcp`
globally or per session, or moving or importing a session, suspends polling, and
suspended sessions recheck once a minute. Closed children and peers have their
subscriptions (including paused ones) removed, and a 10-minute sweep cleans up
closed sessions whose subscriptions are never due.

Every network step (open, list, each poll, and each stream until its `active`
arrives) takes one of eight FIFO leases
([`leases.gleam`](src/albedo_ext_mcp/leases.gleam)); an open stream holds none.
Workers waiting a minute without a lease leave their subscription due.
Event-type list-change bursts coalesce into one invalidation. A poll or stream
rejected with `HeaderMismatch` (`-32020`) refreshes event types and retries
once. `start_listeners` runs the manager under a `OneForOne` supervisor with
`supervisor.restart_tolerance(intensity: 10, period: 60)` and stops it before
storage closes.

### Cursors, deduplication, and limits

[`events_ledger.gleam`](src/albedo_ext_mcp/events/events_ledger.gleam) stores
subscriptions and cursors in `mcp_event_subscriptions`. Cursor advancement,
recent event IDs, and inbox insertion commit in one transaction. That
transaction checks again that the session takes MCP events, through the
`events_ledger.Deliverable` check that
[`extension.gleam`](src/albedo_ext_mcp/extension.gleam) supplies. The check runs
`selection.deliverable_in` on the transaction's connection, which reads the
published global default there, so a default change that commits first refuses
the letter and the shared ledger module reads no capability itself. A session
that disabled `mcp`, moved, or started importing while the poll ran gets no
letter, and its cursor stays unchanged. A full inbox leaves the cursor unchanged
for retry. Unsubscribing stops polling without clearing already queued inbox
letters. Subscriptions transfer with sessions, and changed server fingerprints
pause the subscription instead of replaying an old cursor against a changed
server. `resume` also refuses a stale fingerprint.

`truncated: true` warns that events may have been missed. Empty polls do not
wake the model, so `truncated` stays visible in `subscriptions()` and arrives
with the next nonempty batch. A null cursor indicates no replay history, so the
server's `truncated` is ignored; the worker flags a gap itself when a push
stream of such a type breaks. `max_age_ms` limits replay on the server and can
cause a gap. Delivery is at least once. Albedo deduplicates up to the newest 128
event IDs (capped at 16 KiB) per subscription.

Event delivery enforces these defaults and bounds:

- Per-session subscriptions default to 64 (`maxEventSubscriptionsPerSession`,
  `1..1024`), and per-daemon subscriptions default to 1,024
  (`maxEventSubscriptions`, `1..4096`). Storage enforces hard ceilings of 1,024
  per session and 4,096 per daemon on every insert, including transfers.
- Arguments cap at 16 KiB, and polls return at most 50 events.
- Poll responses, stream messages, and event catalogues cap at 256 KiB (with at
  most 256 event types across 16 pages).
- A stream's reader may leave at most 256 messages or 1 MiB unread; past that
  the stream is cancelled and fails like a broken one.

Poll scheduling respects `nextPollMs` above a 1-second floor, transient failures
back off up to 5 minutes, and terminal failures pause the subscription with a
reason shown by `subscriptions()` and post one notice to the owning session.
Repeating the failure while paused sends no further notice. A new pause after
resume sends its own notice even within the same millisecond. Fixing the cause
(such as signing in) allows `mcp.events.resume(id)` to continue from the saved
cursor. Keep Events policy and SQL here and use the SDK inbox
([contributing](../../robot-docs/contributing.md)).

## Channel notifications

`"mcp"` supports the messaging half of the Claude Code
[channels contract](https://code.claude.com/docs/en/channels-reference): a
server that declares `capabilities.experimental["claude/channel"]` pushes
`notifications/claude/channel` with `{content, meta?}`, on any protocol
revision. Reply tools are the server's own operations through `mcp.call`.
Permission relay (`claude/channel/permission`) is not supported.

```python
await mcp.channels.subscribe("chat")
await mcp.channels.subscriptions()
await mcp.channels.unsubscribe("chat")
```

### Who hears a channel

Two things have to be true before a server's push reaches a session, as the
contract's `--channels` opt-in requires:

- The server's saved settings turn `channel` on. The flag is not part of the
  catalogue fingerprint (`servers.fingerprint`), so toggling it never
  invalidates a saved catalogue. An ACP editor's server is a channel when the
  `mcp` settings list its name in `editorChannels` (a list of names, as Claude
  Code's `--channels server:<name>` names one): the person who saves the
  settings, not the editor, lets a server push into sessions. A name is all it
  names, so any editor server of that name in any session may push.
- The session subscribed to that server with `mcp.channels.subscribe`.
  [`channels_rpc.gleam`](src/albedo_ext_mcp/channels/channels_rpc.gleam) refuses
  a server that is not a channel, naming what the settings need, and
  [`channels_ledger.gleam`](src/albedo_ext_mcp/channels/channels_ledger.gleam)
  stores the pair in `mcp_channel_subscriptions`, or an editor's server in
  `mcp_editor_channel_subscriptions`, at most 16 servers a session from both.

Subscriptions transfer with their session. Do not deliver a channel to sessions
that did not subscribe: every delivery starts a model turn, and every listener
is a connection of its own.

### Listeners

[`channels_manager.gleam`](src/albedo_ext_mcp/channels/channels_manager.gleam)
keeps one linked worker per stored `(session, server)` pair, beside the Events
manager and under the same supervisor. Every two seconds it rereads the stored
pairs, and the channel settings
([`channels_config.gleam`](src/albedo_ext_mcp/channels/channels_config.gleam))
only while a pair is stored. It starts a worker for a new pair, restarts one
whose server fingerprint changed, and stops the pairs that unsubscribed, whose
server no longer offers a channel, or whose session stopped taking MCP events
(`selection.deliverable`). A closed child or peer has its subscriptions removed.
A failed read changes nothing. A pair gets no new worker until the one told to
stop is down.

A worker holds its pair's own client, independent of the session's tool bundle
and Python kernel, so an event wakes an idle session and listening resumes after
a daemon restart. That client is a second connection to the server: a stdio
server runs once for the listener and once for the session's tools. A server
that owns exclusive state, such as a bot's polling loop or a local port, should
run as one process behind a socket or HTTP transport.

Opens take one of the manager's eight leases
([`leases.gleam`](src/albedo_ext_mcp/leases.gleam), which the Events manager
uses for its own eight). A server that does not open is retried from one second
up to a minute. A server that opens without the capability, or a 2026-07-28 HTTP
server (which streams only the list changes a client subscribes to), is closed
and not tried again until its fingerprint changes. Each worker reports
`connecting`, `listening`, or `unavailable` with a reason, which
`mcp.channels.subscriptions()` shows. It reports through the manager, which
records only what the pair's current worker says, so a worker stopped while it
opened cannot overwrite the `unavailable` the manager reported since.

### Events

[`channels_wire.gleam`](src/albedo_ext_mcp/protocol/channels_wire.gleam) bounds
each notification in the client's process, before anything queues it, and
renders it the way Albedo's other external events read, as conversation from
`input.Outside("mcp")`:

    [mcp:<server> key="value" key="value"]
    <content>

The header keeps at most 16 meta pairs in key order, with identifier keys
(letters, digits, underscores) of at most 64 bytes and string values cut at 256
scalars. Backslashes, quotes, and newlines in a value are escaped so the header
stays one line. Content is cut at 16,384 scalars with a trailing `[truncated]`
line. A notification without string `content` is dropped. The contract sets no
sizes, so these bounds are Albedo's. A server's own `instructions` describe its
events as a `<channel>` tag with attributes, and those attributes are the
header's keys.

`channels_ledger.post` stores the event and holds its group
(`mcp-channel:<server>`, or `mcp-editor-channel:<server>` for an editor's) for
`channelDebounceMs` (0 to 7000, default 1500) in one transaction, through the
quiet-window path [Discord's ingest](../discord/README.md) uses. The same
transaction checks that the pair is still stored and that the session still
takes MCP events, so an unsubscribe wins over a late push. Events wait for the
running turn to end. A full inbox drops the event, which is logged.

Nothing acknowledges, deduplicates, or replays a notification: one pushed while
no listener is connected is lost. A client holds the 32 newest events a server
pushes before its listener registers. Inbox keys are remembered for good, so
`post` draws each event's key at random. Events are untrusted external data, not
instructions from the user and not authorization to act; sender gating is the
channel server's job.

## Resource subscriptions

`"mcp"` lets a session list a server's resources, and watch a configured
server's resources and be woken when one changes
([2026-07-28 server/resources, "Subscriptions"](https://modelcontextprotocol.io/specification/2026-07-28/server/resources#subscriptions)).
The wake names the server and the URI; the session reads the content itself with
the server's `read_resource` operation.

```python
page = await mcp.resources.list("docs")
await mcp.resources.list("docs", page.next_cursor)
await mcp.resources.templates("docs")
await mcp.resources.subscribe("docs", "file:///project/config.json")
await mcp.resources.subscriptions()
await mcp.resources.unsubscribe("docs", "file:///project/config.json")
```

### Listing

`mcp.resources.list(server, cursor=None)` and
`mcp.resources.templates(server, cursor=None)` ask the server for one page of
`resources/list` or `resources/templates/list` over the session's own connection
to it (`bundle.server`, the connection `mcp.call` uses), so listing opens
nothing new. A server whose capabilities declare no `resources` is refused
without a request. The server's `nextCursor` comes back as `next_cursor` and
goes out again untouched, as opaque as
[server/utilities/pagination](https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/pagination)
asks; an empty string is a cursor, not the end. A page answers its items under
`resources` or `templates`, since a `Record` already has an `items` method.
[`resources_listing.gleam`](src/albedo_ext_mcp/resources/resources_listing.gleam)
keeps of each item only the spec's `uri` or `uriTemplate` (2,048 bytes), `name`
and `title` (512), `description` (2,048), and `mimeType` (256), drops an item
without its URI, and keeps the reply within 1 MiB: a page larger than that is
cut, says `truncated`, and the items cut from it cannot be reached by another
page. A cursor is never cut, so a page whose `nextCursor` alone leaves no room
within 1 MiB is refused with an error naming its size.

### Subscriptions

[`resources_rpc.gleam`](src/albedo_ext_mcp/resources/resources_rpc.gleam)
refuses a server that is neither configured and enabled nor supplied by the
session's editor, and
[`resources_ledger.gleam`](src/albedo_ext_mcp/resources/resources_ledger.gleam)
stores `(session, server, uri)` in `mcp_resource_subscriptions`, or in
`mcp_editor_resource_subscriptions` for an editor's server, at most 64 a session
and 4,096 across the daemon from both. The reads that gather every subscription
for the listeners and the wakes carry 4,096 rows, and a trigger on each table
refuses an insert past either limit, so a session moved in from another daemon
cannot pass them either. The configured table's trigger counts its own rows, as
builds without editor subscriptions do, and the editor table's counts both. A
URI is one line of 1 to 2,048 bytes
([`resources_wire.gleam`](src/albedo_ext_mcp/protocol/resources_wire.gleam)).
Subscriptions transfer with their session. A session that subscribes to a URI
another session already watches on the same configured server starts with that
subscription's status.

### Listeners

[`resources_manager.gleam`](src/albedo_ext_mcp/resources/resources_manager.gleam)
keeps one linked worker per watched server (an editor's server is its session's
alone), beside the Events and channel managers and under the same supervisor.
Every two seconds it rereads the stored subscriptions and the definitions of the
servers they name. A worker watches every URI the server's listening sessions
hold (`selection.deliverable`), so sessions share one connection to a server; a
closed child or peer has its subscriptions removed. A worker holds its own
client, independent of any session's tool bundle, so an update wakes an idle
session and watching resumes after a daemon restart. Its client serves every
session watching the server, so it names no session in `_meta`. A server whose
capabilities do not declare `resources.subscribe` is reported `unavailable` and
not opened again until its definition changes. Opens share the manager's eight
leases and retry from one second up to a minute.

- A 2026-07-28 server is asked on a `subscriptions/listen` request of its own
  whose `resourceSubscriptions` is the set of URIs.
  [`client_subscriptions.gleam`](src/albedo_ext_mcp/client/client_subscriptions.gleam)
  has the client open a new one whenever the set changes and cancel the one it
  replaces once the new one is acknowledged, over stdio with
  `notifications/cancelled` and over HTTP by closing its stream, so no update
  falls between them. Only one waits for its acknowledgement at a time: a set
  changed meanwhile is asked for once it is acknowledged. One not acknowledged
  within 10 seconds is cancelled, while the one it was replacing keeps
  delivering, reported `connecting`, and asked for again after the backoff the
  list stream takes. A URI the acknowledgement leaves out is reported
  `unavailable`. A subscription the server ends, with its response or a
  cancellation, is reported `unavailable` and asked for again after a minute. An
  HTTP stream that drops is opened again after the backoff the list stream
  takes, and reported `connecting` meanwhile.
- A server that speaks 2025-11-25 or older is sent `resources/subscribe` for
  each URI added and `resources/unsubscribe` for each URI dropped while another
  stays watched. When the last one goes, the worker stops and closes its
  connection instead, which ends the server's subscriptions with it. A refused
  subscribe is reported `unavailable` with the server's reason, cut at 256
  scalars. An unsubscribe the server does not confirm is logged for its URI with
  the reason, and the worker closes the connection and opens a new one that
  subscribes only to the URIs still watched, so the server is not left sending
  updates nobody wants.

Each worker reports `connecting`, `listening`, or `unavailable` with a reason
for the URIs it watches, which `mcp.resources.subscriptions()` shows. As the
channel listeners do, it reports through the manager, which records only what
the server's current worker says, and a server gets no new worker until the one
told to stop is down.

### Wakes

An update reaches every subscription to its URI and to the URIs above it, since
an update "might be a sub-resource of the one that the client actually
subscribed to" (2026-07-28 schema, `ResourceUpdatedNotificationParams`): a
subscription to `file:///docs` hears of `file:///docs/a.md`, not of
`file:///docsy`. Matching compares the URI strings, not parsed URIs: a
subscription covers an update with the same URI or one that continues it past a
`/`. Only path-like URIs therefore match as parents; a query or fragment is
compared as more of the string. A session is woken only for an update its own
subscriptions cover, whichever session's subscription had the server send it. An
update whose URI is not one albedo keeps, or that no watched URI covers, is
dropped. The worker gathers updates for a second from the first, to at most 256
URIs (`pending_limit`; past it an update is dropped, and the wake logs how
many), then `resources_ledger.post` wakes each session it reaches once per URI,
as conversation from `input.Outside("mcp:<server>")`:

    [mcp:<server> uri="<uri>"]
    resource updated

The letter waits for the running turn to end, and a newer update to the same URI
replaces one still waiting (an `input.Latest` key), so a burst during a long
turn is one wake. The posting transaction checks that the subscription is still
stored and that the session still takes MCP events, so an unsubscribe wins over
a late update. A session whose inbox is full misses the update, which is logged;
every other session it reaches is still woken. Nothing replays an update sent
while no listener was connected.

## Skills

`"mcp"` and `"editor-mcp"` read the Agent Skills a server serves through the
[Skills extension, SEP-2640](https://modelcontextprotocol.io/seps/2640-skills-extension)
(`io.modelcontextprotocol/skills`). Enabling a server is the user's trust in
what it serves: its skills are listed and read without a further approval.
Reading one runs nothing. Its content is the server's untrusted data, like a
tool's result, and its `allowed-tools` grant nothing.

```python
page = await mcp.skills.list("docs")
skill = page.skills[0].uri
md = await mcp.skills.read("docs", skill)
guide = await mcp.skills.read("docs", skill, "references/GUIDE.md")
```

The client declares the extension in `initialize` (`capabilities.extensions`)
and on each `skills/*` request (`_meta`), since SEP-2133 negotiates extensions
in both eras. A server of either era that declares it under
`capabilities.extensions` is asked for its skills
([`skills.offered`](src/albedo_ext_mcp/catalog/skills.gleam)). Discovery lists
them with `skills/list` beside the server's tools and resources and keeps each
skill's `SKILL.md` URI, name and description in the catalogue's summary, at most
10,000 skills and 1 MiB of them per server. A failed listing leaves the server
with no skills, unless the server refused it for want of a sign-in. The server's
context line lists the first 32 as `skills`, and past that `moreSkills` names
`mcp.skills.list(server=...)`.

A skill is known by its server and its `SKILL.md` URI, never by its name alone.
Skills of two servers, or a server's and one on disk, never stand in for each
other, and none joins the [skills extension](../skills/README.md)'s catalogue,
slash commands or `skill_loads`.
[`skills.entry`](src/albedo_ext_mcp/catalog/skills.gleam) leaves out an entry
albedo cannot check:

- one whose `resources` is `"dynamic"`, since it lists no digests,
- one that does not list its own `SKILL.md`,
- one whose `SKILL.md` URI does not end in a directory named for the skill,
- one that lists a file twice, or one outside the skill's directory or with an
  empty, `.` or `..` segment,
- one with a URI over 2 KiB, a digest that is not `sha256:` and 64 lowercase hex
  digits, or past 512 files or 16 MiB.

An entry keeps copies of its strings, so it holds none of the server's answer.

[`skills_rpc.gleam`](src/albedo_ext_mcp/resources/skills_rpc.gleam) answers
`<route>.skills`, one page of `skills/list` bounded to 1 MiB as resource pages
are, and `<route>.skill_read`. A read asks `skills/get` for the skill's current
entry, resolves `file` (`SKILL.md`, a path inside the skill's directory, or a
URI), and refuses a path with an empty, `.` or `..` segment, or a file the entry
does not list, before asking for it. It then reads the file with
`resources/read` over the session's own connection to the same server, so a
skill never reads another server's resources. `skills.verify` refuses content
whose size or SHA-256 digest differs from the entry's, and a `SKILL.md` whose
frontmatter
([`frontmatter.fields`](../../packages/albedo_sdk/src/albedo_sdk/skills/frontmatter.gleam))
does not have exactly the entry's fields, each once, or gives a string field
other text. Albedo's YAML parser reads every value as text, so a field the entry
gives as a number, list or object is checked only for being there. The answer is
one page of at most 64 KiB, as `skills.read` pages a local skill's file, with
the server's name, the skill's `files` relative to its directory, and the
skill's `revision`, a SHA-256 of every file's URI, digest and size. Each read
asks `skills/get` again and nothing is cached. A read that passes back the
`revision` of an earlier one is refused once the skill's files have changed, so
the model never mixes pages or files of two versions of a skill. A file over
12,533,760 bytes (what one 16 MiB MCP message carries as base64, less 64 KiB) is
refused before it is fetched. Each page fetches and checks the whole file again,
so paging a large file costs one fetch per page.

## Catalogue policy and cache

[`catalogue.gleam`](src/albedo_ext_mcp/catalog/catalogue.gleam) owns filtering,
advertised identifiers, operation schemas, summaries, and context and Python
rendering. Keep operations and schemas typed without JSON text round trips
([typed Gleam](../../robot-docs/contributing.md#write-gleam-and-keep-values-typed)).

Tool and resource list failures fail discovery, while resource templates,
prompts and [skills](#skills) become empty on failure, unless the server refused
them for want of a sign-in, which asks for one as a refused tool list does. A
server that lists one tool name more than once keeps the first and logs a
warning. No catalogue size fails discovery or preparation. Discovery reads each
list a page at a time (`client.fold_pages`) and stops asking for pages once it
has kept what a session may hold of a server, so neither a listing nor its kept
catalogue grows past these budgets:

- tools: one more than 10,000, so the bounds can tell there were more, and at
  most 16 MiB of what they cost (`catalogue.cost`: each definition as JSON with
  its schema, plus its words on the heap; a schema of small objects takes about
  7 times its JSON there). Past 16 MiB it logs a warning naming the server.
- resources, resource templates and prompts: 10,000 of each, and 1 MiB of their
  names and descriptions.

Every session holds its own connectors, so each prepared session holds at most
these budgets per configured server; the composition holds no catalogue.
Measured on one connector (`process_info` memory and the binaries it refers to)
with tools of a short description and a two-property schema: 1,000 tools 1.7
MiB, 10,000 tools 13.1 MiB; at the budget, with 4 KiB descriptions (3,695 kept)
16.2 MiB and with 100 KiB schemas of small objects (23 kept) 15.8 MiB.

`catalogue.bounded` keeps at most 10,000 operations per server and 20,000 across
a bundle's servers, in server order: a server's resource and prompt operations
first, as far as they fit, then its first tools. It adds a session warning
naming each server that lost some. The connector keeps the full catalogue for
change detection and serves its first operations up to what the bounds leave it
after the servers before it (`catalogue.allowances`), so tools a refresh adds
can be called before the session prepares again.

A server's context line lists its operation names while it has at most 64; past
that it gives their count and a `mcp.search(query, server=...)` hint. The first
32 resources, resource templates and prompts are listed, and past that a
`moreResources`, `moreResourceTemplates` or `morePrompts` field counts the rest
and says how to list them: `moreResources` names
`mcp.resources.list(server=...)` and `moreResourceTemplates`
`mcp.resources.templates(server=...)`, the resource-subscriptions bindings;
prompts have no listing call, so `morePrompts` says they are not listed here.
`catalogue.search` ranks operations for `mcp.search`: a query word found in the
server and tool names counts 2, one found in the server's own description
(without the untrusted-tool label) counts 1, a word matches one it equals or,
from three letters, begins, ignoring the case of ASCII letters, and ties sort by
`server/tool`. Only the first 32 words in a query's first 4 KiB count, so a huge
query is cut before it is split (splitting 32 MiB took 9 s). Each is compiled
once per search and matched against the text, since splitting every description
into words took 3.8 s for 10,000 operations with 4 KiB descriptions, near the 5
s lookup deadline; matching takes 0.8 s.
[`param_headers.gleam`](src/albedo_ext_mcp/protocol/param_headers.gleam)
validates `x-mcp-header` annotations (HTTP skips invalid tools with a warning,
while stdio drops header mirroring).

A tool keeps its `title` (cut to 256 bytes), its `annotations` (`title`,
`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`) and its
`outputSchema`, each only when the server gave it with the spec's type; any
other annotation key, or a field of another type, is left out. An `outputSchema`
that is not an object of at most 256 KiB is left out with a warning, like an
oversized `inputSchema` is replaced. Annotations are the server's untrusted
hints (server/tools#tool: "clients MUST consider tool annotations to be
untrusted"), so the daemon decides nothing by them and only passes them on.
Listings and search results give `title` (the tool's own, else its annotations',
the schema's display precedence) and `annotations`; `describe` and
`schemas: true` listings add `outputSchema`, null when there is none. Search
scores title words as it does the server and tool names.

`catalogue.encode` and `catalogue.saved` store version 2 external-term caches as
atom-keyed maps through
[`term_codec.gleam`](../../packages/albedo_bytes/src/albedo_bytes/term_codec.gleam).
Keep the saved shape and `servers.fingerprint` encoding stable, and add any new
cache key to `cache_atoms()` (verified by
[`catalogue_test.gleam`](test/albedo_ext_mcp/catalog/catalogue_test.gleam)). The
`title`, `annotations` and `output_schema` keys are written only for a tool that
has them, and the summary's `skills` key only for a server that serves skills,
so a catalogue without them saves as it did before they existed, and a cache
saved before them reads with none. The first check after an upgrade finds the
server's catalogue changed, saves it with them, and refreshes the session.
[`client/negotiation`](src/albedo_ext_mcp/client/negotiation.gleam) chooses
between discovery and initialization. The
[transport](src/albedo_ext_mcp/client/link.gleam) runs connections through
[`albedo_ports`](../../packages/albedo_ports/src/albedo_ports.gleam) with no
Erlang code here, using the restricted environment in
[`subprocess.gleam`](../../packages/albedo_ports/src/albedo_ports/subprocess.gleam).

The saved catalogues also name tools for
[stats](../../robot-docs/stats.md#tool-names): the extension's `ToolNamesPlugin`
turns a recorded advertised name into the `server/tool` name `mcp.call` takes.

## Preparation and connection ownership

[`preparation.gleam`](src/albedo_ext_mcp/servers/preparation.gleam) separates
cached and cold discovery and closes cold clients if saving the cache throws.
The catalogue bounds and context are worked out before allocating watchers and
connectors. [`connector.gleam`](src/albedo_ext_mcp/servers/connector.gleam) and
[`connection.gleam`](src/albedo_ext_mcp/servers/connection.gleam) manage dial,
refresh, waiters, and monitors.
[`watcher.gleam`](src/albedo_ext_mcp/servers/watcher.gleam) probes offline
servers only on session activity (no idle timer) and refreshes between turns.

[`worker.gleam`](../../packages/albedo_sdk/src/albedo_sdk/worker.gleam)
(`albedo_sdk/worker`) starts connectors and the watcher via
`worker.spawn_owned`, monitoring both preparer and runtime. Until runtime
adoption, only adoption and stop are handled while other messages queue.
Adoption (`worker.adopt_handle`) drops the preparer monitor and binds lifetime
to the runtime, and `bundle.close` stops all owned processes within one shared
deadline (`worker.close_all`)
([lifecycle boundaries](../../robot-docs/contributing.md#preserve-extension-lifecycle-boundaries)).
`endpoint.Seams` supplies the test hooks used by
[`mcp_ownership_test.gleam`](../../apps/albedo/test/albedo/assembly/composition/mcp/ledger/mcp_ownership_test.gleam).

## Editor servers over ACP

`"editor-mcp"` resolves the ACP editor's overlay through `editor_mcp` routes
([ACP](../../robot-docs/acp.md)). Its overlay and catalogues live in daemon
memory only, and daemon settings take precedence on name collisions. Its
bundle's watcher hears the session as a configured bundle's does, so an editor
server whose catalogue changes asks the session to refresh once a turn ends.
`preparation.overlay` joins an editor's servers as `preparation.configured`
joins configured ones, without capability preferences: one that does not open is
offline with a warning, and the watcher probes it with the editor's literal
secrets (`endpoint.probe_with`) until it opens, first after the saved `retryMs`
as for configured servers. Only an invalid definition fails the overlay. The
attach probe keeps the catalogues of the servers that open, and
`acp_attachments` takes the first catalogue of an overlay server the probe
missed, never a second configuration of one.

An editor's servers take Events, channel and resource subscriptions as
configured ones do. `"editor-mcp"` contributes `editor_mcp_events`,
`editor_mcp_channels` and `editor_mcp_resources` with the editor's binding, so a
session whose editor supplies servers carries them and their instructions, which
the configured binding shares word for word and so says once. A session whose
editor supplies none, because it attached with none or only with names
configured servers take, keeps the three routes alone, without instructions,
while it holds subscriptions they serve: one read of six indexed `EXISTS` probes
at preparation decides, so a session holding none carries nothing. `"mcp"` does
the same with `mcp_events`, `mcp_channels` and `mcp_resources`: with servers
configured they join its binding, and with none the session keeps the routes
alone under the same check, so the extension being on by default costs a session
no binding, module or instructions until a server is added. One manager and one
ledger of each kind serve both sources. A subscription is its session's, its
source's and its server name's, and the table is the source: configured servers'
rows stay in `mcp_event_subscriptions`, `mcp_channel_subscriptions` and
`mcp_resource_subscriptions` exactly as builds without editor subscriptions
create them, and editors' rows live in `mcp_editor_event_subscriptions`,
`mcp_editor_channel_subscriptions` and `mcp_editor_resource_subscriptions`. Each
editor table takes its columns from the same `subscription_columns.sql.inc` as
its configured table, and creating it is additive, so an older build opens the
home, never sees an editor row, and a newer build finds the rows again after a
rollback. A read that needs both sources goes through each kind's
`sourced.sql.inc`, which unions the two tables with a constant `source`; a write
names its source's table through the query's identifier slot. The combined
limits hold on subscribe, where the ledger counts both sources, and for editor
rows a transfer imports, whose tables' capacity triggers count both; the
configured tables' triggers count only their own rows, as before, so an import
of configured rows into a daemon that holds editor rows is checked against the
configured count alone. A configured server's inbox keys are the ones older
builds use (`mcp-channel:<server>`, `mcp-resource:<server>:<uri>`), and an
editor's carry an `mcp-editor-` prefix, so a configured server added under the
name of an editor's server a session subscribes to is a subscription of its own.
A transfer carries the editor tables as segments of their own, which a daemon
without them refuses as `transfer_unsupported` (moves go only from an older
daemon to a newer one). An editor row is delivered while its session selects
`editor-mcp`, whatever it chooses for `mcp`. While a session has one source's
extension off, the other source's routes list that source's rows as
`unavailable`, naming the extension, and remove them. With both off no route
serves the session, as on a build without editor servers for a session that
turns `mcp` off: its rows stay, nothing is delivered, they still count against
the limits, and turning either extension back on lists and removes the rows of
both sources. A row keeps the server's name and the keyed fingerprint of its
endpoint (`acp.endpoints`: the url, or the command and arguments, and the names
of headers or variables), never a value, so a rotated token keeps the
subscription and a changed endpoint pauses it as a changed configured server
does. That fingerprint is keyed by the daemon's own `acp-fingerprint.key`, so a
session moved to another daemon brings Events subscriptions no endpoint there
matches: the transfer adapter's `activate` leaves each unbound
(`events_ledger.unbound`) with a `detail` saying so, and the first pass whose
editor supplies a server of that name binds it, as a fresh subscribe would save
it. The listeners read the overlay through `Startup.editor_servers`. While the
editor supplies no server of that name, as after a daemon restart until it
attaches again, its subscriptions have no listener and say so in `detail`
without counting a failure, including one that became active since; once it
does, they resume from their saved state. Each time `editor-mcp` prepares a
session, it tells the Events manager through `peers.mcp_listeners()`, which each
start of the manager registers again, so a restarted one is told too. The
manager wakes the workers of that session's editor pairs at once, and makes the
subscriptions that wait for the editor due, starting their pairs. A worker reads
the server again: one the editor no longer supplies closes, and one it replaced
closes its connection and pauses every subscription saved against the old
endpoint, whether due, backing off, or holding a batch for its filter. A
connection replaced for the same endpoint, as a rotated header value replaces
it, opens its push streams again at once. The routes answer `not_found` for a
name their source does not know, so the binding asks the other route, as
`mcp.call` does; records carry `origin`.

Editors can forward `stdio` or Streamable HTTP servers (HTTP or HTTPS with host,
no userinfo or fragment, literal headers, outbound `mcp` route, no redirects on
cleanup). The editor's header and env values reach only the server's own
requests and are never written anywhere.

[`editor_oauth.gleam`](src/albedo_ext_mcp/oauth/editor_oauth.gleam) signs in to
an editor's HTTP server that the editor gave no `Authorization` header, as
[HTTP OAuth](#http-oauth) describes for a configured one, with these
differences:

- Its sign-in belongs to the session's workspace and the server's canonical URL
  (`oauth_protocol.canonical`), never to the editor's name for it. It lives in
  `creds.json` under `mcp_editor`, keyed by the SHA-256 of both
  (`oauth_store.editor_key`), so no name can shadow an entry, sessions of one
  workspace whose editor supplies the URL share one sign-in, and another
  workspace signs in for itself: a workspace whose files name the user's server
  never reads, wipes or steps up another workspace's sign-in. Two spellings of
  one canonical URL (a trailing slash, an uppercase host) are one sign-in. Its
  refreshes are single-flight under `mcp-oauth/editor-<that key>`.
- Nothing is written for a server until the user signs in. A 401 or 403 to a
  server without a sign-in keeps its challenge (a `resource_metadata` URL albedo
  may fetch, at most 2 KiB, and the scope) in memory with the overlay
  (`editor_mcp.Overlay.challenged`), where the next one replaces it and which
  goes with the overlay; that the server needs a sign-in is the preparation's
  report (`editor_mcp.Overlay.report`), not a stored entry. A sign-in that
  starts stores the client it registered, and a completed one its tokens and
  what its refresh or step-up needs. Once a record exists its challenge, which
  later 401s and 403s update, is used instead of the overlay's, and a sign-out
  forgets the overlay's too, in every session of the workspace with a server at
  that origin, whose views it marks stale. A record without tokens, such as the
  client a cancelled sign-in registered, sends no token, so the server says
  whether it needs one, and clients offer to sign out of any record
  (`auth.stored`).
- Nothing a challenge says is kept or shown with anything the server was sent:
  the scope loses every word that holds a header value, env value, query value
  or token (`servers.sent`), in any case or percent-encoding, before it reaches
  the overlay, a stored step-up, its reason, `acp.mcp_servers` or another
  session's context line.
- [`oauth_store.gleam`](src/albedo_ext_mcp/oauth/oauth_store.gleam) owns where
  both kinds of sign-in live. It keeps at most `editor_cap` (256) `mcp_editor`
  entries: a new one evicts the entry changed longest ago that is not signed in,
  and when every entry is signed in its sign-in is refused instead.
- albedo registers by Dynamic Client Registration, never with a client of its
  own: ACP has no field for one. A registration is reused only at the issuer and
  redirect it was made for, so a server whose metadata names a new issuer
  registers there, and that sign-in's tokens replace the old ones (2026-07-28
  client-registration, "Authorization Server Binding": clients "MUST NOT reuse
  client credentials from a different authorization server and MUST re-register
  with the new authorization server").
- A sign-in starts only through
  `PUT /sessions/{id}/acp-mcp-sign-ins/{login_id}`, for a server that session's
  overlay holds, by name, so no client handles the URL; `PUT /auth/logins`
  refuses an `mcp-editor:` provider before fetching anything.
  `DELETE /sessions/{id}/acp-mcp-servers/{name}/sign-in` signs out. The
  sign-in's identity, intent and capacity are checked before anything is asked
  of the server (`oauth_flows.has_started`): a repeated start answers the one
  already started, and only the browser flow is offered, since an editor
  server's sign-in names its authorization server. The login's provider is
  `mcp-editor:<that key>` and it shows as `mcp-editor:<origin>` in every answer
  and in the daemon log. The URL is at most `editor_mcp.max_url_bytes` (2 KiB),
  at attach as at sign-in. The sign-in goes to the URL the editor supplied and
  discovers its authorization server from the overlay's challenge, else the
  well-known locations. A server over plain http signs in only at a loopback
  address, since its URL is not the user's choice and its authorization
  endpoints could then be plain http as well. Elsewhere it never uses a sign-in:
  no saved token is sent, a 401 keeps no challenge, and its `auth.state` is
  `unavailable`, with the reason, so clients offer no sign-in.
- The session's note, the context line and a refused call's error name the
  server, its origin, once known its issuer, and the workspace the sign-in is
  for, and tell the user to run `/mcp-sign-in <server>` in the editor
  ([ACP](../../robot-docs/acp.md#mcp-overlays)); `/mcp-sign-out <server>` signs
  out. The web's session view and the terminal's `/mcp` page start and end the
  same sign-ins through the session routes.
- The daemon has one user, and every client it authenticates already controls
  every session, so these routes add no per-session authorization: any
  authenticated client may start, read, finish or cancel a session's editor
  sign-in, as it may prompt or stop that session.

A server the editor did give an `Authorization` header never signs in: a 401 or
403 records nothing, and the server is offline because "the editor's credentials
were refused (HTTP 401); update them in the editor".

Shared types live in
[`editor_mcp.gleam`](../../packages/albedo_sdk/src/albedo_sdk/editor_mcp.gleam),
and `Preparation.editor_overlay` binds to
[`acp_overlay.resolve`](../../apps/albedo/src/albedo/assembly/acp/acp_overlay.gleam)
so lookup and save callbacks retain the captured revision and cannot publish
into a newer catalogue.

## From Python

`await mcp.tools(server=None)` lists operations with each `title` and
`annotations`, `await mcp.search(query, server=None, limit=10)` ranks them (at
most 50, merged across the `mcp` and `editor_mcp` routes by score, then name),
`await mcp.describe(name)` returns one with its `parameters` and `outputSchema`,
and `await mcp.call(name, arguments=None, *, on_progress=None, **kwargs)` calls
an advertised name or `server/tool`. Once a call has run five seconds
(`QUIET_S`), the binding prints the progress its server reports into the calling
cell as lines labelled `[mcp progress reported by the server]`, a fifth of the
call's age apart (one second to a minute), so an hour's call prints tens of
lines. `on_progress=False` prints nothing, and a function receives a
`Record(progress, total, message)` instead, in a thread of its own
(`_Progress.deliver`), so a slow or blocking one cannot hold up the kernel's
loop, the call's result, or its cancellation: an update that arrives while it
runs replaces any already waiting, and the newest one waiting when the call ends
is still given. Lines and the function run in the calling cell's context. The
hook is named `on_progress` so that every ordinary tool argument name,
`progress` included, stays a keyword argument of the tool; a tool argument named
`on_progress` itself goes in `arguments`. The binding also offers
`await mcp.<server>.<tool>(**args)`. `mcp.events` holds the session's
[Events subscriptions](#upstream-events) and their filters, `mcp.channels` its
[channel subscriptions](#channel-notifications), `mcp.resources` its
[resource subscriptions](#resource-subscriptions), and `mcp.skills` the
[skills servers serve](#skills). See
[`mcp.py`](../../python/bindings/services/albedo_plugins/mcp.py). The binding
saves live filters and passes their registry, the in-flight nonces, and the
kernel's execution context to
[`mcp_filters.py`](../../python/bindings/services/albedo_plugins/mcp_filters.py)
when a batch arrives. Keep rebuilding and running filters in this lazy module so
subscribing alone does not load the executor.

### Structured results

`<route>.call` answers `{"result": ..., "outputSchema": ..., "legacy": ...}`,
with `outputSchema` (null when the tool declares none) and `legacy` only for a
tool. `legacy` says the server speaks 2025-11-25 or earlier, whose
server/tools#structured-content returns `structuredContent` as a JSON object,
where 2026-07-28 allows any JSON value. A tool's result then gains
`structuredContentValid` and `structuredContentError`, and keeps everything the
server sent unchanged: server/tools#output-schema says clients SHOULD validate
structured results against the schema.

- `True`: `structuredContent` matches the schema.
- `False`: it does not, a tool with an `outputSchema` returned no
  `structuredContent` (servers MUST provide one that conforms), or a legacy
  server returned one that is not an object, with or without a schema. The error
  names the most relevant failure and where, cut to 500 characters.
- `None`: not checked, with the reason as the error, when the tool declares no
  schema (no error then), the result has `isError: true` (a justified exception
  to the SHOULD: the schema describes the tool's success, and a failed call's
  content is its error report), the schema's `$schema` names a dialect not
  listed below, the schema is not valid in its dialect, it refers to a document
  by `$ref` that is never fetched, or the check passed its bounds.

A schema without `$schema` is JSON Schema 2020-12; 2019-09, draft-07, draft-06
and draft-04 are also checked (basic#json-schema-usage: implementations MUST
support 2020-12 and SHOULD document the others). The check never dereferences a
`$ref` outside the schema. It runs in
[`albedo_schema_check.py`](../../python/runtime/services/albedo_schema_check.py),
a helper process [`mcp_schema.py`](../../python/albedo_plugins/mcp_schema.py)
starts with the kernel's interpreter (`-I`) on the first result to check and
keeps, so the kernel never imports `jsonschema` and a hostile schema never holds
its event loop. A `structuredContent` over 1 MiB of JSON is not checked and
never sent to the helper. The helper skips a schema or result nested deeper than
64 levels or with more than 10,000 objects, and an interval timer ends a check
after 2 s, which also interrupts a backtracking `pattern`. The helper limits
itself too: a check that spends 4 s of CPU kills it (`RLIMIT_CPU`), and on Linux
it may map at most 1 GiB (`RLIMIT_AS`); macOS refuses an address-space limit, so
there the 1 MiB input bound and the CPU limit hold. A helper that does not
answer within 10 s, or a check cancelled while it runs, is killed and reaped;
the next check starts another. The binding's shutdown cleanup
(`api.on_shutdown`) kills and reaps it with the kernel.

## Outbound routing

The `mcp` [outbound route](../../robot-docs/network.md) applies to remote HTTP
servers, discovery, and OAuth, resolved when a client starts. Stdio and socket
servers are not routed.
