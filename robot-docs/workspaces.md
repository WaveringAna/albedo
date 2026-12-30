# Workspaces

A session workspace identifies the directory where its work runs. The daemon
represents it as a local path, an SSH location or a paired machine and path.
[Worktrees](worktrees.md) are separate checkouts that can supply a workspace.

## Locations

A location is the SDK's value
([`sdk/location`](../packages/albedo_sdk/src/albedo_sdk/location.gleam)), and
every check that reads a disk or a host is core's
([`locations`](../apps/albedo/src/albedo/workspace/locations.gleam)).
`location.parse` accepts local strings beginning with `/` or `~`, and remote
locations of the form `[user@]host:/absolute/path`. Bracketed IPv6 addresses are
supported. Remote paths are normalized lexically, which does not resolve
filesystem links. User and host names must begin with a letter or digit.

A paired kernel uses `iroh://<machine-id>/absolute/path` with a 64-digit
lowercase hex ID. [Agent creation](agent-sessions.md#remote-workspaces) resolves
names before storing that location. The kernel driver uses the same probe,
bridge and cleanup commands as SSH. On a paired target
[`mesh/kernel.py`](../python/runtime/services/mesh/kernel.py) opens a stream on
the controller's kernel service. The receiving daemon checks the workspace,
bundle and modules. A failed mesh connection never falls back to SSH.

`locations.workspace` validates an existing local directory when a session is
created or moved. It resolves remote `~` through SSH, but accepts an absolute
remote path without checking its existence at that point. A later operation can
fail when the host or directory is unavailable.

`locations.exists` observes a local or remote folder without opening it. An
unreachable host returns an error, not a missing-folder result. The remote probe
and gather retain their separate time bounds.

[`ssh`](../apps/albedo/src/albedo/workspace/ssh.gleam) caches each host's probe
result for 1 minute when ready and 5 seconds on failure, so repeated reads of an
unreachable host do not each wait on SSH. `ssh.ready` returns that cached
failure. An SSH relay opened for a move, its completion, or letter forwarding
connects through `ssh.reach`. A cached failure in `ssh.reach` starts a fresh
probe, so an action taken after the host comes back is not refused on an earlier
answer. The daemon's cache probes through `albedo_ssh.py`, while
`ssh.start_cache` accepts a custom prober so tests can exercise the cache's
rules without SSH.

A [`relays.Relay`](../apps/albedo/src/albedo/records/transfer/relays.gleam)
holds the target daemon's home and two functions, one to send an HTTP call and
one to close the relay. The move steps that reach a target take the connector as
a parameter (`moves.preflight_with`, `moves.finish_with`), so a test can pass a
relay that calls a daemon in the same VM or simulates a connection failure.

For a move to `name:/absolute/path`, `relays.destination` checks
`$ALBEDO_HOME/iroh/peers/<name>/id`. If the peer directory exists, use the
machine name without an SSH user. An unreadable or invalid identity refuses the
move. With no peer directory the target uses SSH. `iroh://name/absolute/path`
requires a paired identity. A full machine id can replace the name in that URI.
The [move driver](../apps/albedo/src/albedo/records/transfer/moves.gleam) stores
`iroh://<id>/absolute/path` so retries, completion and
[forwarded mail](../apps/albedo/src/albedo/records/transfer/forwarding.gleam)
keep addressing that machine after a restart or alias change. Losing mesh access
does not switch a stored move to SSH. The move driver resolves names
independently of the agent binding.

On the mesh, `relays.connect` starts the
[relay](../python/albedo_transfer_relay.py) on the source. It dials the target
through the local `mesh/control.sock` once per HTTP request. The first dial
returns the target home. The source sends no bearer token. Over SSH the relay
runs on the target and reads that daemon's token there.

The SSH relay starts in the host's login shell, so its first answer waits on the
user's profile as well as on SSH. A relay that has not answered by its deadline
reports `"can't reach the albedo daemon"`, so do not give the preflight's relay
less time to start than its SSH probe (`moves.preflight_relay_open_ms`). With
less time, a reachable target that a move would reach is reported out of reach,
and the user gets the wrong remedy. The move's own steps allow 30 seconds.

[`locations.to_wire`](../apps/albedo/src/albedo/workspace/locations.gleam)
builds the session's location record. It passes the daemon's cached `ssh -G`
lookup to
[`location.label`](../packages/albedo_sdk/src/albedo_sdk/location.gleam). The
SDK shows a remote host's alias and keeps an explicit `user@` unless SSH would
select the same user. The daemon caches the lookup for its lifetime, including
failures. Local paths have no host label.

Extensions reach these checks through the `hosts`
[capability](extensions.md#extension-capabilities)
([`sdk/hosts`](../packages/albedo_sdk/src/albedo_sdk/hosts.gleam)) on
`extension.Daemon` and `extension.Preparation`. It lets extensions `observe` a
host's cached probe, check whether a folder `exists`, and resolve a `workspace`.
The links extension declares `hosts` to show members' presence. It is separate
from `Remote`, which reaches sessions on other daemons.

## Linked workspaces

[`links`](../packages/albedo_sdk/src/albedo_sdk/links.gleam) provides read-only
workspace group and origin lookups (`members`, `explicit_group`, `origin`, and
`group`) plus `create_in` over the `workspace_links` table. Linked workspaces
retain their own data while group readers can include the other members. Linking
and unlinking are separate from creating a [worktree](worktrees.md).

The links extension owns membership changes, session notifications, and
`capture` queries through `ledger_sql.linked_workspaces`. See its
[service](../extensions/links/src/albedo_ext_links/service.gleam),
[ledger](../extensions/links/src/albedo_ext_links/ledger.gleam), and
[linked_workspaces](../extensions/links/src/albedo_ext_links/ledger/sql/linked_workspaces.sql).
The ledger declares `workspace_links` as an adopted table alongside its revision
tables (`link_revision_clock`, `link_revisions`, and
`link_migration_conflicts`). During `ledger.initialise`, it calls
`links.create_in` before running
[`initialise_schema.sql`](../extensions/links/src/albedo_ext_links/ledger/sql/initialise_schema.sql).
[`create_workspace_links`](../packages/albedo_sdk/src/albedo_sdk/links/sql/create_workspace_links.sql)
and `links.create_in` stay in `albedo_sdk/links` under
`albedo_table_ownership`'s `adopted` exemption so SDK's own
`linked_workspaces.sql` read query can access `workspace_links` without
violating the foreign-table check. `links.create_in` checks
`storage.declares_table(ledger, "workspace_links")` so only a host handle or an
extension handle declaring `workspace_links` can create the table, and
extensions query linked rows through `links` group reads or extension-local SQL
rather than an SDK `links.linked` helper.

Group reads also include managed worktrees of each origin, as `links.members`
shows. Which worktree a workspace is and what was made from an origin are core's
records, so every group read takes the `worktree.Origins` carried on its
caller's context (`origins` on `host.Context`, `Preparation`, `Daemon`, and a
sidebar's `extension.Sidebar`). Core's `worktree.origins` resolves that value on
the caller's connection. A failed read, such as before the table exists, acts as
if no worktree contained the workspace.

The links API uses the recorded origin for a managed checkout, its workspace,
and paths inside the checkout. An unrecorded checkout is its own workspace. The
configuration response identifies the origin and lists explicit members, sharing
its ETag and pagination tokens with requests made directly to the origin. For a
merge, the query workspace and the peer path each resolve to their origin. For
an unlink, both the query workspace and the member resolve to their origin, so
unlinking a managed path detaches its origin from the group. The ledger resolves
paths again in the write transaction before checking the observed validators.

At startup and when the daemon records or removes a managed worktree, the ledger
checks legacy explicit memberships. It replaces a managed path with its origin
when the replacement preserves the group's peer relationships, counting multiple
rows that resolve to the same workspace once.

When two groups would claim the same origin with different peer sets, the ledger
keeps the stored rows and returns `409 link_migration_conflict` for the affected
groups, naming a managed path and its origin. Runtime readers still follow the
origin and ignore explicit managed paths in another group. Resolve a conflict by
removing the managed worktree record through the worktrees extension, or by
reconciling the conflicting membership rows offline with a backup before
restarting the daemon. A session transfer carries no links, link revisions, or
migration conflicts.

A change to a group posts a note to every session on this daemon in a member
workspace or in a managed worktree of a member. A join note names the workspaces
that joined, and the host adds what each recipient's own active extensions
report about them through `Daemon.linked_summaries`
([plugins](plugins.md#daemon-contributions)). A session with memory active
receives the memory that its next snapshot will hold for those workspaces,
whereas a session without memory, or whose memory is quarantined, receives only
the join change note.

If a session is preparing when the link commits, its preparation is usually
refused with `"composition inputs changed during preparation"`, and its next
preparation holds the new group in its snapshot. In a narrow window, it can
still publish the older group it read, and it then reads the new group at its
next open or reload.

The host collects all recipients' summaries under one deadline of a few seconds,
so a slow or failing summary drops only itself. When the host cannot read a
session's composition, its note goes out without summaries, and an
already-loaded session sees the joined memory only after it reloads. Links
itself reads no memory.

## Moving a session

[`session_workspace`](../apps/albedo/src/albedo/records/storage/sessions/session_workspace.gleam)
records workspace changes and tracks their application to family members. A
session configuration change and its application are distinct outcomes. The
[session configuration owner](../apps/albedo/src/albedo/records/storage/sessions/session_configuration.gleam)
and
[session workspace owner](../apps/albedo/src/albedo/records/storage/sessions/session_workspace.gleam)
govern the persisted state.

Moving a session between daemons is a separate transfer.
[`transfers`](../apps/albedo/src/albedo/records/transfer/transfers.gleam) owns
export and import, and
[`http_transfers`](../apps/albedo/src/albedo/http/transfer/http_transfers.gleam)
defines the HTTP routes.
[`transfer/segments`](../apps/albedo/src/albedo/records/transfer/segments.gleam)
exports adapter segments and plans row offsets for the import.
[`transfer/codec`](../apps/albedo/src/albedo/records/transfer/codec.gleam) owns
the segment format and streams rows through SQLite statements prepared on the
caller's connection, and its module comment defines the cell encoding. A
zero-byte chunk at a valid offset leaves the staged segment unchanged.
[`transfer_files`](../apps/albedo/src/albedo/records/transfer/transfer_files.gleam)
compares any overlapping bytes before appending the remainder, and a mismatch
leaves the staged segment unchanged. Keep segments byte-identical across
changes. The golden case in
[`transfer_codec_test`](../apps/albedo/test/albedo/records/transfer/transfer_codec_test.gleam)
pins the bytes and digest of a known export.

The [core adapter](../apps/albedo/src/albedo/records/transfer/transfer.gleam)
carries stored media and regular files still in `pastes/<session>` for each
session in scope, including
[uploaded files](../apps/albedo/src/albedo/records/attachments/uploads.gleam)
and [long pastes](../apps/albedo/src/albedo/records/attachments/pastes.gleam).
Earlier messages keep their absolute paths. At activation, `transfers` queues a
note naming the new directory for each affected session unless its inbox is
full. The note does not start a turn. The
[artifact adapter](../extensions/artifacts/src/albedo_ext_artifacts/transfer.gleam)
carries versions and their file contents. The move does not copy workspace files
or unsent media drafts.

Transfer adapters declare which extension data travels. See
[carry rows when a session moves](../docs/extensions.md#carry-rows-when-a-session-moves)
for an adapter's tables, shifts, and activation. A transfer is not ongoing
synchronization between the daemons. After a move, extensions reach the
session's new daemon through `host.Context.ask_moved`, record late arrivals
through `extension.Daemon.tell_refused`, and read the destination host through
`extension.Daemon.moved_host`. The move record belongs to
[`moves`](../apps/albedo/src/albedo/records/transfer/moves.gleam). While listing
bindings or accounting for late occurrences, the source skips an adapter when
all of its declared tables are absent, whereas an adapter with a present table
reports any storage error to the move.

### Preparing a Git handoff

The CLI, the [`/cd` dialog](../web/src/lib/chat/move/GitHandoff.svelte) and the
[composer's move](../web/src/lib/chat/move/move.svelte.ts) request a preview
before publishing. The
[HTTP handler](../apps/albedo/src/albedo/http/http_mesh.gleam) resolves the
source workspace from the session. The
[checkpoint service](../python/runtime/services/mesh/git/checkpoint.py) checks
that the operator approved the current preview, the named remote and specific
worktree paths. It prepares a temporary Git index and creates a new branch only
if the ref is absent. The destination must have the same configured remote. It
checks the commit when creating the worktree, which starts on a local branch of
the pushed name that tracks it. Without a `repo` in the request the destination
clones the remote to `cwd` instead, after checking that it can read the remote
and before the source pushes. The move itself still uses the normal preflight
and checklist. A failed move cannot roll back a Git push. See
[handoff commands](../docs/mesh.md#moving-a-checkout) and the
[two-daemon test](../test/manual/mesh/handoff.py).

`git-copies` tells a client which linked computers already have the repository.
The [source controller](../python/runtime/services/mesh/git/copies.py) reads
each online peer's recent workspaces and asks that peer to compare remotes,
matching a digest of the URL under the same remote name. A computer that did not
answer is left out of the reply, which is different from one that answered
without a copy.

### Move phases

The source's driver in
[`moves`](../apps/albedo/src/albedo/records/transfer/moves.gleam) records each
phase before it leaves it, and a restarted daemon resumes every unfinished move
from its recorded phase (`moves.resume`). It reaches the target through one
relay process and opens it again after a drop. Every call it makes there is one
the target answers the same way when repeated, so a call lost on the way out or
back is simply made again. The target's routes are in
[`http_transfers`](../apps/albedo/src/albedo/http/transfer/http_transfers.gleam).

| Phase        | Calls to the target                                                                          | After a dropped connection or a restart                                                                                                                                                                                                |
| ------------ | -------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `checking`   | None; it waits until no session in scope is mid-turn.                                        | Checks again.                                                                                                                                                                                                                          |
| `exporting`  | Exports here once, then `PUT /transfers/{id}/import` with the manifest; continues to copy.   | Export answers the same manifest for the transfer id, and staging the same manifest and workspace answers the status.                                                                                                                  |
| `copying`    | `GET /transfers/{id}/import`, then `PUT .../segments/{index}?offset=` for each missing byte. | Resumes from the bytes the target reports. A target that lost the import (its staging expired) answers `transfer_not_found`, and the driver stages the manifest again.                                                                 |
| `activating` | One `POST .../activate`, then `GET .../import` only while the import is still activating.    | A repeat is harmless. A segment the target's verification drops (`segment_invalid`, `segment_incomplete`) sends the move back to `copying`. A session that can't run on the profile picked for it fails the move with nothing applied. |
| `checklist`  | None until `finish`, which posts `.../occurrences` over a new connection.                    | `finish` is repeated by the client; see the checklist below.                                                                                                                                                                           |

The activation call carries everything activation needs: the source's protocol,
the profile and model each session runs on, the profile switches the client
picked, and the relatives each moved session leaves on the source. The target
verifies a staged import first.
[`move_profiles`](../apps/albedo/src/albedo/records/transfer/move_profiles.gleam)
checks with `child_models.fits` that each session the client switched can run on
the profile picked for it. When one can't, it answers 422 `profile_unavailable`
with each session's fit, before anything applies. A session on its own profile
goes live all the same. When the target lacks the profile, its input waits there
until someone signs in or picks another model. When the profile there does not
list the model, the session still asks for it, as it does on the machine it
left, and the provider may refuse. A session that names no profile is refused,
since it would run on whatever profile is active there. The source allows this
in the activation (`allow_unfit`), and without that every session must fit,
because an older source may name a profile it only guessed. The target's check
says it takes such sessions (`takes_unfit`). A target that doesn't say so would
refuse them only after the copy, so preflight refuses the move and names what to
do. It records the profile switches and relatives with the first activation, and
applies them in the commit that makes the sessions live. The answer waits up to
ten seconds for the import to go live, so a small move needs no poll.

Once the import is live, its status names the origin of the target's intake
listener (`intake_url`). A binding's `locate` is its path on that listener, so
the driver joins the two for the binding's url on the target without another
call.

A clean move makes one staging call, one call per segment chunk, and one
activation call; the preflight is one call to `POST /transfers/check`.
[`move_driver_test`](../apps/albedo/test/albedo/records/transfer/move_driver_test.gleam)
drives the phases against an in-process target and drops the connection or stops
the source at every call.

Do not add a call to a phase without a repeat answering the same, and do not
make the driver depend on a call's answer it can't read again after a restart.

Deleting a moved session on the source removes the records of its ended moves,
active or failed, with their occurrences, because they name the host and home
the session went to. A move still running keeps its record for its driver.

Each owner keeps its stored states as a type with one codec for the stored and
HTTP spelling. `transfers` owns `TransferState` and `TransferRole`, and `moves`
owns `MoveState` and the binding status. A move reads the target's import state
through `transfers.parse_state`. Bind states through the owning codec. Recovery
queries name the admitted or excluded states, and guarded transitions bind the
expected state separately from the next state. The guard keeps a stale caller
from overwriting a newer transition.

### Moves between versions

Moves between daemons of different builds are supported in one direction only,
from an older daemon to a newer one. Both must speak the same
`transfer.protocol`. Every answer of the transfer routes a move calls, a refusal
too, names the target's protocol, and the source refuses one that names another
or none (`relays.speaking`) as `transfer_protocol`, saying which side to update.
A daemon from before protocol 3 names none. The target refuses a manifest,
check, or activation that names another protocol.

A move to an older daemon is unsupported when the carried schema differs. The
export lists every carried table and every column in the manifest, including
empty tables. An older target does not know a table or column added since its
build. It refuses the manifest at staging, in `transfers.known`, when a segment:

- names an extension the target lacks (`transfer_unsupported`), or one built in
  there that failed to load (`transfer_extension_unavailable`, where older
  targets answer `transfer_unsupported`)
- names a table that extension does not carry there (`transfer_unsupported`)
- has a different table version (`transfer_version`)
- has a column the target's table lacks (`transfer_version`, as
  `owner/table here lacks column`)

The source keeps the target's detail, which names the first thing it lacks, and
reports `transfer_version` as `transfer_target_older` (`relays.staged`). It
keeps `transfer_unsupported`, because a target from before
`transfer_extension_unavailable` gives it both for an older build and for an
extension that failed to load. The move then fails before anything goes live on
the target, and before the target writes a receipt or staging directory. The
source keeps the session, its bindings stay armed, and it still takes input.

The preflight asks the target before a move starts, through
`POST /transfers/check`
([`transfers.check`](../apps/albedo/src/albedo/records/transfer/transfers.gleam)).
The source sends `transfers.shape`, containing every table the export would list
with its version and this daemon's columns without rows, plus one file entry for
each owner that carries files and no tables (such as memory) when that owner has
files to send. The target runs the same `known` checks and nothing else, reading
table columns without writing any receipt or directory, running expiry, or
checking free space.

Because the check knows which extensions are quarantined, the source reads a
missing extension or table from it as `transfer_target_older`
(`relays.checked`), while `transfer_extension_unavailable` stays as it is.
Either code makes the preflight unavailable with that `code` and the target's
detail. A target from before the route returns 404 or 405 without a protocol,
which the preflight refuses as `transfer_protocol`.

Clients read these codes for a person and keep the target's detail as secondary
text. `transfer_target_older` asks to update albedo on the target.
`transfer_extension_unavailable` says the extension failed to load there, with
no update advice. `transfer_unsupported` names both causes. See the
[terminal client](tui.md#moving-a-session) and the
[web client](web.md#moving-a-session).

The daemon has no ordered version to compare. `/server` reports a build label
and digest, which distinguish two builds without showing which is older. The
schema checks are what decide.

Keep older-to-newer moves working:

- Keep adapter names stable. The target finds a segment's adapter by its owner
  name, so a renamed or removed adapter refuses segments from older daemons.
- Keep the segment format byte-identical, as the [codec](#moving-a-session)
  requires.
- Do not bump a carried table's version. The target accepts only its own
  version, so segments from older daemons would be refused.
- Settle rows imported from an older daemon in the adapter's `activate`, as
  webhooks does.

[`move_versions_test.py`](../e2e/scenarios/storage/move_versions_test.py) moves
a session from a pinned older build to this checkout.
[`move_preflight_test.gleam`](../apps/albedo/test/albedo/records/transfer/move_preflight_test.gleam)
checks that the preflight refuses a target that lacks a column, and writes
nothing there.
[`transfer_check_test.gleam`](../apps/albedo/test/albedo/records/transfer/transfer_check_test.gleam)
covers each refusal code, including a quarantined extension. See
[mixed-version moves](testing.md#mixed-version-moves).

Starting an older daemon on a whole home that a newer one upgraded is a
different case. See [downgrades](migrations.md#downgrades).

## Browsing

Without a `location`, `GET /workspaces` lists workspace paths from session
history. Its optional `worktree` filter uses the same
[managed checkout rule](worktrees.md#filter-sessions-by-worktree) as the session
list, before paging. With `location`, the endpoint browses directories instead.

[`folders.directory`](../apps/albedo/src/albedo/workspace/folders.gleam) returns
a directory listing for the folder picker. The same module owns file reads and
existence checks. Remote locations use the location and SSH handling in that
module, so an unavailable host is a distinct failure from a missing local
directory.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Worktrees](worktrees.md)
- [Session attachment](sessions.md)
- [Test execution](testing.md)
- [Terminal client](tui.md)
- [Web client](web.md)
