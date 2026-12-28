# Worktrees (`albedo_ext_worktrees`)

`"worktrees"` ([`extension.gleam`](src/albedo_ext_worktrees/extension.gleam), on
by default) lets models create, inspect, query, and remove isolated checkouts
through the host worktree service.

- **Requires**: `[]`
- **Uses**: `capability.Sessions`, `capability.Worktrees`
- **Tables**: `[]` (core owns `worktrees` and `agent_worktree_caches`)
- **Plugins**: `TransferPlugin`, `ToolPlugin` (`worktrees`), `ManagedPlugin`

[`worktrees.py`](../../python/bindings/session/albedo_plugins/worktrees.py)
exposes `worktrees.create`, `get`, `query`, `list`, and `remove`, delegating to
[Git](../git/README.md) and [Jujutsu](../jj/README.md) `WorktreePlugin`
providers through the host's `Worktrees` capability. `ManagedPlugin` injects
checkout and origin context for worktree sessions, identifying the origin as the
shared scope for project memory and the work ledger.

See [worktrees](../../robot-docs/worktrees.md).
