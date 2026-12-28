# Worktrees

The [worktrees extension](../extensions/worktrees/README.md) exposes isolated
version-control checkouts through the host's worktree service:

- [`sdk/worktree`](../packages/albedo_sdk/src/albedo_sdk/worktree.gleam) defines
  `Provider` (`WorktreePlugin`), `Worktree`, the `Worktrees` capability record,
  `Origins`, and path and command helpers (preserving whitespace in names).
- Core [`worktree`](../apps/albedo/src/albedo/workspace/worktree.gleam) owns
  `worktrees` and `agent_worktree_caches`, placement and naming, provider
  detection, occupancy checks, `remove` with followers, `observation/bus`
  running-session lookup, and `worktree_sql.forget_session` cleanup.
- The
  [transfer adapter](../extensions/worktrees/src/albedo_ext_worktrees/transfer.gleam)
  leaves both tables on the source daemon when a session moves. Checkout paths,
  devices and inodes belong to that daemon's filesystem.

| Function                                                                                        | Owner                                                      |
| ----------------------------------------------------------------------------------------------- | ---------------------------------------------------------- |
| `Repo`, `VcsEntry`, `CreateSpec`, `Provider`, `RemoveError`, `Worktree`, `to_json`              | SDK                                                        |
| `Worktrees`, `Request`, `Origins`, `no_origins`                                                 | SDK capability and origin types                            |
| `join_path`, `relative_subdir`, `parent_dir`, `find_checkout`, `present`, `strip_suffix`        | SDK path helpers                                           |
| `exec`, `is_dir`, `is_file`, `read_file`, `ensure_dir`, `delete_tree`                           | SDK (`exec` uses host `Runner`)                            |
| `walk_files`, `read_bytes`, `read_regular`, `disk_entry`, `lookup`, `git_blob_sha1`, `same_dir` | SDK checkout comparison before removal                     |
| `Identity`, `dir_identity`, `resolved_identity`, `delete_verified`, `discard_created`           | SDK directory identity and deletion bound to it            |
| `initialise`, `worktree_sql.forget_session`                                                     | Core schema setup and `runtime.cleaners` cleanup           |
| `valid_name`, `repo_slug`, `sanitize_slug`, `base_dir`, `worktree_path`, `worktree_id`          | Core checkout placement and naming under `$ALBEDO_HOME/wt` |
| `detect`                                                                                        | Core provider selection (first matching enabled provider)  |
| `create`, `create_for_agent`, `attach_session`                                                  | Core creation and attachment through the capability        |
| `get`, `for_session`, `for_workspace`, `list`, `remove`, `running_occupant`                     | Core reads and removal gated under `Sessions`              |
| `capability`, `origins`                                                                         | Core capability builder and origin lookup                  |

## Layout

`base_dir` places managed checkouts under `$ALBEDO_HOME/wt/<repo>/<checkout>`.
The `Worktree` record distinguishes checkout root `path`, `origin`, and
`workspace` (preserving subdirectories). Creation rejects remote SSH locations.

## Worktree providers

Version-control extensions ([`git`](../extensions/git/README.md) and
[`jj`](../extensions/jj/README.md)) register `WorktreePlugin` providers executed
through host-supplied
[`local_command.Runner`](../packages/albedo_sdk/src/albedo_sdk/local_command.gleam)
([`local_run.gleam`](../apps/albedo/src/albedo/workspace/local_run.gleam)) so
providers never spawn OS processes directly. `create` cleans up the checkout if
recording in SQLite fails. `Request.kind` matches provider kinds
case-insensitively.

`create_for_agent` makes a repository of a plain folder with the first enabled
provider that has an `adopt`, which is `git`. `adopt` commits every file Git
does not ignore and removes its `.git` again when a step fails. Core refuses the
home folder and its parents, and `git` refuses a folder that holds other
repositories. `create`, behind `worktrees.create`, never adopts.

Providers follow these rules:

