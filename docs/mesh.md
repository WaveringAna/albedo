# Link your computers

Linked computers list their sessions together, start work on each other and move
sessions between them. `albedo pair` connects a browser instead, and does not
make it one of the computers.

## Join

Open **settings → computers** in the web client, or `/settings › computers` in
the terminal, on both computers.

1. On the first, create a ticket under **add a computer** and copy it. The first
   time, you can also name the computer.
2. On the second, paste the ticket under **join a computer**. It shows a code.
3. The first now shows the second one asking to join. If both show the same
   code, link it.

Any linked computer can add another. In a paired browser or app, **computers**
controls the computer you paired with. You can create or paste a ticket, approve
a matching code, and remove a computer from your phone. The phone itself does
not join the mesh.

The same steps work from a shell. Run `albedo invite` on the first computer and
`albedo join` on the second, which reads the ticket from standard input. Then
run `albedo machines` on the first to see the code, and `albedo accept CODE`. No
account or SSH login is required.

Each ticket lasts five minutes. A join consumes it even before approval. Issuing
another ticket replaces the pending invitation. Restarting the supervisor
discards incomplete invitations. `--name NAME` on first setup selects a short
machine name instead of the hostname. Tests can pass `--relay local` on **both**
computers to restrict the transport to loopback. Ordinary setup uses a public
iroh relay and can switch to a direct path.

Run `albedo machines` to see endpoint IDs, connection status and pending joins.
Use **remove** in the settings, or `albedo revoke NAME`, to remove a member. A
removed computer needs a new Albedo home to link again. The local controller
ends access and propagates a revocation to the other connected members. A
disconnected member cannot learn the revocation until it reconnects. Removing a
peer cannot erase its files, invalidate credentials it has already seen or stop
detached commands on its computer. A revoked name stays reserved and cannot fall
back to SSH. Removing `$ALBEDO_HOME/mesh/enabled` stops this home's mesh service
but keeps the identity, membership and copies on disk.

## Work on a member

```sh
albedo
albedo --on iris
albedo --on iris sessions
albedo --on iris resume SESSION_ID
```

`albedo` lists the sessions of every connected machine together, with the
machine's name before the title of any session that is not on this computer.
Open one to work on it there. **new session on iris** picks a folder on that
machine and starts a session in it. Press escape on the machine's own session
list to come back. To rename, pin or archive a session on another machine, open
it first. Transcript search covers only this computer. `albedo --on iris` opens
the terminal client on that machine alone.

Open `albedo web` on a member to see the connected homes together. A remote
window keeps its original machine ID, even if the connection drops. A paired
browser can connect directly to other members after the computers exchange
browser grants. Pairing once is enough, including for computers added later.
Only public browser keys travel between computers. An explicit
`albedo pair disable` on a computer keeps that computer out of browser pairing.

Revoke a browser on the computer that paired it. Connected peers pick up the
change on their next successful exchange. A peer that cannot reach the issuer
can honor its last grant for up to seven days. To block access sooner, disable
pairing on that peer too. `--relay local` never advertises a browser endpoint.

Board names and layouts sync between browsers through the mesh. Camera views,
active tabs and draft notes stay local. A popped-out window pauses sync for that
board until it returns. An imported terminal waits for a click before it can
start a shell. A paired browser can import older boards individually with
**recover boards**. Choose only boards from the current pairing.

