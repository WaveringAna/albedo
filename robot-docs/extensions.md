# Extensions

An extension is a named bundle of plugins. The registry in
[extensions.gleam](../apps/albedo/src/albedo/assembly/composition/extensions.gleam)
declares installed extensions and defaults. The
[extension types](../packages/albedo_sdk/src/albedo_sdk/extension.gleam) define
their contributions. See [plugins](plugins.md) for the host contracts,
[Write an extension](../docs/extensions.md) for a working Gleam example, and the
[extension API reference](../docs/extension-api.md) for function-level
documentation and generated signatures.

## The harness base

Python is part of the harness, not an extension. Every session composes the
[harness base](../apps/albedo/src/albedo/kernel/commands/base.gleam) ahead of
its selected extensions. That base contributes:

- the `python` tool
- the kernel's `cells`, `user_shell_output`, and `session` host routes
- the `/kernel` command and its client bindings
- the remote-place context

Every session also runs a kernel. Because no selection adds or removes them,
every extension may rely on the kernel and on the Python bindings that it and
other extensions contribute. Do not declare a requirement on `python`.

The runtime builds the base once at startup and publishes it with the installed
extensions (`Installed.base` in
[runtime/state.gleam](../apps/albedo/src/albedo/runtime/state.gleam)).
`composition.compose` takes that shared value. Do not call `base.contribution()`
per session. A base built on a composing process's heap is copied into every
session's composition, about 10 KB each.

The base keeps the owner name `python`, which the python extension used in
earlier releases. Client command ids such as `python:/kernel:kernelAction` and
the kernel's transfer adapter keep that name. Extension install refuses an
extension with that name. A saved choice that names `python` in the global
`enabled` section, in a session's `session_extensions` rows, or in a
configuration or defaults patch from an older client is accepted and changes
nothing. See `selection.select` and `selection.change_defaults` in
[selection.gleam](../apps/albedo/src/albedo/assembly/composition/selection.gleam).

## Installed and enabled

Installation makes an extension known to the daemon. Session selection combines
global defaults with stored session overrides. `selection.select` preserves
registry order and handles exclusive compaction strategies.
`selection.validate_selection` checks requirements before the selection is used.
A quarantined extension appears in summaries with its reason and no
capabilities. See
[selection.gleam](../apps/albedo/src/albedo/assembly/composition/selection.gleam).

The built-in [personas extension](../extensions/personas/README.md) is enabled
by default. It owns explicit import, export, and catalog lifecycle. Shared typed
catalog and pinned snapshot access live in the SDK so core does not import
extension internals.

## External extensions in Nix builds

Publish the extension as a Nix package from its own flake, for example as
`packages.${system}.default`. Compile it against the consuming daemon's
`albedo_sdk` and compatible Gleam and Erlang versions. Use a shared Albedo flake
input to keep those revisions aligned.

The [Nix shipment](../apps/albedo/shipment.nix) reads `passthru.albedoExtension`
from the derivation. Set it to the Gleam package's top-level module name, for
example `"my_notes"`. The package installs `lib/my_notes/ebin/my_notes.app`,
`lib/my_notes/ebin/my_notes.beam`, and the rest of its compiled application
under `lib/my_notes/`, including any `priv/` resources. Export a public
`extension()` returning `albedo_sdk/extension.Extension` with a unique extension
name.