- Pass `--` before every path or ref argument, and refuse a ref or revision that
  starts with `-`.
- Fail closed when a check cannot run. Git refuses removal when `for-each-ref`
  cannot confirm that a branch contains the checkout's `HEAD`.
- Keep reads read-only. `jj` inspects changes with `jj diff` and a disk walk
  against `@` rather than `jj status` or `workspace update-stale`, which rewrite
  the working-copy snapshot.
- Count everything on disk that the commit does not track as a change, so
  removal without `force` refuses a checkout that holds untracked or ignored
  files, a special file such as a FIFO, a file name that is not UTF-8, or a
  `.git` directory. `walk_files` lists every entry that is not a directory for
  this reason, reads names with OTP's `list_dir_all`, and fails on a name it
  cannot compare rather than skipping it. Compare each tracked entry's type and
  execute bit as well as its contents, and a symbolic link's target rather than
  what it points to. `jj` reads all of these from one `jj file list -T` and, in
  a git-backed store, compares object ids with the git blob id of each file or
  link target. Only the `.git` pointer file that links a colocated workspace to
  its own git worktree is not a change, and that worktree's index must hold
  nothing staged; see the [jj provider](../extensions/jj/README.md).
- Never read incomplete output as evidence. The runner ends a command whose
  output passed its cap `Truncated`, and `worktree.exec` answers that as an
  error whatever the exit status.
- Check an entry's type before reading it (`read_regular`), so a FIFO is never
  opened, and tell a path that is gone (`enoent`) from one that cannot be
  inspected (`dir_identity`, `lookup`). Only the first is absence.
- Read state the tool owns from the tool, not from a cache. `jj` reads every
  workspace's raw name and recorded root from one `jj workspace list`, because a
  rename, a forget, or a recreated name changes a root without telling the
  daemon.
- Confirm what a directory is from the directory before removing it, not from a
  name. A `jj` name can move to another directory, another workspace can take
  the recorded directory, and a directory can be replaced by another repository.
  `jj` removes `path` only when its `.jj/repo` resolves, as jj resolves it, to
  the same directory as this repository's store, its working copy names the
  workspace being removed, and jj records `path` as that workspace's root.
  Compare directories by device and inode, not path strings: `..` after a
  symbolic link leaves the link's target.
- Answer `Elsewhere`, which `force` cannot override, when `path` is not
  confirmed to be the checkout being removed, including when the provider cannot
  read what it is. Answer `Unclean` for every other refusal.

## The worktrees capability

Extensions use `worktrees` on `host.Context` and `extension.Preparation` instead
of importing core. Requiring both `Worktrees` and `Sessions` gates every
operation. Denied capabilities refuse mutations and return `None` for
`for_session` and `running_occupant`. Only `worktrees` and `agents` declare the
capability.

`remove` refuses main checkouts, paths outside `$ALBEDO_HOME/wt`, and occupied
running sessions unless `force` is set. With `force`, it deletes the checkout
even when the provider answers `Unclean`, but never when it answers `Elsewhere`.
When the worktree's provider is not enabled, nothing can check whose the
checkout is or what it holds, so `remove` refuses while the checkout is on disk,
`force` included, and only drops the record of one that is gone. A path counts
as inside `$ALBEDO_HOME/wt` by that name or by its real path, because jj and git
report real paths when the home is reached through a symbolic link.

