# Agents (`albedo_ext_agents`)

`"agents"` ([`extension.gleam`](src/albedo_ext_agents/extension.gleam), on by
default) spawns child and peer sessions, tracks family state and progress,
searches sessions and transcripts, queries running session processes, and loads
explicit prompt files.

- **Requires**: `["mail"]`
- **Uses**: `capability.Correspondence`, `capability.History`,
  `capability.Inbox`, `capability.KernelResources`, `capability.Mail`,
  `capability.Remote`, `capability.SessionControl`, `capability.Sessions`,
  `capability.Worktrees`
- **Tables**: `[]` (core owns the `family` tables)
- **Plugins**: `ServicePlugin`, `ToolPlugin` (`agents`, `prompts`),
  `ManagedPlugin`

[`agents.py`](../../python/bindings/session/albedo_plugins/agents.py) exposes
the Python client API:

- Module helpers include `agents.start` (root peer), `agents.get`,
  `agents.models`, `agents.set_role`, `agents.progress`, `agents.cancel_all`,
  `agents.sessions`, and `resources.query`.
- Methods on `Agent` (`Agent.spawn`, also called as `agents.self.spawn` for
  children) include `messages`, `search_messages`, `switch`, `close`, `cancel`,
  `delete`, and `set_verifier`.

[`prompts.py`](../../python/bindings/session/albedo_plugins/prompts.py) exposes
`PromptSet`, `PromptSource`, `CompactionPolicy`, `prompts.compose`, and
`prompts.load_files`.

Snapshots from `get`, `children`, `siblings`, and `sessions` report
`running=True` while waiting to retry a provider request. `retry_error` gives
the category, `retry_attempt` the next attempt number, and `retry_at_ms` its
scheduled start in Unix milliseconds. All three are `None` outside backoff. Read
a new snapshot to refresh them.

## Starting agents and prompts

`agents.start` and `agents.self.spawn` validate non-empty tasks, accept
`prompts=` (literal text or `PromptSet`, never persona IDs), and accept optional
`assistant_name`. When the caller omits `model` (`""`), both require `prompts`.
Otherwise, the daemon uses ordinary model fallback. `spawn` caps `verifier` at
4,096 Unicode scalars and accepts `cyber_access` and `worktree`. Both, and
`switch`, accept `tier`, refused unless the model offers it.

Only `agents.self.spawn` accepts `kernel=rem`. It transfers an idle remote
visit, paired or over SSH, including its Python objects, to the child. All
aliases in the parent lose access. For a separate process use
`cwd=rem.workspace` instead. See
[handoff limits and recovery](../../robot-docs/agent-sessions.md#giving-a-visit-to-a-child).

The RPCs reject non-string values for `role`, `verifier`, `cwd` and the
`resources` target. For `set_role`, omit `id` or pass null to update the caller.
A malformed ID leaves the role unchanged.

If a start fails, the extension removes an automatically created worktree only
when the session store confirms that it is unoccupied.

`prompts.load_files(paths)` calls
[`sdk/prompt_files`](../../packages/albedo_sdk/src/albedo_sdk/prompt_files.gleam)
to read 1 to 32 explicit absolute regular UTF-8 files (not restricted to `.md`)
on the daemon host.

## Mesh discovery

`agents.sessions()` searches the home daemon and reachable mesh peers. Use
`machine="local"` to search only the home daemon. A mesh name or machine ID
selects one computer and reports an error if it cannot answer. Broad searches
skip peers that time out or exceed the reply budget.

The binding merges each computer's results in activity order, using the last
answer time or the UUIDv7 creation time for sessions without answers. It applies
`offset` and `limit` once to the merged list. Select one machine to page past
1000 matches. The home daemon excludes the caller's own messages from search.

Remote snapshots carry the computer name in `machine`. Their `id`, `parent.id`
and `started_by` include the endpoint ID so a name change cannot redirect mail.
Pass the snapshot or its `id` to `mail.submit` or `mail.request`. Transcript
reads, worktree operations and session controls require a local handle.

## Services, discovery, and workflow

- [`service.gleam`](src/albedo_ext_agents/service.gleam) serves
  `POST /extensions/agents/sessions` (local results only, no fan-out) and
  `POST /extensions/agents/sessions/{id}/{op}` (`switch`, `close`, `cancel`,
  `messages`, `search_messages`, and cross-daemon `moved_here` calls).
- [`sessions.gleam`](src/albedo_ext_agents/sessions.gleam) filters by `query`,
  `cwd`, `open_only`, and `top_level_only` (`limit` clamped to `1..100`), backed
  by trigram FTS5 search (`transcript_text` and `transcript_text_pending`).
- [`resources.gleam`](src/albedo_ext_agents/resources.gleam) reports live kernel
  and job processes for a session, filtered target, or all sessions.
- `agents.delete` refuses deletion and directs callers to the session browser.
  `Agent.close()` marks the member closed first (sending notice letters for
  dropped mail), saves the namespace, and stops the kernel and jobs.
- `ManagedPlugin` adds family doctrine context and a `Stopping` hook (declaring
  `inner_hook_calls: ["mail.submit"]`). That hook reminds an un-quieted child
  once before forwarding its reply unreviewed, and defers reminders while a
  completion wake is pending (`kernel.awaits_wake`).

See [agent sessions](../../robot-docs/agent-sessions.md) for the core
coordinator and family table contract.
