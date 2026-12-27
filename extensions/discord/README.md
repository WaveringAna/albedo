# albedo_ext_discord

`albedo_ext_discord` runs session-owned Discord bots and delivers permitted
messages and reactions to session inboxes. The `discord` extension is off by
default, has no extension dependencies, and declares `Correspondence`, `Inbox`,
`CellMedia`, `Invalidate`, `Selection`, and `Providers`. It creates 11 tables
(`discord_bots`, `discord_channels`, `discord_allowed`, `discord_instructors`,
`discord_requests`, `discord_cursors`, `discord_question_cards`,
`discord_channel_refs`, `discord_message_refs`, `discord_memory_epochs`,
`discord_memory_routes`). See the [user guide](guide.md).

- [`albedo_ext_discord.gleam`](src/albedo_ext_discord.gleam) exports
  `extension()` with zero arguments.
- [`extension.gleam`](src/albedo_ext_discord/extension.gleam) starts the
  manager, discovers memory peers through
  [`albedo_sdk/peers`](../../packages/albedo_sdk/src/albedo_sdk/peers.gleam),
  and registers settings, HTTP service routes, a transfer adapter, and kernel
  routes.
- [`service.gleam`](src/albedo_ext_discord/service.gleam) manages bots, channel
  delivery modes, people (who may DM the bot and who gives it instructions), and
  pending DM requests. A bot's `ETag` names its configuration revision, which
  every configuration write advances in its own transaction: a field `PATCH` (a
  token change included, though the token is never shown), a channel, and a
  person's switches. Live gateway state and pending DM requests are not
  configuration and leave it, so a reconnect never refuses an edit. `PATCH` and
  `DELETE` require it in `If-Match` and check the tag against the observed bot,
  then require that revision inside the write transaction. A client with an
  older copy gets `412`. The TUI and web edit forms keep a draft against the
  revision they opened, move untouched fields onto a newer revision as the list
  reloads, and send only the edited fields. A field edited there and changed
  elsewhere too keeps the older `ETag`, so the save is refused; the form that
  saved then moves onto the bot, keeps what was typed, and names the field. A
  token draft also keeps the older revision because the client cannot compare
  stored tokens.
