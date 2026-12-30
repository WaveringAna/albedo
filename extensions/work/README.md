# Work ledger (`albedo_ext_work`)

`"work"` ([`extension.gleam`](src/albedo_ext_work/extension.gleam), on by
default) stores a revision-checked work ledger shared across linked workspaces.

- **Requires**: `[]`
- **Uses**: `capability.Inbox`, `capability.Invalidate`
- **Tables**: `work`, `work_sessions`
- **Plugins**: `TransferPlugin`, `CommandPlugin` (`/work`), `ClientPlugin`,
  `ServicePlugin`, `GlancePlugin`, `MigrationPlugin`, `CleanPlugin`,
  `FollowPlugin`, `ToolPlugin` (`work`)

[`work.py`](../../python/bindings/session/albedo_plugins/work.py) exposes
`work.list`, `get`, `create`, `update`, and `delete`, while
[`service.gleam`](src/albedo_ext_work/service.gleam) serves
`/extensions/work/items` and `/extensions/work/items/{id}`. Mutating calls check
the caller's last-read revision. `FollowPlugin` moves ledger entries to the
origin checkout on worktree removal.

`work.update(item.id, revision=item.revision, sessions=[a, b])` replaces the
assignments. Pass one agent handle or session id instead of a list to assign one
session. Omit `sessions` to keep the group or pass `[]` to unassign the item.
`item.sessions` lists the assigned ids.

The first session owns `run`. If you omit `run`, its owner stays first while
assigned. Removing the owner clears the run. Set `run` explicitly to bind it to
the first session you pass. The HTTP API shows that first session as
`session_id`, and each returned item lists the whole group in order as
`session_ids`. Sending `session_id` back unchanged preserves the group. A
different id replaces the group. The API notifies `notify_session_id` if
supplied, otherwise the first session. `/work` requests the notice in the
current session.

Deleting a session removes it from the group and bumps the item's revision. If
the first session goes, the next moves up without inheriting its run. Deleting
the last assigned session deletes the item. Surviving children become root items
with new revisions. Unassigned items survive session deletion.

See [legacy work migration](src/albedo_ext_work/legacy_migration.md) and
[workspaces](../../robot-docs/workspaces.md).
