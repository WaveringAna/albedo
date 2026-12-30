# Agents

Core owns the coordinator interface, family database tables, and limits, while
[the agents extension](../extensions/agents/README.md) owns Python RPC, prompt
file loading, and HTTP service routes.

[`sdk/session_control`](../packages/albedo_sdk/src/albedo_sdk/session_control.gleam)
provides typed operations (`Control`) on `host.Context.control` and
`extension.Daemon.control`. Pass that handle directly instead of constructing
`Op` values or storing it globally. The session registry installs the handler in
[`session/session_control`](../apps/albedo/src/albedo/runtime/services/session_control.gleam)
at startup, running calls in the caller's process outside actors. It returns
`"agents are unavailable"` before startup or
`"agents are unavailable; outcome unknown"` on a handler crash.
`/kernel restart <session>` uses the same coordinator. Every agent is a session
([sessions](sessions.md)).

## Starting agents

`agents.start` starts a root peer and `agents.self.spawn` spawns a child. Both
clients list the two kinds together in the chat of the session that started
them, from `GET /sessions?started_by=`.
[Conversation storage](../apps/albedo/src/albedo/records/history/conversation.gleam)
commits session and origin before posting the task, leaving the peer started and
idle if posting fails. Worktree selection runs before start, and workspaces are
shared unless a worktree isolates the child.

