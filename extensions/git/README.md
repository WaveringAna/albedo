# Git worktrees (`albedo_ext_git`)

`"git"` ([`extension.gleam`](src/albedo_ext_git/extension.gleam), on by default)
contributes the Git worktree provider (`kind: "git"`).

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `WorktreePlugin`

`provider` implements `detect`, `create`, `list`, `remove`, and `adopt`, running
`git` through the host-supplied `local_command.Runner` so the extension never
spawns OS processes directly. [Worktrees](../worktrees/README.md) exposes the
model API and context, while core owns checkout layout, persistence, and session
occupancy ([worktrees](../../robot-docs/worktrees.md)).