Board writes check the previous revision. Concurrent renames and layout changes
merge independently. Concurrent changes to the same field on different machines
resolve to one value, not a full edit history. Deletion wins over an older
layout. If the browser still has conflicting edits or drafts it keeps a local
copy. See [gateway routing](../robot-docs/web.md#mesh-machines-on-a-gateway).

Inside a session, `rem = await remote.connect("iris")` visits the paired
machine. Compatible callers in the same session share the kernel. Use
`iroh://iris/absolute/path` to require pairing or `ssh://user@iris/path` to
force SSH. Both sides must have matching Python bundles. The receiver defaults
to its home directory. File transfers are limited to that workspace and 64 MiB
per file. A dropped kernel stream gets a 45-second window to reattach to the
same live visitor and host. Neither end replays bytes that the other has
acknowledged. Losing the supervisor or the kernel ends the visit. Transfers on
separate file streams do not resume. The kernel itself runs as the host user,
without a filesystem sandbox.

Use the [move flow](../robot-docs/workspaces.md) to move the conversation to
`iris:/absolute/path`. It transfers session data, uploads and artifact versions,
not the checkout, user credentials, running processes or kernel memory.

## Send mail between agents

An agent can find a session on a linked computer without moving either session.
For example, when exactly one open session matches:

```python
reviewer, = await agents.sessions(machine="iris", query="release review")
await mail.request(reviewer, "can you check the new release notes?")
```

Omit `machine` to include all reachable computers, or pass `machine="local"` for
sessions here. A search across computers skips peers that cannot answer. If you
name one computer and it cannot answer, the search reports an error. Use
`mail.submit` instead of `mail.request` for a note that needs no reply.

Pass the handle or its full `id`. The ID includes the computer's identity so two
sessions with the same local ID stay distinct. The recipient can reply with
`mail.submit` using the full `session` from the letter. If the recipient goes
offline after discovery, the sender queues the letter on disk and retries for up
to a day. A queued receipt does not mean the recipient has read it.

## Recovery workshop

### Read an offline copy

At the session's home, choose **offline copies** in the desktop session window
menu or run:

```sh
albedo replicate SESSION_ID iris fern
albedo replicate SESSION_ID --stop
```

The list replaces the previous destinations. The copies include committed
history, uploads and artifacts. They update in the background and can lag.
Stopping replication takes effect on each holder when it next hears from the
owner. A copy is not a backup with independent retention.

When the owner is unreachable, `albedo` lists its copies under **saved copies ·
read only**, and enter opens one to read. The web client also lists them, shows
the holder and last sync time, and hides the composer. It can use the freshest
reachable copy and offers downloads rather than running saved artifacts. **Retry
owner** checks for the live session. The CLI on a holder uses its own saved copy
for these reads if `iris` cannot be reached:

```sh
albedo --on iris sessions
albedo --on iris sessions read SESSION_ID 5
```

An access refusal does not trigger this fallback. No send, resume or tool runs
from a read-only copy. To let another computer run the session, configure
failover separately.

### Protect a session with three voters

Use the same build on all three machines. Choose one fixed group. Each machine
runs the command naming the **other two**. For `opal`, `iris` and `fern`:

```sh
# on opal
albedo failover group iris fern
# on iris
albedo failover group opal fern
# on fern
albedo failover group opal iris
```

Allow the group to elect a leader. Create the workspaces on both standbys first.
Configure the same provider profile on each if they need to run turns. At the
owner, use the full UUID of an idle, standalone session:

```sh
albedo failover SESSION_ID --standby iris:/src/app --standby fern:/work/app
albedo failover status SESSION_ID
```

This is an opt-in, restricted mode. Enable it only for a session that can
continue with plain text inputs. Protected sessions reject uploads, shell and
side commands, configuration changes, ordinary moves and other incompatible
mutations. Enrollment requires a clean session with no pending inputs,
unanswered tools, active jobs, family links or active integrations. Some
extension data also makes a session ineligible. There is no automatic failback
or in-place replacement of a previously active session.

All three computers must save the initial checkpoint. The checkpoint includes
native session state, not an arbitrary checkout, live process or machine
credentials. Each home can protect up to 16 sessions, with a 128 MiB limit per
checkpoint. After a successful turn, the owner needs a majority to publish the
next checkpoint. `idle` means the session is ready for takeover. `busy` means a
turn has reserved the session or the next checkpoint is not yet safe. No voter
can start a new turn without a majority.

When both survivors lose contact with an idle owner, a standby with that exact
checkpoint can take ownership. Use the `owner` ID from `failover status` with
`albedo --on OWNER resume SESSION_ID`. The previous owner refuses new work. A
standby that already has a live or older session with that ID will not replace
it. A `promoting` session waits for the import to finish. Check `reason` if a
session stays unavailable. Never remove the guard files, restore an older voting
log or start a second writer to force a takeover.

### Review an interrupted turn

If the original owner crashes while `busy`, the survivors cannot tell whether a
command took effect. They do not rerun it. Bring that owner back, check
`albedo failover status SESSION_ID`, inspect the original transcript, and verify
and settle any external effects. Only then, on that same owner, use the exact
revision just reviewed:

```sh
albedo failover reconcile SESSION_ID --revision N --confirm-effects
```

This requests a new checkpoint. It never retries an input or a tool. A stale
revision, an unanswered tool, an unfinished job or a pending input prevents
release. During `reviewing`, no new turn starts. If sealing fails, check the new
revision and reason before trying again. Without the owner and a verifiable
terminal state, the session stays blocked.

## Moving a checkout

Use this for an ordinary, unprotected session. The session workspace and the
destination repository must be Git worktree roots. Both need the same configured
remote URL. The default remote name is `origin`.

In the web client, pick the computer on the line above the composer. **Context
and repo** pushes a new branch and checks it out there in a new worktree, or in
a new clone when that computer has no copy. Unpushed commits and edited files
go. New files stay unless you select them under **change**. **Just the context**
moves the session into the copy already there. A session in the middle of a turn
moves when the turn ends. For another remote or an existing folder, use
`/cd iris:/src/review` and choose **prepare Git checkpoint**.

In the CLI, preview the changes first:

```sh
albedo handoff SESSION_ID
albedo handoff SESSION_ID --push STATUS_ID --path src/main.rs \
  --to iris --repo /src/app --cwd /src/review --branch albedo/review
albedo handoff status TRANSFER_ID
albedo handoff finish TRANSFER_ID
```

Review unpushed history as well as dirty and untracked files. The count uses
local tracking refs, without fetching. The preview ID binds approval to the
reviewed state. A change requires a fresh preview. The push publishes HEAD,
including unpushed commits, plus the working copy of each explicit `--path`.
Without any `--path` it publishes HEAD alone. The source checkout and index stay
in place. Use a new `albedo/` branch and a new worktree path with an existing
parent. The destination verifies the exact commit. Inspect the move's checklist
before `finish`.

If the push succeeded but the move did not, inspect the recorded branch, commit
and target worktree. Once the checkout is verified, use
`albedo handoff move SESSION_ID iroh://MACHINE_ID/src/review` to retry the move
without pushing again.