`tier=` picks a [tier](models.md#tiers) the model offers. It can cost more, so a
started session has one only when the caller names it, never the caller's own.
The coordinator checks it in the caller's process before the registry creates
anything, because reading a provider's tiers can wait on its endpoint.
`agents.models(tiers=True)` lists the models that offer tiers.

### Remote workspaces

`agents.self.spawn` and `agents.start` accept a path as `cwd`. To start in the
same folder as a visit, pass `cwd=rem.workspace` after
`rem = await remote.connect("box")`. An omitted location inherits the caller's
workspace. `cwd="box:/srv/app"` prefers a paired machine over SSH.
`iroh://box/srv/app` requires a pair. `ssh://user@box/srv/app` forces SSH. Use
an SSH config alias for a custom port.

`cwd=` passes the [workspace](workspaces.md#locations), not the visiting kernel.
A paired visit pins the machine ID at connection time. The child opens its own
stream over the mesh, so either kernel can stop without closing the other. A
closed or degraded visit cannot supply a workspace. Remote workspaces reject
worktrees and verifier commands.

### Giving a visit to a child

`agents.self.spawn(task, name=..., model=..., kernel=rem)` gives a child the
running Python process of an idle remote visit, paired or over SSH. Its objects
and current directory stay in place. The session workspace is the directory the
visit opened, spelled `[user@]host:/path` for an SSH visit. Every parent handle
to that visit stops working. Use `cwd=rem.workspace` instead if the parent still
needs the visit or the child should start with a clean namespace.

The [binding](../python/bindings/session/albedo_plugins/agents.py) accepts a
live connection, not a host name. Omit `cwd`, `worktree` and `verifier`. The
profile and access must match the parent's. The
[visit host](../python/runtime/services/albedo_visits.py) serves paired visits
from the companion and SSH visits from the staged bridge. It checks the parent,
visit, original folder, bundle and module selection, and on a paired host the
peer and the shared workspace. The visiting kernel refuses to move with
unfinished jobs, calls or other active resources.

[Child admission](../apps/albedo/src/albedo/session/registry/handoff.gleam)
reserves the child before switching owners. The daemon records the new link,
reattaches to that instance and checks readiness before releasing the child for
mail and its task. A refusal before the switch leaves the visit with the parent.
After the switch the parent cannot reclaim it. If attachment fails, or the
daemon restarts with a pending reservation, it closes the child and leaves any
recorded kernel for the orphan sweep.

If the call stops before you get an answer, check `await agents.self.children()`
before retrying. A closed child frees its slot but keeps its name. Use a new
name for the retry. See [kernel ownership](kernel.md#idle-remote-visits).

## Prompt values

Pass literal instructions or a `PromptSet` via `prompts=`. `PromptSet` values
must be resolved before creation, never passed as persona IDs, and children do
not inherit parent overrides. Model, effort, and `assistant_name` remain
independent creation arguments. See [prompt values](prompts.md),
[personas](../extensions/personas/README.md), and
[the agents extension](../extensions/agents/README.md).

## Relationships and operations

`agents.self` and `agents.get` provide handle access to `children`, `siblings`,
`switch`, `close`, and `cancel`. A `switch` of a busy session waits in its
[queued change](models.md#changes-during-a-turn). A switch to another model
drops the tier, pending or saved, unless it names one, and a switch to the same
model changes the tier alone. Parent hooks monitor child replies to enforce
verification and parent answers unless a background wake is pending
(`kernel.awaits_wake`).

Live agent snapshots include the next attempt, a short reason and a Unix
millisecond timestamp during [provider backoff](provider-requests.md).
[`bus_queues`](../apps/albedo/src/albedo/platform/bus/bus_queues.gleam) reads
the running owner and retry together. A monotonic deadline ends the backoff even
when the next attempt produces no output. An immediate empty-reply retry has no
backoff. The [agents binding](../extensions/agents/README.md) names the snapshot
fields.

## Messages and resources

Handle `messages` and `search_messages` read session transcripts, and
`agents.sessions` filters open or closed and top-level sessions before
pagination.
[The text index](../apps/albedo/src/albedo/records/storage/transcript/transcript_text.gleam)
keeps lowercased trigrams in FTS5 without storing text or positions. SQLite
triggers put each new or rewritten row in `transcript_text_pending`. To avoid
rewriting index pages for a few rows at a time, the maintenance sweep waits for
64 rows or 256 KiB of decoded payload before indexing a batch. Startup indexes
any remaining rows. Searches include pending rows as candidates without waiting
for indexing. Queries shorter than three code points scan all sessions.
`resources.query` reports live kernel and job processes without guaranteeing
continued process life.

## Limits

The `subagents` settings section in
[`family_limits`](../apps/albedo/src/albedo/platform/settings/family_limits.gleam)
defaults to 12 open children per parent and depth 3 (`-1` disables either
limit), enforced by
[`family.link_in`](../apps/albedo/src/albedo/records/storage/sessions/family.gleam).
The same module owns family tables and schema setup, with capability-checked
helpers in [`sdk/family`](../packages/albedo_sdk/src/albedo_sdk/family.gleam)
([core table operations](extensions.md#core-table-operations)). Remote lookups
check `family_remote` stubs first, and correspondents use
`family.Correspondents`. Use direct mail by session ID instead of extra nesting
for messaging.

## The order of agents

Clients list what a session started in three groups: working, idle, then closed,
which also holds archived sessions with no turn in hand. In a group a blocked
session comes first, then the latest activity. Keep the
[TUI list](../cli/internal/tui/screens/agents/list.go) and the
[web overview](../web/src/lib/sessions/overview.ts) aligned. The TUI's graph
[orders siblings](../cli/internal/tui/screens/agents/order.go) by the most
recent descendant activity, so active children bring their parents' branches up.

## Deletion boundary

`agents.delete` refuses requests because deleting discards worktrees and files
in addition to closing. `Agent.close()` marks the member closed first (rejecting
new mail and sending dropped-mail notices), saves the namespace, keeps files and
transcripts, and shuts down kernels and jobs. Repeat `close` after a timeout to
finish pending cleanup via
[`registry.run_agent_plan`](../apps/albedo/src/albedo/session/registry.gleam)
and [`session.close_agent`](../apps/albedo/src/albedo/session.gleam).

## Related pages

- [All topics](README.md)
- [Agents extension](../extensions/agents/README.md)
- [Change guidance](contributing.md)
- [Session attachment](sessions.md)
- [Inbox](inbox.md)
- [Worktrees](worktrees.md)
