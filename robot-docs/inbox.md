# Inbox

A session's inbox is its queue. Everything the session will read waits there in
order, and nowhere else:

- A person's messages with their attachments, editor prompts, and continuations.
- Letters between agents, webhook deliveries, Discord events, and
  [MCP Events](../extensions/mcp/README.md#upstream-events).
- Scheduled prompts, notes from extensions and the daemon, and the kernel's
  notices about its namespace.
- Job and cell completion notices, shell command receipts, and the notice a turn
  resumed after a restart reads first.

[`mail.gleam`](../apps/albedo/src/albedo/records/storage/mail.gleam) owns the
`mail` table in storage, and
[`inbox.gleam`](../apps/albedo/src/albedo/records/storage/inbox.gleam) turns
rows into submissions and queue items. The session keeps no queue of its own. It
holds only the rows its running turn took, until the commit that writes them
marks them delivered.

Some inputs are written directly during a turn or state change rather than
queued in the inbox. A running turn writes the model's own output, tool results,
and hook context after a call. Session state changes write notes in the same
commit as the change itself, including model switches, capability or context
updates alongside the pinned prompt, rewind summaries, image fitting, and
salvaged output from an interrupted reply.

## Posting an input

[`sdk/input`](../packages/albedo_sdk/src/albedo_sdk/input.gleam) is the single
interface an extension or daemon module uses to give a session something to
read. An `Input` specifies the recipient, the sender, the input kind, the model
text, the display line shown to users, the delivery timing, and an optional
deduplication key.

An extension posts an input through the `input.Inbox` capability on its context,
such as `daemon.inbox.post(daemon.storage, input)`. Calling `post` stores the
row in its own transaction, whereas `post_in` stores it inside the caller's
transaction so the input commits together with the producer's own records, or
neither commits. Producers use `post_in` alongside records such as a webhook
delivery, a Discord message's channel cursor, an MCP Events cursor, or a
schedule advance. `input.note` builds a note.

An extension can file related `event` rows under its own grouping and call
`defer_events_in` in the posting transaction. The row's deadline can delay an
idle turn started only by held events. A typing hint can extend a pending window
without posting a row. Unlike a person's edit hold, these deadlines do not stop
a running turn from reading steering rows. See
[Discord message bursts](../extensions/discord/README.md#message-bursts).

| From                   | Who                                                                  |
| ---------------------- | -------------------------------------------------------------------- |
| `Person`               | The person the session works for                                     |
| `Agent(session, name)` | Another agent session                                                |
| `Outside(name)`        | Someone outside the daemon, such as a webhook sender or Discord user |
| `Daemon(origin)`       | The daemon or an extension (`origin` labels it)                      |

| Key           | Meaning                                                                           |
| ------------- | --------------------------------------------------------------------------------- |
| `Unkeyed`     | Every post stores a row                                                           |
| `Once(k)`     | The row's ID is `k`, and posting `k` again stores nothing, even after it was read |
| `Filed(k, g)` | Same as `Once(k)`, and the row is filed under `g`, the producer's grouping        |
| `Latest(k)`   | A newer post under `k` replaces the row still waiting under that key              |

Calling `withdraw` removes a waiting row posted under a key from the queue, and
withdrawing a row that has already been read changes nothing. Calling `waiting`
returns which keys are still waiting. Both operations keep the session rule used
by history reads, meaning a handle can withdraw from or read the queue of the
session it is bound to, and can access another session's queue only when its
extension declares `Correspondence`.

A post reaches any session under `Inbox`. A post refused because the inbox is
full returns `Full`, which each producer reports in its own terms. Producers
never name rows, positions, or session actors.

The SDK does not import the inbox's daemon module. Instead,
[`inbox.extension_inbox`](../apps/albedo/src/albedo/records/storage/inbox.gleam)
and [`mail.letters`](../apps/albedo/src/albedo/records/storage/mail.gleam) build
`input.Inbox` and `mail.Letters` records of daemon functions. The host passes
them as capabilities in each context that may post or read letters:

- `extension.Setup.inbox` reaches initializers. The webhooks, Discord, and mail
  extensions create the inbox tables first because their own tables refer to
  them. Webhooks also moves deliveries stored before the inbox into it.
- `extension.Startup.inbox` reaches startup callbacks, such as the Discord
  manager that posts gateway messages.
- `extension.Daemon.inbox` reaches services.
- `extension.Preparation` carries `letters`, not an inbox, for owned managed
  contributions.
- `host.Context` carries `inbox` and `letters` for kernel host routes.

Each operation runs the daemon's code on the caller's connection, so commit and
after-commit order match a direct call. Daemon modules call `mail.post_input`,
`mail.post_input_in`, and `mail.withdraw` directly. Do not keep an inbox in
process-wide state, and do not build another one in an extension.

### Reading and filing letters

Producers that inspect the status of their posts read them through
[`sdk/mail`](../packages/albedo_sdk/src/albedo_sdk/mail.gleam) rather than
running SQL on `mail`:

- `statuses_in` reads letters by ID, which is a `Once` key.
- `queued_in` reads the letters still waiting for given sessions.
- `undelivered_in` and `delivered_in` page the letters filed under one grouping
  by whether they were delivered.
- `file_in` assigns a grouping key to earlier unkeyed letters posted by a
  producer, while leaving letters that already have a key unchanged.

A filed letter stores its grouping in `key`, the same column that `Latest` uses,
so filing adds no extra column for transfers to carry. Partial indexes on `key`
index delivered and undelivered rows separately. Choose a grouping that no
`Latest` key of the recipient can equal, such as a prefixed ID.

All four `sdk/mail` functions run on the caller's connection, require the
`Inbox` capability, and execute statements in core's
[`mail`](../apps/albedo/src/albedo/records/storage/mail.gleam) beside the inbox
schema ([core table operations](extensions.md#core-table-operations)).
`sdk/mail` enforces capabilities and the session rule, and `file_in` checks the
recipients of the letters it found before filing them inside the caller's
transaction. These queries keep the session rule used by history reads, so a
handle reaches letters for the session it is bound to and can reach another
session's letters only when its extension declares `Correspondence`
([extension capabilities](extensions.md#extension-capabilities)). Webhooks reads
the letters for its deliveries this way
([extension storage](extensions.md#extension-storage)).

Letters between agents go through `host.Context.send_mail`, which
[`kernels.gleam`](../apps/albedo/src/albedo/runtime/boot/kernels.gleam) binds to
the calling session and
[`forwarding.send`](../apps/albedo/src/albedo/records/transfer/forwarding.gleam).
It resolves the address, forwards to another daemon when needed, and posts the
letter. The [`mail.Letters`](../packages/albedo_sdk/src/albedo_sdk/mail.gleam)
capability in a context reads which requests a session owes and has open under
the same session rule.

### Direct mesh mail

[Session discovery](../extensions/agents/README.md#mesh-discovery) returns a
[qualified address](../apps/albedo/src/albedo/platform/mesh/address.gleam) for
another computer: its 64-character endpoint ID, `~`, and the session ID. A bare
session ID follows the existing local, move and correspondent lookup. The sender
verifies current membership and stores direct mail in `mail_outbox` with the
qualified recipient and a pinned `iroh://ID/` destination. An offline peer need
not answer for the outbox to accept mail.

The [receiving controller](../python/runtime/services/mesh/api.py) replaces the
peer header with the identity authenticated by the stream. The daemon checks the
destination and qualifies the sender itself before recording `mail_remote`. A
repeated delivery acknowledges the original letter ID. Request counts and
replies use the full address, including for
[automatic answers](../apps/albedo/src/albedo/session/turns/session_turn.gleam).
The [loopback exercise](../test/manual/mesh/mail.py) covers an unrelated pair of
sessions, discovery, offline delivery, restart, responses and revocation.

### Other inputs

The session itself stores two inputs directly. It stores a person's input in the
transaction that records its operation receipt (`inbox.insert`, see
[operations](operations.md)), and it stores the restart notice at the front of
the queue (`inbox.post_first`).

The model reads each letter as
[`mail.text`](../apps/albedo/src/albedo/records/storage/mail.gleam) frames it:
an event in `<event>`, an agent's letter in `<mail>`, and question answers in
the `<answers>` block the questions ledger writes. Each frame passes the text
inside through
[`letter.enclosed`](../packages/albedo_sdk/src/albedo_sdk/letter.gleam), which
turns every closing tag of those envelopes, in any case or spacing, into
`<\/event>` and every opening one into `&lt;event`, and leaves other tags such
as `<events>` alone. A sender's text therefore cannot end its block and open one
that looks like another sender's, such as a Discord instructor's message. A
webhook's preview goes through it too, under its `[webhook …]` line. A producer
that writes one of these envelopes itself passes its inner text through
`letter.enclosed` too, as the letter that merges children stopped together
(`child_failure.batch`) does. An agent's answers to a question set arrive in its
`<mail>`, so the questions ledger writes them without an `<answers>` tag of
their own.

## Rows

A row waits while its `delivered_at` and `dropped_at` are null. Its `position`
orders the waiting rows of one recipient. A new row goes last, and the restart
notice goes first. `deliver` says when the session reads it, and `key` names a
`Latest` row. A person's input carries its whole submission in `payload`,
attachments included, and the user-visible line in `display`. The inbox clears
`payload` when the row is delivered or dropped. The row's ID matches its
operation receipt's ID.

[`sdk/letter`](../packages/albedo_sdk/src/albedo_sdk/letter.gleam) names the
kinds and the deliveries. The kind says what a row is, and the delivery says
when it is read:

| Delivery    | Meaning                                                                    | Default for                                       |
| ----------- | -------------------------------------------------------------------------- | ------------------------------------------------- |
| `steer`     | Joins a running turn at its next step                                      | `chat`, `continue`, agent letters, `event`, `job` |
| `wait`      | Waits for the running turn to end                                          | `webhook`                                         |
| `alone`     | Takes a turn of its own                                                    | `acp`                                             |
| `next_turn` | Joins a running turn at its next step, and never starts one                | `note`                                            |
| `attach`    | Joins a running turn at its next step, and writes immediately when at rest | `shell`                                           |

A producer may choose another delivery. For example, a Discord channel
configured to wait for the turn posts `event` rows with delivery set to `wait`.
A resting session starts a turn for `steer`, `wait`, and `alone` rows.

A row in `mail`
([`mail.gleam`](../apps/albedo/src/albedo/records/storage/mail.gleam)) starts in
`Waiting` and reaches one of two terminal storage states, `Delivered` or
`Dropped`. `Held` and `Taken` are logical views over waiting rows whose
`delivered_at` and `dropped_at` columns are still null.

```mermaid
stateDiagram-v2
    [*] --> Waiting : post or insert
    Waiting --> Held : hold_input on typed message
    Held --> Held : renew hold or failed edit
    Held --> Waiting : edit_input, release_input, or matching HoldLapsed
    Held --> Dropped : queue drop or input cancel
    Waiting --> Taken : opening or steering batch selected
    Waiting --> Dropped : withdraw, queue drop, cancel, bounce, or Latest replace
    Taken --> Delivered : commit_operations and mail.receive succeed
    Taken --> Waiting : commit fails and surviving rows return
    Taken --> Dropped : producer withdraw before commit
    Taken --> Delivered : another commit delivers it first; steering skips it
    Delivered --> [*]
    Dropped --> [*]
```

`Held` combines the actor's `state.held` deadline map in
[`session_queue.gleam`](../apps/albedo/src/albedo/session/turns/session_queue.gleam)
with `mail.held_until`, stopping `session_shared.queued` at the first held row.
`Taken` records rows held in memory in `state.active_submissions` during an
opening commit
([`session_turn.gleam`](../apps/albedo/src/albedo/session/turns/session_turn.gleam))
or steering commit
([`session_worker.gleam`](../apps/albedo/src/albedo/session/turns/session_worker.gleam)),
keeping them out of `inbox.waiting` and `QueueDrop` while still allowing keyed
producer withdrawal (`mail.withdraw` on rows with null `payload`) before the
commit lands.

These inbox row states are separate from durable operation states in
[`operations.gleam`](../apps/albedo/src/albedo/records/storage/operations.gleam),
which tracks admission `Status` (`Accepted`, `Rejected`), receipt `Delivery`
(`Awaiting`, `Committed`, `Cancelled`), and `TurnState` (`Running`, `Completed`,
`Interrupted`, `Failed`, `Abandoned`).

A scheduled prompt is a `chat` row from `schedule`, so it steers like a typed
message and its final text stays in the session transcript instead of delivering
automatically to external channels. The posted prompt text tells the model to
call a channel's send API explicitly when it needs to notify externally, while
the transcript labels the sender `scheduled` and keeps the short
`[scheduled <kind> #<id>]` prefix. A heartbeat skips a busy session.

The registry's dispatcher delivers scheduled prompts on its tick. It asks the
`due` callback of every declared extension's `SchedulePlugin`, quarantined ones
included, for occurrences due now. Core reads them with `runtime.schedules`, and
the
[schedule extension](../extensions/schedule/src/albedo_ext_schedule/extension.gleam)
reads due schedules from its own table. For each occurrence the dispatcher
checks the session's move state and calls the occurrence's `advance` in the same
transaction that posts the prompt. A failed `due` read is logged and the next
tick reads again. See
[`dispatch_schedules`](../apps/albedo/src/albedo/session/registry/dispatcher.gleam)
and the [plugin contract](plugins.md#daemon-contributions).

## Reading the queue

The session reads its inbox whenever it makes a turn decision, including when a
row arrives, when a turn ends, at each step of a running turn, and when the
session loads. It first calls `mail.index` to read an index of waiting rows it
has not taken, containing each row's ID, kind, delivery, and stored byte count.
The rules in `turn.gleam` select from that index, and `inbox.take` reads only
the selected rows in full:

- `turn.opening` picks the rows a new turn starts with. An `alone` row goes by
  itself, and rows ahead of an `alone` row go without it. Rows with deliveries
  that never start a turn go ahead of the rows that start the turn, so the
  starting row is the last input the model reads, and each group keeps its queue
  order.
- `turn.steering` picks the rows that join the running turn at its next step. No
  steering rows join a turn started by `alone`.
- `turn.attached` picks the rows that a resting session writes into its
  transcript immediately without starting a turn, such as shell receipts and
  notes left for a moved session about late arrivals.
- `turn.left_behind` picks the rows that a session that moved away writes into
  its transcript for readers on the target daemon, covering every row that never
  starts a turn. The dispatcher settles any rows that would start a turn by
  refusing or forwarding agent letters and dropping everything else with a
  reason.

A turn an [external agent](acp-client.md#request-boundaries) runs has a step
only where a python result is stored, since the agent builds its own requests.
There it takes the steering rows, hands the agent the rows that only ride along
(`turn.rides`) with the result, and sends the rest as a prompt. Where it has no
result to carry them, it takes only the rows `turn.steering_starters` picks,
which would start a turn of their own, and leaves the others waiting.

Each batch takes at most 64 rows and 32 MiB of stored bytes, and the first row
is always taken. A new turn whose bounds stop short of any row that starts a
turn takes the first such row too. The rest wait in the inbox for the next step
or turn, so a session's memory does not grow with its queue.

Sending an agent letter (`mail.post` or `mail.insert`, including `mail.submit`
and `mail.request`) to a closed child or peer is rejected and names the closed
session. When
[`family.close`](../apps/albedo/src/albedo/records/storage/sessions/family.gleam)
closes a session, queued `task`, `request`, and `message` letters waiting in its
inbox are dropped and a bounce notice letter (`message`) is sent back to each
local open sender (`mail.bounce_closed_in`).

A closed agent leaves any remaining unread rows (such as letters already sent
from outside, answers, and notices of its finished jobs and cells) in its inbox,
and reads none of them. In particular, a job that finishes after the close does
not wake it to keep working. It still reads a person's input and the daemon's
notes.

## Telling the session

1. A producer posts the row, using its own transaction when it has records to
   commit together with the row.
2. Once that transaction commits, the session is notified
   ([`store.after_commit`](../packages/albedo_sdk/src/albedo_sdk/store.gleam),
   `mail.put`). When a running session starts, it registers a listener with
   `mail.register`. On notification, it rereads its inbox, publishes the queue
   change, and starts a turn when it is at rest and a waiting row requires one.
   A running turn reads the row at its next step or when it ends. An event filed
   for a burst can restart a request that is still being prepared or has not
   shown output or started a tool, joining that request through the normal
   steering batch.
3. If the session is not running, `mail.waiting` wakes the registry's
   dispatcher. The dispatcher also runs on its tick, loads each session holding
   a waiting row that starts a turn (`mail.recipients`), and settles the rows of
   a session that moved to another daemon. A row that does not start a turn
   never makes the dispatcher load a session.
4. A session reads its inbox when it loads, and starts a turn when a waiting row
   requires one.
5. The commit that writes a row into the transcript marks it delivered
   (`mail.receive`). A row withdrawn after a new turn took it fails that commit;
   the session then starts the turn again with the rows that still wait, without
   reporting a blocked inbox (`withdrawn_since_taken`). For a running turn, the
   [steering commit](../apps/albedo/src/albedo/session/turns/session_worker.gleam)
   checks the selected rows on the writer just before delivery (`mail.settled`).
   It skips rows that stopped waiting, dropped or delivered by another commit,
   and commits the rest in order, so each row reaches the transcript once and
   the turn goes on. If none remain, the worker receives no new input. A missing
   row still fails the commit. `mail.receive` keeps refusing a row that no
   longer waits, which is what stops a second delivery.

Children that fail together land in one turn. A resting parent waits 400 ms
after a child's failure letter arrives so failure letters from sibling children
can join the same turn. A child or peer that cannot start a turn at all, such as
one whose provider account needs sign-in, sends the same kind of letter to each
agent with a `task`, `request`, or `message` waiting in its inbox, once per
distinct reason while it keeps retrying every 15 seconds (`failed_queued`).

Store the input before notifying the session, and notify only after the commit.
Do not pass a submission directly to a session, because an input that skips the
inbox is lost on restart and stays invisible to the queue.

## Notices

A finished job or background cell whose result nobody read is posted as a `job`
row that joins the running turn at its next step, while the model can still act
on the result, and starts a turn when the session rests. If it waited until the
turn ended, the model would only receive it after already reporting to the user.

The kernel's [`albedo_notices`](../python/runtime/cells/albedo_notices.py)
chooses each notice's key and sends `{key, display, text}` to `jobs.completed`
or `cells.completed`.
[The SDK](../packages/albedo_sdk/src/albedo_sdk/notice.gleam) posts the notice
as `Once` under that key. The job route also accepts metadata from local and
remote jobs so kernels can deliver notices across daemon upgrades. The kernel
watches the notice until everything it names was read, awaited, or stopped here,
then withdraws it by key (`jobs.withdraw`, `cells.withdraw`). A cell awaits
`albedo_notices.settle` for local watchers before it reports its result. A
[remote job](../python/bindings/execution/albedo_plugins/remote.py) can
acknowledge a read asynchronously, so the withdrawal can still race the next
steering commit. The kernel never learns row IDs and never polls.

In SSH command mode,
[the fallback job](../python/bindings/execution/albedo_plugins/remote_commands.py)
retries a completion post with the same key. If the reply was lost, the job
watches that key immediately so reading the result during the retry delay
withdraws a notice the daemon may already have stored.

A kernel started before notice keys outlives a daemon upgrade and keeps the
older protocol until it is replaced. Such a kernel sends no key, keeps the key
returned by the route, withdraws by `ids`, and asks `jobs.waiting` or
`cells.waiting` which notices still wait. The routes accept all of it, so a job
or cell that finishes across an upgrade still reports. A kernel upgraded to the
new bundle stops running the old bundle's watchers, so a notice it posted may
still start a turn after its result was read.

The kernel's own notice (variables restored or lost, or a restart) is a note
from `kernel` posted under `Latest("kernel-notice")`
(`session_namespace.set_notice`), so a newer notice replaces one no turn has
read yet.

A finished shell command's receipt is the person's own input, posted `Once`
under the command's ID (`shell_commands.receipt`), and posted again for any
receipt a session finds unattached when it loads. A successful attachment
removes the command from the session's pending list, whether it happens while
idle, at turn opening or during steering. Delivery to the provider is separate.
[`shell_commands.gleam`](../apps/albedo/src/albedo/records/commands/shell_commands.gleam)
keeps the command's output and its attachment and delivery state.

## Ending a turn without user-facing output

A letter, a notice, or an event often needs no user-facing output once the model
finishes handling it. `end_turn(reason="", *, force=False)`, a core kernel name
in [`albedo_cells.py`](../python/runtime/cells/albedo_cells.py) (`no_reply()` is
an alias), ends such a turn without user-facing output once its step's tool
calls finish. It refuses if the current cell has written to stdout or stderr or
attached media, and returns that output and media with the error. Call
`end_turn()` in a separate silent cell after reviewing that result, or pass
`force=True` to end the turn without seeing it.

On success, `end_turn` calls `cells.end_turn`
([`kernel/cells`](../apps/albedo/src/albedo/kernel/commands/cells.gleam)), which
raises the running turn's quiet slot (`turn.quiet`, through
`command.QuietTurn`). The call names the turn that ran the cell. The daemon
sends that ID with each cell (`turn` in the `execute` frame), the cell's capture
keeps it, and a copy run by `cells.run` inherits it. When that turn has ended,
as it may have for a backgrounded cell, the call fails with
`"the turn that ran this cell has ended"` and a later turn goes on untouched. A
turn resumed after a daemon restart is a new turn. A kernel started before the
daemon sent the ID names no turn, and its call quiets whichever turn is running.
Outside a cell, such as in an event filter, `end_turn` raises without calling
the daemon. `cells.no_reply` stays accepted on the host route for kernels
started before the rename, and `end_turn` falls back to it if an older daemon
refuses `cells.end_turn` as unknown.

When the step's tool calls finish, the turn ends without another model request
unless steering inputs or a `Stopping` hook hold it open. It also continues when
another cell of the step printed, attached media or failed, because the model
has not read that result yet (`result_view.unread`). A blocking question ends
the turn regardless (`turn.waiting`), and the model reads the output with the
answer. A backgrounded cell lets the turn end, because it wakes the session when
it finishes. The same holds for a turn an external agent runs, whose prompt is
[cancelled](acp-client.md#request-boundaries) as it ends. When the turn
continues onto another step, its quiet state resets for that step, so subsequent
steps stay active and must call `end_turn()` again if they should also end
without user-facing output. The optional `reason` stays in the cell and is sent
nowhere. Without a running turn, the call fails with `"no turn is running"`.

- The quiet slot belongs to the step that raised it and resets whenever steering
  or a `Stopping` hook continues the turn, and each new turn starts without it.
- Outside a child's obligation to its parent, `end_turn()` (`quieted`) skips the
  agents extension's `"You owe a reply to"` block so a deliberate stop is
  honored, while an unanswered non-crossed `mail.request` still forwards the
  run's last words (`conversation.last_assistant_text`), sending
  `"(finished without writing anything)"` rather than an earlier turn's text. A
  child owing its parent still receives reminders unless a background job or
  backgrounded cell wake is pending.
- Job and cell notices end with `albedo_notices.IDLE`, which tells the model it
  can run as many cells as it needs and call `end_turn()` when finished.

## Managing the queue

The mail extension serves the queue in
[`mail/queue.gleam`](../extensions/mail/src/albedo_ext_mail/queue.gleam), and
`/queue` opens it. The terminal client shows it as a page with drop (`ctrl+x`),
move to the front (`ctrl+t`), and clear actions. The web client's queue panel
uses the same routes. [The OpenAPI document](../docs/openapi.yaml) has them
under `/extensions/mail/sessions/{session_id}/queue`.

- The session owns its queue. The routes read and edit it through the
  `command.Context` that `extension.Daemon.session_state` returns for the
  session (`command.QueueRead`, `QueueDrop`, `QueueArrange`), and the edits are
  made in the inbox itself. The service's handle is bound to no session, so
  those operations need `Correspondence`, which the mail extension declares
  ([extension capabilities](extensions.md#extension-capabilities)).
- Dropping a person's input cancels its receipt, as cancelling the input does.
- A dropped row stays as a record, so a `Once` key dropped from the queue, such
  as a Discord message on catch-up or a repeated webhook delivery, is not posted
  again.
- A row the running turn already took cannot be dropped or moved.
- When what waits changes, the session publishes an `extension` invalidation for
  the queue page's URL (`queue.url`).

A stop cancels a person's waiting inputs. Every other row stays in the inbox and
can start the next turn. Clear the queue to drop them all.

## Editing a waiting message

A person fixes a message they sent while the agent works by editing it where it
waits. The input resource exposes `inputs/{input_id}/hold` and
`inputs/{input_id}/edit` in
[`http_sessions.gleam`](../apps/albedo/src/albedo/http/sessions/http_sessions.gleam):

- A hold (`session.hold_input`) keeps a person's typed message from being read
  while they edit it. The session's queue stops at the first held row
  (`queued`), so neither it nor anything behind it joins the running turn or
  starts the next one, preserving the order the person sent things in.
- A hold lasts `session.hold_ms` and is renewed by asking again. An unrenewed
  hold lapses and the message is read as it was, so a client that goes away
  cannot keep the queue stopped. Holds persist in `mail.held_until`, survive a
  restart, and restore a clamped timer for the remaining window.
- An edit (`session.edit_input`) replaces the waiting message body while keeping
  the same ID, receipt, and queue position, and releases the hold. Pasted text
  and files of the edit are saved under a key of their own, so an edit that
  races with reading the message never overwrites a file referenced by the
  already-read version.
- Both operations return `409 input_not_waiting` if the running turn already
  took the message or if it was already delivered or cancelled. Only typed
  messages are held or edited.

Cancelling one waiting message without touching the turn uses the queue's drop
action, not `inputs/{input_id}/cancel`, which interrupts a turn that input
started.

Both clients edit a person's own queued message the same way. Pressing Up in an
empty composer holds the latest waiting message and loads it with its
attachments into the composer, keeping any existing draft until the edit ends.
Enter saves the edit, Escape lets the message go as it was, and submitting an
empty composer drops it.

The terminal client keeps this behavior in
[`composer.go`](../cli/internal/tui/composer.go). The web client keeps it in
[`transcript.svelte.ts`](../web/src/lib/transcript/transcript.svelte.ts). Its
queue panel shows a pencil icon on your waiting messages (clicking the text
edits too), and its remove button (`×`) loads the message back into the composer
instead of dropping its text. Besides the messages it sent itself, the web
client edits any item the queue marks `editable`, meaning a typed message whose
full text fits in the queue item without images, files, pasted text, or skills
that an edit from the queue would lose.

The web composer keeps the queue edit separate from the session's ordinary
draft. It shows when a hold or save is pending and keeps the submitted edit
visible until the save settles. Slash and shell syntax go into the edited
message as text. A failed save returns that text and its attachments to the same
session's draft.

When the chat unmounts during an edit, it releases the hold and puts the edit in
the draft, while a save already in flight still settles for its original
session. Reloading the page keeps the saved ordinary draft text, while the queue
edit and its attachment bytes live in memory.

## Limits

The inbox holds at most 1000 waiting rows per session (`mail.pending_limit`),
counting every kind. A person's input that finds it full is rejected with
`429 queue_full`. A letter producer gets the error and keeps its own record. A
due schedule is not advanced and tries again on the next tick. The queue page
reads and lists only the first 200 rows (`command.QueueRead` takes the limit)
and counts the rest.

## Storage upgrades

[`mail_kinds`](../apps/albedo/src/albedo/records/storage/migrations/mail_kinds.gleam)
copies an older table into the current kind check. Older event kinds encoded
delivery timing inside the kind value, and the copy splits each row into `event`
or `note` plus its delivery timing. It keeps the `mail_remote` rows that cascade
from the old table.

[`pending_inputs_inbox`](../apps/albedo/src/albedo/records/storage/migrations/pending_inputs_inbox.gleam)
moves inputs from the retired `pending_inputs` table into the inbox at startup,
and again for imported sessions when a transfer activates. Mail imported from a
daemon that already assigned queue positions keeps those positions unless the
same session also carries legacy pending inputs. Legacy pending inputs keep
their saved queue order even when their timestamps tie or go backwards. At
startup, the mail schema assigns positions by arrival when it adds the position
column, and later startups retain existing queue positions. See
[storage migrations](migrations.md).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Durable operation admission](operations.md)
- [Session attachment](sessions.md)
- [Agents](agent-sessions.md)
- [Questions](questions.md)
- [Webhooks](../extensions/webhooks/README.md)
- [Photon iMessage](../extensions/photon/README.md)
- [Discord](../extensions/discord/README.md)
- [Plugins](plugins.md)
