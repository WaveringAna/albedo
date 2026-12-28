# albedo_ext_honcho

`albedo_ext_honcho` syncs enrolled conversations to Honcho and recalls human
peer memories on user prompts. The `honcho` extension is off by default, has no
extension dependencies, declares `Selection`, `History`, `Sessions`,
`Providers`, and `Invalidate`, and creates `honcho_bindings`,
`honcho_boundaries`, `honcho_discord_jobs`, `honcho_fork_runs`, `honcho_forks`,
`honcho_outbox`, `honcho_owner_epochs`, and `honcho_receipts`. Each table
cascades from `sessions(id)`, directly or through its parent binding or fork, so
session deletion needs no `CleanPlugin`.

- [`albedo_ext_honcho.gleam`](src/albedo_ext_honcho.gleam) exports `extension()`
  with zero arguments. In built-in extension order
  ([`extensions.gleam`](../../apps/albedo/src/albedo/assembly/composition/extensions.gleam)),
  `honcho` starts before `discord`. At startup, `start` registers
  `peers.discord_memory()` and looks up `peers.discord_gateway()` through
  [`albedo_sdk/peers`](../../packages/albedo_sdk/src/albedo_sdk/peers.gleam).
- [`config.gleam`](src/albedo_ext_honcho/config.gleam),
  [`sign_in.gleam`](src/albedo_ext_honcho/sign_in.gleam), and
  [`oauth.gleam`](src/albedo_ext_honcho/oauth.gleam) manage settings (`honcho`:
  `workspace`, `humanPeer`, `assistantPeer`, optional `endpoint`), device OAuth
  login, and single-use refresh token rotation. They read canonical
  `accounts.honcho` accounts in `creds.json`, which renew through
  `credentials.renew` in
  [`albedo_sdk/credentials`](../../packages/albedo_sdk/src/albedo_sdk/credentials.gleam)
  under the settings lock and are marked with `credentials.refuse` when the
  sign-in is rejected. They keep a read-only fallback to the top-level legacy
  `honcho` section (`honcho.apiKey`). An expired legacy OAuth grant refreshes
  under the settings lock (`settings_store.lock`) and is promoted into
  `accounts.honcho` through `credentials.update_section`, which then removes the
  legacy section. Give each daemon its own sign-in.

## Enrollment and operator commands

[`delivery.gleam`](src/albedo_ext_honcho/delivery.gleam) supervises the worker
under `OneForOne` (`restart_tolerance(intensity: 10, period: 60)`). Preparation
reads only the session's transcript boundary (`history.snapshot`); `published`
acquires the grant and binds (`ledger.opening_at` + `ledger.bind`) only when
`selection.deliverable` permits Honcho.
[`operator.gleam`](src/albedo_ext_honcho/operator.gleam) serves `/honcho`
actions on `/extensions/honcho/sessions/{session_id}`:

- `/honcho backfill` queues earlier transcript messages (skipping legacy turns
  without saved original text) using a durable scan cursor.
- `/honcho bind` re-binds after a destination change or session move (moves
  leave bindings on the source daemon).
- `/honcho retry` and `/honcho resend` either retry paused delivery after
  checking for an existing receipt by source key, or authorize a potentially
  duplicate send.
- `/honcho clone` and `/honcho cancel-clone` copy fork parent history through
  [`forks.gleam`](src/albedo_ext_honcho/forks.gleam) using captured checkpoint
  maps, preserving the child's stable ID and passing
  `reasoning.enabled = false`.

Disabling Honcho for an active standing session revokes its local grant and
clears queued owner and Discord jobs (`retire_session`) while preserving
`honcho_bindings` and `honcho_receipts` across re-enable and forks. Importing or
moved sessions neither acquire grants nor enqueue or deliver work. Rewinding
drops unsent parts past the cut.

Grant checks inside writer transactions read the global default that core
selection publishes to SQLite: the ledger through
`selection.with_effective_default`, and Discord capture
([`discord.gleam`](src/albedo_ext_honcho/discord.gleam)) through
`selection.default_in`. They never read `extensions.json`, whose settings lock
core configuration holds while it waits for the writer.

## Delivery, recall, and Python binding

- [`client.gleam`](src/albedo_ext_honcho/client.gleam) owns Honcho v3 HTTP
  requests, timeouts and failure classification. Its JSON codecs come from
  [`honcho.openapi.yaml`](honcho.openapi.yaml). Run
  `nix develop -c extensions/honcho/generate.sh` from the repository root after
  changing the spec. Pass `--check` to check for drift. The codecs use the
  shared `albedo_wire` JSON helpers and accept additional response fields.
  Receipt reconciliation reads the ID and source key. Fork copying also requires
  the original peer, content and timestamp.
