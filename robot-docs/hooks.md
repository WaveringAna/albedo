# Hooks

Hooks let extensions answer turn events.
[`hook.gleam`](../packages/albedo_sdk/src/albedo_sdk/hook.gleam) defines the
events and merge rules, and the [runtime](runtime.md) exposes the composed hook
to turns and kernel calls.

## Events

- `Prompted(text, human)` carries the newest model-facing text before a turn's
  first model call. `human` holds original identified user chat or editor text
  in admission order, or `None` for letters, schedules, shell receipts, or wakes
  alone.
- `Calling` carries a tool call before execution.
- `Called` carries the call, output, and start and finish times. It includes
  outer model refusals, while inner pre-execution refusals raise without
  `Called`.
- `Stopping` carries the reply, open-hold count, `quieted` (`end_turn()`), and
  `awaiting` (pending background wake). It runs only when no steering input
  continues the turn.

- `PreCompact` observes an ordinary or forced fold before the strategy changes
  saved state. Its context reaches the fold's summaries, merges, and notes
  rewrites, never the transcript, and it cannot stop the fold. Its `ask` puts a
  question to the session's model over the request as it stands, without running
  hooks or changing the transcript; a session's own Python hooks use it through
  `event.ask`.
- `PostCompact` observes a committed fold before the next request is prepared.
  It cannot stop the request or add model context.

A turn an [external agent](acp-client.md#request-boundaries) runs asks the same
hooks. `Prompted` is asked before the agent hears of the turn, `Stopping` when a
prompt of the agent ends with nothing more to send, and the compaction hooks
around a fold of its history. A PreCompact `ask` is put to the agent, at the end
of the conversation it holds.

See
[`hook.Event` and `hook.Call`](../packages/albedo_sdk/src/albedo_sdk/hook.gleam),
[the model loop](../apps/albedo/src/albedo/agent/model_loop/loop.gleam), and
[Python reporting](../python/runtime/wire/albedo_hook.py).

## Hook context

A hook is a `fn(hook.Context, hook.Event) -> hook.Verdict`, declared statically
via `HookPlugin` or dynamically on a managed contribution when preparation state
is needed. `hook.Context` carries the calling session, loaded workspace, and the
extension's capability-limited storage handle.
[`composition.hooks`](../apps/albedo/src/albedo/assembly/composition/composition.gleam)
builds contexts via `extension.hook_context` on every lookup. Read handles,
sessions, and workspaces from the context instead of capturing handles during
preparation because compositions copy across processes
([extension storage](extensions.md#extension-storage)).

For a static hook that receives every inner Python call, use
`extension.hook_plugin(ask)`. To select calls, supply a resolver to
`HookPlugin(ask, inner_hook_calls)`. The host calls the resolver whenever it
reads the static declaration. Managed hooks supply the resolved value directly.
`None` reports every inner call, `Some(names)` reports the named calls, and
`Some([])` skips inner reports. Lifecycle events still reach the hook.

Checklist and Honcho observe lifecycle events and declare an empty list. At
composition time, the command hooks extension allows all inner reports when it
has `PreToolUse` or `PostToolUse` commands and otherwise allows none. The daemon
sends the union to kernels, waits for unrestricted reporting acknowledgment
before live rebinds, clears filters on detach or reattach, and rejects stale
replays.

## Combining verdicts

[`hook.ask`](../packages/albedo_sdk/src/albedo_sdk/hook.gleam) calls hooks in
[`composition.hooks`](../apps/albedo/src/albedo/assembly/composition/composition.gleam)
order. It runs the harness base first, followed by selected extensions in
registry order (static hooks in plugin order before managed hooks). Do not
reorder hooks elsewhere. Argument replacements chain sequentially so later
gating hooks inspect final arguments. First block and first halt win, context
and notes accumulate, and crashed hooks add a note and proceed.

`hook.route` handles kernel inner-call reports and returns a halt as a refusal.
Outer notes publish to the user via the model loop, while
[`albedo_hook.py`](../python/runtime/wire/albedo_hook.py) prints inner notes and
context into cell output (capped at 65,536 characters). Synchronous `host_now`
reporting in [`albedo_cells.py`](../python/runtime/cells/albedo_cells.py) waits
up to 30 seconds, whereas async reporting waits without that timeout. Ordinary
errors fail open.

## Command hooks

The [hooks extension](../extensions/hooks/README.md) reads
`$ALBEDO_HOME/hooks.json`, at most 1 MiB of UTF-8 JSON, and maps events to
`UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `Stop`, `PreCompact`, and
`PostCompact`. It runs matching shell commands via
[`albedo_hook_command.py`](../python/runtime/process/albedo_hook_command.py)
with process-group cleanup (600 s per-command default timeout, 660 s extension
helper timeout) and fails open on non-2 errors or invalid output. Exit status 2,
`decision: "block"` and `permissionDecision: "deny"` block. So does
`permissionDecision: "ask"`, with `permissionDecisionReason` as the reason,
because Albedo has no approval prompt. The extension fails closed, ending the
turn, when the helper's verdict is too large to read whole, except for
compaction hooks. Compaction hooks report progress in the compaction status and
cannot veto a fold. See the extension's
[compaction hook contract](../extensions/hooks/README.md#compaction-hooks) for
payloads, output, and deadlines.

Plain matchers such as `^Bash$` or `Edit|Write` cost the least, because an event
they don't match starts no process.

## Session hooks

A session can set its own hooks: plain Python functions, saved by source in the
hooks extension's table and run in the session's kernel on the same events. The
extension posts a `session_hook` frame through the `KernelEvents` capability and
waits for the kernel's verdict, so a session hook needs no host process. Calls a
cell makes hold the kernel's loop, so the kernel runs the session's hooks on
those itself before reporting them. See the extension's
[session hook contract](../extensions/hooks/README.md#session-hooks).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Agents](agent-sessions.md)
- [Honcho](../extensions/honcho/README.md)
- [Plugins](plugins.md)
