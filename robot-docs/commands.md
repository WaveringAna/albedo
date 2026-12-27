# Commands

A command declaration describes its slash name, arguments, caller permissions,
and result.
[`command.gleam`](../packages/albedo_sdk/src/albedo_sdk/command.gleam) owns
declaration, dispatch, catalog projection, and host routes. Clients also carry
presentation-only commands outside daemon declarations. See also
[commands extension](../extensions/commands/README.md).

## The catalog

[`command.catalog_json`](../packages/albedo_sdk/src/albedo_sdk/command.gleam)
projects prepared commands read by the
[CLI catalog client](../cli/internal/daemon/actions.go). Resource commands bind
HTTP operations instead of exposing an arbitrary execution endpoint.
[`command.resource(name, description)`](../packages/albedo_sdk/src/albedo_sdk/command.gleam)
declares one with no arguments and no handler. Its client calls the extension's
service, so give the service's routes the arguments instead.

## Contributing commands

Extensions contribute static declarations via `CommandPlugin` or dynamic ones on
managed contributions. A `Command(Invocation)` handler receives the session ID,
scoped extension storage, and a typed `StateOp` interface. The host binds each
command into `Command(Context)` (`command.bind`). Commands hold no inbox. Turns
and state changes use `StateOp` and user turns, while inbox posting belongs to
host routes and startup workers
([add a slash command](../docs/extensions.md#add-a-slash-command)). A handler
that writes extension rows calls `Invocation.invalidate` with the changed
resource URLs, which requires the `Invalidate` capability.

A `StateOp` answers with a typed `StateResult`. `ModelGet` and `ModelSelect`
return `SelectedModel`, `ReloadCatalogs` returns `CatalogsReloaded`,
`QueueRead(limit)` returns `Queued`, `QueueDrop` returns `QueueDropped`,
`KernelJobs` returns `RunningJobs`, and `KernelRead` and `KernelEnsure` return
`AttachedKernel`. Other operations return `JsonState`. Match the variant your
operation returns and treat any other variant as an error. Encode JSON only at
the wire with `command.result_json`, or run and encode in one step with
`command.state_json`.

[`command_state`](../apps/albedo/src/albedo/runtime/services/command_state.gleam)
stores each session actor's state closure (`command_state.context`), running
calls in the caller process rather than deadlocking the actor. The four
`StateError` variants are `SessionUnavailable`, `JobNotFound`,
`OutputLost(detail)`, and `Other(detail)`. Timeout errors use `Other` with the
message `"session state call failed; outcome unknown"`. Match on variants when
deciding behavior, and use `command.state_error_text` for display. Model calls
cannot invoke user-only commands or submit user turns
([`command.call`](../packages/albedo_sdk/src/albedo_sdk/command.gleam)).

## Python bindings

At kernel boot,
[`commands.py`](../python/bindings/session/albedo_plugins/commands.py) generates
async methods for model-callable commands alongside `commands.catalog()` and
`commands.invoke(name, arguments)`. Model calls return data rather than
submitting turns.

## Client commands

[CLI command handling](../cli/internal/tui/chat/commandmenu/menu.go) merges
daemon commands with client views. Settings commands share core owners
([settings](settings.md)), workspace commands follow
[workspaces](workspaces.md), and kernel commands follow [kernel](kernel.md).
Built-in resource declarations live in
[`client.gleam`](../extensions/commands/src/albedo_ext_commands/client.gleam):

- `putCompaction` binds a client-owned `action_id` for typed admission recovery
  and domain result polling instead of treating `202` as finished
  ([compaction receipts](operations.md#compaction-receipts)).
- `/reload personas`, `/persona`, and `albedo personas` commands integrate with
  the [personas extension](../extensions/personas/README.md#terminal-and-cli).
- Title inference and `/retitle` belong to
  [generated titles](sessions.md#generated-titles).
- `/shake` binds `getSessionMedia` without arguments and `shakeSessionMedia`
  with arguments (model calls use `commands.shake`), requiring `History` on
  other sessions ([shake](media.md#shake)).

A choice argument is typed by its label or its value and sends the declared
value, so `/live-output default` sends null. The terminal
([`parseChoiceField`](../cli/internal/daemon/extensions.go)) and the web client
([`form`](../web/src/lib/runtime/commands.ts)) read it the same way, and both
refuse a word no choice names.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Persisted settings](settings.md)
- [Plugins](plugins.md)
