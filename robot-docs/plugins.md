# Plugins

Plugins are contributions declared by an [extension](extensions.md), not
independently installed packages.
[`Plugin`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam) defines the
host contracts. See the
[SDK helper contracts](extensions.md#sdk-imports-and-native-bindings) for HTTP,
subprocesses, cache expiry, and background jobs. The
[extension API reference](../docs/extension-api.md) provides function-level
documentation. [Write an extension](../docs/extensions.md) walks through a
complete extension that uses the common contributions.

## Session contributions

`ContextPlugin` loads workspace context. `ToolPlugin` declares instructions,
tools, Python modules, and routes without allocating resources or doing I/O in
the declaration. `CommandPlugin` contributes session commands, and `HookPlugin`
contributes a static [hook](hooks.md). Because `HookPlugin` receives the same
`hook.Context` as a managed contribution's hook, a hook that needs no prepared
state does not need a `ManagedPlugin`. See
[extension.gleam](../packages/albedo_sdk/src/albedo_sdk/extension.gleam).

`ToolPlugin` and `StartedTool` both take an `extension.ToolContribution`. Start
with `extension.empty_tool_contribution` and set the fields the extension
supplies. Use `StartedTool` when a route needs a startup handle.

`ManagedPlugin` and `OwnedManagedPlugin` both prepare a session contribution
from an `extension.Preparation`, which supplies:

- the preparation owner
- the extension's [storage handle](extensions.md#extension-storage) in `storage`
- the daemon's `letters`, session ID, and workspace
- an `editor_overlay` callback that resolves the session's ACP editor overlay
  without allocating a client
- an `intake_port` callback that reads the webhook intake's current port
- a `preferences` callback that loads the session's
  [capability preferences](extensions.md#sdk-imports-and-native-bindings), read
  by the host from `capabilities.json` and the session's saved choices
- a `project_files` callback that returns the directory for reading the
  workspace's project files (for a remote workspace, a mirror refreshed when
  stale)
- an `instructions` callback that loads the instruction files the session
  selects

`storage` is bound to the prepared session, so it reads the session's own
history without a capability
([extension capabilities](extensions.md#extension-capabilities)). `letters`,
`editor_overlay`, and `intake_port` are capabilities, and the host denies any of
them that the preparing extension does not declare in `uses`. `preferences`,
`project_files`, and `instructions` are the session's own data, so every
preparing extension receives them.

`OwnedManagedPlugin` is for resources that must survive handoff and be adopted
by the owner, while `ManagedPlugin` adopts nothing through the owner. The
`agents` extension uses `ManagedPlugin` to prepare family context and a hook
that reads `letters`. The browser extension returns its registry-backed route as
a `StartedTool` from daemon startup.

[`composition.gleam`](../apps/albedo/src/albedo/assembly/composition/composition.gleam)
collects these contributions in registry order. Managed contributions can
observe session events, provide a hook that needs what preparation supplies, and
define adoption and close callbacks. Observers run inside the session actor and
must only send and return. Once a turn's inputs commit, the observer reports
`TurnStarted` with its isolated letter ID if it has one, and it reports
`TurnEnded` however the turn ends. In between, `Responding` reports each request
of the turn whose model began to answer, at its first thinking, text, or tool
call arguments, or with a whole answer. Preparation, compaction, retry waits,
and a request restarted or failed before it answered report none.
`CallWriting(name, code)` reports a tool call being written whenever the session
shows a generating progress snapshot, at most about ten times a second: `name`
is the tool and `code` is the last 512 scalars of a Python call's decoded code,
empty when there is none. Every observer hears it.

Resource close callbacks must be idempotent. `OwnedManagedPlugin` returns
`Result(Option(Owned), String)`. `extension.owned(contribution, adopt, close)`
constructs the opaque value with both callbacks, and `None` retains no resource
or contribution. The opaque result prevents accidentally returning an ordinary
contribution with default callbacks. Resource monitoring remains the allocator's
responsibility.

## Record an external answer

`ExternalAnswerPlugin` records the final assistant text for a successful turn
that read one outside `Event` with `Alone` delivery. The callback receives the
session ID, the inbox row ID, and the final text. Use the row ID to look up the
original delivery in your extension's tables.

The
[session's turn completion](../apps/albedo/src/albedo/session/actor/coordinator.gleam)
calls each active recorder inside the
[completion transaction](../apps/albedo/src/albedo/records/history/conversation.gleam).
Write only your extension's tables on the supplied connection. Leave network
delivery to a separate worker after the commit. A recorder failure rolls back
turn completion.

## Host route context

[`host.Context`](../packages/albedo_sdk/src/albedo_sdk/host.gleam) supplies
kernel host routes with the store, the daemon's `inbox` and `letters`, the
session ID, the workspace, and the loaded search, worktree, and image generation
providers. Its `storage` field holds the
[storage handle](extensions.md#extension-storage) of the extension whose route
runs, bound to the calling session. The composition sets `storage` for each
extension's routes and replaces each
[capability](extensions.md#extension-capabilities) that the extension does not
declare in `uses` with a denying stand-in. Every field except the session ID,
workspace, `progress`, `origins`, and `storage` is a capability. See
[inbox](inbox.md#posting-an-input).

Key fields and callbacks on `host.Context` connect routes to daemon services:

- `worktrees` removes a worktree through
  `context.worktrees.remove(context.storage, cwd, target, force)`. Core captures
  every declared extension's `FollowPlugin` callbacks when it supplies this
  capability, including disabled or quarantined extensions.
- `progress`, `read_shell_output`, and `send_mail` are bound to the calling
  session, as is `session_state`. The `commands` route runs commands with that
  context, and the harness base's `cells.end_turn` (or `cells.no_reply` for
  older kernels) ends the turn quietly through it.
- `send_mail` sends an agent letter from the session through
  [`forwarding.send`](../apps/albedo/src/albedo/records/transfer/forwarding.gleam).
- `ask_moved` relays a call to the daemon a session moved to through
  [`moves.ask_moved`](../apps/albedo/src/albedo/records/transfer/moves.gleam).
- `correspondents` searches the daemon's mail tables to find a session on
  another daemon that wrote to a caller. Pass it to `family.locate` and
  `family.remote`.
- `control` exposes the daemon's session coordinator for the typed
  [`sdk/session_control`](../packages/albedo_sdk/src/albedo_sdk/session_control.gleam)
  functions. See [agents](agent-sessions.md).

[`kernels.kernel_routes`](../apps/albedo/src/albedo/runtime/boot/kernels.gleam)
builds `host.Context` from the same loaded `Cached` snapshot as the route
composition. Reloads replace the callback for later calls, while calls already
running keep their captured context, including the old workspace while a family
move is deferred.

Routes that need only these values can be static `ToolPlugin` contributions, as
in [work](../extensions/work/src/albedo_ext_work/extension.gleam) and
[paperclips](../extensions/paperclips/src/albedo_ext_paperclips/extension.gleam).
Use `context.workspace` for their loaded workspace. The database's desired
workspace and the process working directory can differ from it.

Kernel RPC methods take argument objects. Use
[`rpc.args`](../packages/albedo_sdk/src/albedo_sdk/rpc.gleam) with the keys the
method accepts, including optional keys. Each route dispatches its methods and
maps domain errors to `#(code, message)` with `result.map_error`. The kernel
receives one error envelope with a code and message. Bindings use
[`scoped_host`](../python/albedo_api.py) to raise an extension-specific
`HostError` subtype while preserving both fields. Most keep that host in a
module-level [`HostSlot`](../python/albedo_api.py), whose `dict_reply`,
`list_reply` and `records` also check a reply's shape. Keep configuration reads
in host routes that return only the fields the binding needs.

Routes with the `Intake` capability read the listener port from
`host.Context.intake_port`. Static commands read the same capability through
their
[`command.Invocation`](../packages/albedo_sdk/src/albedo_sdk/command.gleam).

## Image generation drivers

`ImagegenPlugin` contributes a named
[`imagegen.Provider`](../packages/albedo_sdk/src/albedo_sdk/imagegen.gleam). Its
`generate` callback receives validated reference images and the session,
profile, and call identities. It returns encoded image data and optional request
and generation identifiers. The shared
[image generation extension](../extensions/imagegen/README.md) owns driver
selection and admission, while Python owns local publication.

Run the request once. Do not retry an uncertain outcome or fall back to another
service. The callback runs in a cancellable worker, so keep sockets there and
ensure any resource-owning child terminates when that worker dies.

## Owned worker helper

[`worker.observer(owner, run, observed, wait_ms)`](../packages/albedo_sdk/src/albedo_sdk/worker.gleam)
starts an owned worker with `worker.start` and returns its opaque
`extension.Owned` contribution. The contribution starts from
`extension.empty()`. Its `observe` sends `observed(handle, event)` to the worker
inbox, and its `adopt` and `close` callbacks come from the started worker.

`observer` returns `Error(Nil)` when the worker does not start. The caller maps
that error to its own startup message with `result.replace_error`. `wait_ms` is
the startup wait passed to `worker.start`.

## Daemon contributions

The same `Plugin` type declares provider and model catalogs, login, services,
startup, migrations, settings, cleanup, state transfer, history and worktree
following, and scheduled prompts. See
[extension.gleam](../packages/albedo_sdk/src/albedo_sdk/extension.gleam).

### Lifecycle, settings, and feature plugins

- `ServicePlugin` defines an admission policy and a body limit for its routes.
- `MigrationPlugin` distinguishes schema migrations from data migrations. Each
  migration names itself and declares whether it is
  [breaking](extensions.md#migrations).
- `CleanPlugin` runs for installed extensions when a session is deleted,
  including disabled extensions.
- `StartupPlugin` receives an `extension.Startup` carrying the store, the
  extension's [storage handle](extensions.md#extension-storage), the daemon's
  `inbox`, and an `invalidate` callback. Both `inbox` and `invalidate` are
  [capabilities](extensions.md#extension-capabilities) that the extension must
  declare in `uses`. A background service started in `StartupPlugin` keeps the
  `invalidate` callback to notify clients after committing a change. The
  callback returns the plugins that reach what it started, as described below.
- `FeaturePlugin` names the owner of a
  [shared library](extensions.md#shared-extension-libraries) that the extension
  calls. It contributes nothing to a session, and the host grants that owner to
  the extension's storage handle as described in
  [shared library tables](extensions.md#shared-library-tables).
- `PlatformPlugin` restricts an extension to the named host operating systems
  ([`sdk/platform`](../packages/albedo_sdk/src/albedo_sdk/platform.gleam)). On
  other platforms `extension.install` omits the extension rather than
  quarantining it.

`extension.install` quarantines any extension named after a reserved daemon
settings section listed by
[`core_settings.names`](../apps/albedo/src/albedo/platform/settings/core_settings.gleam).
The kernel's own tables, startup reconciliation, and session cleanup are not
plugins. The [runtime owns them](kernel.md#ownership).

The installed `AcpPlanPlugin` reads a
[retained ACP plan](acp.md#session-snapshots) through its own session-bound
storage. Session selection controls writes and tool exposure separately.

### FollowPlugin

`FollowPlugin` keeps an extension's rows in step with core changes that its rows
depend on. Its callback receives a
[`follow.Change`](../packages/albedo_sdk/src/albedo_sdk/follow.gleam) and the
connection of the transaction making the change, so an error rolls that change
back. Every declared extension's follower runs in registry order, regardless of
whether the extension is enabled for the session or quarantined. Because a
quarantined extension's tables can still hold rows that must follow the change,
skip work only when your tables do not exist and ignore changes your extension
does not track. Core reads the follower list with `runtime.followers`.

- `Forked` follows a fork or a rewind's archive copy after the prefix is copied.
  See
  [`history.fork_in`](../apps/albedo/src/albedo/records/history/history.gleam).
- `Truncated` follows a rewind after the transcript tail is deleted. See
  [`history.remove_tail`](../apps/albedo/src/albedo/records/history/history.gleam).
- `WorktreeCreated` follows a newly recorded worktree.
- `WorktreeRemoved` follows worktree removal after the checkout and its record
  are deleted. See
  [the worktree service](../apps/albedo/src/albedo/workspace/worktree.gleam),
  which extensions reach through the `worktrees` capability.

`lcm-memory` follows forks and truncations for the LCM graph. `notes`,
`rolling`, and `snapcompact-memory` follow truncations for their saved state.
`work` and `personas` follow worktree removal for their workspace rows. `links`
checks legacy memberships after either change.

### LinkedSummaryPlugin

`LinkedSummaryPlugin` tells a session what an extension knows about workspaces
that just joined its workspace's [link group](workspaces.md#linked-workspaces).
Its `summary` takes those workspaces and returns text that stands on its own
after the links note's sentence, or `""` for nothing. Memory contributes the
memory that the session's next snapshot will hold for those workspaces. The
`links` extension does not call `LinkedSummaryPlugin` directly. Instead, `links`
asks the host once for every notified session through `Daemon.linked_summaries`
under the `Sessions` [capability](extensions.md#extension-capabilities), then
posts each note.

The host's
[`linked_summaries`](../apps/albedo/src/albedo/runtime/services/linked_summaries.gleam)
reads every recipient's plugins in one runtime observation from the active
extensions in each loaded composition, in registry order. It then runs every
plugin of every recipient side by side outside the runtime actor under one
guardian process per call. The guardian traps exits and starts each plugin on a
helper linked to itself. If a plugin crashes or its linked child or port dies
and takes it down, only its own answer is lost, and the caller only monitors the
guardian.

The caller collects answers for two seconds and then kills the guardian, whose
helpers die with it. If the caller stops, the guardian kills itself and its
helpers. Those two seconds bound how long the caller waits for answers once the
runtime has reported which plugins apply, not the entire call. Reading the
plugins and starting the guardian happen before that window, and a busy
scheduler can stretch the total time.

A plugin that fails or misses the deadline is left out and logged, and notes are
still posted regardless of what individual plugins did. A disabled or
quarantined extension adds nothing. Sessions with no composition loaded also add
nothing, as do recipients when the runtime refuses or times out the read, such
as when observation slots are full. Those sessions learn of joined workspaces
from a composition prepared after the link. A preparation running when the link
commits is usually refused rather than published, as
[preparation and kernels](runtime.md#preparation-and-kernels) describes, though
one can still publish the group it read, and an already loaded composition keeps
its snapshot. Both read the new group at the session's next open or reload.

### SchedulePlugin

`SchedulePlugin` contributes a `due` callback that receives the extension's
storage handle and returns the scheduled prompts due at a given time as
[`extension.Due`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam) values.
The registry's dispatcher calls every declared extension's callback on its tick,
quarantined extensions included, and posts each prompt. The extension owns the
timing and repetition. Each `Due` carries an `advance` callback that runs in the
posting transaction and returns `False` when another tick already advanced the
occurrence. See [inbox rows](inbox.md#rows).

### StatsPlugin

`StatsPlugin` reports counts for a window of time to `GET /stats` and the yearly
wrapped. Its `facts` callback receives the extension's storage handle and an
`extension.StatsWindow`, from `since_ms` up to but not including `until_ms`, and
returns `extension.StatsFact` values: an `id` stable within the extension, a
plain `label` a client may show as is, and a count. Read only the extension's
own tables. Core asks every installed extension, enabled or not, through
`runtime.stats_sources`, and leaves out and logs one that fails. See
[stats and wrapped](stats.md#extension-facts).

`ToolNamesPlugin` names an extension's tools for the same reports. Its `names`
callback receives the extension's storage handle and the tool names transcripts
recorded, and answers pairs of a recorded name and the name to report, leaving
out names it does not know. The `mcp` extension answers `server/tool` for its
configured servers' tools. See [tool names](stats.md#tool-names).

### Startup callbacks and returned plugins

Startup callbacks run after the schema transaction commits. The host does not
roll back an earlier successful startup if a later startup or dependency check
fails. Extensions own the lifetime of long-lived startup resources.

A startup callback returns the plugins that need what it started, passing a
process handle to the extension's routes, service, commands, prepared
contributions, or transfer adapter. Build those plugins inside the callback so
their closures capture the handle. Install places them in the extension right
after the `StartupPlugin`, and the host reads them from the installed list as it
reads declared ones. Do not find a started process through a registered name or
another process-wide lookup.

The callback returns
[`extension.Started`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
values. `StartedTool`, `StartedCommand`, `StartedManaged`,
`StartedOwnedManaged`, `StartedService`, `StartedTransfer`, and `StartedHook`
carry the payloads of `ToolPlugin`, `CommandPlugin`, `ManagedPlugin`,
`OwnedManagedPlugin`, `ServicePlugin`, `TransferPlugin`, and `HookPlugin`, and
install converts each to its corresponding plugin. Because the host reads every
other plugin kind before startup or from static declarations,
`extension.Started` has no variant for them and the compiler rejects returning
one. Install checks the default selection again after startup, so a returned
tool, command, route, or Python module that clashes quarantines its extension.
Declarations that need no started resource stay in the static plugin list. The
[Discord extension](../extensions/discord/README.md#bot-process-and-transfers)
returns its routes, service, and transfer adapter this way, and the
[image generation extension](../extensions/imagegen/README.md#cancellation-and-recovery)
returns the prepared contribution whose routes reach its call admission.

## Provider account and profile contributions

Core reaches these provider contracts through the installed extensions, enabled
or not. A quarantined extension contributes nothing, so its accounts are not
polled for quota. Do not import a provider extension from core to reach the same
behavior.

- `QuotaPlugin` contributes a
  [`usage_feed.Source`](../packages/albedo_sdk/src/albedo_sdk/usage_feed.gleam).
  `accounts` lists the extension's sign-in accounts as `Target` values.
  `profile` maps a saved profile that names the extension to one `Target`, or
  `Error(Nil)`. Both receive the runtime's key environment for key account
  reads. `heal` runs after every report the feed returns for one of the source's
  targets. Use `accounts_source` for a source with only sign-in accounts, and
  `key_target` for an API key. See [quota](quota.md#accounts).
- `ProfileModelPlugin` contributes a `ProfileModel` for saved profiles that name
  the extension. `efforts(home, profile, model)` replaces the catalog's effort
  list when it returns `Some`. `replay(profile, model, inputs)` refuses a model
  switch whose projected history the profile cannot replay. See
  [model efforts](models.md#profile-effort-and-replay-rules).
- `AgentPlugin` marks an extension whose saved profiles run their turns through
  an external agent instead of an upstream. `launch(profile)` returns an
  `AgentLaunch` with the executable's path, its arguments, the variables added
  to its environment, and the profile's `mode` and `flavor`, or an error that
  names what the profile lacks. `extension.agent_launch(extensions, name)`
  returns the launch of the extension named `name` when it is among
  `extensions`, so the caller chooses whether disabled extensions count.
  `runtime.agent_launch` asks the extensions a session enables, unlike the
  contracts above. See [agent launch](settings.md#agent-launch-on-a-profile) for
  the profile's `agent` object and [agent profiles](models.md#agent-profiles)
  for how a session resolves it.
- `KeyEnvironmentPlugin` names the environment variables that may hold an API
  key for an endpoint. The [runtime](../apps/albedo/src/albedo/runtime.gleam)
  composes every declared lookup into one `key_environment.KeyEnvironment`. It
  passes that value in `ModelContext.keys`, as the third argument of
  `ModelCatalog.list`, and to quota sources. Key account readers take it as an
  argument instead of reading shared state. See
  [typed key accounts](auth.md#typed-key-accounts).

Helpers in
[extension.gleam](../packages/albedo_sdk/src/albedo_sdk/extension.gleam) collect
these contributions (`quota_sources`, `profile_model`, `agent_launch`, and
`key_environment`).

## Persisted extension settings

Use [`settings.Section`](../packages/albedo_sdk/src/albedo_sdk/settings.gleam)
for a typed section decoder and validation.
`settings.update(section, encode, change)` performs a locked read-modify-write
of that section without extension-owned native code. Follow the
[typed update contract](settings.md#typed-extension-updates) for encoder
overlays, pure callbacks, defaults, and failure behavior. Credentials and
multi-document mutations retain specialized owners.

## MCP settings and editor probes

`McpServersPlugin` supplies an
[`McpServers`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam) record for
the daemon's `mcp` settings group and for ACP overlays. `names` lists configured
server names, and `validate` checks one server's saved definition and secrets
without resolving environment references or starting anything. `check` starts an
enabled server once and closes it, and fails with an
[`mcp_check.Failure`](../packages/albedo_sdk/src/albedo_sdk/mcp_check.gleam),
its kind and reason, when the server does not open
([why a server is unavailable](../extensions/mcp/README.md#why-a-server-is-unavailable)).
`definitions` supplies names and enabled flags for discovery. `view` redacts
saved data and `patch` merges one server's changes before validation.
`EditorMcpPlugin` contributes `probe`, which starts an editor's candidate
servers once and returns their catalogues without publishing them, and
`sign_ins`: `status`, where the sign-in of an editor HTTP server stands for a
workspace and a URL, which `GET /sessions/{id}` reports under `acp.mcp_servers`;
`start`, which resolves the sign-in
`PUT /sessions/{id}/acp-mcp-sign-ins/{login_id}` starts; and `sign_out`, which
`DELETE /sessions/{id}/acp-mcp-servers/{name}/sign-in` calls.

The daemon looks these up with `extension.mcp_servers`,
`extension.editor_mcp_probe` and `extension.editor_sign_ins` over the installed
extensions, so a disabled MCP extension still answers while a quarantined one
does not. The first contribution in registry order wins. See
[MCP](../extensions/mcp/README.md#configure-servers) and
[ACP](acp.md#mcp-overlays) for what happens when none is installed.

## HTTP services

`ServicePlugin` serves routes below `/extensions/<name>/` while the extension is
enabled globally. Session selection does not control these routes. The
[daemon ingress](../apps/albedo/src/albedo/lifecycle/server.gleam) applies the
service's admission policy before calling its handler. After a successful
feature write, call the supplied `Daemon.invalidate` callback to notify clients.
An RPC or command that writes the same rows calls `host.Context.invalidate` or
`command.Invocation.invalidate` the same way. Each needs the `Invalidate`
capability. Percent-encode a session ID or other path value in the URLs it
names.

A route that acts on a session named in its path, such as the
[run jobs](../extensions/run/src/albedo_ext_run/service.gleam) and
[mail queue](../extensions/mail/src/albedo_ext_mail/queue.gleam) routes, reaches
that session's state through `Daemon.session_state(id)`. A missing session
returns `session unavailable`. See the
[session data and effects contract](extensions.md#session-data-and-effects).

`Daemon.control` is the session coordinator, matching `host.Context.control` for
kernel routes. `Daemon.storage` is the serving extension's
[storage handle](extensions.md#extension-storage). Because it is bound to no
session, a service reads the history of a session its path names only when its
extension declares `History`. `Daemon.intake_port` reads the webhook intake's
current port. Every `Daemon` field except `home`, `storage`, and `origins` is a
[capability](extensions.md#extension-capabilities), and `extension.service`
replaces each undeclared capability with a denying stand-in.

[`service.routes(body_limit, build)`](../packages/albedo_sdk/src/albedo_sdk/service.gleam)
supplies daemon-token authentication and a fixed body limit, and dispatches the
buffered request against the `http_api.Route` list that `build` returns for the
daemon. Each route names a method, a path pattern of `Lit`, `Param`, and a tail
`Rest` segment, the representation it serves, its accepted query parameters, and
its body kind.
[`http_api.dispatch`](../packages/albedo_sdk/src/albedo_sdk/http_api.gleam)
checks them in this order before the handler runs:

1. An unmatched path returns `404`. A matched path with another method returns
   `405` with an `Allow` header. When patterns of different shapes match one
   path, only the most specific name the resource. A literal segment outranks a
   `Param`, which outranks `Rest`, and a pattern that ends outranks a `Rest`
   that matched nothing, so `/x` answers for `/x` even beside `/x/*`.
2. The `Accept` header must allow the route's representation.
   `JsonRepresentation` serves JSON whenever the client accepts it at any
   quality, as core routes do, and refuses with `406` only a client that does
   not accept JSON. `AnyRepresentation` skips the check.
3. An unknown or repeated query parameter returns `400`.
4. `JsonBody` decodes a strict JSON body, and `EmptyBody` refuses any body.

The handler receives the captured path parameters, the query, and the decoded
body as `Matched`. Because routing finishes first, a handler never decodes
parameters or reads SQLite for a request that would fail routing. Use
`http_api.limit_parameter`, which refuses `limit` outside `1..maximum`, and
`http_api.page_cursor`, which returns a `PageStateError` that
`http_api.page_failure` maps to a problem response rather than silently
restarting the page. A `204` response carries no body.

[`service.json(body_limit, handle)`](../packages/albedo_sdk/src/albedo_sdk/service.gleam)
remains for services that route by hand. Its handler receives the daemon, path
segments below the mount, and a buffered `Request(BitArray)`, and it returns a
response or `http_api.Failure`. New JSON services use `service.routes`.

[`sdk/http_api`](../packages/albedo_sdk/src/albedo_sdk/http_api.gleam) owns the
HTTP contract that extension services share with the daemon. It defines
`Failure`, problem and bounded JSON replies, strict body and query decoding,
`Accept` negotiation, preconditions, revision validators, and paging tokens. It
ranks `Accept` headers with
[`albedo_web/accept`](../packages/albedo_web/src/albedo_web/accept.gleam). A
content validator is `albedo_web/etag.strong`, and a timestamp is
`albedo_clock.format_rfc3339`. The daemon's
[HTTP adapter](../apps/albedo/src/albedo/http/http_api.gleam) imports these
definitions and keeps session creation, input admission, ACP attachment, and
daemon failure codes. Extensions import the SDK module, never the daemon
adapter.

Domain error mapping remains extension-owned. Services that stream, serve
non-JSON content, or need different admission policies use
[`extension.Service`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
directly. See
[Expose a JSON service](../docs/extensions.md#expose-a-json-service) for
registration steps.

[`http_api.resource(url, etag, value)`](../packages/albedo_sdk/src/albedo_sdk/http_api.gleam)
encodes resource envelopes. `revision_etag(namespace, id, revision)` formats
integer-ID validators, and `notification(status)` encodes `NotRequested`,
`Queued`, or `Failed(detail)`. A mutable resource sends its validator as an
`ETag` header (`http_api.reply_with_etag`, `created_with_etag`) and takes the
client's copy back in `If-Match`, not in a body field. Callers retain URL and
payload selection, fingerprint inputs, notification effects, invalidation,
transactions, and precondition checks.

## Client declarations

[`client_api`](../packages/albedo_sdk/src/albedo_sdk/client_api.gleam) owns
typed field kinds, declarative request bindings, and resource pages.
`ClientPlugin` commands are validated during installation, before the extension
initializer runs. A malformed command quarantines its extension with the command
and field in the error. Installation behavior is owned by
[`extension.install`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam).

After preparation,
[composition](../apps/albedo/src/albedo/assembly/composition/composition.gleam)
requires each client binding to name a command contributed by the same
extension, including commands prepared by managed plugins. A missing command
makes that extension inactive for the session, closes its prepared
contributions, and reports the extension and command names.

Build page actions with `client_api.actions`, which returns validated `Actions`
or an error naming the action. `Page` requires this validated value. JSON
services return declaration failures as `500 invalid_client_declaration` instead
of sending malformed controls to clients.

Validation rejects repeated or empty field names, action names, and binding
keys, choices on non-choice field kinds, empty choice lists, incompatible
defaults, malformed JSON pointers, undeclared form inputs, and unmatched path
placeholders. A null default means no preset value. Displayed defaults may bind
only to row or session data. Actual row and session values are resolved and
checked by the clients when the user opens a form. These declaration checks do
not authorize requests or validate submitted domain values.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Extensions](extensions.md)
- [Commands](commands.md)
- [Settings](settings.md)
- [The detached kernel](kernel.md)
- [Sessions](sessions.md)
- [Inbox](inbox.md)
- [Worktrees](worktrees.md)
- [Compaction](compaction.md)