Core deletes only the directory it found at the path before the provider looked
([`delete_verified`](../packages/albedo_sdk/src/albedo_sdk/worktree.gleam)): it
records the directory's device and inode, renames the path to a private name in
the same parent, checks the renamed directory is that one, and only then deletes
it. A directory put in its place since is renamed back and the removal fails. A
path that was absent authorizes only dropping the record. A creation whose
record fails undoes its checkout the same way, bound to the directory the
creation made (`discard_created`): it removes the checkout with `force` and
leaves it when the provider answers `Elsewhere`, as when the workspace was
renamed in the meantime. OTP has no `openat`, so a directory swapped out and
back again between the provider's checks and the rename goes unseen. Removal
deletes the checkout and runs all declared `WorktreeRemoved`
[followers](plugins.md#daemon-contributions) in the deletion transaction.
Creation runs `WorktreeCreated` in the insertion transaction, where `links`
reconciles membership and `work` moves work-ledger items to origin on removal.
`personas` deletes the persona heads, baselines, and definitions scoped to the
removed workspace. Closing an agent does not remove its worktree.

## Build cache cleanup

Use [`albedo worktrees usage`](../cli/internal/cli/storage.go) to see logical
file sizes by checkout, including unregistered folders. Shared blocks can make
the space recovered smaller. Preview eligible outputs with
`albedo worktrees gc --dry-run`. For manual cleanup, finish any external builds,
stop the daemon and run `albedo worktrees gc`. The
[storage helper](../apps/albedo/src/albedo/records/storage/accounting/storage_cli.gleam)
takes the home lock before applying cleanup.

The [registry](../apps/albedo/src/albedo/session/registry.gleam) monitors one
[cache worker](../apps/albedo/src/albedo/session/registry/maintenance.gleam)
separately so a large checkout scan cannot hold up session maintenance. It
checks at the first sweep and daily thereafter. Between daily sweeps it checks
hourly when eligible worktrees exist. A worktree directory total of at least 10
GiB or less than 5 GiB free triggers an earlier pass. Set
`ALBEDO_WORKTREE_BUDGET_GIB` in the daemon environment to change the soft
threshold. Zero disables automatic cleanup. A pass considers all eligible
checkouts, oldest closure first. It never removes a checkout or a branch.

[Creation](../apps/albedo/src/albedo/workspace/worktree.gleam) records the
directory identity only for automatically created agent worktrees. The
[candidate query](../apps/albedo/src/albedo/workspace/worktree/sql/cache_candidates.sql)
requires an attached Git agent closed for at least an hour and no other session
pointing into the checkout. Older checkouts, explicit worktrees, deleted session
records and jj workspaces stay untouched. The daemon skips live sessions and
held kernels. Stop external tools before manual cleanup. Albedo cannot observe
every process started outside the session.

[Artifact discovery](../apps/albedo/src/albedo/workspace/worktree/artifacts.gleam)
checks checkout identity, repository membership and ignored build roots beside
tracked manifests. The
[file checks](../apps/albedo/src/albedo/workspace/worktree/cache_files.gleam)
recognize Gleam module caches and metadata under `_gleam_artefacts`, Cargo
targets named by compiler dependency files and completed incremental caches
under a tagged target. Source copies, headers and unrecognized outputs stay. A
link, nested directory, unexpected file, unreadable entry or write within the
last hour protects its whole cache directory.

Before removing files, the worker
[sets the directory aside](../packages/albedo_sdk/src/albedo_sdk/worktree.gleam)
under a private name and checks its identity, contents, Git index, ignore rules
and session eligibility again. A failed check restores the directory or reports
where it remains. Cleanup unlinks only the inspected files and removes the empty
directory. A subsequent build may recompile dependencies.

## Agents

Agent creation accepts an existing worktree or request to create one, placing
the child's workspace inside the checkout. See
[worktrees extension](../extensions/worktrees/README.md) and
[agents](agent-sessions.md).

## Filter sessions by worktree

The
[`worktree` predicate](../apps/albedo/src/albedo/session/registry/session_collection/sql/worktree_predicate.sql)
matches sessions at a recorded checkout's `workspace`, `path`, subdirectories,
or under `$ALBEDO_HOME/wt/<repo>/<checkout>` even after removal.
`GET /sessions?worktree=true` lists matching sessions and `false` lists others.

## Managed context

Worktree sessions receive managed context from the `worktrees` extension naming
checkout and origin for shared memory and work items
([workspaces](workspaces.md)).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Agents](agent-sessions.md)
- [Files extension](../extensions/files/README.md)
- [Plugins](plugins.md)
