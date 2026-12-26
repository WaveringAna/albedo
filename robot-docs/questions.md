# Questions

[The questions extension](../extensions/questions/src/albedo_ext_questions/extension.gleam)
lets a model ask a set of structured questions. A top-level session asks the
person. Any session can ask another agent. The asker either stops until the
answers arrive or keeps working.

## Python

[The Python plugin](../python/bindings/session/albedo_plugins/questions.py)
exposes `await ask(questions, blocking=True, title=None, to=None)` and the
`questions` object with `ask`, `list`, `get`, `answer`, `dismiss`, `withdraw`,
and `wait`. Host refusals raise `QuestionsError`.

Each question is a dict with `question` and optional `id`, `label`, `options`,
`multi`, `recommended`, and `placeholder`. An option is a label string or a dict
with `label` and optional `description`. A question without options takes free
text.
[The types module](../packages/albedo_questions/src/albedo_questions/types.gleam)
validates a set and holds its bounds: one to eight questions, at most six
options each, and the text limits named by its `max_` constants. It fills a
missing `id` with `q1`, `q2`, and so on, and rejects duplicate ids.

`to=None` asks the person.
[RPC handling](../extensions/questions/src/albedo_ext_questions/rpc.gleam)
refuses that from a session that has a family record, so a subagent passes
`to="parent"` or another agent's name or session id. It also refuses a session
asking itself and a target that is closed.