Package any additional runtime OTP applications under `lib/<app>/`. Use the
daemon's existing copies of shared dependencies such as the SDK. The shipment
includes each compiled application before sealing and registers constructors in
the order supplied. Session selection follows the usual defaults. See the
[Home Manager example](../docs/home-manager.md#build-with-extra-extensions).

## Session composition

[`composition.compose`](../apps/albedo/src/albedo/assembly/composition/composition.gleam)
loads static contributions and prepares managed contributions for the harness
base and then each selected extension. `composition.extensions` lists only the
selected extensions. A failed load, failed preparation, module clash, or
duplicate tool, command, or route leaves that extension inactive and adds a
warning.

Extensions compose in registry order, except that each one composes after the
selected extensions it requires. An extension whose requirement is unselected or
already inactive is left out before it loads or prepares. Leaving it out early
prevents it from claiming a tool, command, or route name that a later extension
could use. A requirement cycle composes in registry order, and its members are
removed afterwards if any requirement ends up inactive.

A composition is immutable. A refresh prepares a replacement, and the host
closes the replaced composition. Managed resources close in reverse preparation
order. Adoption failure closes the candidate. Owned callbacks return an optional
opaque `Owned` value with explicitly attached adoption and close callbacks.
`None` contributes nothing. The ownership contract is defined by
`PreparationOwner`, `Preparation`, and `OwnedManagedPlugin` in
[extension.gleam](../packages/albedo_sdk/src/albedo_sdk/extension.gleam).

During reload, application workers borrow the adopted candidate and the previous
session. The runtime settles their results and closes the unretained resources.
See [reload ownership](runtime.md#extension-reload-ownership) for rejection,
worker death, and late-result cleanup.

## Extension settings

`SettingsPlugin` registers an extension's settings declaration.
[`settings/declared.gleam`](../packages/albedo_sdk/src/albedo_sdk/settings/declared.gleam)
collects declarations and validates declared values.
[`core_settings.all`](../apps/albedo/src/albedo/platform/settings/core_settings.gleam)
lists the daemon's own sections before each extension's
`extension.settings_sections`. The daemon exposes them through its settings
resources. See [persisted settings](settings.md) for conditional updates and
recovery, and [plugins](plugins.md) for contribution types.

### Settings panes

For a field editor, give the section the same name as its extension ID and
register its editable fields with `SettingsPlugin`. The clients match sections
from `/settings/extension_settings` to globally enabled extensions outside
quarantine. The section label names the entry under **extensions** in
**settings**. The [extension author guide](../docs/extensions.md#read-settings)
shows a complete field declaration. Use `settings.Info` for a public, read-only
value computed when clients read settings. Both clients display the value, and
the daemon refuses edits, including resets.

For a service sign-in, register a `LoginPlugin` with kind `oauth.Service`. The
clients match providers and saved service accounts from `/auth` by provider ID.
Reuse the section name as the provider ID to put the account controls beside the
fields. A service with only an account gets its own entry. A saved service
account remains accessible when its provider stops offering sign-in. Model
accounts belong under **providers**.

The [web pane builder](../web/src/lib/settings/panes.ts) and
[terminal settings index](../cli/internal/tui/screens/settings/index.go) own
navigation and controls. Both generate field editors from the declaration. A
service with a dedicated management screen also shows its declared settings in
its pane. For example, **Discord** includes message debounce. Its bot manager
appears in the same web pane. In the terminal, it opens from **manage Discord**
when a session is open. See [web settings](web.md#settings) and
[terminal settings](tui.md#settings).

## SDK imports and native bindings

### Package layout and core isolation

An extension belongs to the module path `albedo_ext_<dir>/` and its top module,
`albedo_ext_<dir>`, which exports every constructor the directory builds. The
[registry](../apps/albedo/src/albedo/assembly/composition/extensions.gleam)
imports only these top modules. Every extension is the workspace package
`albedo_ext_<dir>`, keeping both under its `src/`, such as
[`extensions/checklist`](../extensions/checklist)
([extension packages](workspace-packages.md#current-packages)).

A package depends only on what it imports and never on another extension.
`test/packages.sh check` refuses cross-extension dependencies. Use SDK modules
for shared extension helpers and contracts, and import modules within your own
extension for feature behavior. The SDK is the workspace package
[`albedo_sdk`](workspace-packages.md#current-packages), and its modules live
under `albedo_sdk/*`. Standard library and other declared dependency imports,
including [workspace packages](workspace-packages.md) and the
[shared extension libraries](#shared-extension-libraries), remain available.

Extensions import nothing from the core `albedo/*` modules. Storage uses the
scoped [`sdk/storage`](../packages/albedo_sdk/src/albedo_sdk/storage.gleam)
handle described in [extension storage](#extension-storage), and the HTTP
contract is
[`sdk/http_api`](../packages/albedo_sdk/src/albedo_sdk/http_api.gleam). No other
harness module is open to extensions. Extensions reach daemon data and services
through SDK contracts, context capabilities, and preparation fields:

- **Workspace locations and hosts.** A workspace location uses
  [`sdk/location`](../packages/albedo_sdk/src/albedo_sdk/location.gleam).
  Extensions reach the hosts that workspaces live on through the `hosts`
  [capability](#extension-capabilities), which core's `locations` and `ssh`
  serve.
- **Worktrees.** The worktree contract is
  [`sdk/worktree`](../packages/albedo_sdk/src/albedo_sdk/worktree.gleam).
  Extensions reach the host's worktree service through the `worktrees`
  capability, which core's
  [`worktree`](../apps/albedo/src/albedo/workspace/worktree.gleam) serves.
- **Session preparation inputs.** A preparation reads its session's project
  files, instruction files, and capability preferences through
  `extension.Preparation`'s `project_files`, `instructions`, and `preferences`
  fields. Core's
  [`project_files`](../apps/albedo/src/albedo/workspace/project_files.gleam),
  [`instruction_files`](../apps/albedo/src/albedo/workspace/instruction_files.gleam),
  and
  [`capability_preferences`](../apps/albedo/src/albedo/platform/settings/capability_preferences.gleam)
  supply those values. They are the session's own data, not capabilities.
- **Skills catalog.** The skills catalog lives in the SDK under
  [`sdk/skills/`](../packages/albedo_sdk/src/albedo_sdk/skills).
- **Kernel access.** Every kernel module is private to core, including
  [`albedo/kernel`](../apps/albedo/src/albedo/kernel.gleam),
  [`kernel/journal`](../apps/albedo/src/albedo/kernel/journal.gleam),
  [`kernel/jobs`](../apps/albedo/src/albedo/kernel/commands/jobs.gleam),
  [`kernel/resources`](../apps/albedo/src/albedo/kernel/resources.gleam),
  [`kernel/tool`](../apps/albedo/src/albedo/kernel/execution/tool.gleam), and
  the [harness base](#the-harness-base) modules, along with link, launch,
  recovery, termination, and cell storage. Extensions take kernel types from
  [`sdk/kernel`](../packages/albedo_sdk/src/albedo_sdk/kernel.gleam), and read
  the kernel's job book and recorded processes through the `kernel_jobs` and
  `kernel_resources` [capabilities](#extension-capabilities). Reach the kernel
  through Python bindings and host routes, not by driving cells.
- **Extension selection.** The saved extension selection is the `selection`
  capability, not an import of `extension/selection`.
- **Transfer adapters.** Transfer adapters import
  [`sdk/transfer`](../packages/albedo_sdk/src/albedo_sdk/transfer.gleam) for the
  `Adapter`, `Table`, `Shift`, and `Activation` types.
- **Shared packages and host effects.** Extensions import the
  [workspace packages](#workspace-packages) directly. Use supplied host or
  session callbacks for daemon effects that the SDK does not expose, and follow
  the [shared contribution rules](contributing.md).

### SDK modules

The primary SDK modules cover declarations, storage, HTTP, runtime hooks, and
provider contracts:

- [`sdk/extension`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
  defines extension declarations, contributions, preparation and startup
  contexts, and preparation ownership.
- [`sdk/storage`](../packages/albedo_sdk/src/albedo_sdk/storage.gleam) provides
  an extension's storage handle and the store operations for running its own
  SQL. See [extension storage](#extension-storage).
- [`sdk/service`](../packages/albedo_sdk/src/albedo_sdk/service.gleam)
  implements buffered JSON extension HTTP services.
- [`sdk/http_api`](../packages/albedo_sdk/src/albedo_sdk/http_api.gleam)
  provides HTTP failures, problem and JSON replies, strict request decoding
  through `albedo_json` with field policy, representation choices,
  preconditions, revision validators, and paging tokens shared with the daemon.
  It reads `Accept` headers through `albedo_web/accept`.
- [`sdk/worker`](../packages/albedo_sdk/src/albedo_sdk/worker.gleam) handles
  owned worker startup, trap-exit custom lifetime loops (`spawn_owned`),
  adoption, and bounded parallel shutdown (`close_all`), while
  [`sdk/supervisor_owner`](../packages/albedo_sdk/src/albedo_sdk/supervisor_owner.gleam)
  supervises background extension managers against the store owner with explicit
  `supervisor.restart_tolerance`. Its `start_owned` answers the owner's PID,
  which outlives the supervisor's restarts and exits once the supervisor gives
  up or the store closes. Monitor it, not a restarted child, to learn when
  nothing the supervisor runs will return.
- [`sdk/helper_port`](../packages/albedo_sdk/src/albedo_sdk/helper_port.gleam)
  manages long-lived line-delimited JSON helper ports: `open` monitors the
  spawned reader before handshake, `max_line_bytes` (16 MiB) bounds incomplete
  line buffers with `albedo_process.collect_over` before idle waits, and `close`
  waits synchronously for reader and port shutdown.
- [`sdk/startup`](../packages/albedo_sdk/src/albedo_sdk/startup.gleam) records
  boot-stage timing under `ALBEDO_BOOT_TIMING=1`.
- [`sdk/host`](../packages/albedo_sdk/src/albedo_sdk/host.gleam) defines the
  context and routes for kernel host calls.
- [`sdk/peers`](../packages/albedo_sdk/src/albedo_sdk/peers.gleam) runs the
  typed peer service registry shared across installed extensions. The runtime
  starts one unnamed registry actor with `peers.start(installed)`, stops it
  before the store closes, and calls `peers.retain` after startup to publish the
  survivors' registrations and drop quarantined owners. Extensions with
  `Providers` register under a publisher `peers.Key` and query authorized
  consumer services (`peers.discord_memory()`, `peers.discord_gateway()`, and
  `peers.mcp_listeners()`) via `peers.lookup` or `peers.lookup_status`
  (`peers.Status`: `Present`, `Starting`, `Unavailable`, `NotInstalled`) through
  `Startup.peers` and `host.Context.peers`.
- [`sdk/kernel`](../packages/albedo_sdk/src/albedo_sdk/kernel.gleam) defines the
  `Kernel` handle carried by a tool context, `command.KernelRead`, and
  `command.KernelEnsure` (which boots a kernel for work outside a turn), the
  live background `Job` projected by `command.KernelJobs`, the job book's
  records, pages, and failures, and the `Jobs`, `Resources`, and `Events`
  records of the `kernel_jobs`, `kernel_resources`, and `kernel_events`
  capabilities. The kernel runtime behind the handle stays in core, which builds
  those records (`kernel/jobs.capability`, `kernel/resources.capability`, and
  `kernel/events.capability`). `Events.post` carries a typed `json.Json` value;
  keep it typed through extension and kernel code and let `kernel/wire` encode
  it at the socket boundary.
- [`sdk/python_repair`](../packages/albedo_sdk/src/albedo_sdk/python_repair.gleam)
  owns the python tool's replay repair. It detects whether cell source shows
  token-stream corruption, and `replay_item` elides that source from python
  calls through `replay.rewrite_tool_input` while leaving every other item
  unchanged.
- [`sdk/rpc`](../packages/albedo_sdk/src/albedo_sdk/rpc.gleam) handles host-call
  dispatch and argument decoding.
- [`sdk/selection`](../packages/albedo_sdk/src/albedo_sdk/selection.gleam)
  defines the `Selection` record of the `selection` capability (whether an
  extension is enabled by default, whether the session permits a globally
  enabled extension, and which models have a raised context cap) together with
  `default_in`, `with_effective_default`, `session_enabled`,
  `session_enabled_in`, `deliverable`, and `deliverable_in`. These read the
  global defaults that core selection publishes to the `extension_defaults`
  table
  ([`grants.publish`](../packages/albedo_sdk/src/albedo_sdk/extension/grants.gleam)),
  never `extensions.json`, so they are safe inside a writer callback. The shared
  reads and grant retirement are in
  [`published_defaults`](../packages/albedo_sdk/src/albedo_sdk/published_defaults.gleam),
  which never takes the settings lock. Check a delivery with `deliverable_in`
  inside the transaction that records it, so a default change, session choice,
  or move that commits first refuses it. A value read before the writer can be
  stale by commit. See
  [the writer rule](contributing.md#keep-actor-handlers-responsive).
  `Selection.enabled_by_default` reads settings and is for code outside a
  writer. Core selection publishes the defaults under the settings lock:
  - at install, once the schema has committed and before any startup plugin
    delivers;
  - after successfully saving `extensions.json` (`selection.save_then_publish`).
    Delivery continues to use the last published defaults until publication
    commits. If publication fails after the save, reconciliation can retry it. A
    settings group committed to its recovery journal follows the normal settings
    recovery procedure if file replacement is interrupted;
  - for every `extensions` settings patch, including one that changes no file,
    so repeating a patch brings SQLite up to date;
  - and whenever `selection.reconcile_defaults` finds the published defaults
    behind `extensions.json`, as after a hand edit. Session preparation, a
    settings read, and each maintenance sweep check this with one reader query
    and take the settings lock only for a change, so a hand edit reaches
    deliveries within one sweep even while no session is prepared.
    [Core selection](../apps/albedo/src/albedo/assembly/composition/selection.gleam)
    builds the capability and supplies the global defaults callback in
    [`core_tables.Tables`](../packages/albedo_sdk/src/albedo_sdk/core_tables.gleam).
    `session_enabled` resolves explicit `session_extensions` overrides over the
    global default (letting per-session opt-ins run even when globally
    disabled), and `deliverable` adds
    `Standing(importing: False, moved: False)`. Inbound pollers, workers, and
    HTTP intake (`mcp`, `photon`, `discord`, `webhooks`, `honcho`) gate delivery
    on `deliverable` / `deliverable_in` under `capability.Selection` without
    requiring `Sessions`. Failed reads deny delivery.
- [`sdk/command`](../packages/albedo_sdk/src/albedo_sdk/command.gleam) defines
  session command declarations and state operations.
- [`sdk/follow`](../packages/albedo_sdk/src/albedo_sdk/follow.gleam) defines
  `follow.Context` (carrying `db` and `origins`) and the core history and
  worktree `Change` values that `FollowPlugin` callbacks receive.
- [`sdk/hook`](../packages/albedo_sdk/src/albedo_sdk/hook.gleam) defines turn
  and tool hook events and verdicts.
- [`sdk/tool`](../packages/albedo_sdk/src/albedo_sdk/tool.gleam) provides
  retrieval tool schemas, paging, and rendering.
- [`sdk/compaction`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam)
  defines the compaction `Strategy` contract, its `Context`, and request
  preparation. See [compaction](compaction.md).
- [`sdk/transfer`](../packages/albedo_sdk/src/albedo_sdk/transfer.gleam) defines
  transfer adapters (`Adapter`, including `redacted` TEXT columns replaced on
  export by a random `credentials` reference that names no secret, `disabled`
  INTEGER flags exported as `0`, and `activate` notes for the move's report),
  the tables and files a session's move carries, and `occurred_in`. See
  [moving a session](workspaces.md#moving-a-session).
- [`sdk/client_api`](../packages/albedo_sdk/src/albedo_sdk/client_api.gleam)
  defines declarative client HTTP operations.
- [`sdk/imagegen`](../packages/albedo_sdk/src/albedo_sdk/imagegen.gleam) defines
  provider-neutral image generation contracts.
- [`sdk/web_search`](../packages/albedo_sdk/src/albedo_sdk/web_search.gleam)
  defines web search provider contracts and selection.
- [`sdk/retrieval`](../packages/albedo_sdk/src/albedo_sdk/retrieval.gleam)
  defines what scoring lines and embedding texts take and answer, and
  [`sdk/provider_order`](../packages/albedo_sdk/src/albedo_sdk/provider_order.gleam)
  keeps an ordered, switchable list of providers with the page that edits it.
- [`sdk/search`](../packages/albedo_sdk/src/albedo_sdk/search.gleam) searches
  transcripts with bounded database reads. It unpacks transcript rows with a
  no-op image reader (`fn(_) { Error(Nil) }`) because `tool.row_text` formats
  image metadata and prose without loading stored image payloads. For
  `transcript.ask`, `passages` ranks the 400 rows that hold the rarest words of
  the question by
  [`sdk/passages`](../packages/albedo_sdk/src/albedo_sdk/passages.gleam), which
  cuts a text into runs of whole lines of about 900 characters and scores them
  with BM25. It reads those rows in one query, up to 32 MiB of payload, and
  ranks them together with the passages its caller found another way, as the
  [ask extension](../extensions/ask/README.md#vectors) does by meaning. `walk`
  pages through a session's passages in either direction.
- [`sdk/sessions`](../packages/albedo_sdk/src/albedo_sdk/sessions.gleam) reads
  what the `sessions` table records about sessions, including their names,
  workspaces, and whether a transfer is importing or has moved them. See
  [extension storage](#extension-storage).
- [`sdk/page`](../packages/albedo_sdk/src/albedo_sdk/page.gleam) handles sidebar
  rows and command argument parsing.
- [`sdk/http`](../packages/albedo_sdk/src/albedo_sdk/http.gleam) sends buffered
  HTTP requests under Albedo's network policy. Each call sends through
  [`albedo_http/buffered`](../packages/albedo_http/src/albedo_http/buffered.gleam)
  with the caller's route and Albedo's trusted roots, and formats failures.
  Callers build `buffered.Timeouts` and `buffered.Body` and read
  `buffered.Response`. `request` returns status, headers, and bytes, including
  non-2xx responses. `failure` formats status errors.
- [`sdk/settings`](../packages/albedo_sdk/src/albedo_sdk/settings.gleam) handles
  extension settings declarations, decoding, and `read_extension_section` reads
  of a named section in `extensions.json`.
- [`sdk/settings/declared`](../packages/albedo_sdk/src/albedo_sdk/settings/declared.gleam)
  maintains the registry of declared extension settings and validates their
  values. See [extension settings](#extension-settings).
- [`sdk/credentials`](../packages/albedo_sdk/src/albedo_sdk/credentials.gleam)
  handles credential recovery, persistence, notifications, `mcp_secrets`, and
  `update_section` updates to an extension-owned section. Only the sections in
  `credentials.extension_sections` (`discord`, `honcho`, `mcp`, `webhooks`) are
  writable this way, and an empty result removes the section. `accounts` and
  every other section belong to the host's credential store; `promote_section`
  is the one path that moves an extension's legacy section into
  `accounts.<section>`, in a single write. The `change` callback may update
  other sections under the reentrant settings lock, and the document is reread
  before merging so those writes survive. A nested update to a section whose
  update is already running fails before its callback runs, so the outer
  update's result is what persists. Homes match by the settings lock's absolute
  path, and an outer update whose section changed underneath it fails rather
  than overwrite that change. `promote_section` rereads the document after its
  `account` callback and refuses to promote a legacy section that callback
  changed. `replace`, `forget`, `sweep`, `staged`, `resolve`, `is_reference`,
  `unusable`, and `SecretColumn` implement
  [staged extension secrets](auth.md#staged-extension-secrets), and
  [`sdk/credential_sweeper`](../packages/albedo_sdk/src/albedo_sdk/credential_sweeper.gleam)
  runs an extension's sweep at startup and every `interval_ms` under its store.
  `text` and `lenient_text` treat missing or non-string credential fields as
  empty strings.
- [`sdk/key_accounts`](../packages/albedo_sdk/src/albedo_sdk/key_accounts.gleam)
  builds typed snapshots of profile-bound key accounts. `fast_mode` selects the
  current connection before invoking the provider's support callback, and a
  selection failure returns `FastUnknown` with the provider's error prefix. The
  callback owns model and endpoint eligibility, mode, source, and unavailable
  reasons.
- [`sdk/key_environment`](../packages/albedo_sdk/src/albedo_sdk/key_environment.gleam)
  carries the runtime's composed `KeyEnvironmentPlugin` lookups. Pass the value
  from the context you receive to key account readers. See
  [typed key accounts](auth.md#typed-key-accounts).
- [`sdk/accounts`](../packages/albedo_sdk/src/albedo_sdk/accounts.gleam)
  provides pure account pool ordering.
- [`sdk/rotation`](../packages/albedo_sdk/src/albedo_sdk/rotation.gleam) handles
  rate-limit account rotation.
- [`sdk/oauth`](../packages/albedo_sdk/src/albedo_sdk/oauth.gleam) provides
  OAuth sign-in and token helpers. Build `DeviceFlow` inside `oauth.device`'s
  start callback so runtime environment overrides are read after sealed
  declarations load. It runs a device flow through
  [`albedo_oauth/device`](../packages/albedo_oauth/src/albedo_oauth/device.gleam),
  sending through `sdk/http` and wording each failure.
- [`sdk/oauth_flows`](../packages/albedo_sdk/src/albedo_sdk/oauth_flows.gleam)
  implements the sign-in service that runs `oauth.Login` declarations. The
  daemon starts it and passes the opaque `Service` handle to its HTTP handlers.
  Extensions do not call it. See [sign-in](auth.md#sign-in).
- [`sdk/google_oauth`](../packages/albedo_sdk/src/albedo_sdk/google_oauth.gleam)
  provides shared Google token renewal.
- [`sdk/model_lists`](../packages/albedo_sdk/src/albedo_sdk/model_lists.gleam)
  provides provider model-list helpers.
- [`sdk/usage_feed`](../packages/albedo_sdk/src/albedo_sdk/usage_feed.gleam)
  defines quota sources and readings for the [usage feed](usage-feed.md).

The SDK also provides these helpers:

- [`sdk/cached_fetch`](../packages/albedo_sdk/src/albedo_sdk/cached_fetch.gleam)
  performs bounded fetches of a URL-backed cache file. It allows HTTPS, and
  plain HTTP only on loopback. `refresh` starts at most one background fetch per
  refresh key when the file is stale, while `reload` fetches immediately and
  reports the failure. A fetch commits through `commit`, a rename that a failed
  fetch never reaches, and `isolated` runs a large decode in a fresh process.
- [`sdk/credential_store`](../packages/albedo_sdk/src/albedo_sdk/credential_store.gleam)
  provides `creds.json` reads, private atomic writes of JSON documents through
  `albedo_file`, the saved account sections, and cache file age. Hold the
  settings lock from
  [`sdk/settings_store`](../packages/albedo_sdk/src/albedo_sdk/settings_store.gleam)
  across a read and the write that depends on it.
- [`sdk/settings_documents`](../packages/albedo_sdk/src/albedo_sdk/settings_documents.gleam)
  is an internal whole-document helper over `settings_store` used by host and
  SDK modules (`read`, `object`, `with_lock`, `commit_group`).
  `albedo_extension_raw_store` blocks `albedo_sdk/settings_documents` in
  extension and shared-library code, which instead uses
  `settings.read_extension_section`, `credentials.mcp_secrets`, and
  `credentials.update_section`. An extension that must keep a credential
  consistent with its own tables stages it
  ([staged extension secrets](auth.md#staged-extension-secrets)). It must not
  take `settings_store.lock` inside a writer callback. Holding the lock while
  waiting for the writer is the allowed order, which `credentials.replace` uses.
- [`sdk/host_resources`](../packages/albedo_sdk/src/albedo_sdk/host_resources.gleam)
  exposes what the host lends the SDK outside any session. That includes
  Albedo's `priv` directory, the two Python launch policies (`open_python` for a
  long-running helper port an extension reads itself, and `open_kernel_script`),
  and the CA roots Albedo's trust policy keeps, which `network_context` passes
  to every connection. See [host resources](runtime.md#host-resources).
- [`sdk/priv`](../packages/albedo_sdk/src/albedo_sdk/priv.gleam) resolves paths
  and reads files shipped in Albedo's `priv` directory as the host installed it.
  A failed read names the path and the file error, and `shipped` names a shipped
  file only when there is an installed `priv` directory.
- [`sdk/model_facts`](../packages/albedo_sdk/src/albedo_sdk/model_facts.gleam)
  loads Albedo's facts about models, merged by
  [`sdk/layered_table`](../packages/albedo_sdk/src/albedo_sdk/layered_table.gleam)
  from the shipped default, a remote copy, and local overrides.
  [`sdk/context_limits`](../packages/albedo_sdk/src/albedo_sdk/context_limits.gleam),
  [`sdk/cache_ttl`](../packages/albedo_sdk/src/albedo_sdk/cache_ttl.gleam),
  [`sdk/media_facts`](../packages/albedo_sdk/src/albedo_sdk/media_facts.gleam),
  [`sdk/reasoning_facts`](../packages/albedo_sdk/src/albedo_sdk/reasoning_facts.gleam),
  and
  [`sdk/modality_facts`](../packages/albedo_sdk/src/albedo_sdk/modality_facts.gleam)
  read its context window, prompt-cache lifetime, clip, reasoning effort, and
  input modality sections. See [model facts](model-facts.md).
- [`sdk/location`](../packages/albedo_sdk/src/albedo_sdk/location.gleam) parses,
  normalizes, and formats where a session works as a local path or
  `[user@]host:/path`. It reads nothing itself, so `label` and `to_json` take
  the ssh config lookup from their caller. See
  [locations](workspaces.md#locations).
- [`sdk/hosts`](../packages/albedo_sdk/src/albedo_sdk/hosts.gleam) defines what
  a host's probe observed, why a host is not ready (`Failure`), and the `Hosts`
  record of the `hosts` capability. Core's `ssh` and `locations` run every
  operation.
- [`sdk/worktree`](../packages/albedo_sdk/src/albedo_sdk/worktree.gleam) defines
  the worktree contract. That contract covers the provider a version-control
  extension contributes, the `Worktree` record, the `Worktrees` record of the
  `worktrees` capability, the `Origins` reads that linked groups take, and
  helpers for providers. See [worktrees](worktrees.md).
- [`sdk/capabilities`](../packages/albedo_sdk/src/albedo_sdk/capabilities.gleam)
  handles skill, instruction, and MCP preferences, their validation, and the
  precedence rule where a session's choice overrides the global default. The
  host loads them. Core's
  [`capability_preferences`](../apps/albedo/src/albedo/platform/settings/capability_preferences.gleam)
  reads `capabilities.json` and the session's saved choices, and a preparing
  extension reads its session's choices through `Preparation.preferences`.
- [`sdk/links`](../packages/albedo_sdk/src/albedo_sdk/links.gleam) provides
  read-only workspace group and origin lookups (`members`, `explicit_group`,
  `origin`, `group`) and `links.create_in` for initialising `workspace_links`.
  Each group read takes the `worktree.Origins` carried by the caller's context,
  and `links.create_in` checks
  `storage.declares_table(ledger, "workspace_links")` so only a host handle or
  an extension handle that declares `workspace_links` can create the table. See
  [linked workspaces](workspaces.md#linked-workspaces).
- [`sdk/skills/catalog`](../packages/albedo_sdk/src/albedo_sdk/skills/catalog.gleam)
  provides the Agent Skills catalog behind each session's `skills`
  configuration, with its scanner, frontmatter policy, and prompt mentions.
  `scan_at` reads project skills from the directory returned by its `readable`
  argument. See [skills](../extensions/skills/README.md).
- [`sdk/file_fingerprint`](../packages/albedo_sdk/src/albedo_sdk/file_fingerprint.gleam)
  computes a file's content fingerprint.
- [`sdk/local_command`](../packages/albedo_sdk/src/albedo_sdk/local_command.gleam)
  models a bounded local command, how it ended, and how its output is collected.
  The host runs it. Core's
  [`local_run`](../apps/albedo/src/albedo/workspace/local_run.gleam) finds the
  program on `PATH` and starts it with the usage feed's environment allowlist.
  The SDK starts no process itself.
- [`sdk/helper`](../packages/albedo_sdk/src/albedo_sdk/helper.gleam) runs Python
  helper subprocesses with explicit outcomes. `run` sends one request and
  collects the answer. `open` starts a long-running helper from the kernel's
  Python tree and returns its port, which the caller reads and closes. An
  extension uses these instead of the launch policies in `sdk/host_resources`,
  which the lint reserves for the host.
- [`sdk/renderer`](../packages/albedo_sdk/src/albedo_sdk/renderer.gleam) runs
  the optional `albedo-render` binary, collects its report lines, and deletes a
  scratch directory after each render.

### Compiler, package, and lint enforcement

The compiler and [package checks](workspace-packages.md#enforcement) enforce
extension imports. Each extension builds as a standalone package. It cannot
import daemon or host harness modules, and the package checker refuses a
dependency on Albedo or another extension. Use SDK helpers, supplied callbacks,
or context capabilities for host behavior. Shared code belongs in the
[shared libraries](#shared-extension-libraries), and provider contributions
still resolve from the active composition.

Two lint rules enforce the remaining boundaries in the commit and review
profiles:

- `albedo_extension_external` flags `@external(erlang, M, _)` unless `M` has an
  `.erl` file in the extension's package `src/`. OTP modules also violate this
  rule. Call an SDK Gleam helper instead of its native implementation, or keep
  feature-specific natives with their owner. A packaged extension's binding
  takes the package's name, `albedo_ext_<dir>_ffi`.
- `albedo_core_extension_import` checks every Gleam module in Albedo's own
  `src/`. Only the registry
  [`extensions.gleam`](../apps/albedo/src/albedo/assembly/composition/extensions.gleam)
  may import an extension's top module `albedo_ext_<dir>` to call its
  constructors. The [rule](gleam-lint.md#extension-boundary-review) rejects
  internal extension imports and bindings to extension-owned Erlang modules even
  in the registry.

The SDK also builds independently of Albedo and extensions.
[`albedo_package_external`](gleam-lint.md#package-bindings) refuses SDK bindings
to their Erlang modules. Move reusable behavior into the SDK, or have the host
supply it through a context capability. Core reaches extension behavior through
plugin contracts in the active composition.

These lint rules read Gleam source only. Core Erlang modules must not call
extension natives, and SDK and extension Erlang natives must not call
daemon-owned Erlang modules. Because no lint rule checks those Erlang calls,
check them in review.

The first four rules do not restrict SDK implementation imports or JavaScript
external bindings. The [lint profiles](gleam-lint.md#extension-boundary-review)
run the same boundary checks.

### Process-wide registration rules

Process-wide infrastructure lives where every layer can use it, in process
helpers such as
[`albedo_process`](../packages/albedo_process/src/albedo_process.gleam) in
[workspace packages](workspace-packages.md).
[`albedo_process/registry`](../packages/albedo_process/src/albedo_process/registry.gleam)
holds keyed ETS registries whose tables outlive their callers.
[`sdk/priv`](../packages/albedo_sdk/src/albedo_sdk/priv.gleam) reads Albedo's
`priv` directory from the [host resources](runtime.md#host-resources) the daemon
installed at boot. The daemon keeps its own handler registries in those tables,
each behind a typed handle in the module that owns it, such as the coordinator
in
[`session_control`](../apps/albedo/src/albedo/runtime/services/session_control.gleam)
and the state closures in
[`command_state`](../apps/albedo/src/albedo/runtime/services/command_state.gleam).
Extensions reach them only through capabilities they
[declare](#extension-capabilities) in their context, such as `control` and
`session_state`.

Do not let the SDK or an extension find a process, handler, or callback through
a process-wide registration, such as a registered name, a registry key, a
persistent term, or a named table, when it carries daemon or extension behavior.
Pass a capability or opaque handle in a context instead. The same rule covers a
process an extension starts itself. Create its handle in the `StartupPlugin`
callback and return the `extension.Started` contributions that use it, as
described in [startup plugins](plugins.md#daemon-contributions). To share a
typed service across extensions without an import or a process-wide
registration, register and look up a `peers.Key` through `Startup.peers` and
`host.Context.peers` under `Providers`
([`sdk/peers`](../packages/albedo_sdk/src/albedo_sdk/peers.gleam)).

Two kinds of state are exempt from this ban. First, the
[host resources](runtime.md#host-resources) record stays process-wide because
the host installs it once per VM for work outside any session and never changes
it. Second, caches, single-flight claims, subscriptions, and locks may stay
process-wide because they hand out no behavior.

Two checks enforce the process-wide registration rule in SDK, extension, and
workspace package code. The `albedo_process_registration` lint rule inspects
Gleam bindings and the `gleam_erlang` and `gleam_otp` naming APIs, while the
Erlang registration check scans `.erl` and `.hrl` files. Both fail on a use that
is not in the
[reviewed allow-list](../tools/lint/src/albedo_lint/registrations.gleam). Add an
entry only for a cache, single-flight claim, subscription, lock, VM-wide
setting, or handle name, and state its reason.

A handle name is a fresh name from `process.new_name` that an opaque handle
holds so its supervised process keeps one address across restarts. The handle is
the interface callers use, not enforced isolation. The name is still registered,
and any Erlang code could find it among the registered names. Do not find a
process by enumerating registered names, even by a known prefix. Test probes
under `test/` may do so to inspect a running daemon. Fix any other finding by
passing a capability or handle in a context.
[Gleam lint](gleam-lint.md#process-wide-registration-checks) describes what each
check matches.

### Workspace packages

General BEAM helpers live in
[workspace packages](workspace-packages.md#current-packages) under `packages/`.
They sit below `albedo_sdk` and import nothing from Albedo or extensions.
Extensions, the SDK, and the daemon import their Gleam APIs directly.

Use these workspace packages for shared operations:

- Read clocks through `albedo_clock` (scaled for tests, see
  [clocks](runtime.md#clocks)).
- Slice text by scalar through `albedo_bytes/scalars`.
- Parse strict JSON through `albedo_json`.
- Open outbound HTTP connections via
  [`network_context.connection_options()`](../packages/albedo_sdk/src/albedo_sdk/network_context.gleam).
- Save extension settings through `sdk/settings` rather than
  `albedo_file/journal` directly.
- Use `albedo_model` and `sdk/image` for provider types and image validation.

See [workspace packages](workspace-packages.md#current-packages) for each
package's modules and contracts.

## Extension storage

Each extension declares the tables it creates in the `tables` field of its
[`extension.Extension`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam).
Write the list as a `pub const tables: List(String)` of string literals in a
Gleam module under the extension's directory, and pass that constant to the
constructor. The lint reads the constant, not the constructor call. Extensions
in the same directory, such as `lcm` and `lcm-memory`, share the directory's
declaration. List only tables that a `CREATE TABLE` in that directory makes, or
tables in a [shared library](#shared-library-tables) whose tables the directory
owns and whose `tables` constant the extension passes. Listing a core table in
`tables` produces a lint finding rather than granting write access. See
[Gleam lint](gleam-lint.md#extension-storage-rules) for the two tables allowed
explicitly.

Core tables belong to the daemon, not to an extension. Those tables include
`sessions`, `session_family`, `mail`, `transcript`, `transfer_occurrences`,
`session_extensions`, and the other tables the daemon creates. Extension SQL
names only the extension's own tables. Read or change a core table through a
typed core or SDK operation that takes the extension's handle, never through
extension SQL. Those operations enforce the capability and session rules
([extension capabilities](#extension-capabilities)), which no lint rule can
check in SQL. For example, an extension data migration moves sessions' choices
for approved renames through `context.rename_migrated_choices()`, which calls
the host-only `extension.rename_session_choices` helper that owns the write to
`session_extensions`. Reach another extension's tables through the
[shared library](#shared-library-tables) that owns them.

The typed core reads that extensions use are:

- [`sdk/sessions`](../packages/albedo_sdk/src/albedo_sdk/sessions.gleam) reads a
  session's `names`, given name, family name, and title (`label` returns the
  name that agents and `family.name_of` use), `standing` (importing or moved),
  batch `importing`, `describe` (names and workspace), and discovery reads
  (`find`, `all`, `occupied`).
- [`sdk/history`](../packages/albedo_sdk/src/albedo_sdk/history.gleam) provides,
  besides standard history reads, `conversation_page` for bounded pages of
  identified human submissions and visible assistant replies, `seqs` for a page
  of a session's transcript rows, `spans` for when ranges of rows were written,
  and `context_use` for a session's pin and the prompt tokens of its latest
  request.
- [`sdk/mail`](../packages/albedo_sdk/src/albedo_sdk/mail.gleam) provides
  `statuses_in` for the letters an extension posted by ID, `queued_in` for
  letters still waiting for sessions, `undelivered_in` and `delivered_in` for a
  page of letters filed under one grouping (`input.Filed`), `file_in` to assign
  a grouping key to earlier unkeyed letters, and `requested` for whom a session
  asked for work.
- [`sdk/transfer`](../packages/albedo_sdk/src/albedo_sdk/transfer.gleam)
  provides `occurred_in`, which checks an occurrence that a session's previous
  daemon ran after its export.
- [`follow.Forked`](../packages/albedo_sdk/src/albedo_sdk/follow.gleam) carries
  the branch's copied rows as `branch_seqs`, so a follower maps source rows to
  their copies without reading the transcript.

A read whose name ends in `_in` takes the caller's connection as well as its
handle, so it runs inside the caller's transaction or read snapshot alongside
the extension's own reads. Where a feature once filtered its own rows by a core
fact in one SQL statement, it now reads its rows and asks the typed read about
the sessions or letters they name.

Keep that split bounded. Ask about the rows of one page, or about the letters
waiting for sessions (`mail.pending_limit` bounds that set), rather than about
every row an extension ever kept. Do not filter a page by a core fact by walking
the extension's history in Gleam. Page from the side whose index the filter
selects, just as webhooks' receipts page the letters filed under their hook in
the requested state.

A grouping can live in a column the table already has, as `input.Filed` stores
it in the letter's key. Keep local bookkeeping that should not travel in a table
that transfers omit, such as webhooks' `webhook_upgrades` table. Adding a column
to a carried table is allowed. Moves are supported only from an older daemon to
a newer one, and staging refuses a move to an older daemon whose tables lack the
column. See [moves between versions](workspaces.md#moves-between-versions).

Settle an owner's imported rows in its transfer adapter's `activate` callback,
which runs as the import goes live. `schedule` reads every due job and leaves
out any importing session's jobs, so neither those jobs nor jobs left due by a
tick crowd out other sessions.

The host gives each extension a
[`storage.Storage`](../packages/albedo_sdk/src/albedo_sdk/storage.gleam) handle
that carries the shared store, the extension's name, its declared tables, and
its declared capabilities. `extension.storage_of` builds it. No plugin variant
hands an extension the raw store. Contexts and callbacks receive the handle or a
connection according to their role:

- Contexts that carry the handle in a `storage` field are `Setup`, `Startup`,
  `Daemon`, `Preparation`, `ModelContext`, the tool `Context`, `host.Context`,
  `hook.Context`, `compaction.Context`, `web_search.Query`,
  `transfer.BindingsContext`, `transfer.Activation`, `DataMigrationContext`, and
  the `extension.Sidebar` passed to `GlancePlugin`.
- Callbacks that receive the handle directly are `SchedulePlugin`, `FoldPlugin`,
  and `extension.storage_initialise`.
- Callbacks that receive a connection directly and need no handle are
  `CleanPlugin`, `SchemaMigration`, and `Due.advance`. `FollowPlugin` receives
  `follow.Context`, which carries `db` (the transaction's connection) and
  `origins` (`worktree.Origins`).
- Transfer adapter callbacks `disarm`, `occurrences`, and `refuse` take the
  handle directly, while `activate` reads it from `transfer.Activation`.

When the host builds one context before it knows which extension receives it, it
fills `storage` with `extension.unscoped`, which names no extension and no
tables. The host replaces it before an extension's callback runs:

- `composition.tools`, `composition.tool`, and `composition.routes` wrap each
  extension's tools and routes, so one `host.Context` per composition reaches
  each route with its own extension's handle bound to the calling session. They
  wrap when read, not in `composition.compose`. The composition is copied
  between processes, and a stored wrapper copied its handle once per closure,
  about 18 KB per idle session. `composition.definitions` reads tool definitions
  without wrapping, and `composition.tool` wraps only the tool a call names.
- `composition.commands` and `composition.command_entries` bind each declared
  `command.Command(command.Invocation)` with `extension.scoped_commands` into
  the `command.Command(command.Context)` the dispatchers run. Each call turns
  the handle-free `command.Context` the host built into a `command.Invocation`
  that carries the command's extension's handle, bound to the context's session,
  as `storage`. A `command.Context`, such as `host.Context.session_state`,
  carries no handle, and the types keep a command from running without one. Read
  the handle from the invocation instead of capturing one in a command. A
  captured handle is copied with every copy of the composition (skills' load
  recorder cost about 16 KB per idle session).
- `composition.hooks` gives each hook, from a `HookPlugin` or a managed
  contribution, a `hook.Context` that carries its extension's handle bound to
  the session it asks for, built by `extension.hook_context` when the hooks are
  read. Read it there instead of capturing one in the hook (agents' hook cost
  about 0.3 KB per idle session). See [hook context](hooks.md#hook-context).
- `extension.service` scopes the `Daemon` its handler receives.
- `extension.upstream`, `fast_mode`, `tiers`, `cyber_catalog`, and
  `cyber_access` scope the `ModelContext` for the provider they ask. Profile
  listings use the saved protocol and request access facts only from a provider
  that declares `CyberCatalogPlugin`. Child model filtering asks
  `CyberAccessPlugin` and excludes models without a matching callback.
- `extension.compaction` and `extension.notes` scope the `compaction.Context`.
- `extension.searches` scopes each provider's `web_search.Query`, while
  `extension.session_searches` scopes kernel web search callbacks to the bound
  kernel session with `session_storage_of` and rejects any mismatched
  `query.session`.
- `extension.finders` scopes the `ModelContext` of each saved profile it lists,
  and runs its calls through that profile's network route.
- `extension.transfers` scopes each adapter's `BindingsContext`, its
  `Activation`, and the handle its `disarm`, `occurrences`, and `refuse`
  receive, and gates the inbox in the `Activation`. The daemon passes them
  `extension.unscoped`.
- `extension.install` builds each extension's `Setup` and `Startup`.

Keep each extension's SQL, generated query bindings, schema, and migrations in
its own package under its namespace. Only shared execution belongs in the SDK
and tooling. Keep query files under the owning module's `sql/` directory and the
generated modules under the extension's `generated/sql/` directory. Pass a
generated schema script to `extension.schema_initialise` when installation only
needs that script.

Use [`sdk/storage`](../packages/albedo_sdk/src/albedo_sdk/storage.gleam) to
schedule generated queries on the extension's handle. Pass a query with `db: _`
to `storage.reading` or `storage.writing` for a single operation. Generated
reads and statements with `RETURNING` return a list. A query that selects one
column returns that column's values unless it names a row type. Generated writes
without `RETURNING` return `Nil`. Both return the SQLite error message on
failure. On a connection already supplied by a callback, call the generated
query directly. Use one `storage.snapshot` for related reads that must see the
same state, and one `storage.transaction` on the writer for changes that must
commit together. Follow the
[database access rule](contributing.md#use-marmot-for-database-access) when
migrating existing raw SQL callers.

Typed core and SDK operations take the handle itself, such as `sdk/history`,
`sdk/family`, `sdk/search`, `sdk/links`, `worktree`, `kernel/journal`, an
`input.Inbox` callback, or a `mail.Letters` read. Pass them the handle from your
context. Core owns the tables those operations touch
([core table operations](#core-table-operations)), and the functions listed by
`capability.functions` check the handle's declared capabilities
([extension capabilities](#extension-capabilities)). No extension code holds the
raw store. Core code that holds the store passes `storage.host(store)`, a handle
with no extension, no tables, and every capability. Do not call `storage.new`,
`storage.host`, `storage.grant`, `storage.declare`, `storage.bind`,
`storage.ledger`, `storage.core`, `storage.require_host`, or
`storage.reads_any_session_or_bound` from an extension.

A table keyed by session references `sessions(id)` with `ON DELETE CASCADE`, and
session deletion removes its rows. For rows a cascade cannot reach, register a
generated query or a callback that calls owner-local generated queries in
`CleanPlugin`. The host runs it on the session deletion transaction's
connection, for every installed extension, so skip a table that does not exist
yet. See [database access](contributing.md#use-marmot-for-database-access).
Register owner-local generated migration scripts with `SchemaMigration`, and
keep any required ordering and backfill in the owning migration callback.

Nothing parses query SQL to check its table scope at run time, though
`storage.declares_table` checks declared tables at run time for operations such
as `links.create_in`. The connection a callback receives is the shared writer's
or a reader's. Two lint rules enforce the contract in extension code:

- `albedo_extension_raw_store` flags imports of internal and generated SDK
  modules (`albedo_sdk/store`, `albedo_sdk/core_tables`,
  `albedo_sdk/extension/*`, `albedo_sdk/oauth_flows`, `albedo_sdk/helper_trace`,
  `albedo_sdk/observation`, `albedo_sdk/published_defaults`,
  `albedo_sdk/settings_documents`, and `albedo_sdk/generated/sql/*`), host-only
  functions in the storage, peer, credential, settings, migration, host resource
  and extension modules, raw-connection data functions
  (`albedo_sdk/images.{read_in,store_images,insert}` and
  `albedo_sdk/follow.apply`), and `storage.owned_by` outside a shared library.
  See [raw store access](gleam-lint.md#raw-store-access) for the full list.
- `albedo_table_ownership` flags SQL that names another extension's created
  table. It also flags SQL that names a table the extension does not declare,
  including one it creates. SQLite's `sqlite_` schema tables, `pragma_`
  functions, `json_each`, and `json_tree` are exempt. Core tables are not
  exempt. Read them through the typed operations above. The rule also flags a
  `tables` entry the extension does not create, and SQL in an SDK module that
  names a core table ([core table operations](#core-table-operations)).

### Host-only runtime gates

The SDK also enforces host boundaries at run time when a caller passes a
`storage.Storage` handle to host entry points:

- **Handle gates in `sdk/storage`.** `storage.require_host(storage, operation)`
  returns `Ok(Nil)` only for a host handle (`Host`), and returns
  `Error("<ext> cannot call host-only <operation>")` for a declared extension
  handle (`Declared`). `storage.reads_any_session_or_bound(storage, wanted)`
  allows a host handle, any session-bound extension handle, or an unbound
  extension handle declaring `wanted`, returning `capability.refusal` otherwise.
  `storage.declares_table(storage, table)` returns `True` for a host handle or
  an extension handle whose `tables` list includes `table`.
  [`links.create_in`](../packages/albedo_sdk/src/albedo_sdk/links.gleam) uses it
  so only the host or an extension declaring `workspace_links` can create that
  table.
- **Host dispatchers and extractors in `sdk/extension`.** `extension.install`
  checks `storage.require_host` on `host.storage` before initialising
  `session_extensions` or running setup and startup callbacks.
  `extension.transfers` gates every adapter callback (`bindings`, `disarm`,
  `occurrences`, `refuse`, and `activate`) with `storage.require_host` before
  rescoping the handle. `extension.compaction` and `extension.notes` gate
  `project` and `compact` with `storage.require_host` on `context.storage`
  before binding the extension's session handle. `extension.service` gates its
  returned `Service.handle` with `storage.require_host` on `daemon.storage`,
  returning an HTTP `403` plain-text refusal when called with an extension
  handle. `extension.fast_mode`, `extension.tiers`, `extension.cyber_catalog`,
  `extension.cyber_access`, and `extension.upstream` gate `context.storage` with
  `storage.require_host` (`fast_mode` returns `FastUnknown(reason)`, `tiers`
  returns `TiersUnknown(reason)`, and the other three return `Error(reason)`).
- **Session choice renames.**
  `extension.rename_session_choices(ledger, former, name)` is host-only
  (`storage.require_host`), requires non-empty distinct names, and is blocked in
  extensions by `albedo_extension_raw_store`. During `extension.migrate`, a
  `DataMigration` moves session choices through
  `context.rename_migrated_choices()`, which runs only approved renames (`"lcm"`
  to `"coding-lcm"`) on the host handle and rejects other extensions.
- **Image writes and connection reads in `sdk/images`.** `images.store_images`,
  `images.insert`, and `images.read_in` all require a host handle via
  `storage.require_host` on `ledger`, and `albedo_extension_raw_store` blocks
  all three in extension and shared-library code.

### Core table operations

Core keeps the schema, migrations, and statements of its own tables. The SDK
modules that read or change them hold no SQL on them. Each one checks the
handle's capabilities and its session rule, runs its own logic, and calls typed
operations that core injects.
[`sdk/core_tables`](../packages/albedo_sdk/src/albedo_sdk/core_tables.gleam)
defines the contract, with one record of operations per area gathered in
`core_tables.Tables`. Core implements each area's record next to that area's
schema, and
[`storage/core_store`](../apps/albedo/src/albedo/runtime/services/core_store.gleam)
gathers them:

- `Sessions`
  ([`storage/session_rows`](../apps/albedo/src/albedo/records/storage/sessions/session_rows.gleam))
  provides the reads of `sdk/sessions` on the `sessions` table (`Names`,
  `Summary`, and `Standing`), along with the session reads of `sdk/history`
  (`info`, `listing`, `acp_marker`, and `context_use`). `Names`, `Summary`,
  `Standing`, and `ContextUse` are typed in
  [`sdk/session_info`](../packages/albedo_sdk/src/albedo_sdk/session_info.gleam)
  below the store, and `sdk/sessions` names its types by alias.
- `Family`
  ([`session/family`](../apps/albedo/src/albedo/records/storage/sessions/family.gleam))
  owns the `session_family` and `family_remote` tables and the family columns of
  `sessions`, and provides the reads and writes of `sdk/family`.
- `Transcript`
  ([`storage/transcript_rows`](../apps/albedo/src/albedo/records/storage/transcript/transcript_rows.gleam))
  provides the reads of `sdk/history` and `sdk/search` on `transcript`,
  `continuation_markers`, and the `transcript_text` index. A search pages
  through `core_tables.Window` values, and core returns each window's `Hits`.
- `Mail`
  ([`storage/mail`](../apps/albedo/src/albedo/records/storage/mail.gleam))
  provides the reads of `sdk/mail` on the `mail` table and `file_in`'s write.
  `mail.Status` names `core_tables.Status`.
- `Images`
  ([`storage/images`](../apps/albedo/src/albedo/records/storage/images.gleam))
  provides the payload reads and inserts of `sdk/images` on the `images` table.
  Core's own writes, such as `images.externalize`, use the same insertion.
- `Requests`
  ([`storage/requests`](../apps/albedo/src/albedo/records/storage/requests.gleam))
  provides the reads of `sdk/request_history` on `provider_requests`, and its
  `last_turn` selects the turn through the same statement.
  `request_history.LastTurn` names `core_tables.LastTurn`.
- `Transfers`
  ([`transfer/transfers`](../apps/albedo/src/albedo/records/transfer/transfers.gleam))
  provides the read of `transfer.occurred_in` on `transfer_occurrences`. It
  returns the recorded detail, and `sdk/transfer` builds the `Occurrence`.

The operations reach SDK code through the storage handle, so there is one path.
The host starts the store with the record
(`store.start(path, configure, tables)`), and every handle on that store reaches
it with `storage.core`. Only the host and the SDK call `storage.core`. An
extension calls the SDK functions, which check its capabilities first, and the
`albedo_extension_raw_store` lint rule refuses `storage.core` in extension code.

Every operation takes the connection it runs on. An SDK function that runs
several statements in one read snapshot or transaction still opens it once and
passes the same connection to each operation, and an `_in` function passes the
caller's connection on. A function that reads or writes outside a snapshot runs
its operation with `storage.reading` or `storage.writing`, which return
`the store stopped` once the store has closed.

To read or change a core table from the SDK, add an operation to the area's
record and implement it next to the table's schema. Do not add SQL on a core
table to an SDK module. The `albedo_table_ownership` lint rule flags it
([Gleam lint](gleam-lint.md#extension-storage-rules)). SQL in the SDK on the
SDK's own tables, such as `session_extensions`, `breaking_migrations`, and
`workspace_links`, stays there, as does an extension's SQL on its own tables
through `storage`. A test that starts a store passes `core_store.tables()`, so a
test of these SDK functions runs where core is available.

### Migrations

An extension changes its stored data with a `MigrationPlugin`. Both variants of
[`extension.Migration`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
take a `name` and a
[`migration.Compatibility`](../packages/albedo_sdk/src/albedo_sdk/migration.gleam):

- `SchemaMigration(name, compatibility, apply)` runs on a connection right after
  the extension's initialiser, at every startup. Make `apply` idempotent.
  Register a generated column batch with
  `extension.column_migration(name, compatibility, apply)` when the migration
  only adds the columns. If added columns require a backfill, use their returned
  names in the schema migration callback on the same connection.
- `DataMigration(name, compatibility, run)` runs after core data migrations with
  a `DataMigrationContext` holding `storage` (the extension's handle), `home`
  (the daemon home path), `backup` (the pre-upgrade backup path), `origins`
  (`worktree.Origins`), `rename_migrated_choices`
  (`fn() -> Result(Int, String)`), which runs only approved session choice
  renames (`"lcm"` to `"coding-lcm"`), and `transcript_seq_from`
  (`fn(sqlight.Connection, String, Int) -> Result(Option(Int), String)`), which
  runs only for approved extensions (`"lcm-memory"`) so its startup migration
  can check transcript row ownership in one transaction without holding runtime
  `History` authority. It returns the rows it rewrote.

Mark a migration `Breaking` when a build without it would misread or lose the
extension's data, for example after a rename or a format rewrite. The host
records a breaking migration's name in the home before it writes, and a build
that does not know the name refuses that home. Prefix the name with the
extension's name and never change it. When you remove a breaking migration, or
the extension that declares it, add its name to `migrations.retired`. See
[downgrades](migrations.md#downgrades).

### Shared library tables

A [shared library](#shared-extension-libraries) runs its SQL under the handle of
the extension that owns its tables, even when another extension calls it. The
library declares a `storage.Owner` with `storage.owned_by`, from the owning
extension's name and the library's `tables` constant. That owning extension
passes the same `tables` constant as its own `tables` and creates them in its
`initialise`.

Functions in the shared library run their SQL under
`storage.as_owner(caller, owner, session)`. An extension that calls the library
declares that owner with `extension.FeaturePlugin(library.owner())`, and
`extension.storage_of` grants the extension's handle each owner it declares.
`as_owner` returns a handle scoped to the owner's name and tables when the
caller declares the owner, or the caller's own handle when the caller is the
owner. It returns an error otherwise, so a setup that calls an undeclared
owner's library quarantines its extension. The grant does not limit SQL at run
time.

`session` names the session whose data the call reads or writes. `as_owner`
applies the same rule to it as the SDK history reads
([extension capabilities](#extension-capabilities)). A handle bound to that
session, or a host handle, passes. Any other handle passes only when its
extension declares `History`, because the owner's handle would otherwise read
another session's rows for any caller. Pass `Some(session)` from every library
function keyed by a session, and pass the session that holds the row from a
function keyed by a session row such as an LCM node. Pass `None` only for work
on no session's data, such as `initialise`.

- [`albedo_rolling`](../packages/albedo_rolling/src/albedo_rolling.gleam)
  declares `rolling.owner()`, owned by `rolling`. Its strategy and `initialise`
  read and write `rolling_compaction_state` under rolling's handle.
  `snapcompact` and `snapcompact-memory` declare it, because the text fallback
  and their setup use rolling's strategy and table.
- [`albedo_lcm/graph`](../packages/albedo_lcm/src/albedo_lcm/graph.gleam)
  declares `graph.owner()`, owned by `lcm-memory`. Every graph function that
  takes a handle runs under it, including those
  [`albedo_lcm`](../packages/albedo_lcm/src/albedo_lcm.gleam) calls.
  `coding-lcm` and `persistent-agent` declare it. Bulk cross-session repair
  (`graph.repair_row_references`) is restricted to `lcm-memory`'s own handle.
- [`albedo_questions/ledger`](../packages/albedo_questions/src/albedo_questions/ledger.gleam)
  declares `ledger.owner()`, owned by `questions`. `discord` declares it to read
  and settle the sets its cards show. A function keyed by a session runs under
  that session, and the owner's own unbound handle passes for its HTTP service.
  A function keyed by a set's id passes `None`, because the caller cannot name
  the session before the row is read: holding the id is what admits the call.
- [`albedo_models_dev`](../packages/albedo_models_dev/src/albedo_models_dev.gleam)
  touches no tables, so it declares no owner.

The table rules treat a library's SQL and `tables` as belonging to the owning
extension directory, which the lint's
[`layout.library_tables`](../tools/lint/src/albedo_lint/layout.gleam) names, so
table names and schemas stay where they were and stored data needs no migration.
A library that owns no tables names none.

Pass a library function the handle from your context. Do not build a handle for
the owner, and do not reach the owner's tables through the raw store. A new
library that touches tables declares an owner the same way, names its owning
directory in `layout.library_tables`, and requires each calling extension to
declare a `FeaturePlugin`.

### No storage baseline

Every extension declares its tables and runs its SQL through its handle, so both
storage rules apply to all extension code without exceptions. There is no
baseline to add a finding to. Fix a new finding by declaring the table, by
moving the SQL behind the handle, or by reading or changing the core table
through a typed core or SDK operation, adding one where none exists. See
[Gleam lint](gleam-lint.md#extension-storage-rules) for what the rules match.

### Selection grants

An extension that exports a session can bind to its own explicit selection with
`selection.acquire_grant_in` and recheck it with `selection.grant_in`. Both
require `Selection`, and reading another session's grant also requires
`Sessions`. The opaque token changes after a disable or return to inheritance.
The SDK owns the grant table and revokes tokens in the same transaction as the
choice. Global defaults confer no explicit grant.

Use `effective_grant_in` and `acquire_effective_grant_in` for deliveries
authorized by the daemon default or an explicit choice. Call them inside
`selection.with_effective_default`, which reads the published default on the
writer, passes it to your callback, and commits any revocations before your
callback starts its transaction. A session choice takes precedence. Equivalent
enabled choices keep the same token. Disabling the effective selection revokes
it, so an earlier delivery cannot reuse it after re-enrollment.

## Extension capabilities

Some context fields carry authority beyond an extension's own session data, such
as posting to any session, controlling sessions, reaching other daemons, or
calling other extensions' providers. These fields are capabilities.

Each extension declares the capabilities its code uses in the `uses` field of
its
[`extension.Extension`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam).
Write the list as a constant of
[`capability.Capability`](../packages/albedo_sdk/src/albedo_sdk/capability.gleam)
constructors in a Gleam module under the extension's directory, and pass that
constant to the constructor as `uses:`, `uses: editor_uses`, or
`uses: module.uses`. An extension that uses no capability passes `uses: []`.
Each constructor has its own declaration, even where several extensions share a
directory and its [`tables`](#extension-storage). `editor-mcp` passes
`editor_uses` and `mcp` passes `uses`, both
`[EditorOverlay, Inbox, KernelEvents, Providers, Selection, Sessions]`, and an
extension with no capabilities passes `uses: []`. Set `uses` only in the
constructor. A record update such as
`extension.Extension(..bundled, plugins: ...)` keeps its record's declaration.

<!-- BEGIN GENERATED capabilities -->
<!-- prettier-ignore -->
| Capability | Context fields |
| --- | --- |
| `CellMedia` | `host.Context.stage_media` |
| `EditorOverlay` | `extension.Preparation.editor_overlay`, `extension.Startup.editor_servers` with `Sessions` |
| `Hosts` | `extension.Daemon.hosts`, `extension.Preparation.hosts` |
| `Inbox` | `host.Context.inbox`, `extension.Daemon.inbox`, `extension.Startup.inbox`, `extension.Setup.inbox`, `transfer.Activation.inbox` |
| `Intake` | `host.Context.intake_port`, `extension.Daemon.intake_port`, `extension.Preparation.intake_port`, `transfer.BindingsContext.intake_url`, `command.Invocation.intake_port` |
| `Invalidate` | `host.Context.invalidate`, `extension.Daemon.invalidate`, `extension.Startup.invalidate`, `command.Invocation.invalidate` |
| `KernelEvents` | `extension.Startup.kernel_events` with `Sessions` |
| `KernelJobs` | `extension.Daemon.kernel_jobs` |
| `KernelResources` | `host.Context.kernel_resources` with `Sessions` |
| `LocalAgents` | `extension.Daemon.local_agents` |
| `Mail` | `host.Context.letters`, `host.Context.send_mail`, `extension.Preparation.letters` |
| `Models` | `extension.Daemon.models`, `extension.Daemon.efforts`, `extension.Daemon.model_info`, `extension.Daemon.chats` |
| `Providers` | `host.Context.searches`, `host.Context.finders`, `host.Context.imagegens`, `host.Context.peers`, `extension.Daemon.searches`, `extension.Daemon.finders`, `extension.Startup.peers` |
| `Remote` | `host.Context.correspondents`, `host.Context.ask_moved`, `extension.Daemon.tell_refused`, `extension.Daemon.moved_host` |
| `Selection` | `extension.Startup.selection`, `command.Invocation.selection` |
| `SessionControl` | `host.Context.control`, `extension.Daemon.control` |
| `SessionState` | `host.Context.session_state`, `extension.Daemon.session_state` |
| `Sessions` | `host.Context.worktrees` with `Worktrees`, `host.Context.kernel_resources` with `KernelResources`, `extension.Daemon.sessions`, `extension.Daemon.linked_summaries`, `extension.Daemon.worktrees` with `Worktrees`, `extension.Preparation.worktrees` with `Worktrees`, `extension.Startup.kernel_events` with `KernelEvents`, `extension.Startup.editor_servers` with `EditorOverlay` |
| `ShellOutput` | `host.Context.read_shell_output` |
| `Upstream` | `extension.Daemon.upstream` |
| `Worktrees` | `host.Context.worktrees` with `Sessions`, `extension.Daemon.worktrees` with `Sessions`, `extension.Preparation.worktrees` with `Sessions` |

<!-- END GENERATED capabilities -->

`History` and `Correspondence` have no context field. They let the SDK read
another session's history and read or change another session's letters
([cross-session reads](#cross-session-history-and-correspondence)).
`host.Context.stage_media` stages media only for the calling session's cell. The
`command.Context` that `session_state` supplies has its own `intake_port`, which
also needs `Intake`.

`capability.fields` in
[`sdk/capability`](../packages/albedo_sdk/src/albedo_sdk/capability.gleam) is
the source of this table. To regenerate it, run
`python3 test/checks/generate.py capabilities` inside `nix develop`. The host
gate denies those exact fields, and the lint rule reads the constant from
source.
[`extension_capability_test`](../apps/albedo/test/albedo/assembly/composition/extension_capability_test.gleam)
keeps its own copy of this section's rules, written by hand. It runs every host
call the section names, including each capability field, listed function, and
`command.StateOp`, once for each capability left out, and fails when
`capability.fields` or the function lists name a call its copy does not. The
lint also reads the SDK's constructors from source to learn where the host calls
extension code with a context.

Every other context field is plain data that the host always passes:

- session IDs, the workspace, the daemon home, the storage handle, and the
  preparation owner
- the tool context's kernel and image limits
- `host.Context.progress`, which is bound to the calling session
- the worktree `origins` on `host.Context`, `Preparation`, `Daemon`,
  `extension.Sidebar`, `DataMigrationContext`, and `follow.Context`
- a preparation's `preferences`, `project_files`, and `instructions`, which read
  the session's own data

`ModelContext`, `compaction.Context`, `web_search.Query`, and `hook.Context`
carry no capability.

### Runtime capability gates

The host gates capabilities where it scopes `storage`. `extension.scoped` (used
by `composition.tools`, `composition.tool`, and `composition.routes`) scopes
`peers` and gates each extension's routes, `extension.scoped_commands` gates
each call's `command.Invocation`, `extension.service` gates its `Daemon`,
`composition.prepare` gates its `Preparation`, `extension.install` scopes
`peers` and gates its `Setup` and `Startup`, and `extension.transfers` gates
each adapter's `BindingsContext` and `Activation`.

When an extension does not declare a capability, the host replaces that field
with a stand-in of the same type:

- Operations returning a `Result` return
  `Error("<extension> does not declare <capability>")`. The inbox's `post` and
  `post_in` return `input.Failed` with that text, `intake_port` returns
  `Error(Nil)` as it does while the listener is down, and job book reads return
  `Unavailable` with that text. `Daemon.sessions` and `Daemon.moved_host` return
  the refusal as an error.
- `Daemon.models`, the reader `Daemon.efforts` returns, and the selection's
  `raised_caps` return an empty list, and `Daemon.linked_summaries` returns an
  empty dictionary. `Daemon.chats`, `session_allows`, `enabled_by_default`,
  `session_enabled`, `session_enabled_in`, `deliverable`, and `deliverable_in`
  return `False`. `invalidate` and `tell_refused` do nothing. `intake_url`,
  `Startup.editor_servers`, and the reader `Daemon.model_info` returns answer
  `None`.
- On `host.Context`, a denied `Providers` capability passes empty lists for
  `searches` and `imagegens` without logging because reading a list calls
  nothing. On `Startup.peers` and `host.Context.peers`, a denied `Providers`
  capability passes `peers.denied`, whose `register` returns the refusal error,
  whose `lookup_status` logs the refusal once per hour and returns
  `Unavailable`, and whose `lookup` therefore logs once per hour and returns
  `None`.
- A denied `worktrees` capability (missing `Worktrees` or `Sessions`) returns
  the refusal on every operation, except that `for_session` and
  `running_occupant` return `None` and `for_sessions` returns an empty
  dictionary.
- A denied `hosts` capability reports every host as `unreachable` with the
  refusal as its detail, and returns the refusal from `exists` and `workspace`.

The first denied call for each extension and capability within an hour logs a
warning that names both. A denied provider list logs nothing because reading a
list calls nothing. Extensions that declare what they use see the host's values
unchanged.

### Peer service registry

The runtime starts one unnamed peer registry actor per runtime with
[`peers.start(installed)`](../packages/albedo_sdk/src/albedo_sdk/peers.gleam)
and registers its stop callback with `storage.stop_before_close`. Passing
`installed` lets lookups distinguish a missing publisher from one that has not
registered yet. The host exposes this `peers.Peers` handle on `Startup.peers`
and `host.Context.peers`, both gated under `capability.Providers`.

Each service is identified by an opaque `peers.Key(id, publisher, consumers)`,
such as `peers.discord_memory()` (publisher `"honcho"`, consumer `"discord"`),
`peers.discord_gateway()` (publisher `"discord"`, consumer `"honcho"`), and
`peers.mcp_listeners()` (publisher `"mcp"`, consumer `"editor-mcp"`).
`DiscordMemory.prepare` runs before Discord enters its writer and reads the
settings memory capture needs. The capture function it returns runs inside the
writer and must not read settings. `peers.register` succeeds only on a scoped
handle whose owner equals `key.publisher` and remains active.
`peers.lookup_status` returns `peers.Status`:

- `Present(service)` when the caller is `"host"` (unscoped) or an active
  extension listed in `key.consumers`, startup has settled, and the publisher
  registered and survived quarantine
- `NotInstalled` when `key.publisher` is not in `installed`
- `Starting` when `key.publisher` is installed and startup has not settled,
  whether or not it has registered yet
- `Unavailable` when startup settled without an entry or when the caller is
  unauthorized or inactive

`peers.lookup` maps `Present(service)` to `Some(service)` and every other
`Status` to `None`.

`peers.settlement` tells a scoped handle whether its own extension survived
startup: `Pending` until the host settles the active set (or while the registry
does not answer), then `Active` or `Inactive` (quarantined, or the registry has
stopped). A startup worker that acts on outside input should wait for `Active`,
because the host can quarantine an extension after its startup already ran.

During `extension.install`, the host wraps `host.peers` with
`peers.scope(host.peers, extension.name)` before gating `Startup`, so
`peers.register` tags each entry with its publisher. Registrations made before
startup settles stay staged and invisible to lookups, so a consumer cannot
obtain, and keep, a callback from a publisher that later fails startup. After
startup plugins finish and dependency or conflict quarantine cascades settle,
`extension.install` calls `peers.retain(host.peers, active_names)` to update the
active extension list, mark startup settled, publish staged registrations owned
by active extensions, and drop those owned by quarantined ones. Consumers that
act on external input before then must wait for their peer to leave `Starting`;
the Discord gateway starts no bot until it does
([Discord extension](../extensions/discord/README.md)). `retain` is a no-op on
scoped handles. Registry calls go through `actor_call.try_call`, so a registry
stopping concurrently answers `Unavailable` or a registration error instead of
crashing the caller. During route dispatch, `extension.scoped` wraps
`context.peers` with `peers.scope(context.peers, extension.name)` before calling
`gate_host`. `peers.start`, `peers.empty`, `peers.denied`, `peers.scope`, and
`peers.retain` are host-only and blocked in extension and shared-library code by
`albedo_extension_raw_store`, while `peers.register`, `peers.lookup`, and
`peers.lookup_status` stay allowed.

### Capability-checked SDK functions

Typed SDK operations take the storage handle, and several act beyond the
caller's own data. `capability.functions` lists them with the capability whose
authority they grant. Under the `Sessions` rule, any function returning the ID
of a session other than one its caller passed in requires `Sessions`:

- **Listings.** `history.sessions`, `search.candidates`, `family.children`,
  `resources.recorded_kernels`, `sessions.all`, and `mail.requested` list
  sessions. Because `kernel_resources.recorded` calls `recorded_kernels` with
  the extension's handle, it needs `Sessions` besides `KernelResources`.
- **Name lookups.** `family.resolve`, `family.locate`, `family.remote`, and
  `sessions.find` resolve a name to a session ID.
- **Related sessions.** `family.get` (parent ID) and `family.started_by` return
  a related session's ID.
- **Worktree sessions.** Core's `worktree.get`, `for_session`, `for_workspace`,
  `list`, `remove`, and `running_occupant` return the session a worktree records
  or runs. Because extensions call them through the `worktrees` capability with
  their own handle, that field needs `Sessions` as well as `Worktrees`.

`sessions.occupied` returns no ID, yet it reveals whether any session works in a
workspace, so it requires `Sessions` too. `family.set_role` and
`family.set_verifier` change another session's family row, so they require
`SessionControl`. `images.reader` and `history.read_input` are also in
`capability.functions` under `History` (`storage.permit`) because reading
arbitrary image payloads by hash or unpacking arbitrary input payloads is not
scoped to one session.

Several functions require multiple capabilities. `search.candidates` requires
both `Sessions` and `History` because it finds other sessions by what their
messages say. `mail.requested` requires `Mail` and `Sessions` because it reads a
session's letters and returns their recipients. `mail.statuses_in`, `queued_in`,
`undelivered_in`, `delivered_in`, and `file_in` read or file letters in the
inbox, so they require `Inbox` (which posts them). Any function listed more than
once needs every listed capability, and these mail functions also enforce the
session rule below.

### Cross-session history and correspondence

Holding another session's ID from a letter, a webhook, or a model-supplied tool
argument does not let an extension read that session's history.
`capability.session_functions` lists the SDK functions that take a session ID, a
`transcript.Snapshot`, or a kernel cell naming a session and read that session's
stored history:

- **Session rows:** `history.get`, `history.acp_marker`, and
  `history.context_use`.
- **Transcript:** `history.snapshot`, `source_stats`, `latest_user_seq`,
  `rows_before`, `fold_sources`, `conversation_page`, `uploaded_image`, `seqs`,
  `spans`, `tool.transcript_read`, `tool.source_page`, `search.newest`, `page`,
  `page_without`, `running_call`, `ranked`, `passages`, `walk`, `last_row`, and
  `transcript_grep`. (`sdk/search` unpacks transcript rows with a no-op image
  hash reader because `tool.row_text` formats image metadata and prose.)
- **Request history:** `request_history.last_turn` and
  `request_history.outputs`.
- **Images:** `images.bytes`.
- **Kernel journal:** `journal.get`, `find_call`, `draft`, `prepare`,
  `unfinished`, `recent`, `trace`, and `saved_trace`.

Each per-session reader calls `storage.permit_session` with the session it
reads, while `images.bytes` calls
`storage.reads_any_session_or_bound(ledger, capability.History)` and checks
authorization in two steps:

- A host handle or an unbound extension handle declaring `History` reads any
  session (`images.bytes` returns `Error(Nil)` when an unbound handle lacks
  `History`).
- A handle bound to a session reads that session's rows (`history.fold_sources`
  and `history.uploaded_image` attach session-scoped `StoredData.read` closures
  only after `storage.permit_session` succeeds). On `StoredData`, `images.bytes`
  decodes that `read` closure first and only falls back to a content-hash lookup
  when `storage.permit(ledger, "albedo_sdk/images", "reader")` passes (host
  handle or declared `History`).

The same rule covers a session's letters under `Correspondence` instead of
`History`. The [`sdk/mail`](../packages/albedo_sdk/src/albedo_sdk/mail.gleam)
inbox reads and filing helpers (`statuses_in`, `queued_in`, `undelivered_in`,
`delivered_in`, `file_in`, and `requested`) are listed under `Correspondence`.
Each checks the rule for every session whose letters it reaches. `queued_in`
checks the recipients it names and `requested` checks its sender before reading.
`statuses_in` and the filed pages check the recipients of the letters they find,
and `file_in` checks the recipients of the letters it would file before writing.
One letter to a session the handle may not reach refuses the whole call, and
these functions also require the capability `capability.functions` lists for
them.

`capability.session_functions` also names, by field, the single-session reads on
`input.Inbox` and `mail.Letters` that the host hands extensions. Those fields
are `withdraw` and `waiting` on the inbox, and `owed_requesters`, `owes_reply`
(which reads both named sessions), and `open_json` on letters.
[`inbox.extension_inbox`](../apps/albedo/src/albedo/records/storage/inbox.gleam)
and [`mail.letters`](../apps/albedo/src/albedo/records/storage/mail.gleam) check
them. `post`, `post_in`, and `post_image_event_in` on the inbox reach any
session under `Inbox`. An extension declaring `Inbox` can therefore post to any
session, but can withdraw from or read another session's queue only when it
declares `Correspondence` too (withdrawing can remove another producer's
letter).

`Daemon.session_state` reaches any session's actor under `SessionState`. Because
a service's handle is bound to no session, the gate keeps the same rule for the
operations that read a session's letters or history.
[`command.other_session_needs`](../packages/albedo_sdk/src/albedo_sdk/command.gleam)
decides every `command.StateOp` in an exhaustive `case`, so a new operation does
not compile until it is classified:

- `QueueRead`, `QueueDrop`, and `QueueArrange` require `Correspondence`.
- `ContextSummary`, `ContextPage`, `KernelJobs`, `KernelRead`, and
  `KernelEnsure` require `History` because their results carry what the session
  ran and its output, including retained output from background jobs; the two
  kernel operations hand back the kernel handle itself, which reads all of that.
  `Shake` requires `History` too because it drops media from the session's
  history.
- The rest require only `SessionState`. They set or report the session's
  settings, drive its turn, or start, stop, or replace its kernel or jobs, and
  return no output.

`capability.session_functions` lists the operations that require a capability by
constructor name for the lint to read, and
[`extension_capability_test`](../apps/albedo/test/albedo/assembly/composition/extension_capability_test.gleam)
runs every operation against that classification. `extension.gate_daemon` checks
them with `storage.permit_session` for the session the context serves, and
refuses an operation whose two classifications disagree.

An extension that declares every capability these operations need gets the
host's `session_state` unchanged. `host.Context.session_state` serves the
calling session bound to its handle, so the host does not wrap it. The `mail`
extension's queue service declares `Correspondence` for this reason, and the
`run` extension's service declares `History` because it lists and reads any
session's jobs.

`History` and `Correspondence` grant nothing of each other. Letters track where
a producer's posts stand, which a service can inspect without reading any
transcript. A transcript holds what the model said and ran, which letters do not
show.

`sessions.describe` follows the same rule under `Sessions` instead of `History`.
It returns a session's workspace rather than its history, and every `Sessions`
listing shows that workspace already.

### Bound handles and plain operations

The host binds a handle to a session wherever it scopes `storage` for a single
session context or callback, using `extension.session_storage_of`:

- **Session-bound contexts and callbacks.** The tool `Context` and
  `host.Context` in `extension.scoped`, `Preparation` in `composition.prepare`,
  `compaction.Context` in `extension.compaction` and `notes`, `ModelContext` for
  each provider, `web_search.Query` in `extension.searches`, `hook.Context` in
  `composition.hooks`, `FoldPlugin` folds, and the `extension.Sidebar` of a
  `GlancePlugin` read all carry a session-bound handle.
- **Unbound contexts and callbacks.** `Setup`, `Startup`, `Daemon`,
  `transfer.BindingsContext`, `transfer.Activation`, `SchedulePlugin`, and
  `DataMigrationContext` handles are bound to no session.

A service or startup worker cannot read a session's history without `History` or
its letters without `Correspondence`. The host cannot bind a handle to a session
that only an extension's own tables name, such as the session that owns a
webhook or a Discord bot, so a service reaching those sessions' letters declares
`Correspondence`. `storage.as_owner` keeps the caller's bound session and checks
the session named by a feature call. Only the host calls `storage.bind`.

Family facts such as `family.role`, `family.closed`, `family.owns`, and
`family.name_of` stay plain because they address a session without reading its
history. So do `sessions.names`, `standing`, `standing_in`, and `importing`,
which report only on sessions named by their caller, and `transfer.occurred_in`,
which reads no session's data. `images.reader` and `history.read_input` check
`storage.permit` under `capability.History`, so a host handle or an extension
handle declaring `History` passes. `images.bytes` checks
`storage.reads_any_session_or_bound(ledger, capability.History)`: a host handle,
a session-bound handle (via its `StoredData.read` closure), or an unbound handle
declaring `History` passes, while an unbound handle without `History` receives
`Error(Nil)`, and hash fallback requires `History` via
`storage.permit(ledger, "albedo_sdk/images", "reader")`. Finding another
session's ID still takes a `Sessions` function, and reading its history takes
`History`.

Callbacks that hold only a connection (from `storage.snapshot`, `storage.query`,
or a connection-receiving plugin) have no handle to check. Readers that take a
connection and read a session's stored data therefore stay in core, such as
`session_rows.read_info`, `transcript_rows.snapshot`, `journal.traces_in`, and
`cell_storage.session_hashes`, which extension code cannot import.
`images.read_in`, `images.store_images`, and `images.insert` also enforce
`storage.require_host` at runtime, and `albedo_extension_raw_store` refuses SDK
raw-connection functions (`images.read_in`, `images.store_images`,
`images.insert`, and `follow.apply`) in extension and shared-library code. Read
through handle-taking counterparts instead, such as `history.get`,
`history.snapshot`, `request_history.last_turn`, or `images.bytes` (plus
`images.reader` when `History` is declared). Transfer exports collect the images
named by moved sessions' kernel cells in core
(`cell_storage.export_image_hashes` in `transfers.images`), not in the kernel's
transfer adapter.

`History` is separate from `Sessions` so discovery does not imply reading.
`links` and `worktrees` list sessions and their metadata without reading
transcripts. `schedule` checks that the session a new schedule names exists,
which needs `History` but not discovery. `agents` reads and searches other
sessions' messages, so it declares both, and it declares `Correspondence` to
show which requests other sessions owe and await. `webhooks` and `discord` read
and file the letters they posted to the sessions owning their hooks and bots
from an upgrade, an import, a service, or a gateway manager bound to no session.
They declare `Correspondence`, not `History`, because they read no transcript.

`extension.storage_of` records the extension's `uses` in its handle, and each
listed function calls `storage.permit` before acting. A handle whose extension
does not declare the capability returns
`Error("<extension> does not declare <capability>")`, logged the same way as a
denied field. `worktree.for_session`, `for_workspace`, and `running_occupant`
return `None`, as do `journal.trace` and `saved_trace`. `permit_session` refuses
the same way. A host handle (`storage.host` or `extension.unscoped`) may call
every operation, and a handle returned by `storage.as_owner` for a shared
library keeps its caller's capabilities. `permit` and `permit_session` refuse
any function not named in their lists, so a misspelled name cannot pass a check.

Because extension SQL names no core table, every core read an extension makes
goes through one of these typed operations and its capability check. Add a typed
operation for any new core read, and list it in `capability.functions` or
`capability.session_functions` when it returns another session's ID or reads
another session's history.

### Static capability lint

The `albedo_extension_capability` lint rule checks capability declarations in
extension source code. It flags any capability field read or call to a
`capability.functions` entry that an extension running it does not declare. A
call to a `capability.session_functions` entry may read only the session bound
to its handle, which the lint cannot determine from a variable. The lint counts
that call as a use of the capability, and flags it as undeclared only when the
handle comes from a context with no `session` field, such as `daemon.storage`.
The host refuses other cross-session reads at run time.

A read belongs to one extension when only that extension's constructor reaches
the function holding it through calls or function references within the
constructor's module. Every other read is shared. Code in another module of the
directory, a function reached by two constructors, or a public function
referenced by another module in the directory may run under any extension in the
directory, so each must declare the capability. Keep a read needed by only one
extension in a function reached only by its constructor. A directory that moves
plugins between `Extension` values shares every read.

The lint also flags these violations:

- a declared capability that the extension never reads
- a name that is not a valid capability
- a capability constant that no extension passes
- a `uses:` argument other than `[]` or a reference to a capability constant in
  the directory
- a record update that sets `uses`
- any capability read in a shared library or in code reached by another
  extension directory, because that code runs under the installing extension's
  declaration (pass needed data or callbacks as parameters instead)

The rule inspects field accesses on variables typed as a context and record
patterns matching a context. A variable's type comes from a type annotation, an
alias of a known variable, or the callback position of an anonymous function
passed to an SDK call such as a `StartupPlugin` callback or a route handler.
Pass contexts to helpers with an annotated parameter so those helpers' reads
count. Every extension declares its capabilities, so the rule has no baseline.
See [Gleam lint](gleam-lint.md#extension-capability-rule) for what it matches.

Declare only what the extension reads. Do not declare a capability to reserve it
for later.

## Session data and effects

### History, projection, and request identity

[`sdk/history`](../packages/albedo_sdk/src/albedo_sdk/history.gleam) owns
read-only history observations, including generic folds, boundary snapshots,
uploaded image pages, and session metadata lists. The daemon reads history
through the same functions and keeps every transcript write and every statement
on its tables ([core table operations](#core-table-operations)). Keep the
captured snapshot across related reads.
[`sdk/transcript`](../packages/albedo_sdk/src/albedo_sdk/transcript.gleam) and
[`sdk/session_info`](../packages/albedo_sdk/src/albedo_sdk/session_info.gleam)
own the shared value types, including a session stage's stored spelling.
[`sdk/transcript_codec`](../packages/albedo_sdk/src/albedo_sdk/transcript_codec.gleam)
owns the stored row format, including its
[compressed form](sessions.md#compressed-payloads), and
[`sdk/image_fit`](../packages/albedo_sdk/src/albedo_sdk/image_fit.gleam) applies
legacy image fit rows to earlier images. New copies are made at the
[request boundary](media.md#picture-fitting), not written to the transcript.

Some `transcript_codec` packing functions are public only because the daemon
calls them across modules. Treat them as internal storage helpers, read history
through the typed `sdk/history` functions, and never write core transcript,
session, or image tables from an extension.

Replay projection, note encoding, and image validation use
[`sdk/projection`](../packages/albedo_sdk/src/albedo_sdk/projection.gleam),
[`sdk/message_content`](../packages/albedo_sdk/src/albedo_sdk/message_content.gleam),
[`sdk/note`](../packages/albedo_sdk/src/albedo_sdk/note.gleam), and
[`sdk/image`](../packages/albedo_sdk/src/albedo_sdk/image.gleam), which reads
headers through
[`albedo_image`](../packages/albedo_image/src/albedo_image.gleam). Callers of
`sdk/projection` pass the repair applied to each replay item. The host passes
`preparation.replay_repair`, which is the python tool's
[`sdk/python_repair`](../packages/albedo_sdk/src/albedo_sdk/python_repair.gleam),
and an extension that projects history, such as the proxy, passes that repair
directly.

`message_content` shares one decoder per field. `replay_parts` reads an item's
text, refusal, and calls together and refuses the item when any is malformed,
because cross-provider projection rebuilds the item from all of them. Use
`calls` to pair tool results and `output_text` to show an answer: each reads
only its own fields, so a malformed sibling, such as a numeric `refusal`, hides
neither a valid call nor the answer text.

[`sdk/request_history`](../packages/albedo_sdk/src/albedo_sdk/request_history.gleam)
owns the request `Prefix` type. Its `last_turn` returns the latest successful
transcript turn's input identity, and background pings do not replace that
observation. Because it reads only the turn's sequence, head hash, and inputs, a
malformed cost or cache-mark column on that row, or any malformed ping row, does
not fail it. `requests.last_turn` in the daemon still reads and validates the
whole row and its pings.

### Inbox, mail, images, and session state

- **Inbox input (`sdk/input`, `sdk/letter`).** Give a session something to read
  by describing the input and posting it through the `input.Inbox` carried by
  `extension.Setup`, `extension.Startup`, `extension.Daemon`, or `host.Context`.
  Pass the inbox value on to the code that posts, as the Discord manager keeps
  it in its state, and do not store it in process-wide state. `post_in` takes
  the caller's connection so feature changes and their input commit together,
  notifying the session after commit. Do not reach into the inbox's storage or
  the session's actor. See [inbox](inbox.md).
- **Agent mail (`sdk/mail`).** Agents' letters to each other go through
  `host.Context.send_mail`, which is bound to the calling session. The
  [`mail.Letters`](../packages/albedo_sdk/src/albedo_sdk/mail.gleam) field on
  `host.Context` and `extension.Preparation` reads the requests a session owes
  and has open.
- **Images and codecs (`sdk/images`, `sdk/image_codec`).**
  [`sdk/images`](../packages/albedo_sdk/src/albedo_sdk/images.gleam) owns image
  payload reads and inserts. `images.reader` requires a host handle or `History`
  via `storage.permit(ledger, "albedo_sdk/images", "reader")`. `images.bytes`
  checks `storage.reads_any_session_or_bound(ledger, capability.History)` (so an
  unbound extension handle without `History` receives `Error(Nil)`), decodes
  `InlineData` or a session row's `StoredData.read` closure first, and only
  falls back to a hash lookup when `storage.permit` grants `images.reader`.
  `images.read_in`, `images.store_images`, and `images.insert` require a host
  handle through `storage.require_host` (and `insert` validates 64-character
  lowercase hex SHA-256 hashes, canonical padded base64 payloads, and hash
  digests). `albedo_extension_raw_store` refuses `read_in`, `store_images`, and
  `insert` in extension and shared-library code. The daemon keeps the `images`
  schema, release, and elision, and runs every statement on the table
  ([core table operations](#core-table-operations)).
  [`sdk/image_codec`](../packages/albedo_sdk/src/albedo_sdk/image_codec.gleam)
  owns historical image row packing, validated loading with lazy readers, legacy
  compaction fingerprints, image externalization, referenced-hash scans, and
  legacy base64 decoding. The packed shapes are private constructors in
  `image_codec` and `transcript_codec` so rows keep the bytes earlier daemons
  wrote.
  [`transcript_codec_golden_test`](../packages/albedo_sdk/test/albedo_sdk/protocol/transcript_codec_golden_test.gleam)
  checks packing and decoding of historical rows against
  [golden rows](../packages/albedo_sdk/test/fixtures/transcript-codec-golden.txt)
  from the earlier Erlang codec. Change a packed shape only with a migration,
  and keep those rows passing.
- **Notifications and session state (`command.Context`, `sdk/notice`,
  `sdk/webhook_address`).** The daemon retains migration transactions and
  publishes notifications after commit. `extension.Daemon.invalidate` announces
  service changes, while a background service without a request context keeps
  the `extension.Startup.invalidate` callback its `StartupPlugin` received and
  calls it after commit. `host.Context.progress` is bound to its session.
  `host.Context.session_state` is the calling session's
  [`command.Context`](../packages/albedo_sdk/src/albedo_sdk/command.gleam), and
  `extension.Daemon.session_state` returns the context of the session named by a
  service request. Both reach session state through `command.StateOp` values
  answered by the session's actor, using the daemon's session-to-actor lookup in
  [`command_state`](../apps/albedo/src/albedo/runtime/services/command_state.gleam).
  Because the SDK cannot discover a session's state callback, use the context
  the host supplies, and do not call `state` from inside the session's actor
  because the call waits on that actor. `host.Context.read_shell_output` reads
  only that session's captured user-command output.
  [`sdk/notice`](../packages/albedo_sdk/src/albedo_sdk/notice.gleam) decodes
  completion notices posted by a kernel under its own keys and withdraws them by
  key once their result is read, using the route's `host.Context.inbox`.
  [`sdk/webhook_address`](../packages/albedo_sdk/src/albedo_sdk/webhook_address.gleam)
  builds delivery paths and addresses from a port, using
  `extension.Daemon.intake_port` and `extension.Preparation.intake_port` (which
  return `Error(Nil)` while the intake listener has no port). See
  [webhooks](../extensions/webhooks/README.md#setup).

### Family, overlays, profiles, and provider helpers

[`sdk/session_control`](../packages/albedo_sdk/src/albedo_sdk/session_control.gleam)
exposes typed session operations and defines the coordinator's `Op` and `Reply`
values, which only the daemon's session registry handles. Each typed function
takes the `session_control.Control` carried by `host.Context.control` and
`extension.Daemon.control`. See [agents](agent-sessions.md).
[`sdk/family`](../packages/albedo_sdk/src/albedo_sdk/family.gleam) owns
extension-facing family operations and their capability checks.
[`session/family`](../apps/albedo/src/albedo/records/storage/sessions/family.gleam)
owns the family tables, their schema, and every statement on them, along with
child admission, limits, closing, family revisions, remote stubs, and deletion
claims.
[`sdk/session_identity`](../packages/albedo_sdk/src/albedo_sdk/session_identity.gleam)
owns the shared family member, address, stub, and local or remote destination
values. Extensions forward requests with `host.Context.ask_moved`, record late
arrivals with `extension.Daemon.tell_refused`, and read the destination host
with `extension.Daemon.moved_host`. These operations use the daemon's
[move owner](../apps/albedo/src/albedo/records/transfer/moves.gleam).

`extension.Preparation.editor_overlay` resolves an authorized editor overlay for
MCP preparation. The daemon binds it to
[`acp_overlay.resolve`](../apps/albedo/src/albedo/assembly/acp/acp_overlay.gleam).
The returned
[`sdk/editor_mcp.Overlay`](../packages/albedo_sdk/src/albedo_sdk/editor_mcp.gleam)
captures its catalogue revision in lookup and save callbacks so a stale
preparation cannot publish into a newer revision. Keep resource adoption with
the MCP preparation owner. Obtaining this value does not allocate a client.

`extension.Startup.editor_servers` reads the servers any session's editor
supplies now, for work outside a preparation such as MCP subscriptions. The
daemon binds it to `acp_overlay.supplied`, which reads only the attachment actor
and answers None while the daemon holds no overlay for the session. Each
`editor_mcp.Supplied` carries the keyed fingerprint of the server's endpoint
(`acp.endpoints`), which a durable record keeps in place of the server: it
covers the url, or the command and arguments, and the names of headers or
variables, never their values.

[`sdk/profiles`](../packages/albedo_sdk/src/albedo_sdk/profiles.gleam) owns
provider-profile validation and decoding, including generic settings reads, and
requires no session context. Native persistence and settings locking retain
their existing owners.
[`albedo_bytes`](../packages/albedo_bytes/src/albedo_bytes.gleam),
[`albedo_bytes/text`](../packages/albedo_bytes/src/albedo_bytes/text.gleam), and
[`albedo_bytes/term`](../packages/albedo_bytes/src/albedo_bytes/term.gleam)
provide binary framing, native text conversion, and legacy term-order
operations. Keep those conversions at foreign-data boundaries.

## Shared extension libraries

Code used by several extensions lives in a shared library, a
[workspace package](workspace-packages.md#layers) in the layer of the extension
packages. A library depends on the SDK and the general packages, never on Albedo
or an extension. Because it has no extension constructor and declares no
capability, it reads no capability itself. Instead, it runs under whichever
extension calls it and takes what it needs as a parameter. Importing a shared
library does not enable an extension or substitute for selecting a provider.

- [`albedo_opencode`](../packages/albedo_opencode/src/albedo_opencode.gleam)
  shares gateway request encoding, Responses replay reduction, and usage cost
  interpretation between OpenCode Go and Zen.
- [`albedo_models_dev`](../packages/albedo_models_dev/src/albedo_models_dev.gleam)
  owns shared model enrichment from the models.dev catalogue and its cache
  refresh policy. The `models` extension declares its settings and catalog, and
  the provider extensions call it for limits and endpoints.
- [`albedo_lcm`](../packages/albedo_lcm/src/albedo_lcm.gleam) and
  [`albedo_lcm/graph`](../packages/albedo_lcm/src/albedo_lcm/graph.gleam) hold
  the LCM strategy and the compaction graph shared by `coding-lcm`,
  `lcm-memory`, and `persistent-agent`. `lcm-memory` owns the graph's tables.
- [`albedo_rolling`](../packages/albedo_rolling/src/albedo_rolling.gleam) holds
  the rolling strategy, which `rolling` installs and `snapcompact`'s fallback
  runs. `rolling` owns its table.

- [`albedo_questions`](../packages/albedo_questions/src/albedo_questions/ledger.gleam)
  holds question sets and their ledger. `questions` owns the table and serves
  it, and `discord` shows a set as a card.

The lint knows the libraries by name in
[`layout.libraries`](../tools/lint/src/albedo_lint/layout.gleam). An extension
imports no other extension's modules, enforced by standalone compilation and the
[package dependency checks](workspace-packages.md#enforcement). Move code shared
by multiple extensions into a library, and reach another extension's behavior
through a plugin contract in the active composition. For example, `links` tells
sessions about a workspace that joined their group without reading memory.
Memory contributes a `LinkedSummaryPlugin`, which the host runs for each
recipient whose composition has memory active
([daemon contributions](plugins.md#daemon-contributions)). A library that
touches tables runs under its owner's handle, as
[shared library tables](#shared-library-tables) describes.

## Boundaries to preserve

`extension.invoke` catches a tool crash and returns a refusal stating that its
effects are unknown. A `Fatal` failure ends the turn when the host could not
record what a call did. Inspect effects before retrying an interrupted or
crashed operation. Tool output can contain text and images, and consumers must
use the provider's image limits. See
[extension.gleam](../packages/albedo_sdk/src/albedo_sdk/extension.gleam).

Extensions can expose Python bindings, such as
[MCP](../extensions/mcp/README.md), [skills](../extensions/skills/README.md),
and [image generation](../extensions/imagegen/README.md). Every session has the
kernel these bindings load into, so a binding needs no requirement. A binding is
an interface to its host routes, not a separate permission grant. Its module is
`python/albedo_plugins/<module>.py`, listed in `python_modules` or
`shared_python_modules` on `ToolContribution` or `Managed`. See
[add a Python binding](../docs/extensions.md#add-a-python-binding).

Keep static imports of `albedo_plugins` out of the kernel. The
[`python-layers` check](testing.md#static-checks) enforces this so the kernel
can run with any subset of the [packaged bindings](workspace-packages.md#nix).
The same check
[rejects import cycles between plugin modules](../pyproject.toml), including
lazy imports. If a lazy executor needs binding state, pass it at the call site
as [MCP does](../python/bindings/services/albedo_plugins/mcp.py) or put the
shared state in a
[separate module](../python/bindings/execution/albedo_plugins/hooks_state.py).

Use `python_modules` for modules owned by one contribution and
`shared_python_modules` for modules intentionally shared across contributions or
extensions (such as `"mcp"` shared by configured servers, the editor overlay,
and MCP events). `extension.module_clash` normalizes names canonically
(prefixing undotted names with `"albedo_plugins."`, so `"mcp"` and
`"albedo_plugins.mcp"` match) and allows multiple extensions or plugins to share
a canonical module only when every contributor lists it in
`shared_python_modules`. `composition.python_modules` and
`composition.declared_python_modules` (called by `selection.preload_modules`)
collect both fields with `extension.all_python_modules` and deduplicate them
with `extension.unique_python_modules`, which deduplicates by canonical module
name while keeping the first spelling so a shared module loads once. Either
spelling is valid in a session and in a spare's preload list, because both
resolve names with `albedo_api.plugin_module`. Any overlap where a contributor
lists the canonical module in `python_modules`, or declaring the same canonical
module in both `python_modules` and `shared_python_modules` even within one
extension, fails installation and composition checks.

Declare a binding's module in a static `ToolPlugin` unless loading depends on
the session, as the editor's `mcp` does. Spares import both `python_modules` and
`shared_python_modules` declared statically by the harness base and the default
extensions before a session adopts them. A module named only by a managed plugin
loads at adoption instead. See
[fresh spare kernels](kernel.md#fresh-spare-kernels).

An extension owns the tables it creates. Keep SQL that names those tables inside
the owning extension and expose operations through its interfaces. Declare them
as described in [extension storage](#extension-storage). The
[`albedo_table_ownership` lint rule](../tools/lint/src/albedo_lint/rules/storage/table_ownership.gleam)
checks that boundary. Use migration and cleanup plugins for extension-owned
storage. Follow the
[extension change rules](contributing.md#preserve-extension-lifecycle-boundaries)
when changing selection, discovery, or resource lifetime.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Compaction](compaction.md)
- [Plugins](plugins.md)
- [Honcho](../extensions/honcho/README.md)
- [Persisted settings](settings.md)
- [Workspace packages](workspace-packages.md)