- [`worker.gleam`](src/albedo_ext_honcho/worker.gleam) runs bounded concurrent
  per-session delivery workers (`max_running = 8`, at most one in-flight task
  per `#(Kind, session)`), FIFO queueing, `dirty` wake coalescing, per-key retry
  timers, and linked worker tasks with trapped exits. Queued text splits at
  25,000 Unicode scalars per part, delivered outside the database when
  `selection.deliverable` holds.
- A prompt hook queries the human peer on user prompts and adds up to 4,000
  Unicode scalars as a hidden note. **Honcho observations** in web settings or
  `/v` in the TUI display that note.
- [`honcho.py`](../../python/bindings/services/albedo_plugins/honcho.py) and
  [`client.gleam`](src/albedo_ext_honcho/client.gleam) expose
  `await honcho.status()` and `await honcho.ask(question)` (3-second connect
  timeout and 60-second total timeout).

## Discord senders and audiences

[`albedo_ext_honcho.gleam`](src/albedo_ext_honcho.gleam) connects to Discord at
runtime through
[`albedo_sdk/peers`](../../packages/albedo_sdk/src/albedo_sdk/peers.gleam)
instead of wiring in
[`extensions.gleam`](../../apps/albedo/src/albedo/assembly/composition/extensions.gleam).
Because `honcho` starts before `discord` in built-in extension order, startup
registers `peers.discord_memory()` (`DiscordMemory` with `capture` and `wake`)
before `discord` starts reconciling.

Honcho checks `peers.lookup_status(host.peers, peers.discord_gateway())` for
attachment state and uses `peers.lookup` for allowance and reply delivery:

- `Present(peer)` queries Discord bot attachment and epoch (`peer.attachment`),
  checks reply permission (`peer.allowed`), and sends `!recall` answers
  (`peer.reply`).
- `NotInstalled` treats sessions as unattached (`Ok(#(None, ""))`).
- `Starting` or `Unavailable` (such as when `discord` is quarantined) fails
  `attachment` closed with `Error("Discord attachment state is unavailable")` so
  owner-memory export, operator recall, `honcho.ask`, and `honcho.status` cannot
  resume with an empty epoch, and pending Discord jobs retry instead of being
  discarded.

In [`worker.gleam`](src/albedo_ext_honcho/worker.gleam) (`discord.step` in
[`discord.gleam`](src/albedo_ext_honcho/discord.gleam)), unauthorized jobs
(`Ok(False)` from `authorized`) are discarded before calling `reply`. A
`!recall` answer is sent at most once, because Discord's send has no idempotency
token. `send_recall` marks the job dispatched in the transaction that rechecks
its authorization, before calling `reply`:

- A reply that fails with `NotSent`, such as when the bot is offline or not yet
  connected, or `discord_gateway` is no longer present, clears the mark. The job
  then retries with backoff, asking Honcho again.
- A successful reply, or one that fails with `MaybeSent` after a send began,
  consumes the job.
- A job still marked dispatched on a later step, such as after a restart during
  the send, is dropped without sending. The drop comes before the retry
  deadline, configuration, and authorization checks, so none of them can keep it
  queued.

When attached to a Discord bot, each channel, DM, and thread uses a separate
Honcho peer per `(bot, epoch, channel, user_id)` (where `epoch` rotates on bot
attach, detach, or token change, and remote sessions also key by `grant_token`)
and supports `!recall <question>` directly in Discord. By default, ordinary
transcript export, operator recall, and `honcho.ask` pause while a bot is
attached. Attaching keeps the session's existing transcript and notes.

For a trusted audience, turn on **owner memory on Discord** in Honcho's
extension settings (`honcho.allowDiscordOwnerMemory` in `extensions.json`). This
daemon-wide opt-in allows Honcho-enabled Discord sessions to export eligible
transcript entries and recall the operator's private memories. Anyone who can
read bot replies may receive those memories. Discord's scoped sync and `!recall`
continue independently.

Run `/honcho bind` after an attachment change to start ordinary sync at a new
transcript boundary. Turning the setting off pauses owner sync and recall.
Operations that already read the enabled setting may complete. Malformed Honcho
settings leave owner memory inactive and show the configuration error in
`/honcho status`.

Re-enabling the toggle allows pending export for an unchanged attachment and
grant the next time the worker runs, such as on a session turn, an already
scheduled retry, or daemon startup. Run `/honcho retry` to wake the worker
without a turn. Disable Honcho for the session to revoke its grant and discard
pending work.

See [Discord extension](../discord/README.md).

## Related pages

- [Discord extension](../discord/README.md)
- [Hooks](../../robot-docs/hooks.md)
- [Outbound network routes](../../robot-docs/network.md)
- [All robot docs](../../robot-docs/README.md)