A blocking `ask` raises the turn's quiet slot, as
[`end_turn`](inbox.md#ending-a-turn-without-user-facing-output) does, so the
turn ends when the cell's step finishes, even when another cell of the step left
output the model has not read. Put no dependent work after it in the same cell.
`blocking=False` returns at once and the turn continues. `questions.wait(id)`
turns an open set the caller asked into a blocking one and raises the quiet
slot. `questions.withdraw(id, reason="")` closes a set the caller asked.

## Suggested sessions

`await questions.suggest(suggestions, title="Suggested sessions")` offers the
person one to six sessions to start. Each suggestion is a dict with `name`,
`task`, and `model`, and optional `description`, `effort`, `tier`, `role`,
`cwd`, and `worktree`, with the meanings `agents.start` gives them. The daemon
checks each model when the agent suggests it. A subagent cannot suggest
sessions.

The suggestions are stored as a set with one question whose options each carry a
`start`. The set never blocks, and `answer` refuses it. When the person chooses
one,
[the service](../extensions/questions/src/albedo_ext_questions/service.gleam)
claims it in the ledger, and
[`starting.run`](../extensions/questions/src/albedo_ext_questions/starting.gleam)
starts the stored session through the
[coordinator](agent-sessions.md#starting-agents) as a root peer owned by the
suggesting session. No model turn runs in between. Like a peer from
`agents.start`, it owes the suggesting session an answer. The answer arrives as
mail and wakes that session, which tells the person what came of the work.

The option's `start.state` moves from `ready` to `starting`, then to `started`
with its `session_id` or to `failed` with an `error`. A claim lets one caller
start each suggestion. A failed one can be tried again, and so can one still
`starting` after five minutes, since the daemon may have stopped before it
recorded the session. In that case the session can already exist, so check the
session list before starting it again. A worktree made for a session that did
not start is removed.

The person can write a note on a suggestion. Sent with the start, it is added to
the new session's task. They can also decline a suggestion, with or without a
note, which sets `start.state` to `declined`. A declined suggestion can still be
started while the set is open. A note sent without starting or declining changes
no state.

Each started session leaves the suggesting session a `NextTurn` note, which
never starts a turn. A decline without a note and a dismissal of the set leave
the same kind of note. A note sent without a start is a message from the person,
so it wakes the suggesting session. The set is answered once every suggestion is
started or declined.

The built-in
[`recent-work` skill](../apps/albedo/priv/skills/recent-work/SKILL.md) uses this
to offer work it finds in sessions, branches, and the remote.

## Answers

An answer maps each question id to an option label, a zero-based option index, a
list of labels and indices, free text, a `{selected, custom, note}` object, or
null. Labels match without regard to case. Text that matches no option is kept
as a custom answer. A question left out is recorded as skipped. An unknown
question id or an index outside the options is refused. A single-select question
keeps one option, and an option wins over custom text given with it.

`note` is what the person adds to an answer, up to the length of a custom
answer. It never counts as the answer: a note with nothing chosen resolves to
`None` with `skipped` set, and the `<answers>` block says that there was no
choice.

`questions.get(id)` returns the set with `.answers`, the selected labels,
indices, custom text, note, and skipped flag for each question, and `.resolved`,
one value for each question: a string, a list of strings for `multi`, or `None`.
A session can read only sets it asked or was asked.

## Delivery

[The ledger](../packages/albedo_questions/src/albedo_questions/ledger.gleam)
settles a set and posts to the [inbox](inbox.md) in one transaction. Each post
uses `Steer` delivery and a `Once` key built from the set id.

- Asking an agent posts `<question-request>` to the target as a request letter.
  If the target's inbox is full, the ask fails with a conflict and no set is
  stored.
- An answer posts `<answers>` to the asking session. It carries one line for
  each question and the typed values as JSON.
- A dismissal posts `<answers status="dismissed">` with the reason, if one was
  given.
- An agent's answer or dismissal reaches the asker as that agent's `<mail>`,
  which frames it already, so it has no `<answers>` tag: its first line names
  the set and, for answers, the `questions.get` call that reads them.
- Withdrawing a set that was addressed to an agent leaves that agent a note. The
  note is best effort, and the withdrawal stands if it cannot be posted.

Only the addressee can answer or dismiss a set. The person answers sets asked
with `to=None`, and the target agent answers the rest. Settling a set that is no
longer open is a conflict. A session can hold 32 open sets it asked. `ask` fails
with `full` beyond that.

A person's client names itself when it settles a set: the terminal client sends
`terminal`, the web client `web`, and a Discord card `discord`. The set keeps
the name as `settled_via`. The `<answers>` block carries it as `via`, and the
transcript line says where, as in "answered CLI auth design in Discord". A
client that sends no name leaves all three without one.

## HTTP

[The service](../extensions/questions/src/albedo_ext_questions/service.gleam)
serves the person's side under `/extensions/questions`. OpenAPI defines the
request and resource fields.

- `GET /sessions/{session_id}` lists the sets that session asked the person.
  `status=open` is the default, and `status=all` includes settled sets.
- `GET /sets/{set_id}` reads one set.
- `POST /sets/{set_id}/answer` and `POST /sets/{set_id}/dismiss` settle a set
  addressed to the person. Both refuse a set addressed to an agent.
- `POST /sets/{set_id}/start` starts the suggestion at a zero-based index. The
  reply is 200 even when the session could not start, so read `start.state`. It
  takes an optional `note`.
- `POST /sets/{set_id}/reply` sends a `note` about a suggestion, declines it
  with `decline`, or both.

A settling request may carry the `revision` it read and a `via` naming the
client. A revision that no longer matches is refused with 409. Promotion by
`questions.wait` changes the revision. Do not replay a settling request
automatically. After a 409, read the sets again.

Asking, withdrawing, waiting, and settling over HTTP each mark the asking
session's listing URL changed. A client re-reads the open sets when an extension
invalidation names a URL under `/extensions/questions/`, and after a stream
reset. The extension also contributes a sidebar glance of the session's open
sets and a `/questions` command.

## Clients

[The terminal dock](../cli/internal/tui/chat/questions/dock.go) takes the
composer's place while a set is open. A new blocking set opens the dock. A set
that does not block arrives folded to one row above the composer when the
composer holds text. Escape folds the dock, and Tab on an empty composer or
`/questions` opens it again. Drafts last as long as their set is open.

In the dock, digits pick options, and any other character starts the person's
own answer, so no letter is a command. Enter moves to the next question and
sends from the review tab or from a single question. Ctrl+Enter or Alt+Enter
sends from anywhere. Space picks an option without sending, and the last row
takes a note. Ctrl+D dismisses the set. Page Up and Page Down still scroll the
transcript.

[The web dock](../web/src/lib/chat/QuestionDock.svelte) sits above the composer
and draws from the store in
[`questions.svelte.ts`](../web/src/lib/runtime/questions.svelte.ts). It is a
form, and each question a fieldset named by its legend, with radios for one
answer and checkboxes for several. Digits pick options, and ↑ and ↓ walk the
options and the field for the person's own answer, taking a single choice as
they land on it. Enter moves to the next question and sends from the last.
Ctrl+Enter or ⌘↵ sends from anywhere, and Escape folds the dock. Both clients
send `{selected, custom, note}` objects and the revision they read. Both keep
the last sets they read when a refresh fails.

A set can also settle where a client hears no notice, as on a Discord card. The
answer still arrives as the person's message, so each client reads the open sets
again when a message lands while it holds one.

Both docks draw a set of suggestions as rows that start their session when
pressed, by a click in the web client or by Enter or a digit in either. In the
terminal, Space opens a note for the row and Ctrl+X declines it. While the note
is open, Enter starts with it and Tab sends only the note. The web rows have a
button for each. All text in the web dock has the size of the chat's text. The
terminal dock returns to the composer as soon as the person types anything else.
An empty chat offers `/recent-work` while its session has that skill, as a
button in the web client and on Tab in the terminal client.

## Discord

`await discord.ask(...)` asks the person the same way and also shows the set as
a card in the bot owner's DM. See
[Discord question cards](../extensions/discord/README.md#question-cards).

## Storage

The `question_sets` table holds each set with its questions and answers as JSON.
The table belongs to the questions extension. Its SQL lives in the shared
[`albedo_questions`](../packages/albedo_questions/README.md) library, which runs
under the owner's handle for any extension that declares it
([shared library tables](extensions.md#shared-library-tables)). `settled_via`
came later as an [additive migration](migrations.md). The extension
[carries a moved session's rows](../extensions/questions/src/albedo_ext_questions/transfer.gleam)
to the destination daemon and deletes a session's rows when the session is
deleted. Rows a deleted session was only the target of stay until their asker
withdraws them. The extension reports how many sets were asked in a window as
its [stats fact](stats.md#extension-facts), through `ledger.asked`.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Inbox](inbox.md)
- [Agents](agent-sessions.md)
- [Terminal client](tui.md)
- [Web client](web.md)
- [Plugins](plugins.md)
- [Discord](../extensions/discord/README.md)