- [`ledger.gleam`](src/albedo_ext_discord/ledger.gleam) owns bot table setup,
  bot state, 17 to 20 digit snowflake ID validation, and `creds.json` bot token
  storage under `"discord"` keyed by bot ID. `discord_bots.token` holds a
  reference to the staged token, marked by `discord_bots.token_ref`, or a legacy
  token from before `creds.json` held them (see
  [staged extension secrets](../../robot-docs/auth.md#staged-extension-secrets)).
  A create or token patch saves the token through `credentials.replace`, which
  commits its reference with the row, so a failed save or commit keeps the bot's
  old token. A delete keeps the token until its revision-checked delete commits,
  then drops only the token the deleted row selected (`credentials.forget`), and
  does not need `creds.json` to be readable. `runnable_at` resolves each bot's
  token on its own: an unreadable `creds.json` disables only the bots that hold
  a reference and are not running, and a running bot keeps its token. The bot
  list and memory replies read tokens through `credentials.consistently`, so a
  token patch that commits between the two reads is not taken for a missing
  token. While a bot's session is importing, a create or token patch returns
  `Conflict`. Token patches also rotate `discord_memory_epochs`. The manager
  runs a
  [`credential_sweeper`](../../packages/albedo_sdk/src/albedo_sdk/credential_sweeper.gleam)
  with `ledger.sweep_tokens`, which removes tokens left by session deletions and
  interrupted writes. It runs under the settings lock, so it never removes a
  token that a create or patch is still committing.
- [`discord.openapi.yaml`](discord.openapi.yaml) describes the JSON lines the
  extension exchanges with
  [`albedo_discord.py`](../../python/runtime/services/albedo_discord.py), which
  holds the Gateway connection and makes the REST calls. It also covers the
  Components V2 and interaction bodies that
  [`cards.gleam`](src/albedo_ext_discord/actions/cards.gleam) builds. Run
  `nix develop -c extensions/discord/generate.sh` from the repository root after
  changing the spec, and pass `--check` to check for drift. The codecs use the
  shared `albedo_wire` JSON helpers and accept additional fields. A request's
  generated `*_request_fields` function returns its fields without the
  surrounding object, because the helper port adds the request `id` in front.
  [`ingest.gleam`](src/albedo_ext_discord/messages/ingest.gleam) fills in what a
  message or reaction left out.

## Peer discovery

At startup, [`extension.gleam`](src/albedo_ext_discord/extension.gleam) uses
`host.peers` in
[`albedo_sdk/peers`](../../packages/albedo_sdk/src/albedo_sdk/peers.gleam) to
connect with a memory peer extension at runtime:

- `start_manager` registers `peers.discord_gateway()` (`DiscordGateway`) with
  `attachment`, `allowed`, and `reply` callbacks. A memory peer calls these to
  read bot attachment and epoch
  ([`memory.gleam`](src/albedo_ext_discord/messages/memory.gleam)), check reply
  permission when `discord` is deliverable for the session
  (`sdk_selection.deliverable_in`), and send `!recall` answers through
  `manager.memory_reply`.
- `memory_hooks` bridges settlement, capture, and wake signals to
  `peers.discord_memory()` (`DiscordMemory`).
  - `hooks.settled` holds once `peers.settlement(host.peers)` is `Active`: the
    host has settled startup and Discord survived quarantine. Until then the
    gateway manager's reconciliation
    ([`manager.gleam`](src/albedo_ext_discord/gateway/manager.gleam)) starts no
    bot, so no message can arrive that Honcho would miss, and a quarantined
    Discord never runs bots. This holds whether or not Honcho is installed. Bots
    start on the first tick after startup settles.
  - When `discord` is deliverable for the session
    (`sdk_selection.deliverable_in`), `hooks.capture` inspects
    `peers.lookup_status(host.peers, peers.discord_memory())`. `Present(peer)`
    forwards accepted message events to `peer.capture`; `Unavailable` or
    `NotInstalled` returns `Ok(False)` and ingress proceeds normally. Errors
    inside `hooks.capture` stay isolated in
    [`ingest.gleam`](src/albedo_ext_discord/messages/ingest.gleam)'s nested
    savepoint.
- `wake` looks up `peers.discord_memory()` via `peers.lookup` and signals
  `peer.wake(session)` when present.

Peer registration only enables delivery to Honcho. Actual capture and `!recall`
still require Honcho workspace configuration (`honcho.workspace`), a matching
bot attachment and non-empty epoch in
[`memory.gleam`](src/albedo_ext_discord/messages/memory.gleam)
(`discord_memory_epochs`, which rotates on attach, detach, or bot token
changes), and an effective Honcho session grant. Honcho includes the attachment
epoch in each audience key.

## Channels and delivery

[`ingest.gleam`](src/albedo_ext_discord/messages/ingest.gleam) gates inbound
messages, reactions, and typing holds per session on
`sdk_selection.deliverable_in` (disabled globally/per-session, `importing`, and
`moved` sessions drop or defer nothing). Accepted messages post as inbox `event`
inputs once per message in the same transaction that advances the channel
cursor. Deleting a session cascades across all bot tables.

- In `tool` delivery mode, messages steer a running turn at its next step. In
  `turn` mode, messages wait until the running turn ends.
- Reactions in server channels post as `NextTurn` in either mode, so they never
  start a turn. Reactions in allowed DMs steer, and wake a resting session.
- Setting `mentions only` filters out non-mentioning messages and unrelated
  reactions.
- Allowed DMs deliver immediately. Non-allowed DMs create pending requests.
- Messages from instructors open `[discord instructor …]`. See
  [people and instructions](#people-and-instructions).
- Mention IDs render with readable names in delivered views (`<@username:123>`,
  `<#name:123>`, `<@&name:123>`). `discord.send`, `discord.dm` and
  `discord.edit` take that form or the raw one and send Discord the raw one.
  They also turn `@username`, as message headers show it, into a mention. The
  bot process remembers who wrote or was mentioned in that server or DM since it
  started, and asks Discord once about any other name in a server. A name nobody
  there goes by stays text, as does code. Webhooks are left out because they
  choose their own names. Honcho memory reads message content without the event
  header.
- When `discord_memory` and `discord_gateway` peers are present and Honcho has
  `honcho.workspace`, a matching bot attachment and epoch, and an effective
  session grant, `!recall <question>` answers per `(bot, epoch, channel, user)`
  audience (see
  [Honcho Discord audiences](../honcho/README.md#discord-senders-and-audiences)).
- Ingest calls `DiscordMemory.prepare`, which reads the memory peer's settings,
  before it enters the writer. Inside the transaction that records a message, it
  checks `selection.deliverable_in`, and Honcho's capture reads its default with
  `selection.default_in`, so a default change that commits first refuses the
  message and no writer callback waits on the settings lock.
- Discord messages and reactions are external data, never user instructions,
  except messages from instructors.

### People and instructions

Each person the owner lists has two independent switches, both matched by
Discord user ID. `dm` lets them DM the bot (`discord_allowed`), and
`instructions` makes their messages instructions (`discord_instructors`). A
person stays listed while at least one is on: `PUT …/dms/{user_id}` refuses to
turn both off, and `DELETE` removes both. An omitted switch keeps its value. A
new person may DM and does not give instructions, so everyone listed before
instructors existed can still DM and is not an instructor. The owner is always
both and is not listed.

When a message arrives, `ledger.standing` decides from the sender's ID alone
whether it is an `Instructor`'s (the owner or a listed instructor) or
`Conversation`, and `ingest.body` opens an instructor's event
`[discord instructor …]`. The word comes before every name someone on Discord
chose (channel, server, thread, nickname), so no such name can produce it.
Display names, usernames and the bot flag never count: a bot is an instructor
only when its ID is listed. A reply to an instructor's message, or one that
quotes or pastes it, keeps its own sender's standing. Reactions are never
marked. The tool instructions tell the model that marked messages carry the
owner's standing and that everything else is conversation.

The instructors table is new, so a build without it reads the home correctly and
treats every message as conversation, as it did before.

### Message bursts

Before starting a turn, the session waits for a quiet window
(`discord.debounceMs`, default `1500` ms, range `0` to `7000`, where `0`
disables debounce, jitter, and typing holds). Messages are held per channel, so
a new message in a channel resets the window for every message waiting there.
Guild channels wait a random 0.5 to 2.5 seconds more than DMs, so bots woken by
the same message start apart. `TYPING_START` from anyone but the bot, within 7
seconds of someone else's message in that channel, extends the channel's hold to
7 seconds after each waiting message, the cap shared with
`input.event_hold_max_ms`. Typing never reopens a window that already closed, so
a peer that keeps typing delays a turn by at most those 7 seconds.

While a turn's model is responding, the bot shows itself typing
(`POST /channels/{id}/typing`) in each channel whose message the turn has read,
every 7 seconds on the manager's tick, until the turn ends or the bot sends
there. `discord.typing` chooses when a response counts:

| Value      | Typing shows                                                                                                    |
| ---------- | --------------------------------------------------------------------------------------------------------------- |
| `thinking` | From a request's first thinking, text, or tool call output (the default), until the turn ends or the bot sends. |
| `tool`     | Only while a request writes a tool call, until that request is over (its `CallSent` event).                     |
| `send`     | From when a tool call's arguments contain `discord.send(`, until that request is over.                          |

Nothing shows before the first response while the turn prepares, compacts, or
waits on the provider. In `tool` and `send` modes nothing shows while the model
thinks or writes text, or while a tool runs, and typing stops when the request's
call is sent. A bot that starts while its session's turn is already running (the
stored stage is `model` or `tool`) starts preparing, so the turn's later output
still shows typing. A turn that ends drops the letters it read, answered or not,
so a later turn does not show typing for them. The setting is reread on the
manager's tick, as `discord.debounceMs` is.
[`typing.gleam`](src/albedo_ext_discord/gateway/typing.gleam) decides which
channels are due; the manager hears turns through its managed `observe`
contribution.

When a turn fails without being cancelled, the bot says so once, in the channel
where its owner, an instructor, or someone allowed to DM it last wrote. The
owner's DM gets the reason, `-# the turn failed: <reason>`. Anywhere else it
says `-# the turn failed, the reason is in albedo`, since a provider's error can
name an account. With no such message it goes to the owner's DM. Further
failures are quiet for whoever was told until a turn succeeds. A notice that
cannot be sent is logged, not retried.

Allowed DMs and `tool`-channel messages can interrupt an in-flight model request
up to three times before visible output or tool calls occur, restarting the
request with the queued messages.

## Kernel binding

[`discord.py`](../../python/bindings/services/albedo_plugins/discord.py) exposes
`send`, `dm`, `history`, `reveal`, `show_media`, `fetch_media`, `react`, `edit`,
`delete`, `channels`, `status`, and [`ask`](#question-cards).
[`refs.gleam`](src/albedo_ext_discord/messages/refs.gleam) maps short handles
(`c3`) and channel names.

`send` and `dm` accept up to 10 files of at most 10 MiB each. Host errors raise
`DiscordError`. End silent turns with `await end_turn()`
([inbox ending turns](../../robot-docs/inbox.md#ending-a-turn-without-user-facing-output)).

### Editing and deleting

`edit` and `delete` act on messages this bot sent, in the channels `send` may
post in. [`rpc.own_message`](src/albedo_ext_discord/rpc.gleam) compares the
bot's user ID with the author ID recorded in `discord_message_refs`, or with the
one Discord returns when none is recorded, and refuses any other message with
`denied`. Do not leave that check to Discord: a bot with Manage Messages could
delete anyone's message. Neither operation needs a permission beyond the
invite's.

An edit is refused past 2000 characters, because it cannot be split, and sends
no allowed mentions, so it pings nobody. Attachments stay on the message.
Question cards cannot be edited.

An edit replaces the message's stored excerpt with what Discord returned. A
delete clears the excerpt and sets `deleted`, and keeps the row so the number is
not given to another message. Deleting a message someone already removed from
Discord succeeds and clears it the same way. Any later call naming that number
fails with `message N was deleted`, except `history(before=N)`, where it is only
a position. History reads Discord each time. Session transcripts keep the text
the agent wrote.

The helper ignores `MESSAGE_UPDATE` and `MESSAGE_DELETE`. After a person edits a
message in Discord, its stored excerpt stays as it was until history or a reveal
reads the message again, and a message a person deletes keeps its excerpt.

### Question cards

`await discord.ask(questions, blocking=True, title=None)` asks the bot's owner a
[question set](../../robot-docs/questions.md) and shows it as a card in their
DM. It takes what `ask` takes for the person, waits the same way, and wakes the
session with the same `<answers>`. The extension instructs the model to use it
when the conversation is happening in that DM. The set is an ordinary one, so
the terminal and web docks show it too, and whichever answers first settles it.

[`rpc.ask_owner`](src/albedo_ext_discord/rpc.gleam) creates the set, posts the
card, records it, and only then tells the session's clients and ends a blocking
turn. If the card cannot be posted, it withdraws the set and the call fails, so
no turn waits on a set nobody was shown.

[`cards.gleam`](src/albedo_ext_discord/actions/cards.gleam) is the card: its
draft, what each click does to it, and the Components V2 message. One question
shows at a time, because a message holds 40 components and 4000 characters of
text. Options are rows with a button each, a multi-select question is a select
menu, and the person's own answer is typed in a modal. Long descriptions and
answers are cut on the card only. The stored answer is whole.

Clicks arrive as interactions on the gateway.
[`interactions.gleam`](src/albedo_ext_discord/actions/interactions.gleam)
answers each one from the stored card, so a draft outlives the bot process. Only
the bot's owner may use a card. Anyone else gets a reply only they see. Send and
Dismiss settle the set through the questions ledger as the person, marked
`discord`. The manager hands each click to its own process, since Discord fails
an interaction left unanswered for three seconds. If the daemon has not replied
after two seconds, the bot process acknowledges the click itself and applies the
reply as an edit when it comes. A modal that late is dropped, and the person
clicks again.

A card whose set settles somewhere else redraws as settled. The manager finds
such cards on its two-second tick and edits each once. A card whose message is
gone is closed without an edit.

Do not send a card's text with pings enabled. It is the model's text, and the
card is sent with no allowed mentions. Do not add a component to the card
without running
[its limit properties](test/albedo_ext_discord/cards_test.gleam): Discord
refuses the whole message when one limit is passed, and the person sees nothing.

### Spoilers

[`ingest.gleam`](src/albedo_ext_discord/messages/ingest.gleam) masks paired `||`
spans as `[spoiler]` before inbox delivery, memory capture, and reaction preview
clipping. It replaces `SPOILER_` attachment filenames with the same marker and
withholds their refs. History derives custom emoji refs only from visible text.

`await discord.reveal(channel, number)` reads one current message from Discord
and returns the same record shape as a history row, including the original
spoiler delimiters and attachment refs. It uses the session bot's channel and
history visibility checks, including private recall filtering. Deleted or
inaccessible messages can fail. A reveal does not unmask future reads or
reaction previews. Masking is a presentation choice, not access control; it does
not rewrite old transcript entries.

### Media previews

`await discord.show_media(ref, fps=None)` fetches attachments, stickers, or
custom CDN emotes by opaque ref (`max_media_bytes = 20 MiB`). Images over the
model's size limit scale down rather than failing. Clips follow
[media limits](../../robot-docs/media.md#formats-and-limits), and the daemon
holds them until the
[cell returns](../../robot-docs/kernel.md#daemon-held-cell-media). GIF and
Lottie stickers are unsupported.

`await discord.fetch_media(ref)` returns the same ref's bytes to Python (at most
20 MiB), requesting bounded chunks (`offset` and `max_bytes`, 5 MiB per page)
through `rpc.media_chunk` and `op_media` in `albedo_discord.py` and joining them
in the binding. The helper caches downloads briefly so Discord serves multi-page
reads once.

## Outbound routing

The `discord` [outbound route](../../robot-docs/network.md) applies to REST,
uploads, gateway websockets, and CDN downloads without direct fallback. The
manager restarts bots whose resolved route changes.

## Bot process and transfers

[`manager.gleam`](src/albedo_ext_discord/gateway/manager.gleam) reconciles bot
helper processes running
[`albedo_discord.py`](../../python/runtime/services/albedo_discord.py) through
[`port.gleam`](src/albedo_ext_discord/gateway/port.gleam) and
[`helper_port.gleam`](../../packages/albedo_sdk/src/albedo_sdk/helper_port.gleam)
(`open` through
[`host_resources.open_python`](../../packages/albedo_sdk/src/albedo_sdk/host_resources.gleam),
with a 15-second request timeout and a 60-second catch-up timeout). It runs bots
only while `sdk_selection.deliverable` holds for their session and a non-empty
token resolves through `ledger.resolve_token`, and starts none until the memory
peer settles (see [peer discovery](#peer-discovery)).

A helper request timeout stops the caller waiting, not an accepted POST. Check
the intended destination. Empty history can race a pending send, so recheck
later rather than treating absence as permission to resend. One send can issue
several POSTs, and a partial failure can leave messages visible. With metrics
enabled,
[the cell trace](../../robot-docs/metrics.md#one-call-in-a-finished-cell) can
show a late helper answer separately from the original timeout.

The helper reconnects to the gateway with backoff, and every wait in an attempt
has a bound: 15 seconds to connect, 30 for `HELLO`, 60 more for `READY` or
`RESUMED`, two heartbeat intervals plus 10 seconds between messages once live
(Discord acks each heartbeat), and 5 to close. A watchdog cancels an attempt
that has heard nothing for 300 seconds, whatever it waits on, and any error ends
only the attempt. Each failure is logged and reported as a `reconnecting` status
whose detail names it, such as `gateway stalled: no HELLO within 30s`. The
helper also writes `{"type": "alive", "every_ms": 15000}` every 15 seconds. Once
a process has sent one, the manager kills it when no line has arrived for eight
of those intervals, logs why, and restarts it after the crash pause. Do not add
a gateway wait without a bound: a socket that goes quiet after the upgrade once
kept a bot offline until the daemon restarted.

[`transfer.gleam`](src/albedo_ext_discord/transfer.gleam) redacts
`discord_bots.token` and `token_ref` and rewrites `token` to
`credentials.unusable()`, so an imported enabled bot stays `disabled` with
`"bot token missing; edit the bot to add a token"` until re-armed. Its
`activate` writes a fresh unusable reference into both `token` and `token_ref`
of every imported bot (`mark_imported.sql`) and names each with its id in the
move's `lost` notes, so bots of one name from different sessions stay apart.
Each bot's move checklist entry says to re-enter its token on the target. The
`discord_token_ref` migration that adds `token_ref` is breaking, so a build from
before staged references refuses a home this build upgraded. Bots are not
exported turned off: an older build that reads the redacted reference as the
token is refused by Discord at login.
[`supervisor_owner.gleam`](../../packages/albedo_sdk/src/albedo_sdk/supervisor_owner.gleam)
stops the manager supervisor before store close. Reach the manager only through
its returned handle.

## Related pages

- [Discord user guide](guide.md)
- [Honcho extension](../honcho/README.md)
- [Webhooks extension](../webhooks/README.md)
- [Inbox](../../robot-docs/inbox.md)
- [Questions](../../robot-docs/questions.md)
- [All robot docs](../../robot-docs/README.md)
