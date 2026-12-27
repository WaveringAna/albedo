# Persisted settings

The daemon owns persisted settings groups and exposes projections for clients.
The iroh actor owns the [pairing addresses](web.md#paired-browser). It saves
them with the paired apps, outside these groups. Session-specific choices also
use SQL-backed configuration. See [commands](commands.md) for command access and
[sessions](sessions.md) for session state.

The `ui` group persists `assistant_name` in `picker.json`. An empty or absent
name displays as `albedo` in chat.

The `ui` group's `live_output` is the home's default
[live output pace](sessions.md#live-output-pace): `stream`, `capped`, or `off`,
read as `capped` when absent. Other values are `400 invalid_request`.
[`settings.patch_group`](../apps/albedo/src/albedo/platform/settings/settings.gleam)
pins a saved value in memory (`live_output.saved_default`), where sessions read
it at each delta, so a save reaches running sessions at once. A session's
configuration `live_output` overrides it, and null follows it. That override
changes without an idle session, a change note, or a history boundary.

The shared [Prometheus switch](../docs/daemon-lifecycle.md#prometheus-metrics)
writes only `prometheus` (a boolean in `picker.json`) via `PATCH /settings/ui`.
Without a saved value, a valid operator port and token imply on, even if binding
failed. A saved false wins. The
[startup decision](../apps/albedo/src/albedo/platform/settings/metrics_settings.gleam)
reads the recovered document under the settings lock. An invalid or timed-out
read cannot enable metrics. The
[projection](../apps/albedo/src/albedo/platform/settings/projection.gleam)
returns a separate read-only `prometheus_status` of `off`, `running`,
`unconfigured`, `invalid_config` or `bind_failed`. This is a startup result, not
a live probe. It does not change on PATCH. An invalid saved switch projects as
false without rewriting the file, so clients can still read notices and repair
it with a boolean patch. This does not recover an unreadable document. Older
daemons can omit both fields. Never put the scrape secret in the settings store.

## HTTP resources

[`settings/settings.gleam`](../apps/albedo/src/albedo/platform/settings/settings.gleam)
defines the groups `providers`, `mcp`, `extensions`, `extension_settings`,
`capabilities`, `models`, and `ui`, and implements `observe_group` and
`patch_group`. A patch holds the settings lock while it checks `If-Match`,
builds a candidate of the saved documents, and validates it. It then publishes
the changed documents with the group's next revision. A group's ETag covers its
value and that revision. Conditional patches require `If-Match`. A missing
precondition returns `428 precondition_required`, and a stale one returns
`412 precondition_failed`. The `mcp` group checks servers through the installed
`McpServersPlugin`. If no owner is installed, the group shows empty definitions
and composition revisions skip MCP. Other settings writes preserve saved servers
and credentials. See [MCP](../extensions/mcp/README.md#configure-servers).

Saved documents and patches stay native JSON terms. Each patch value is checked
where the candidate uses it, in a fixed order, so a patch with several faults
reports the same one each time. Keep that order when changing a check. Failures
fall into these classes:

- `400 invalid_request` with `invalid settings candidate` indicates a malformed
  value, an unknown field, a profile rejected by its owner, or a crash in an MCP
  plugin callback. Provider checks also return `400` with `credential_conflict`,
  `account_unknown`, `provider_unknown`, or `two profiles cannot take one name`.
  An empty `account_ids` list returns `400 invalid_request`. Send `null` to
  clear the list.
- `409` indicates `invalid_default_profile`, `unknown_profile`,
  `profile_exists`, `catalog_changed`, or `settings_capacity`. A profile that
  [cannot chat](models.md#what-a-provider-can-do) is an
  `invalid_default_profile`.
- `503 settings_unavailable` with the underlying reason indicates a busy lock or
  a failed recovery.
- `422` indicates a changed MCP server that failed its connection check. The
  check's
  [`mcp_check.Failure`](../packages/albedo_sdk/src/albedo_sdk/mcp_check.gleam)
  picks the code (`mcp_server_unstartable`, `mcp_server_unreachable`,
  `mcp_server_timeout`, `mcp_server_refused`, `mcp_server_malformed`, or
  `mcp_server_incompatible`), and the detail names the server and gives the
  extension's reason, the one its session warning repeats. Nothing is saved. It
  is not a 5xx: the daemon knows the outcome, and a client treats a 5xx answer
  to a change as possibly applied.
- `503 settings_unavailable` with
  `"Albedo could not complete the settings request."` covers several failures.
  The daemon may be unable to read a saved document or publish changes. It also
  returns this error when a saved section or a patch section such as `profiles`
  or `definitions` is present but is not an object.
- `503 mcp_unavailable` occurs when an `mcp` patch saves a server while no
  extension checks MCP servers.

## Provider and extension settings

[`settings.projection`](../apps/albedo/src/albedo/platform/settings/projection.gleam)
builds read projections, including secret-presence information. Both reads and
patch responses use the generated `albedo_wire/settings` codecs
([wire generator](../packages/albedo_wire/generate.sh)). The projection skips
malformed saved model overrides and shows out-of-bounds optional profile values
as null. Editing another setting leaves those saved values intact. New overrides
must pass the patch checks. The publisher checks the response against the schema
before committing changed documents.
[`settings.declared`](../packages/albedo_sdk/src/albedo_sdk/settings/declared.gleam)
handles declared extension settings across the seven `settings.Kind` variants in
[`settings.gleam`](../packages/albedo_sdk/src/albedo_sdk/settings.gleam):

- `Info` computes a read-only value when the pane opens.
- `Whole` accepts an integer in bounds, optionally unset.
- `Text` accepts a non-blank string up to `text_limit` bytes, optionally unset.
- `Capped` accepts a bounded integer or `no_limit`.
- `Toggle` (`settings.toggle`) accepts JSON booleans and requires a default.
  Missing or null values use the default. A null patch clears the override. The
  wire kind is `boolean`. An explicit `false` overrides the default just as
  `true` does.
- `Pairs` (`settings.map`) accepts a string map up to `map_entries`.
- `Choices` (`settings.choices`) maps rows to `fixed` options or to keys from a
  `Pairs` field.

Field rules validate shape only, while semantic validation belongs to the
section's `check`. Because a `Choices` field's `rows` callback runs on every
read of the group, keep that callback cheap.

Provider validation belongs to
[SDK profile decoding](../packages/albedo_sdk/src/albedo_sdk/profiles.gleam). A
profile's `rotation` is saved as given (`failover`, `spread`, or `first`). Other
values return `400 invalid_request`, and `null` clears the setting. Reads report
`failover` when absent or unknown. See [rotation](auth.md#rotation) for how it
uses `account_ids`. A saved profile without an `extension` field belongs to
`profiles.default_extension()`, because profiles saved before the field existed
were OpenAI-compatible. Read a profile's extension with that default instead of
naming the extension again. Do not assume every provider setting is a secret or
that a presence indicator returns the credential value.

### Agent launch on a profile

A saved profile can carry an `agent` object, the command that starts an external
agent for the profile, with its environment and options.
[SDK profile decoding](../packages/albedo_sdk/src/albedo_sdk/profiles.gleam)
reads it into `profiles.Agent` on both `Provider` and `SavedProfile`, and
`normalize_profile` keeps it:

```json
"agent": {
  "command": ["agy", "acp"],
  "env": { "LOG_LEVEL": "debug", "API_KEY": { "env": "MY_AGENT_KEY" } },
  "mode": "default",
  "flavor": "antigravity",
  "models": ["gemini-4-neon", "claude-opus-5-5"],
  "fallback": "claude"
}
```

- `command` is required. Its first item is the executable, a path or a name
  found on `PATH`, and the rest are its arguments. It holds 1 to 256 items of at
  most 4096 bytes each, with no NUL byte.
- `env` maps variable names to a literal string or to `{"env": "VAR"}`, which
  names a variable of the daemon's own environment. `config.json` is not a
  secret store, so write a secret as a reference. A name holds ASCII letters,
  digits and underscores and does not start with a digit.
- `mode` is the value of the agent's `mode` option, such as `plan` for `agy`. It
  is optional and written by hand: no client asks for it, and a client that
  saves the profile keeps it. Without it the agent keeps its own.
- `flavor` names an agent the daemon starts
  [in a way of its own](acp-client.md#system-prompt): `antigravity` for Google's
  `agy acp` or `omp` for `omp acp`. Any other value is refused. Without it the
  agent is a generic one.
- `models` lists up to 256 model ids. It is optional and written by hand: no
  client asks for it, and a client that saves the profile keeps it. A model
  picker lists it only while the agent cannot be asked for its own models. See
  [agent profiles](models.md#agent-profiles).
- `fallback` names another saved profile. It cannot be the profile's own name.
  The session's [requests outside a turn](acp-client.md#requests-outside-a-turn)
  go to it.

A profile with an unknown `agent` field or an invalid value is invalid as a
whole, like one with a bad model. `null` reads as no agent.

The `providers` settings group reads and writes the object, so the terminal and
web clients set an agent up without a hand edit of `config.json`:

- `GET /settings/providers` shows a profile's `agent` with every member present,
  or null. It names the environment `environment`, and each variable is
  `{"source": "literal" | "env", "value": ...}`
  ([`projection.agent_value`](../apps/albedo/src/albedo/platform/settings/projection.gleam)).
- A patch's `agent` is merged into the saved one
  ([`settings.merged_agent`](../apps/albedo/src/albedo/platform/settings/settings.gleam)):
  a null member is removed, an array replaces the saved one, and `environment`
  merges by variable, where a null variable is removed and a null map clears
  them all. `"agent": null` removes the agent, and a patch without the field
  keeps what is saved.
- The merged object is validated by `normalize_profile`, so the rules above hold
  for a patch as for a hand edit, and a refusal is `400 invalid_request`.
- A patch that sets `agent.fallback` must name a profile the result holds.
  Anything else is `409 unknown_profile`. A fallback written by hand is not
  checked on a later patch, so a dangling one does not block other edits.
- A rename moves a fallback with its profile: an agent profile that fell back to
  the renamed one names the new name.

A literal variable is saved in `config.json` and returned by `GET` as written.
The clients say to write a secret as a reference.

A form asks the agent which models it has before it saves.
`PUT /agent-enquiries/{profile}` takes the same `agent` patch, and
[`settings.profile_with_agent`](../apps/albedo/src/albedo/platform/settings/settings.gleam)
merges it as a save would, without saving. See
[asking the agent](models.md#asking-the-agent).

### Profile renames and deletions

A `providers` patch's `renames` moves a profile, its key, and the default to a
new name. A rename may not take a name a saved profile holds. Once the patch is
published,
[`http_auth`](../apps/albedo/src/albedo/http/connections/http_auth.gleam) moves
the sessions on the profile through
[`profile_names.rename_provider`](../apps/albedo/src/albedo/records/history/profile_names.gleam)
and notifies loaded sessions.

Transcript rows belong to the profile that wrote them, not to its name. Sealed
reasoning replays only to that profile. A row keeps the name it was written
under, and each session with rows from a profile records a note in
`session_profile_renames`. Each note states that rows up to a sequence number
tagged `from` belong to the profile now named `to`. A row's owner is the
earliest note that covers it (`profile_names.renamed`), and a fork copies rows
tagged with their owner.

A profile that is gone leaves its rows to no profile. Their notes name
`profile_names.retired`, the empty name, which no profile has:

- A patch that deletes a profile (`profiles.<name>: null`) retires its rows
  (`profile_names.retire_provider`), so a profile created later with that name
  does not take them over.
- A rename first retires rows already tagged with the new name. No saved profile
  holds that name, so those rows came from a profile deleted by hand or before
  deletions were recorded. The renamed profile does not take them over.

Sessions on a deleted profile keep naming it. Do not move rows between profiles
by name alone.

A `providers` patch checks that each profile's extension is installed and that
each account it chooses belongs to that provider. A choice that was already
saved, for the same extension and endpoint, is kept even when its account is
gone, for example after signing in again. It does not block a model change or
edits to other profiles, and a request on that profile reports the missing
account. Choosing an unknown account is `400 account_unknown`. A profile that
was saved under an extension that is no longer installed, and that the patch
leaves as it is, is not checked (`settings.validate_provider_accounts`), so it
does not block edits to the other profiles. Changing it, renaming it or adding
another one for that extension is `400 provider_unknown`, and deleting it works.

## Typed extension updates

[`settings.update`](../packages/albedo_sdk/src/albedo_sdk/settings.gleam)
changes one `extensions.json` section using its existing `Section(a)`, an
encoder `fn(a) -> List(settings.Edit)`, and a callback
`fn(a) -> Result(a, String)`. Use `load_section` to read the same declaration. A
missing document or section uses the section's empty-object defaults.
List-valued settings can use a section with no declared UI fields.

The settings lock covers recovery, a fresh read, field validation, decoding, the
section check, the change callback, encoding, final validation, and publication.
The encoder returns `Set(key, value)` and `Remove(key)` edits. Omitted keys,
including unknown keys, and other sections survive. Setting and removing the
same key in one update is refused. Use `Set(key, json.null())` to store null
rather than delete a key. Invalid existing data or a callback or validation
error causes no update write. Success returns the final decoded and checked
value after publication.

Keep the callback, encoder, and section check pure and bounded. Do not call
settings I/O from them or perform external effects, and keep secrets out of
errors. Purity is a caller contract because the function types do not enforce
it. Use `settings.update` for single-section extension settings. Credentials and
changes spanning documents keep their specialized owners and validation. See
[persistence and recovery](#persistence-and-recovery) for the publication
boundary and recovery limits.

[`sdk/provider_order`](../packages/albedo_sdk/src/albedo_sdk/provider_order.gleam)
uses a pure update to save provider order and exclusions. It merges a caller's
visible selection into the fresh saved values, retaining hidden provider slots
and exclusions.
[`selection.gleam`](../apps/albedo/src/albedo/assembly/composition/selection.gleam)
also uses this API for global enablement, compaction strategy replacement, and
raised context caps.

## Session configuration and catalog

`GET /settings/extensions` answers the saved defaults beside the global
extension inventory, under the ETag a `PATCH` of the defaults must match, so a
client reads the rows and their validator together. The global inventory and the
session catalog report the same display title.
[Extension shelves](../apps/albedo/src/albedo/assembly/composition/shelves.gleam)
use the declared settings label, then a matching sign-in or search service
label, then the extension ID. Clients display the title and use the ID for
selection and dependency checks.

[`session_configuration`](../apps/albedo/src/albedo/records/storage/sessions/session_configuration.gleam)
owns persisted session preferences and selections.
[`session_configure`](../apps/albedo/src/albedo/session/routing/session_configure.gleam)
handles model and effort changes and validates the request before applying it.
The command and HTTP paths use these owners. Settings groups that change
composition are `extensions`, `mcp`, and `capabilities`, as defined by
[`settings.composes`](../apps/albedo/src/albedo/platform/settings/settings.gleam).

The saved session effort records intent as `inherit`, `default`, or an explicit
level. A model change preserves that choice. An unsupported explicit level is
rejected before the new configuration is saved. Do not infer whether a saved
level was selected by the user or an older client. See
[reasoning defaults](models.md#reasoning-defaults) for profile precedence,
provider resolution, and legacy null behavior.

The session's `prompts` projection is null or bounded prompt metadata.
`assistant_name` is a separate optional assistant label. Creation stores
resolved prompt content. A child without an override does not inherit its
parent's prompts or display identity.

An idle session accepts a `prompts` object or `prompts: null` in its conditional
configuration PATCH. Omission preserves the current value, and `null` clears the
custom prompt value. `assistant_name` has the same independent omitted, null, or
set semantics. Clearing prompts does not reset the assistant label, model, or
effort. A value without main `system` text keeps legacy `SYSTEM.md` and
`APPEND_SYSTEM.md` behavior, including source-change invalidation. Each of those
files is limited to 1 MiB.
[`instruction_files.named`](../apps/albedo/src/albedo/workspace/instruction_files.gleam)
fails session preparation on a larger file instead of skipping it, because a
silently skipped `SYSTEM.md` would change the system prompt unnoticed.

Human persona selectors load a definition first and submit its prompt value and
assistant label. Applying preset model and effort defaults is a client choice
that sends ordinary explicit configuration fields. Core creation and
configuration have no persona-ID lookup or `apply_persona_defaults` switch.
Existing selection-catalog revision checks and supported-effort validation still
apply. Invalid, busy, or stale edits save nothing.

The configuration transaction saves the current prompt snapshot and metadata,
appends a visible change note, and records a history boundary. Physical columns
`persona_snapshot` and `persona_metadata`, and table `session_personas`, retain
their existing names for stored-data compatibility. The generic
[`storage/session_prompts`](../apps/albedo/src/albedo/records/storage/sessions/session_prompts.gleam)
owner handles reads, binding, historical copying, and legacy decoding. Old
persona snapshots retain their effective identity instructions and compaction
policy without a catalog lookup.

Forks select the snapshot at their checkpoint and remap relevant boundaries.
Rewinding restores the kept prefix's snapshot and removes discarded future
boundaries in the same transaction. The archived original retains its complete
timeline. Model and effort keep their existing rewind behavior. Transfers carry
snapshots and boundaries without consulting the destination catalog.

Assistant history includes a `speaker` JSON part for a nonstandard captured
label. The ordinary `albedo` label is omitted to preserve text-only reply wire
content. Canonical clients interpret absent historical metadata as `albedo`, not
the current assistant label. History captures attribution from timeline metadata
in the same snapshot as each page, without rewriting transcript bodies or
consulting current catalog heads. See [prompt values](prompts.md),
[the persona library](../extensions/personas/README.md), and
[prompt context](context.md#selected-prompts).

## Persistence and recovery

[`sdk/settings_store`](../packages/albedo_sdk/src/albedo_sdk/settings_store.gleam)
uses a home lock and a durable `.settings-recovery` record for grouped changes.
Lock holders recover a committed record before reading or writing settings.
Recovery publishes destination files sequentially, then removes the record.
[`albedo_file/journal`](../packages/albedo_file/src/albedo_file/journal.gleam)
writes and replays the record `{settings_group, 1, Documents}`. The settings
store chooses which documents a group may replace, their limits, and the
messages. The lock coordinates participating readers. It does not make the
sequence atomic to external filesystem readers. Recovery errors report the
failed step without exposing journal bytes, which can contain credentials.

The store returns failures as values. `lock` passes a `LockFailure` to its
`unavailable` callback, either `Busy` when the lock stays held for 20 seconds or
`Unrecovered(reason)` when recovery fails. Use `settings_store.reason` to keep a
caller's own busy message and still report a recovery failure. `load`,
`section`, and `commit` return `Result` values. `commit` refuses a group with
`Refused` when a document is not publishable, and with `Unavailable(reason)`
when it could not be recorded or published. `read_capabilities` reads
`capabilities.json` under the lock, up to `capability_bytes`.

The raising `read`, `object`, `commit_group`, and `check` remain for existing
callers. They throw the term `{settings, Message}`, so call them only inside
`guarded`, which returns that message and any other crash as
`"invalid settings"`. Use the result functions in new code. `read_json` and
`read_object` read any JSON file, holding the lock of its directory when it is
one of the settings documents, and return the native reason as an atom. The
lock's held mark is a process dictionary entry that `settings_store` clears
through
[`albedo_protect.finally`](../packages/albedo_protect/src/albedo_protect.gleam)
when a run crashes.

The [HTTP settings contract](../docs/http-api-design.md#shared-settings) defines
caller-visible updates.
[API architecture](../docs/http-api-architecture.md#settings-crash-recovery)
explains the commit and recovery sequence.
[Home-manager activation](../docs/home-manager.md#activate-with-the-daemon-stopped)
merges native files under a different procedure.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Plugins](plugins.md)
- [Extensions](extensions.md)
- [Commands](commands.md)
- [Models](models.md) for catalog metadata and reasoning defaults.
